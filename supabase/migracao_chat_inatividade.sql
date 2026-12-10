-- ============================================================
-- CHAT WHATSAPP — sai do atendimento quem para de responder
-- (10/12/2026). Idempotente. Rodar DEPOIS de migracao_chat_distribuicao.sql.
--
-- Decisão do usuário (10/12/2026): "Se funcionário passar mais de 30 min
-- sem responder e continuar chegando mensagem, desliga ela."
-- Motivo: a Terezinha ficou em "Estou em atendimento" até as 22 h sem
-- olhar o app (sem push no aparelho); quando a Wanessa saiu, todo
-- cliente ficou com ela e o repasse de 3 min não tinha pra quem mandar.
--
-- A regra (vendedor com "Estou em atendimento" ligado):
--  * "última ação" = a mais recente entre: ligou o atendimento, mandou
--    mensagem pelo app, ou assumiu/resolveu/passou adiante uma conversa;
--  * "chegada" = conversa distribuída/repassada para ela, ou mensagem de
--    cliente numa conversa dela, depois da última ação;
--  * desliga quando a PRIMEIRA chegada sem ação tem 30 min ou mais E
--    ainda chegou alguma coisa nos últimos 30 min ("continua chegando").
--    Quem ficou parado sem cliente nenhum não é desligado.
-- Ao desligar: as conversas em andamento dela vão para os colegas ativos
-- (ou para a fila, e o alerta de 5 min vai para todos os vendedores),
-- push para ela e para o gestor, e registro em chat_plantao_desligados.
--
-- Roda dentro de chat_alertas_espera (a cada minuto, n8n): sem mudança
-- no n8n.
--
-- Para desligar a regra:   update chat_config set inativo_min = null where id = 1;
-- Para mudar o tempo:      update chat_config set inativo_min = 45 where id = 1;
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_redistribuir_de(uuid)') is null then
    raise exception 'Rode antes migracao_chat_distribuicao.sql.';
  end if;
end $$;

-- ---------- CONFIGURAÇÃO ----------
alter table chat_config add column if not exists inativo_min integer default 30;
alter table chat_config drop constraint if exists chat_config_inativo_min_check;
alter table chat_config add constraint chat_config_inativo_min_check check (inativo_min is null or inativo_min >= 5);

-- quando a pessoa ligou "Estou em atendimento" (conta como ação: quem
-- acabou de ligar não é desligado pelo que chegou antes)
alter table chat_plantao add column if not exists desde timestamptz;

-- ---------- REGISTRO ----------
create table if not exists chat_plantao_desligados (
  id bigserial primary key,
  usuario uuid not null references auth.users(id) on delete cascade,
  desligado_em timestamptz not null default now(),
  sem_resposta_desde timestamptz,
  chegadas integer
);
alter table chat_plantao_desligados enable row level security;
create index if not exists chat_plantao_desligados_em on chat_plantao_desligados (desligado_em);

-- ---------- QUEM ESTÁ PARADO ----------
-- Só leitura: serve também para conferir antes de ligar a regra
--   select * from chat_inativos(30);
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
    join chat_eventos e on e.responsavel = b.usuario and e.tipo in ('distribuiu', 'repassou')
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

-- ---------- DESLIGA ----------
create or replace function chat_desligar_inativos()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; r record; g record; v_nome text;
begin
  select * into cfg from chat_config where id = 1;
  if not coalesce(cfg.distribuir, false) or cfg.inativo_min is null then return; end if;
  perform chat_travar();

  for r in select * from chat_inativos(cfg.inativo_min) loop
    delete from chat_plantao where usuario = r.usuario;
    insert into chat_plantao_desligados (usuario, sem_resposta_desde, chegadas)
    values (r.usuario, r.sem_resposta_desde, r.chegadas);
    perform chat_redistribuir_de(r.usuario);

    select coalesce(initcap(lower(split_part(btrim(vd.nome), ' ', 1))), 'Vendedor(a)') into v_nome
    from profiles p left join vendedores vd on vd.codigo = p.codigo_vendedor where p.id = r.usuario;

    perform chat_push(r.usuario, 'Você saiu do atendimento',
      cfg.inativo_min || ' min sem responder os clientes. Quando voltar, ligue "Estou em atendimento" no Chat WhatsApp.');
    for g in select id from profiles where role = 'gestor' and expo_push_token is not null loop
      perform chat_push(g.id, coalesce(v_nome, 'Vendedor(a)') || ' saiu do atendimento',
        cfg.inativo_min || ' min sem responder com clientes chegando. As conversas foram para os colegas (ou para a fila).');
    end loop;
  end loop;
end $$;

