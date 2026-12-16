-- ============================================================
-- CHAT WHATSAPP — cobrança: não perguntar "Posso mandar entregar?" quando
-- a entrega já está combinada (16/12/2026). Idempotente.
-- Rodar DEPOIS de migracao_chat_cobranca_ajuste.sql.
--
-- Análise das 56 cobranças de 10 a 16/12 (supabase/analise_chat_cobranca.sql),
-- correções aprovadas pelo usuário em 16/12/2026:
--  1. "taxa" e "frete" entram na lista de palavras de entrega. Três vezes o
--     "preço" era a taxa de entrega ("a taxa é 3,00"): a entrega já estava
--     andando, e numa delas a cliente respondeu que a irmã já tinha comprado.
--  2. Também não cobra quando a entrega foi falada ANTES do preço no mesmo
--     dia, por qualquer um dos lados. Caso real: o cliente pediu para
--     entregar, a loja mandou "Ficou 21,00" (o total) e a cobrança saiu;
--     resposta: "Achei que já tava chegando". A regra antiga só olhava o que
--     a loja mandou depois da última mensagem do cliente.
-- A própria cobrança ("Posso mandar entregar?", automática) não conta.
-- O resto da regra fica igual a migracao_chat_cobranca_ajuste.sql.
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_cobranca_candidata(bigint)') is null then
    raise exception 'Rode antes migracao_chat_cobranca.sql e migracao_chat_cobranca_ajuste.sql.';
  end if;
end $$;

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
      and not m.automatica and m.apagada_em is null and m.criado_em > cliente.ultima
  ), preco as (
    select t.id, t.criado_em from turno t
    where t.tipo = 'texto' and t.texto ~* 'r\$\s?\d|\d+,\d{2}'
    order by t.criado_em limit 1
  )
  select p.id, (select max(t.criado_em) from turno t)
  from preco p
  where (select max(t.criado_em) from turno t) <= p.criado_em + interval '3 minutes'
    -- 1. entrega/retirada/endereço/taxa/frete já falados pela loja neste turno
    and not exists (select 1 from turno t where t.texto ~* 'entreg|retir|endere[cç]|taxa|frete')
    -- 2. ... ou por qualquer um dos lados antes do preço, no mesmo dia
    and not exists (
      select 1 from chat_mensagens m
      where m.conversa_id = p_conversa and m.criado_em < p.criado_em
        and (m.criado_em at time zone 'America/Fortaleza')::date
            = (p.criado_em at time zone 'America/Fortaleza')::date
        and not m.automatica and m.apagada_em is null
        and m.texto ~* 'entreg|retir|endere[cç]|taxa|frete'
    )
    -- 3. a vendedora já perguntou algo depois do preço (ou junto com ele)
    and not exists (select 1 from turno t where t.criado_em >= p.criado_em and t.texto like '%?%')
    -- uma por conversa por dia (enviada ou dispensada)
    and not exists (
      select 1 from chat_cobrancas k
      where k.conversa_id = p_conversa
        and (k.criado_em at time zone 'America/Fortaleza')::date = (now() at time zone 'America/Fortaleza')::date
    )
$$;

revoke execute on function chat_cobranca_candidata(bigint) from public, anon, authenticated;

notify pgrst, 'reload schema';
