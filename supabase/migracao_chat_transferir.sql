-- ============================================================
-- CHAT WHATSAPP — "Transferir para…" e ajuste do desligamento por
-- inatividade (10/12/2026). Idempotente. Rodar DEPOIS de
-- migracao_chat_inatividade.sql.
--
-- Decisões do usuário (10/12/2026):
--  * Desligar quem está 30 min sem responder SÓ SE houver outro vendedor
--    em atendimento. Se só tiver ela, fica ligada. (Na 1ª versão a
--    Terezinha foi desligada sozinha e tudo foi para a fila.)
--  * Desligar é só desativar o "Estou em atendimento", não é punição:
--    sem push para o gestor; a pessoa vê o aviso no app e, no celular,
--    recebe um push; o registro fica em chat_plantao_desligados.
--  * "Transferir para…": escolhe a pessoa na lista de quem está em
--    atendimento (além do "Passar adiante", que segue o rodízio).
--  * Repasse continua em 3 min.
--  * Não bloquear quem liga o atendimento sem push: a maioria atende
--    pelo computador (site), que não recebe push.
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_inativos(integer)') is null then
    raise exception 'Rode antes migracao_chat_inatividade.sql.';
  end if;
end $$;

-- ---------- HISTÓRICO: novo tipo 'transferiu' ----------
alter table chat_eventos drop constraint if exists chat_eventos_tipo_check;
alter table chat_eventos add constraint chat_eventos_tipo_check
  check (tipo in ('assumiu', 'devolveu', 'resolveu', 'reabriu', 'distribuiu', 'repassou', 'transferiu'));

-- Igual à de migracao_chat_distribuicao.sql, mais 'transferiu' (com quem
-- transferiu em usuario: não conta como "assumida" de ninguém).
create or replace function chat_trg_evento()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare v_motivo text := nullif(current_setting('chat.motivo', true), '');
begin
  if new.situacao is distinct from old.situacao then
    insert into chat_eventos (conversa_id, tipo, usuario, responsavel)
    values (new.id, case when new.situacao = 'resolvida' then 'resolveu' else 'reabriu' end, auth.uid(), old.responsavel);
  end if;
  if new.responsavel is distinct from old.responsavel and new.situacao = 'aberta' then
    if v_motivo in ('distribuiu', 'repassou') and new.responsavel is not null then
      insert into chat_eventos (conversa_id, tipo, usuario, responsavel, anterior)
      values (new.id, v_motivo, null, new.responsavel, old.responsavel);
    elsif v_motivo = 'transferiu' and new.responsavel is not null then
      insert into chat_eventos (conversa_id, tipo, usuario, responsavel, anterior)
      values (new.id, 'transferiu', auth.uid(), new.responsavel, old.responsavel);
    else
      insert into chat_eventos (conversa_id, tipo, usuario, responsavel, anterior)
      values (new.id, case when new.responsavel is null then 'devolveu' else 'assumiu' end, auth.uid(),
              coalesce(new.responsavel, old.responsavel), old.responsavel);
    end if;
  end if;
  return null;
end $$;

-- ---------- QUEM ESTÁ PARADO (transferência também é chegada) ----------
create or replace function chat_inativos(p_min integer)
returns table (usuario uuid, ultima_acao timestamptz, sem_resposta_desde timestamptz, ultima_chegada timestamptz, chegadas integer)
language sql stable security definer set search_path = public, pg_temp as $$
  with ativos as (
    select pl.usuario, pl.desde
    from chat_plantao pl join profiles p on p.id = pl.usuario and p.role = 'vendedor'
    where pl.ate > now()
  ), base as (
    select a.usuario, greatest(
      coalesce(a.desde, '-infinity'),
      coalesce((select max(m.criado_em) from chat_mensagens m
                where m.autor = a.usuario and m.direcao = 'enviada'), '-infinity'),
      coalesce((select max(e.criado_em) from chat_eventos e where e.usuario = a.usuario), '-infinity')
    ) as ultima_acao
    from ativos a
  ), chegadas as (
    select b.usuario, b.ultima_acao, e.criado_em as quando
    from base b
    join chat_eventos e on e.responsavel = b.usuario and e.tipo in ('distribuiu', 'repassou', 'transferiu')
                       and e.criado_em > b.ultima_acao
    join chat_conversas c on c.id = e.conversa_id and not c.nao_atendimento
    union all
    select b.usuario, b.ultima_acao, m.criado_em
    from base b
    join chat_conversas c on c.responsavel = b.usuario and c.situacao = 'aberta' and not c.nao_atendimento
    join chat_mensagens m on m.conversa_id = c.id and m.direcao = 'recebida'
                         and m.criado_em > greatest(b.ultima_acao, c.atribuida_em)
  )
  select usuario, max(ultima_acao), min(quando), max(quando), count(*)::integer
  from chegadas
  group by usuario
  having min(quando) <= now() - make_interval(mins => p_min)
     and max(quando) > now() - make_interval(mins => p_min)
