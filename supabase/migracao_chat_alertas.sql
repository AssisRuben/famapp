-- ============================================================
-- CHAT WHATSAPP — alerta de mensagem não respondida (30/11/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_midia.sql.
--
-- O relógio começa na primeira mensagem do cliente ainda sem resposta e
-- para quando alguém responde (app ou celular da loja), resolve, ou marca
-- "não é atendimento". Só conta minuto com a loja aberta (chat_horario).
-- Aos chat_config.alerta_min (5) minutos: 1 push por espera — pro
-- responsável ou, se estiver na fila, pra todos os vendedores — e destaque
-- no app (o navegador não recebe push: lá é som + aviso na tela).
--
-- Também passa a GRAVAR o que a aba de performance vai precisar
-- (chat_esperas e chat_eventos): o que não for gravado não volta.
-- ============================================================

-- Com migracao_chat_performance.sql instalada, rodar este arquivo de novo
-- desfaria os alertas dela: para aqui.
do $$
begin
  if to_regclass('public.chat_plantao') is not null then
    raise exception 'A migração de performance já está instalada. Rode migracao_chat_performance.sql, não este arquivo.';
  end if;
end $$;

-- ---------- CONFIGURAÇÃO ----------
alter table chat_config add column if not exists alerta_min integer not null default 5;

-- dia: 0 = domingo ... 6 = sábado. abre/fecha nulos = fechado.
-- Padrão provisório; o definitivo (7:30-22h, domingo até 21h) entra em
-- migracao_chat_performance.sql. Para mudar:
--   update chat_horario set abre = '07:00', fecha = '20:00' where dia = 6;
create table if not exists chat_horario (
  dia integer primary key check (dia between 0 and 6),
  abre time,
  fecha time,
  check ((abre is null) = (fecha is null)),
  check (abre < fecha)
);
insert into chat_horario (dia, abre, fecha)
select d, '08:00', '22:00' from generate_series(0, 6) d
on conflict (dia) do nothing;

-- Feriado em que a loja não abre:
--   insert into chat_dias_fechados values ('2026-12-25');
create table if not exists chat_dias_fechados (data date primary key);

-- ---------- COLUNAS E HISTÓRICO ----------
alter table chat_conversas add column if not exists esperando_desde timestamptz;
alter table chat_conversas add column if not exists alerta_em timestamptz;
alter table chat_conversas add column if not exists resolvida_em timestamptz;
-- contato pessoal, fornecedor etc.: sem alerta e fora das métricas
alter table chat_conversas add column if not exists nao_atendimento boolean not null default false;
create index if not exists idx_chat_conversas_espera on chat_conversas (esperando_desde)
  where esperando_desde is not null;

create table if not exists chat_esperas (
  id bigserial primary key,
  conversa_id bigint not null references chat_conversas(id) on delete cascade,
  inicio timestamptz not null,
  alerta_em timestamptz,
  -- quem era o responsável quando o alerta disparou (null = fila)
  responsavel_no_alerta uuid references auth.users(id) on delete set null,
  fim timestamptz,
  fim_motivo text check (fim_motivo in ('resposta', 'resolvida', 'nao_atendimento')),
  -- null com motivo 'resposta' = respondida pelo celular da loja
  respondido_por uuid references auth.users(id) on delete set null,
  unique (conversa_id, inicio)
);
create index if not exists idx_chat_esperas_inicio on chat_esperas (inicio);

create table if not exists chat_eventos (
  id bigserial primary key,
  conversa_id bigint not null references chat_conversas(id) on delete cascade,
  tipo text not null check (tipo in ('assumiu', 'devolveu', 'resolveu', 'reabriu')),
  -- null = automático (cliente voltou a escrever)
  usuario uuid references auth.users(id) on delete set null,
  responsavel uuid references auth.users(id) on delete set null,
  criado_em timestamptz not null default now()
);
create index if not exists idx_chat_eventos_criado on chat_eventos (criado_em);

alter table chat_horario enable row level security;
alter table chat_dias_fechados enable row level security;
alter table chat_esperas enable row level security;
alter table chat_eventos enable row level security;
revoke all on chat_horario, chat_dias_fechados, chat_esperas, chat_eventos from anon;
revoke insert, update, delete, truncate on chat_horario, chat_dias_fechados, chat_esperas, chat_eventos from authenticated;

drop policy if exists "chat_esperas: gestor le" on chat_esperas;
create policy "chat_esperas: gestor le" on chat_esperas for select
using (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'));
drop policy if exists "chat_eventos: gestor le" on chat_eventos;
create policy "chat_eventos: gestor le" on chat_eventos for select
using (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'));

-- ---------- RELÓGIO DA LOJA ----------

-- Minutos com a loja aberta entre dois instantes (até 30 dias atrás).
create or replace function chat_minutos_abertos(p_ini timestamptz, p_fim timestamptz)
returns numeric language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(sum(greatest(0, extract(epoch from
      least(p_fim, (d.dia + h.fecha) at time zone 'America/Fortaleza')
      - greatest(p_ini, (d.dia + h.abre) at time zone 'America/Fortaleza')) / 60)), 0)
  from (
    select g::date as dia
    from generate_series(
      (greatest(p_ini, p_fim - interval '30 days') at time zone 'America/Fortaleza')::date::timestamp,
      (p_fim at time zone 'America/Fortaleza')::date::timestamp, interval '1 day') g
  ) d
  join chat_horario h on h.dia = extract(dow from d.dia)::integer and h.abre is not null
  where not exists (select 1 from chat_dias_fechados f where f.data = d.dia)
$$;

create or replace function chat_loja_aberta()
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from chat_horario h
    where h.dia = extract(dow from now() at time zone 'America/Fortaleza')::integer
      and (now() at time zone 'America/Fortaleza')::time >= h.abre
      and (now() at time zone 'America/Fortaleza')::time < h.fecha
      and not exists (
        select 1 from chat_dias_fechados f where f.data = (now() at time zone 'America/Fortaleza')::date
      )
  )
$$;

-- ---------- RELÓGIO DA ESPERA ----------

-- Única fonte da verdade: recalcula do zero a partir das mensagens.
-- Figurinha sozinha não inicia espera; envio que falhou não conta como
-- resposta (o cliente continua esperando).
create or replace function chat_recalcular_espera(p_conversa bigint, p_motivo text, p_quem uuid)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_base timestamptz; v_ini timestamptz; v_alerta timestamptz;
begin
  select * into c from chat_conversas where id = p_conversa for update;
  if c.id is null then return; end if;

  if not c.nao_atendimento then
    select max(criado_em) into v_base from chat_mensagens
    where conversa_id = c.id and direcao = 'enviada' and status <> 'falhou';
    v_base := greatest(v_base, c.resolvida_em);
    select min(criado_em) into v_ini from chat_mensagens
    where conversa_id = c.id and direcao = 'recebida' and tipo <> 'figurinha'
      and criado_em > coalesce(v_base, '-infinity'::timestamptz);
  end if;
  if v_ini is not distinct from c.esperando_desde then return; end if;

  if c.esperando_desde is not null and v_ini is not null and p_motivo = 'recebida' then
    -- chegou atrasada uma mensagem mais antiga da MESMA espera
    update chat_esperas set inicio = v_ini where conversa_id = c.id and fim is null;
    update chat_conversas set esperando_desde = v_ini where id = c.id;
    return;
  end if;

  if c.esperando_desde is not null then
    update chat_esperas set fim = now(), fim_motivo = p_motivo, respondido_por = p_quem
    where conversa_id = c.id and fim is null;
  end if;
  if v_ini is not null then
    -- mesma espera de novo (a resposta falhou): reabre, sem novo alerta
    insert into chat_esperas (conversa_id, inicio) values (c.id, v_ini)
    on conflict (conversa_id, inicio) do update set fim = null, fim_motivo = null, respondido_por = null
    returning alerta_em into v_alerta;
  end if;
  update chat_conversas set esperando_desde = v_ini, alerta_em = v_alerta where id = c.id;
end $$;

create or replace function chat_trg_espera()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform chat_recalcular_espera(
    new.conversa_id,
    case when new.direcao = 'recebida' then 'recebida' else 'resposta' end,
    new.autor
  );
  return null;
end $$;

drop trigger if exists chat_espera_nova on chat_mensagens;
create trigger chat_espera_nova after insert on chat_mensagens
for each row execute function chat_trg_espera();

-- só quando entra ou sai de "falhou"; entregue/lida não mexe na espera
drop trigger if exists chat_espera_falha on chat_mensagens;
create trigger chat_espera_falha after update of status on chat_mensagens
for each row when (new.direcao = 'enviada' and (old.status = 'falhou') <> (new.status = 'falhou'))
execute function chat_trg_espera();

-- ---------- HISTÓRICO DE ATENDIMENTO ----------
create or replace function chat_trg_evento()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.situacao is distinct from old.situacao then
    insert into chat_eventos (conversa_id, tipo, usuario, responsavel)
    values (new.id, case when new.situacao = 'resolvida' then 'resolveu' else 'reabriu' end, auth.uid(), old.responsavel);
  end if;
  if new.responsavel is distinct from old.responsavel and new.situacao = 'aberta' then
    insert into chat_eventos (conversa_id, tipo, usuario, responsavel)
    values (new.id, case when new.responsavel is null then 'devolveu' else 'assumiu' end, auth.uid(),
            coalesce(new.responsavel, old.responsavel));
  end if;
  return null;
end $$;

drop trigger if exists chat_evento_conversa on chat_conversas;
create trigger chat_evento_conversa after update of situacao, responsavel on chat_conversas
for each row when (new.situacao is distinct from old.situacao or new.responsavel is distinct from old.responsavel)
execute function chat_trg_evento();

-- ---------- LADO DO n8n ----------

-- Marca as esperas que passaram do limite (uma vez cada) e devolve os
-- pushes prontos, no máximo um por aparelho. Sem texto da mensagem (LGPD).
create or replace function chat_alertas_espera()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare v_min integer; v jsonb;
begin
  if not chat_loja_aberta() then return jsonb_build_object('pushes', '[]'::jsonb); end if;
  select alerta_min into v_min from chat_config where id = 1;

  with novas as (
    update chat_conversas c set alerta_em = now()
    where c.esperando_desde is not null and c.alerta_em is null and not c.nao_atendimento
      and chat_minutos_abertos(c.esperando_desde, now()) >= v_min
    returning c.id, c.responsavel, c.esperando_desde, c.codigo_cliente, c.nome_whatsapp
  ), marcadas as (
    update chat_esperas e set alerta_em = now(), responsavel_no_alerta = n.responsavel
    from novas n where e.conversa_id = n.id and e.fim is null
    returning e.conversa_id
  ), nomes as (
    select n.id, n.responsavel,
      coalesce(nullif(initcap(lower(array_to_string((string_to_array(btrim(cl.nome), ' '))[1:2], ' '))), ''),
               nullif(n.nome_whatsapp, ''), 'Um cliente') as nome
    from novas n left join clientes cl on cl.codigo = n.codigo_cliente
  ), destinos as (
    -- responsável com push; sem responsável (ou sem aparelho), a equipe
    select distinct n.id, n.nome, p.expo_push_token as token
    from nomes n
    join profiles p on p.expo_push_token is not null and (
      p.id = n.responsavel
      or (p.role = 'vendedor' and not exists (
            select 1 from profiles r where r.id = n.responsavel and r.expo_push_token is not null))
    )
  ), por_aparelho as (
    select token, count(*) as total, min(nome) as nome from destinos group by token
  )
  select jsonb_agg(jsonb_build_object(
    'to', token,
    'title', case when total = 1 then nome || ' está sem resposta' else total || ' clientes sem resposta' end,
    'body', 'Esperando há mais de ' || v_min || ' min no Chat WhatsApp.'
  )) into v from por_aparelho;
  return jsonb_build_object('pushes', coalesce(v, '[]'::jsonb));
end $$;

-- ---------- LADO DO APP ----------

create or replace function chat_resolver(p_conversa bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set situacao = 'resolvida', responsavel = null, nao_lidas = 0, resolvida_em = clock_timestamp()
  where id = c.id;
  perform chat_recalcular_espera(c.id, 'resolvida', auth.uid());
end $$;

create or replace function chat_marcar_atendimento(p_conversa bigint, p_atendimento boolean)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set nao_atendimento = not p_atendimento where id = c.id;
  perform chat_recalcular_espera(c.id, 'nao_atendimento', auth.uid());
end $$;

create or replace view vw_chat_conversas as
select
  c.id, c.telefone, c.nome_whatsapp, c.codigo_cliente, cl.nome as nome_cliente,
  c.responsavel,
  case when c.responsavel is not null then coalesce(vd.nome, 'Gestor(a) da Farmácia') end as nome_responsavel,
  c.situacao, c.ultima_msg_em, c.ultima_msg_texto, c.ultima_msg_direcao, c.ultima_msg_cliente_em, c.nao_lidas,
  c.ultima_msg_cliente_em + make_interval(days => cfg.dias_resposta) as responder_ate,
  coalesce(c.ultima_msg_cliente_em >= now() - make_interval(days => cfg.dias_resposta), false) as pode_responder,
  c.nao_atendimento,
  c.esperando_desde,
  case when c.esperando_desde is not null then floor(chat_minutos_abertos(c.esperando_desde, now()))::integer end as espera_min,
  -- fora do horário nada fica "atrasado": volta na abertura
  coalesce(c.esperando_desde is not null and chat_loja_aberta()
    and chat_minutos_abertos(c.esperando_desde, now()) >= cfg.alerta_min, false) as atrasada
from chat_conversas c
cross join chat_config cfg
left join clientes cl on cl.codigo = c.codigo_cliente
left join profiles pr on pr.id = c.responsavel
left join vendedores vd on vd.codigo = pr.codigo_vendedor
where chat_pode_ver();

revoke all on vw_chat_conversas from anon, authenticated;
grant select on vw_chat_conversas to authenticated;

-- ---------- PERMISSÕES DE EXECUÇÃO ----------
revoke execute on function chat_minutos_abertos(timestamptz, timestamptz), chat_loja_aberta(),
  chat_recalcular_espera(bigint, text, uuid), chat_trg_espera(), chat_trg_evento(), chat_alertas_espera(),
  chat_resolver(bigint), chat_marcar_atendimento(bigint, boolean)
from public, anon, authenticated;
-- as duas primeiras são usadas pela view, que roda função como quem consulta
grant execute on function chat_minutos_abertos(timestamptz, timestamptz), chat_loja_aberta(),
  chat_resolver(bigint), chat_marcar_atendimento(bigint, boolean) to authenticated;

-- ---------- CONVERSAS QUE JÁ EXISTEM ----------
-- As abertas entram no relógio, mas sem disparar push retroativo.
do $$
declare r record;
begin
  for r in select id from chat_conversas where esperando_desde is null and situacao = 'aberta' loop
    perform chat_recalcular_espera(r.id, 'recebida', null);
  end loop;
  update chat_conversas set alerta_em = now()
  where esperando_desde is not null and alerta_em is null and esperando_desde < now() - interval '5 minutes';
end $$;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select * from chat_horario order by dia;
-- select id, nome_whatsapp, esperando_desde, alerta_em, nao_atendimento from chat_conversas where esperando_desde is not null;
-- select * from chat_esperas order by id desc limit 20;
