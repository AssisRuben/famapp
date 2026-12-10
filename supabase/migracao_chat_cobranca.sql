-- ============================================================
-- CHAT WHATSAPP — cobrança automática depois do preço (10/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_resolver_paradas.sql
-- (refaz chat_alertas_espera a partir da versão de lá).
--
-- Decisão do usuário (10/12/2026): a loja mandou o preço e o cliente
-- não respondeu -> a mensagem aparece no campo de digitação; se ninguém
-- enviar, sai sozinha. Texto simples, parecido com o de uma pessoa:
-- "Posso mandar entregar?".
-- Dados de 01 a 09/12: de 150 preços, 40 (27%) ficaram sem resposta em
-- 24 h, a loja nunca voltou a falar e nenhum desses clientes comprou em
-- 48 h. 2+1 min seria cedo (63 dos 103 cobrados iam responder sozinhos);
-- aos 30 min, 40 dos 56 cobrados eram os que nunca responderiam.
--
-- Regra (cada conversa, uma vez por dia no máximo):
--  * depois da última mensagem do cliente, a loja mandou um texto com
--    preço ("R$" ou valor com centavos) e, depois dele, nada além do que
--    saiu nos 3 min seguintes (quem continua a conversa já está cuidando);
--  * cliente não escreveu mais nada; conversa aberta, "é atendimento";
--  * aos cobranca_aviso_min (20) min da última mensagem da loja: o app
--    põe o texto no campo e mostra "sai sozinha às HH:MM" + "Não enviar";
--  * aos cobranca_envio_min (30) min: o servidor envia, com a loja aberta
--    e no mesmo dia (preço da noite não vira cobrança de manhã).
-- A mensagem fica marcada como automática (balão "Automática"), sem autor:
-- não é resposta de ninguém e não tira o crédito da compra de quem mandou
-- o preço (crédito vai para a última mensagem COM autor).
--
-- Para mudar o texto: update chat_config set cobranca_texto = '...' where id = 1;
-- Para desligar:      update chat_config set cobranca_envio_min = null where id = 1;
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_resolver_paradas()') is null then
    raise exception 'Rode antes migracao_chat_resolver_paradas.sql.';
  end if;
end $$;

-- ---------- CONFIGURAÇÃO ----------
alter table chat_config add column if not exists cobranca_texto text default 'Posso mandar entregar?';
alter table chat_config add column if not exists cobranca_aviso_min integer default 20;
alter table chat_config add column if not exists cobranca_envio_min integer default 30;
alter table chat_config drop constraint if exists chat_config_cobranca_check;
alter table chat_config add constraint chat_config_cobranca_check check (
  (cobranca_envio_min is null or cobranca_envio_min >= 5)
  and (cobranca_aviso_min is null or cobranca_aviso_min >= 1)
  and (cobranca_envio_min is null or cobranca_aviso_min is null or cobranca_aviso_min < cobranca_envio_min)
  and (cobranca_texto is null or length(btrim(cobranca_texto)) between 1 and 500)
);

-- ---------- MENSAGEM AUTOMÁTICA ----------
alter table chat_mensagens add column if not exists automatica boolean not null default false;

-- Uma linha por preço cobrado (enviada) ou dispensado (cancelada).
create table if not exists chat_cobrancas (
  id bigserial primary key,
  conversa_id bigint not null references chat_conversas(id) on delete cascade,
  preco_msg_id bigint not null references chat_mensagens(id) on delete cascade,
  situacao text not null check (situacao in ('enviada', 'cancelada')),
  mensagem_id bigint references chat_mensagens(id) on delete set null,
  usuario uuid references auth.users(id) on delete set null,
  criado_em timestamptz not null default now(),
  unique (preco_msg_id)
);
alter table chat_cobrancas enable row level security;
create index if not exists chat_cobrancas_conversa on chat_cobrancas (conversa_id, criado_em);

-- ---------- QUAL PREÇO ESTÁ SEM RESPOSTA ----------
-- Sem olhar o relógio: só se a conversa está no ponto da cobrança.
-- base = última mensagem da loja (a contagem dos 20/30 min parte dela).
create or replace function chat_cobranca_candidata(p_conversa bigint)
returns table (preco_msg_id bigint, base timestamptz)
language sql stable security definer set search_path = public, pg_temp as $$
  with c as (
    select c.* from chat_conversas c
    where c.id = p_conversa and c.situacao = 'aberta' and not c.nao_atendimento
      and c.esperando_desde is null and c.ultima_msg_direcao = 'enviada'
      and c.ultima_msg_cliente_em >= now() - make_interval(days => (select dias_resposta from chat_config where id = 1))
  ), cliente as (
    select max(m.criado_em) as ultima from chat_mensagens m, c
    where m.conversa_id = c.id and m.direcao = 'recebida'
  ), turno as (
    -- o que a loja mandou depois da última mensagem do cliente
    select m.* from chat_mensagens m, c, cliente
    where m.conversa_id = c.id and m.direcao = 'enviada' and m.status <> 'falhou'
      and not m.automatica and m.criado_em > cliente.ultima
  ), preco as (
    select t.id, t.criado_em from turno t
    where t.tipo = 'texto' and t.apagada_em is null and t.texto ~* 'r\$\s?\d|\d+,\d{2}'
    order by t.criado_em limit 1
  )
  select p.id, (select max(t.criado_em) from turno t)
  from preco p
  where (select max(t.criado_em) from turno t) <= p.criado_em + interval '3 minutes'
    -- uma por conversa por dia (enviada ou dispensada)
    and not exists (
      select 1 from chat_cobrancas k
      where k.conversa_id = p_conversa
        and (k.criado_em at time zone 'America/Fortaleza')::date = (now() at time zone 'America/Fortaleza')::date
    )
$$;

-- ---------- APP: cobrança desta conversa ----------
-- null = nada a cobrar. O app mostra a partir de aviso_em.
create or replace function chat_cobranca_da_conversa(p_conversa bigint)
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'preco_msg_id', k.preco_msg_id,
    'aviso_em', k.base + make_interval(mins => coalesce(cfg.cobranca_aviso_min, cfg.cobranca_envio_min)),
    'envio_em', k.base + make_interval(mins => cfg.cobranca_envio_min),
    'texto', cfg.cobranca_texto
  )
  from chat_config cfg
  cross join lateral chat_cobranca_candidata(p_conversa) k
  where cfg.id = 1 and cfg.cobranca_envio_min is not null and cfg.cobranca_texto is not null
    and chat_pode_ver()
    and (k.base at time zone 'America/Fortaleza')::date = (now() at time zone 'America/Fortaleza')::date
    -- mesma janela do envio: passou dela, não sai mais e o aviso some
    and now() < k.base + make_interval(mins => cfg.cobranca_envio_min + 30)
