-- ============================================================
-- Reunião com a equipe de vendas: novembro/2026 x outubro e setembro.
-- SÓ LEITURA. Rodar no SQL Editor do Supabase; devolve 1 célula (JSON).
-- Não traz dado de cliente (nome, CPF, telefone).
--
-- Mesmas regras do Painel (migracao_devolucao_mes_seguinte.sql):
-- cancelada/devolvida fora, devolução de outro mês conta -1 venda,
-- custo = valor_total_custo (foto do custo, vale de 01/09/2026 em diante).
-- ============================================================
with base as (
  select
    to_char(v.data_emissao, 'YYYY-MM') as mes,
    v.id as venda_id,
    v.data_emissao,
    v.hora_emissao,
    v.numero_nota_origem,
    vi.codigo_vendedor,
    vd.nome as vendedor,
    vi.codigo_produto,
    coalesce(pc.nome, 'Produto ' || vi.codigo_produto) as produto,
    coalesce(nullif(trim(pc.grupo), ''), 'SEM GRUPO') as grupo,
    vi.quantidade_produtos as qtd,
    vi.valor_total_bruto as bruto,
    vi.valor_total_liquido as liquido,
    vi.valor_total_custo as custo
  from venda_itens vi
  join vendas v on v.id = vi.venda_id
  join vendedores vd on vd.codigo = vi.codigo_vendedor
  left join produto_catalogo pc on pc.codigo = vi.codigo_produto
  where v.tipo_cancelamento is null
    and v.data_emissao between date '2026-09-01' and date '2026-11-30'
),
notas as (  -- 1 linha por nota x vendedor (devolução fora)
  select mes, venda_id, codigo_vendedor, vendedor,
         count(distinct codigo_produto) as produtos, sum(liquido) as liquido
  from base
  where numero_nota_origem is null
  group by 1, 2, 3, 4
),
notas_vend as (
  select mes, codigo_vendedor,
         round(avg(produtos), 2) as produtos_por_nota,
         round(100.0 * count(*) filter (where produtos = 1) / count(*), 1) as pct_notas_1_produto
  from notas group by 1, 2
),
vend as (
  select mes, codigo_vendedor, vendedor,
         count(distinct venda_id) filter (where numero_nota_origem is null)
           - count(distinct venda_id) filter (where numero_nota_origem is not null) as notas,
         count(distinct data_emissao) filter (where numero_nota_origem is null) as dias_com_venda,
         round(sum(liquido), 2) as faturamento,
         round(sum(bruto), 2) as bruto,
         round(sum(liquido) - sum(custo), 2) as margem
  from base group by 1, 2, 3
),
loja as (
  select mes,
         count(distinct venda_id) filter (where numero_nota_origem is null)
           - count(distinct venda_id) filter (where numero_nota_origem is not null) as notas,
         count(distinct data_emissao) as dias_com_venda,
         round(sum(liquido), 2) as faturamento,
         round(sum(bruto), 2) as bruto,
         round(sum(liquido) - sum(custo), 2) as margem,
         count(*) filter (where custo is null) as itens_sem_custo
  from base group by 1
),
loja_notas as (
  select mes, round(avg(produtos), 2) as produtos_por_nota,
         round(100.0 * count(*) filter (where produtos = 1) / count(*), 1) as pct_notas_1_produto
  from (select mes, venda_id, sum(produtos) as produtos from notas group by 1, 2) x
  group by 1
),
grupos as (
  select mes, grupo, round(sum(qtd), 0) as qtd, round(sum(liquido), 2) as faturamento,
         round(sum(liquido) - sum(custo), 2) as margem
  from base group by 1, 2
),
prod as (
  select codigo_produto, produto, grupo,
         round(coalesce(sum(qtd) filter (where mes = '2026-10'), 0), 0) as qtd_out,
         round(coalesce(sum(qtd) filter (where mes = '2026-11'), 0), 0) as qtd_nov,
         round(coalesce(sum(liquido) filter (where mes = '2026-10'), 0), 2) as fat_out,
         round(coalesce(sum(liquido) filter (where mes = '2026-11'), 0), 2) as fat_nov,
         round(coalesce(sum(liquido - custo) filter (where mes = '2026-10'), 0), 2) as margem_out,
         round(coalesce(sum(liquido - custo) filter (where mes = '2026-11'), 0), 2) as margem_nov
  from base
  where produto not ilike 'TAXA%'
  group by 1, 2, 3
),
compl as (
  select to_char(m.data_emissao, 'YYYY-MM') as mes, m.codigo_vendedor, m.nome_vendedor,
         count(*) as itens, count(distinct m.venda_id) as atendimentos, round(sum(m.valor), 2) as valor
  from vw_venda_complementar_marcada m
  join vendas v on v.id = m.venda_id and v.tipo_cancelamento is null
  where m.data_emissao between date '2026-09-01' and date '2026-11-30'
  group by 1, 2, 3
),
ofertas as (
  select to_char(data, 'YYYY-MM') as mes, codigo_vendedor,
         sum(clientes_ofertados) as clientes_ofertados, count(*) as dias_preenchidos
  from venda_complementar_oferta_diaria
  where data between date '2026-09-01' and date '2026-11-30'
  group by 1, 2
),
adicional as (
  select c.id, c.nome, c.data_inicio, c.data_fim, c.criterio_quantidade, c.minimo_para_concorrer,
         a.codigo_vendedor, a.nome_vendedor,
         round(sum(a.quantidade), 0) as qtd, round(sum(a.valor), 2) as valor
  from campanhas_venda_adicional c
  join vw_venda_adicional_vendas a on a.campanha_id = c.id
  join vendas v on v.id = a.venda_id and v.tipo_cancelamento is null
  where c.data_inicio <= date '2026-11-30' and c.data_fim >= date '2026-10-01'
  group by 1, 2, 3, 4, 5, 6, 7, 8
),
contatos as (
  select to_char(contatado_em at time zone 'America/Sao_Paulo', 'YYYY-MM') as mes,
         codigo_vendedor, motivo, tipo_contato, count(*) as qtd
  from contatos_clientes
  where contatado_em >= timestamptz '2026-09-01 00:00-03'
    and contatado_em < timestamptz '2026-12-01 00:00-03'
  group by 1, 2, 3, 4
)
select jsonb_build_object(
  'atualizacao', jsonb_build_object(
    'ultima_venda', (select max(data_emissao) from vendas),
    'dias_sem_venda_nov', (
      select jsonb_agg(d::date order by d)
      from generate_series(timestamp '2026-11-01', timestamp '2026-11-30', interval '1 day') d
      where not exists (select 1 from vendas v where v.data_emissao = d::date))
  ),
  'loja', (select jsonb_agg(to_jsonb(l) || (to_jsonb(n) - 'mes') order by l.mes)
           from loja l left join loja_notas n using (mes)),
  'vendedores', (select jsonb_agg(to_jsonb(x) || (to_jsonb(n) - 'mes' - 'codigo_vendedor') order by x.mes, x.faturamento desc)
                 from vend x left join notas_vend n using (mes, codigo_vendedor)),
  'metas', (select jsonb_agg(to_jsonb(m) order by m.mes, m.codigo_vendedor, m.semana nulls first)
            from (select codigo_vendedor, nome_vendedor, mes, semana, valor_meta, round(valor_realizado, 2) as realizado
                  from vw_metas_progresso where ano = 2026 and mes between 9 and 11) m),
  'comissoes_fechadas', (select jsonb_agg(to_jsonb(c) order by c.mes, c.codigo_vendedor)
            from (select codigo_vendedor, mes, margem_bruta_mes, meta_mensal, percentual_atingido_mensal
                  from comissoes_fechadas where ano = 2026 and mes between 9 and 11) c),
  'grupos', (select jsonb_agg(to_jsonb(g) order by g.mes, g.faturamento desc) from grupos g),
  'vendedor_grupo_nov', (select jsonb_agg(to_jsonb(x)) from (
      select codigo_vendedor, grupo, round(sum(liquido), 2) as faturamento, round(sum(liquido) - sum(custo), 2) as margem
      from base where mes = '2026-11' group by 1, 2 order by 1, 3 desc) x),
  'top_margem_nov', (select jsonb_agg(to_jsonb(p)) from (select * from prod order by margem_nov desc limit 20) p),
  'maiores_quedas', (select jsonb_agg(to_jsonb(p)) from (select * from prod order by margem_nov - margem_out limit 20) p),
  'maiores_altas', (select jsonb_agg(to_jsonb(p)) from (select * from prod order by margem_nov - margem_out desc limit 20) p),
  'margem_negativa_nov', (select jsonb_agg(to_jsonb(p)) from (select * from prod where margem_nov < 0 order by margem_nov limit 15) p),
  'por_dia', (select jsonb_agg(to_jsonb(x) order by x.dia) from (
      select data_emissao as dia, round(sum(liquido), 2) as faturamento, round(sum(liquido) - sum(custo), 2) as margem,
             count(distinct venda_id) filter (where numero_nota_origem is null) as notas
      from base where mes in ('2026-10', '2026-11') group by 1) x),
  'por_hora_nov', (select jsonb_agg(to_jsonb(x) order by x.hora) from (
      select extract(hour from hora_emissao)::int as hora, round(sum(liquido), 2) as faturamento, count(distinct venda_id) as notas
      from base where mes = '2026-11' and numero_nota_origem is null group by 1) x),
  'complementares', (select jsonb_agg(to_jsonb(c) order by c.mes, c.valor desc) from compl c),
  'ofertas_complementares', (select jsonb_agg(to_jsonb(o) order by o.mes, o.codigo_vendedor) from ofertas o),
  'venda_adicional', (select jsonb_agg(to_jsonb(a) order by a.data_inicio, a.id, a.qtd desc) from adicional a),
  'contatos', (select jsonb_agg(to_jsonb(c) order by c.mes, c.codigo_vendedor) from contatos c)
) as dados_reuniao;
