-- ============================================================
-- ALERTAS — abertura mais rápida (11/12/2026). Idempotente.
-- Rodar no SQL Editor do Supabase.
--
-- O card "Cliente de alto valor sumindo" baixava os ~7.800 clientes da
-- loja (vw_clientes_valor_geral, 8 páginas — cada página recalculava a
-- view inteira, ~73 mil itens de venda) pra achar ~450 candidatos. Esta
-- função devolve só os candidatos. O app usa a função se ela existir;
-- sem ela, continua do jeito antigo (mais lento, mesmo resultado).
--
-- Regra = filtrarCandidatosAltoValor em app/src/lib/resgate.ts (mudou
-- um, muda o outro): top 25% em valor comprado (corte = valor do
-- cliente na posição floor(n * 0.25), do maior pro menor), última
-- compra entre p_dias_max e p_dias_min dias atrás e p_min_compras+
-- compras. Grupo de controle e "já contatado" continuam no app.
-- Conferido em 11/12/2026: 452 candidatos, igual à regra do app.
-- ============================================================

create or replace function alertas_alto_valor_sumindo(p_dias_min integer, p_dias_max integer, p_min_compras integer)
returns table (codigo integer, nome text, telefone text, valor_total numeric, ultima_compra date, qtd_compras bigint)
language sql stable security invoker set search_path = public, pg_temp as $$
  with base as materialized (
    select g.codigo, g.nome, g.telefone, g.valor_total, g.ultima_compra, g.qtd_compras
    from vw_clientes_valor_geral g
    where g.valor_total > 0
  ),
  corte as (
    select b.valor_total from base b
    order by b.valor_total desc
    offset (select floor(count(*) * 0.25)::integer from base)
    limit 1
  ),
  hoje as (select (now() at time zone 'America/Sao_Paulo')::date as d)
  select b.codigo, b.nome, b.telefone, b.valor_total, b.ultima_compra, b.qtd_compras
  from base b, hoje
  where b.valor_total >= coalesce((select c.valor_total from corte c), 0)
    and b.ultima_compra between hoje.d - p_dias_max and hoje.d - p_dias_min
    and b.qtd_compras >= p_min_compras
  order by b.valor_total desc
$$;

revoke execute on function alertas_alto_valor_sumindo(integer, integer, integer) from public, anon;
grant execute on function alertas_alto_valor_sumindo(integer, integer, integer) to authenticated;

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- Depois, rodar SOZINHO (VACUUM não roda junto com outros comandos):
--
--   vacuum (analyze) vendas, venda_itens, clientes;
--
-- vendas nunca passou por vacuum: uma contagem simples lia 34 mil
-- linhas a mais da tabela só pra conferir visibilidade.
-- ------------------------------------------------------------