$$;

-- ---------- APP: "Não enviar" ----------
create or replace function chat_cancelar_cobranca(p_conversa bigint, p_preco_msg bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  if not exists (select 1 from chat_mensagens where id = p_preco_msg and conversa_id = c.id) then
    raise exception 'Mensagem não encontrada.';
  end if;
  insert into chat_cobrancas (conversa_id, preco_msg_id, situacao, usuario)
  values (c.id, p_preco_msg, 'cancelada', auth.uid())
  on conflict (preco_msg_id) do nothing;
end $$;

-- ---------- SERVIDOR: envia as que venceram ----------
-- Só com a loja aberta, no mesmo dia, e até 30 min depois da hora (se o
-- n8n ficou parado, não sai cobrança atrasada).
create or replace function chat_enviar_cobrancas()
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; r record; v_id bigint; n integer := 0; v_texto text;
begin
  select * into cfg from chat_config where id = 1;
  if cfg.cobranca_envio_min is null or cfg.cobranca_texto is null or not chat_loja_aberta() then return 0; end if;
  v_texto := btrim(cfg.cobranca_texto);
  perform chat_travar();

  for r in
    select c.id, k.preco_msg_id, k.base
    from chat_conversas c
    cross join lateral chat_cobranca_candidata(c.id) k
    where c.situacao = 'aberta' and not c.nao_atendimento and c.esperando_desde is null
      and c.ultima_msg_direcao = 'enviada'
      and c.ultima_msg_em >= now() - make_interval(mins => cfg.cobranca_envio_min + 30)
      and now() >= k.base + make_interval(mins => cfg.cobranca_envio_min)
      and now() <  k.base + make_interval(mins => cfg.cobranca_envio_min + 30)
      and (k.base at time zone 'America/Fortaleza')::date = (now() at time zone 'America/Fortaleza')::date
  loop
    insert into chat_mensagens (conversa_id, direcao, tipo, texto, status, autor, criado_em, automatica)
    values (r.id, 'enviada', 'texto', v_texto, 'pendente', null, clock_timestamp(), true)
    returning id into v_id;
    update chat_conversas set
      ultima_msg_em = clock_timestamp(), ultima_msg_texto = left(v_texto, 160), ultima_msg_direcao = 'enviada'
    where id = r.id;
    insert into chat_cobrancas (conversa_id, preco_msg_id, situacao, mensagem_id)
    values (r.id, r.preco_msg_id, 'enviada', v_id)
    on conflict (preco_msg_id) do nothing;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- VIEW: balão "Automática" ----------
-- Igual à de migracao_chat_editar_apagar.sql; nome_autor = 'Automática'
-- quando for, e a coluna automatica no fim.
create or replace view vw_chat_mensagens as
select
  m.id, m.conversa_id, m.direcao, m.tipo, m.texto, m.status, m.erro, m.autor, m.criado_em,
  case
    when m.direcao = 'recebida' then null
    when m.automatica then 'Automática'
    when m.autor is null then 'Celular da loja'
    else coalesce(vd.nome, 'Gestor(a) da Farmácia')
  end as nome_autor,
  case when m.apagada_em is null then m.midia_path end as midia_path,
  m.midia_segundos, m.midia_status, m.midia_mime, m.midia_nome,
  m.resposta_de,
  case when q.id is not null then q.direcao else m.resposta_direcao end as resposta_direcao,
  case when q.id is not null then q.tipo when m.resposta_previa is not null then 'texto' end as resposta_tipo,
  case when q.id is not null then q.texto else m.resposta_previa end as resposta_texto,
  case
    when q.id is null or q.direcao = 'recebida' then null
    when q.automatica then 'Automática'
    when q.autor is null then 'Celular da loja'
    else coalesce(qv.nome, 'Gestor(a) da Farmácia')
  end as resposta_autor,
  m.editada_em, m.apagada_em, m.acao_status, m.acao_erro,
  case when g.gestor and (m.editada_em is not null or m.apagada_em is not null) then
    (select a.texto_antes from chat_acoes a
     where a.mensagem_id = m.id and a.status <> 'falhou' order by a.id limit 1)
  end as texto_original,
  q.apagada_em is not null as resposta_apagada,
  m.automatica
from chat_mensagens m
join chat_conversas c on c.id = m.conversa_id
cross join (select chat_sou_gestor() as gestor) g
left join profiles pr on pr.id = m.autor
left join vendedores vd on vd.codigo = pr.codigo_vendedor
left join chat_mensagens q on q.id = m.resposta_de
left join profiles qp on qp.id = q.autor
left join vendedores qv on qv.codigo = qp.codigo_vendedor
where chat_pode_ver();

revoke all on vw_chat_mensagens from anon, authenticated;
grant select on vw_chat_mensagens to authenticated;

-- ---------- A CADA MINUTO ----------
-- Igual à de migracao_chat_resolver_paradas.sql, mais chat_enviar_cobrancas()
-- depois do "loja aberta".
create or replace function chat_alertas_espera()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb; v_tem_plantao boolean;
begin
  perform chat_resolver_paradas();
  perform chat_desligar_inativos();
  perform chat_distribuir_pendentes();
  if not chat_loja_aberta() then return jsonb_build_object('pushes', '[]'::jsonb); end if;
  perform chat_enviar_cobrancas();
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
revoke execute on function chat_cobranca_candidata(bigint), chat_enviar_cobrancas(),
  chat_cobranca_da_conversa(bigint), chat_cancelar_cobranca(bigint, bigint)
from public, anon, authenticated;
grant execute on function chat_cobranca_da_conversa(bigint), chat_cancelar_cobranca(bigint, bigint) to authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- conversas no ponto da cobrança agora:
-- select c.id, coalesce(c.nome_whatsapp, '?') as nome, k.base,
--   k.base + make_interval(mins => cfg.cobranca_envio_min) as envio_em
-- from chat_conversas c cross join lateral chat_cobranca_candidata(c.id) k
-- cross join chat_config cfg where cfg.id = 1 and c.situacao = 'aberta';
-- cobranças feitas:
-- select * from chat_cobrancas order by id desc limit 20;
