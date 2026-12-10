-- ============================================================
-- CHAT WHATSAPP — cobrança: não cobrar quando a entrega já foi falada
-- nem quando a vendedora já perguntou algo (10/12/2026). Idempotente.
-- Rodar DEPOIS de migracao_chat_cobranca.sql.
--
-- Decisão do usuário (10/12/2026), a partir de uma conversa real:
--   "16,32 total com a entrega" / "algo mais ?" / "alguma vitamina" /
--   "desodorante" -> sairia "Posso mandar entregar?" sem sentido.
-- Novas exceções, olhando o que a loja mandou depois da última mensagem
-- do cliente:
--  1. alguma mensagem fala de entrega, retirada ou endereço
--     (entreg…, retir…, endereç…/endereco);
--  3. do preço em diante, a vendedora fez pergunta (tem "?").
-- O resto da regra fica igual a migracao_chat_cobranca.sql.
-- ============================================================

do $$
begin
  if to_regprocedure('public.chat_cobranca_candidata(bigint)') is null then
    raise exception 'Rode antes migracao_chat_cobranca.sql.';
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
    -- 1. entrega/retirada/endereço já falados: "Posso mandar entregar?" não faz sentido
    and not exists (select 1 from turno t where t.texto ~* 'entreg|retir|endere[cç]')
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