$$;

-- ---------- DESLIGA (só se houver outro vendedor em atendimento) ----------
-- Quem está parado há mais tempo sai primeiro; a conta de "outro ativo" é
-- refeita a cada uma, então de dois parados só um sai e o outro fica.
create or replace function chat_desligar_inativos()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; r record;
begin
  select * into cfg from chat_config where id = 1;
  if not coalesce(cfg.distribuir, false) or cfg.inativo_min is null then return; end if;
  perform chat_travar();

  for r in select * from chat_inativos(cfg.inativo_min) order by sem_resposta_desde loop
    continue when not exists (
      select 1 from chat_plantao pl join profiles p on p.id = pl.usuario and p.role = 'vendedor'
      where pl.ate > now() and pl.usuario <> r.usuario
    );
    delete from chat_plantao where usuario = r.usuario;
    insert into chat_plantao_desligados (usuario, sem_resposta_desde, chegadas)
    values (r.usuario, r.sem_resposta_desde, r.chegadas);
    perform chat_redistribuir_de(r.usuario);
    perform chat_push(r.usuario, 'Atendimento desligado',
      'Passou ' || cfg.inativo_min || ' min sem resposta e um colega ficou com as conversas. '
      || 'Quando voltar, ligue "Estou em atendimento" no Chat WhatsApp.');
  end loop;
end $$;

-- ---------- APP: meu atendimento ----------
-- ativo + quando foi desligado hoje pela regra (para o aviso na tela).
create or replace function chat_meu_atendimento()
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  with eu as (
    select exists (select 1 from chat_plantao where usuario = auth.uid() and ate > now()) as ativo
  )
  select jsonb_build_object(
    'ativo', eu.ativo,
    'inativo_min', (select inativo_min from chat_config where id = 1),
    'desligado_em', case when not eu.ativo then (
      select max(d.desligado_em) from chat_plantao_desligados d
      where d.usuario = auth.uid()
        and (d.desligado_em at time zone 'America/Fortaleza')::date = (now() at time zone 'America/Fortaleza')::date
    ) end
  )
  from eu
  where chat_pode_ver()
$$;

-- ---------- APP: quem está em atendimento (lista do "Transferir para…") ----------
create or replace function chat_em_atendimento_lista()
returns table (usuario uuid, nome text, esperando integer)
language sql stable security definer set search_path = public, pg_temp as $$
  select pl.usuario, coalesce(vd.nome, 'Vendedor(a)'),
    (select count(*) from chat_conversas c
     where c.responsavel = pl.usuario and c.situacao = 'aberta'
       and c.esperando_desde is not null and not c.nao_atendimento)::integer
  from chat_plantao pl
  join profiles p on p.id = pl.usuario and p.role = 'vendedor'
  left join vendedores vd on vd.codigo = p.codigo_vendedor
  where pl.ate > now() and chat_pode_ver()
  order by 2
$$;

-- ---------- APP: transferir ----------
create or replace function chat_transferir(p_conversa bigint, p_para uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_de text;
begin
  c := chat_conversa_visivel(p_conversa);
  perform chat_travar();
  if c.situacao <> 'aberta' then raise exception 'A conversa está resolvida.'; end if;
  if not chat_em_atendimento(p_para) then
    raise exception 'Essa pessoa não está mais em atendimento. Escolha outra.';
  end if;
  if not chat_passar(c.id, p_para, 'transferiu') then return; end if;

  select coalesce(initcap(lower(split_part(btrim(vd.nome), ' ', 1))), 'Um colega') into v_de
  from profiles p left join vendedores vd on vd.codigo = p.codigo_vendedor where p.id = auth.uid();
  if p_para is distinct from auth.uid() then
    perform chat_push(p_para, 'Passou para você: ' || chat_nome_push(c.id),
      coalesce(v_de, 'Um colega') || ' transferiu a conversa. Responda no Chat WhatsApp.');
  end if;
end $$;

-- ---------- PERMISSÕES ----------
revoke execute on function chat_meu_atendimento(), chat_em_atendimento_lista(), chat_transferir(bigint, uuid)
from public, anon;
grant execute on function chat_meu_atendimento(), chat_em_atendimento_lista(), chat_transferir(bigint, uuid)
to authenticated;
revoke execute on function chat_inativos(integer), chat_desligar_inativos() from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select * from chat_inativos(30);
-- select * from chat_eventos where tipo = 'transferiu' order by id desc limit 10;