-- ---------- "Estou em atendimento" grava desde quando ----------
-- (igual à de migracao_chat_distribuicao.sql, mais a coluna desde)
create or replace function chat_definir_plantao(p_ativo boolean)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_ate timestamptz; v_agora timestamp := now() at time zone 'America/Fortaleza';
begin
  if not chat_pode_ver() then raise exception 'Usuário sem perfil.'; end if;
  if not p_ativo then
    delete from chat_plantao where usuario = auth.uid();
    perform chat_redistribuir_de(auth.uid());
    return;
  end if;
  select (v_agora::date + h.fecha) at time zone 'America/Fortaleza' into v_ate
  from chat_horario h where h.dia = extract(dow from v_agora)::integer;
  -- fora do horário (ou dia fechado): vale por 4 h
  if v_ate is null or v_ate <= now() then v_ate := now() + interval '4 hours'; end if;
  insert into chat_plantao (usuario, ate, desde) values (auth.uid(), v_ate, now())
  on conflict (usuario) do update set ate = excluded.ate, desde = excluded.desde;
  perform chat_distribuir_pendentes();
end $$;

-- ---------- A CADA MINUTO ----------
-- Igual à de migracao_chat_distribuicao.sql, mais chat_desligar_inativos()
-- antes da distribuição (o que sair de quem foi desligado já é distribuído
-- no mesmo minuto).
create or replace function chat_alertas_espera()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb; v_tem_plantao boolean;
begin
  perform chat_desligar_inativos();
  perform chat_distribuir_pendentes();
  if not chat_loja_aberta() then return jsonb_build_object('pushes', '[]'::jsonb); end if;
  select * into cfg from chat_config where id = 1;
  select exists (
    select 1 from chat_plantao pl join profiles p on p.id = pl.usuario
    where pl.ate > now() and p.expo_push_token is not null
  ) into v_tem_plantao;

  with novas as (
    update chat_conversas c set alerta_em = now()
    where c.esperando_desde is not null and c.alerta_em is null and not c.nao_atendimento
      and chat_minutos_abertos(c.esperando_desde, now()) >= cfg.alerta_min
    returning c.id, c.responsavel
  ), marcadas as (
    update chat_esperas e set alerta_em = now(), responsavel_no_alerta = n.responsavel
    from novas n where e.conversa_id = n.id and e.fim is null
    returning e.conversa_id
  ), gestor as (
    -- exige alerta_em na espera: as antigas (sem push retroativo) ficam fora
    update chat_esperas e set alerta_gestor_em = now()
    from chat_conversas c
    where e.conversa_id = c.id and e.fim is null and e.alerta_em is not null and e.alerta_gestor_em is null
      and c.esperando_desde is not null and not c.nao_atendimento
      and cfg.alerta_gestor_min is not null
      and chat_minutos_abertos(c.esperando_desde, now()) >= cfg.alerta_gestor_min
    returning c.id
  ), destinos as (
    select n.id, p.expo_push_token as token, cfg.alerta_min as minutos
    from novas n
    join profiles p on p.expo_push_token is not null and (
      p.id = n.responsavel
      or (
        not exists (select 1 from profiles r where r.id = n.responsavel and r.expo_push_token is not null)
        and case when v_tem_plantao
          then exists (select 1 from chat_plantao pl where pl.usuario = p.id and pl.ate > now())
          else p.role = 'vendedor' end
      )
    )
    union
    select g.id, p.expo_push_token, cfg.alerta_gestor_min
    from gestor g join profiles p on p.role = 'gestor' and p.expo_push_token is not null
  ), com_nome as (
    select d.token, d.id, max(d.minutos) as minutos,
      coalesce(nullif(initcap(lower(array_to_string((string_to_array(btrim(cl.nome), ' '))[1:2], ' '))), ''),
               nullif(c.nome_whatsapp, ''), 'Um cliente') as nome
    from destinos d
    join chat_conversas c on c.id = d.id
    left join clientes cl on cl.codigo = c.codigo_cliente
    group by d.token, d.id, cl.nome, c.nome_whatsapp
  ), por_aparelho as (
    select token, count(*) as total, min(nome) as nome, max(minutos) as minutos from com_nome group by token
  )
  select jsonb_agg(jsonb_build_object(
    'to', token,
    'title', case when total = 1 then nome || ' está sem resposta' else total || ' clientes sem resposta' end,
    'body', 'Esperando há mais de ' || minutos || ' min no Chat WhatsApp.'
  )) into v from por_aparelho;
  return jsonb_build_object('pushes', coalesce(v, '[]'::jsonb));
end $$;

-- ---------- PERMISSÕES ----------
revoke execute on function chat_inativos(integer), chat_desligar_inativos() from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- quem seria desligado agora:
-- select * from chat_inativos(30);
-- quem já foi desligado:
-- select d.*, vd.nome from chat_plantao_desligados d join profiles p on p.id = d.usuario
-- left join vendedores vd on vd.codigo = p.codigo_vendedor order by d.id desc;
