-- ============================================================
-- Análise da carteira de clientes da Aline (vendedora 28), 17/12/2026.
-- SÓ LEITURA. Uma linha por cliente da carteira; quem comprou em
-- dezembro vem primeiro (maior valor no topo).
--   compras_dez / valor_dez: tudo que o cliente comprou em dezembro, com
--     qualquer vendedor (mesma regra do card da carteira);
--   valor_dez_aline: a parte vendida pela própria Aline (vendedor do item);
--   valor_nov: novembro inteiro, para comparar;
--   ultimo_contato_aline: último contato registrado pela Aline no app.
-- Vendas canceladas/devolvidas ficam de fora.
-- Para outra vendedora: trocar o 28 abaixo.
-- ============================================================
with vend as (
  select codigo, nome from vendedores where codigo = 28
),
cart as (
  select cc.codigo_cliente, cc.criado_em
  from carteira_clientes cc join vend on vend.codigo = cc.codigo_vendedor
),
itens as (
  select v.codigo_cliente, v.id as venda_id, v.data_emissao,
         coalesce(vi.codigo_vendedor, v.codigo_vendedor) as vendedor,
         vi.valor_total_liquido as valor
  from vendas v
  join venda_itens vi on vi.venda_id = v.id
  where v.tipo_cancelamento is null
    and v.codigo_cliente in (select codigo_cliente from cart)
    and v.data_emissao >= date '2026-06-17'
)
select
  (select nome from vend) as vendedora,
  c.nome as cliente,
  to_char(cart.criado_em at time zone 'America/Fortaleza', 'DD/MM/YYYY') as na_carteira_desde,
  count(distinct i.venda_id) filter (where i.data_emissao >= date '2026-12-01') as compras_dez,
  coalesce(sum(i.valor) filter (where i.data_emissao >= date '2026-12-01'), 0) as valor_dez,
  coalesce(sum(i.valor) filter (where i.data_emissao >= date '2026-12-01'
                                 and i.vendedor = (select codigo from vend)), 0) as valor_dez_aline,
  coalesce(sum(i.valor) filter (where i.data_emissao >= date '2026-11-01'
                                 and i.data_emissao < date '2026-12-01'), 0) as valor_nov,
  coalesce(sum(i.valor), 0) as valor_6m,
  to_char(max(i.data_emissao), 'DD/MM/YYYY') as ultima_compra,
  (select to_char(max(k.contatado_em) at time zone 'America/Fortaleza', 'DD/MM/YYYY')
     from contatos_clientes k
    where k.codigo_cliente = cart.codigo_cliente
      and k.codigo_vendedor = (select codigo from vend)
      and k.tipo_contato <> 'nao_contatado') as ultimo_contato_aline
from cart
join clientes c on c.codigo = cart.codigo_cliente
left join itens i on i.codigo_cliente = cart.codigo_cliente
group by cart.codigo_cliente, cart.criado_em, c.nome
order by valor_dez desc, valor_6m desc;
