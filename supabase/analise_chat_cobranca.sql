-- ============================================================
-- Análise da cobrança automática "Posso mandar entregar?" (16/12/2026).
-- SÓ LEITURA. Uma linha por cobrança (enviada ou dispensada com
-- "Não enviar") desde a instalação (10/12/2026).
--   - o preço que ficou sem resposta e quanto tempo esperou;
--   - se a cobrança chegou/foi lida;
--   - se o cliente respondeu depois, em quanto tempo e o quê;
--   - se comprou até 48 h depois do preço (só conversa ligada a cliente).
-- Sem nome nem telefone do cliente.
-- ============================================================
with cob as (
  select k.id, k.conversa_id, k.situacao, k.criado_em,
         p.texto as preco_texto, p.criado_em as preco_em,
         m.status as cobranca_status, m.criado_em as cobranca_em,
         c.codigo_cliente
  from chat_cobrancas k
  join chat_mensagens p on p.id = k.preco_msg_id
  left join chat_mensagens m on m.id = k.mensagem_id
  join chat_conversas c on c.id = k.conversa_id
)
select
  cob.id,
  cob.situacao,
  to_char(cob.preco_em at time zone 'America/Fortaleza', 'DD/MM HH24:MI') as preco_hora,
  left(regexp_replace(cob.preco_texto, '\s+', ' ', 'g'), 80) as preco_texto,
  round(extract(epoch from (coalesce(cob.cobranca_em, cob.criado_em) - cob.preco_em)) / 60) as min_ate_cobranca,
  cob.cobranca_status,
  round(extract(epoch from (r.criado_em - coalesce(cob.cobranca_em, cob.criado_em))) / 60) as min_ate_resposta,
  left(regexp_replace(r.texto, '\s+', ' ', 'g'), 100) as resposta_cliente,
  r.tipo as resposta_tipo,
  cob.codigo_cliente is not null as ligada_a_cliente,
  v.compras as compras_48h,
  v.valor as valor_48h
from cob
left join lateral (
  select m.texto, m.tipo, m.criado_em from chat_mensagens m
  where m.conversa_id = cob.conversa_id and m.direcao = 'recebida'
    and m.criado_em > coalesce(cob.cobranca_em, cob.criado_em)
  order by m.criado_em limit 1
) r on true
left join lateral (
  select count(distinct x.id) as compras, sum(x.valor) as valor
  from (
    select vd.id, sum(vi.valor_total_liquido) as valor,
           (vd.data_emissao + coalesce(vd.hora_emissao, time '23:59')) at time zone 'America/Fortaleza' as quando
    from vendas vd join venda_itens vi on vi.venda_id = vd.id
    where vd.codigo_cliente = cob.codigo_cliente and vd.tipo_cancelamento is null
      and vd.data_emissao between (cob.preco_em at time zone 'America/Fortaleza')::date
                              and (cob.preco_em at time zone 'America/Fortaleza')::date + 2
    group by vd.id, vd.data_emissao, vd.hora_emissao
  ) x
  where x.quando >= cob.preco_em and x.quando <= cob.preco_em + interval '48 hours'
) v on cob.codigo_cliente is not null
order by cob.preco_em;
