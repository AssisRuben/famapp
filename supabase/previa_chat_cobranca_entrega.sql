-- ============================================================
-- PRÉVIA (só leitura, 16/12/2026) de migracao_chat_cobranca_entrega.sql:
-- aplica as duas regras novas às cobranças que já saíram e mostra quais
-- teriam sido puladas, e por quê. Rodar ANTES da migração.
--   regra 1: "taxa"/"frete" no que a loja mandou depois da última
--            mensagem do cliente (até o preço + 3 min);
--   regra 2: entrega/retirada/endereço/taxa/frete falados antes do preço,
--            no mesmo dia, por qualquer um dos lados.
-- ============================================================
with cob as (
  select k.id, k.conversa_id, k.situacao, p.criado_em as preco_em,
         left(regexp_replace(p.texto, '\s+', ' ', 'g'), 60) as preco_texto,
         (select max(m.criado_em) from chat_mensagens m
           where m.conversa_id = k.conversa_id and m.direcao = 'recebida'
             and m.criado_em < p.criado_em) as cliente_ultima
  from chat_cobrancas k
  join chat_mensagens p on p.id = k.preco_msg_id
),
avaliado as (
  select cob.*,
    (select left(regexp_replace(t.texto, '\s+', ' ', 'g'), 80) from chat_mensagens t
      where t.conversa_id = cob.conversa_id and t.direcao = 'enviada' and not t.automatica
        and t.apagada_em is null and t.criado_em > coalesce(cob.cliente_ultima, '-infinity')
        and t.criado_em <= cob.preco_em + interval '3 minutes'
        and t.texto ~* 'taxa|frete'
      order by t.criado_em limit 1) as regra1_trecho,
    (select case m.direcao when 'recebida' then 'cliente: ' else 'loja: ' end
            || left(regexp_replace(m.texto, '\s+', ' ', 'g'), 80)
      from chat_mensagens m
      where m.conversa_id = cob.conversa_id and m.criado_em < cob.preco_em
        and (m.criado_em at time zone 'America/Fortaleza')::date
            = (cob.preco_em at time zone 'America/Fortaleza')::date
        and not m.automatica and m.apagada_em is null
        and m.texto ~* 'entreg|retir|endere[cç]|taxa|frete'
      order by m.criado_em desc limit 1) as regra2_trecho
  from cob
)
select id, situacao,
       to_char(preco_em at time zone 'America/Fortaleza', 'DD/MM HH24:MI') as preco_hora,
       preco_texto, regra1_trecho, regra2_trecho
from avaliado
where regra1_trecho is not null or regra2_trecho is not null
order by preco_em;
