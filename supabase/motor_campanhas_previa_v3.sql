-- ============================================================
-- Motor de campanhas — PRÉVIA v3 (só leitura, 25/11/2026)
--
-- Pedido do gestor: desconto de cada produto alinhado com CUSTO, PREÇO
-- e ELASTICIDADE, variando de produto pra produto, e NUNCA 0% (não faz
-- sentido promoção sem desconto). Antes (motor por papel, 22/10) o
-- desconto vinha de faixas fixas: chamariz 30%, kit 33/25%,
-- perfumaria/MIP 15 ou 10% — quase todo mundo igual.
--
-- Seleção do motor atual (vetos, uso contínuo, receita, margem < 30%,
-- estoque, papéis e cotas), mas aberta além do acervo já aprovado —
-- ver CANDIDATOS. Muda o PREÇO:
--
-- 1. ELASTICIDADE por produto: inclinação de ln(qtd semanal) contra
--    ln(preço médio pago na semana), 12 meses. Semana com preço fora de
--    50%-150% da mediana do produto é descartada (erro de caixa, ex.:
--    Farmadi vendido a R$0,20). Produto com pouca variação de preço não
--    tem dado pra medir nada, então a estimativa é puxada pra do GRUPO
--    (mesma regressão, com os produtos do acervo naquele grupo, cada um
--    centrado na própria média), e a do grupo pro padrão 1,2. O peso de cada um é
--    a variação de preço que ele teve (soma de quadrados do log) — mais
--    variação, mais confiança. Resultado limitado a 0,4..4.
--
-- 2. DESCONTO = o que, pela elasticidade, leva o volume ao alvo do
--    papel no período: d = 1 - (1 + alvo)^(-1/e).
--      chamariz +60%, kit +50%, perfumaria +35%, MIP +30%.
--    Produto que reage muito ao preço precisa de pouco desconto;
--    produto que reage pouco precisaria de muito.
--    Limites: no mínimo 5%; no máximo o teto do papel (30/34/25/20%)
--    e o que ainda deixa 20% de margem sobre o custo. Se nem 5% cabe na
--    margem, o produto SAI da campanha (não entra com 0%).
--
-- 3. PREÇO DE CARTAZ terminado em 9 (14,79 / 8,99). Arredonda pra cima
--    se ainda sobrar 5% de desconto, senão pra baixo. O % gravado é o
--    real depois do arredondamento.
--    Kit: desconto >= 30% e margem aguenta -> "Compre 3, pague 2";
--    senão "X% no 2º item", com X = 2 x desconto (múltiplo de 5).
--
-- 4. QUEM ENTRA: com o desconto e a elasticidade, estima volume extra e
--    lucro no período. Pontuação = lucro incremental + valor do tráfego
--    (cada unidade extra vale a margem normal dela — 150% no chamariz,
--    cujo papel é trazer gente; 100% nos demais). Produto
--    que reage pouco ao preço gasta margem sem trazer volume e cai no
--    ranking — fica de fora em vez de entrar com desconto inútil.
--
-- Rode no SQL Editor do Supabase. Não grava nada.
-- ============================================================

with ctx as (
  select (now() at time zone 'America/Sao_Paulo')::date as hoje
),
parametros as (
  select
    0.20::numeric as margem_minima_resultante,  -- margem que sobra depois do desconto
    0.05::numeric as desconto_minimo,           -- promoção de verdade: nunca abaixo
    1.5::numeric  as cobertura_estoque,
    10            as estoque_minimo_abs,
    8             as min_clientes,              -- 15 -> 8 (25/11): 15 deixava só 81 de 2.651 candidatos
    8             as min_vendas_90d,
    15            as dias_campanha,
    1.2::numeric  as elast_padrao,              -- sem dado nenhum
    0.4::numeric  as elast_min,
    4.0::numeric  as elast_max,
    0.15::numeric as confianca_k                -- variação de preço que "vale" tanto quanto a estimativa de cima
),
-- valor_trafego: quanto da margem normal de 1 unidade a campanha aceita
-- gastar pra vender 1 unidade a mais (o cliente leva outras coisas na
-- cesta). 0,5 tirava 37 de 49 produtos (25/11/2026) — margem real de
-- farmácia não paga desconto só com o item promovido.
cfg_papel (papel, alvo_volume, teto, valor_trafego, qtd) as (
  values ('chamariz',   0.60::numeric, 0.30::numeric, 1.5::numeric, 4),
         ('kit',        0.50::numeric, 0.34::numeric, 1.0::numeric, 4),
         ('perfumaria', 0.35::numeric, 0.25::numeric, 1.0::numeric, 10),
         ('mip',        0.30::numeric, 0.20::numeric, 1.0::numeric, 6)
),
-- CANDIDATOS (25/11/2026 — antes só o acervo já aprovado):
--   a) produto que já esteve em campanha aprovada (gestor já revisou), ou
--   b) não-medicamento sem princípio ativo (perfumaria, fralda, higiene...), ou
--   c) medicamento cujo princípio ativo é TODO de venda livre (MIP) —
--      lista conservadora abaixo; combinação só entra se cada componente
--      estiver na lista (Torsilax = carisoprodol+... fica fora).
-- O catálogo não tem tarja: medicamento novo fora dessa lista não entra
-- (cartaz de tarja vermelha é proibido, RDC 96/2008). Sempre fora:
-- vetados, receita retida (tipo_lista), injetável, taxa/serviço.
mip_regex as (
  select '^(DIPIRONA|METAMIZOL|PARACETAMOL|ACIDO ACETILSALICILICO|ACETILSALICILICO|CAFEINA|ISOMETEPTENO|ORFENADRINA'
      || '|LORATADINA|DEXCLORFENIRAMINA|SIMETICONA|DIMENIDRINATO|BISACODIL|LACTULOSE|LOPERAMIDA'
      || '|ESCOPOLAMINA|HIOSCINA|BUTILBROMETO|CARBONATO DE CALCIO|HIDROXIDO DE ALUMINIO|HIDROXIDO DE MAGNESIO'
      || '|BICARBONATO DE SODIO|CARBONATO DE SODIO|ACIDO CITRICO|AMBROXOL|BROMEXINA|ACETILCISTEINA|GUAIFENESINA'
      || '|NAFAZOLINA|CLORETO DE SODIO|DICLOFENACO DIETILAMONIO|SALICILATO DE METILA|CANFORA|MENTOL'
      || '|CLOTRIMAZOL|MICONAZOL|OXIDO DE ZINCO|DEXPANTENOL|PANTENOL|NEOMICINA|BACITRACINA'
      || '|ACIDO ASCORBICO|VITAMINA|COLECALCIFEROL|SULFATO FERROSO|POLIVITAMINICO|ZINCO|MAGNESIO|CALCIO)' as re
),
candidatos as (
  select pc.codigo as codigo_produto,
         exists (select 1 from campanha_produtos cp where cp.codigo_produto = pc.codigo) as do_acervo
  from produto_catalogo pc
  cross join mip_regex m
  where pc.estoque_atual > 0
    and not exists (select 1 from campanha_produtos_vetados v where v.codigo_produto = pc.codigo)
    and nullif(trim(pc.tipo_lista), '') is null
    and upper(pc.nome) !~ '(TAXA|RECARGA|SERVICO|SERVIÇO|\mAMP\M|INJ)'
    and (
      exists (select 1 from campanha_produtos cp where cp.codigo_produto = pc.codigo)
      or (upper(coalesce(pc.grupo, '')) !~ '(ETICO|GENERICO|SIMILAR|ORELHINHA|CONTROLAD|ANTIMICROB)'
          and pc.principio_ativo is null)
      or (pc.principio_ativo is not null
          and upper(coalesce(pc.grupo, '')) !~ '(CONTROLAD|ANTIMICROB)'
          and not exists (
            select 1 from regexp_split_to_table(pc.principio_ativo, '\s*[+,/;]\s*') parte
            where translate(parte, 'ÁÂÃÀÉÊÍÓÔÕÚÇ', 'AAAAEEIOOOUC') !~ m.re
          ))
    )
),
aprovados as (   -- nome mantido pro resto da consulta: agora = candidatos
  select codigo_produto, do_acervo from candidatos
),
-- UMA varredura das vendas do ano, só do acervo — volume, elasticidade
-- e preço praticado saem daqui (3 varreduras + a view estouravam o
-- timeout do SQL Editor, 25/11/2026).
itens as materialized (
  select vi.codigo_produto, v.id as venda_id, v.codigo_cliente, v.data_emissao,
         vi.quantidade_produtos as qtd, vi.valor_total_liquido as valor
  from vendas v
  join venda_itens vi on vi.venda_id = v.id
  where v.tipo_cancelamento is null
    and vi.quantidade_produtos > 0
    and v.data_emissao > (select hoje from ctx) - 365
    and vi.codigo_produto in (select codigo_produto from aprovados)
),
praticado as (   -- mesma regra de vw_preco_praticado_atual: preço da última venda (180 dias)
  select distinct on (i.codigo_produto) i.codigo_produto,
         round(i.valor / i.qtd, 2) as preco_praticado
  from itens i cross join ctx
  where i.valor > 0 and i.data_emissao >= ctx.hoje - 180
  order by i.codigo_produto, i.data_emissao desc, i.venda_id desc
),
recorrencia as (   -- cliente que comprou o mesmo produto em 3+ dias diferentes no semestre
  select codigo_produto, count(*) filter (where dias >= 3) as recorrentes, count(*) as clientes
  from (
    select i.codigo_produto, i.codigo_cliente, count(distinct i.data_emissao) as dias
    from itens i cross join ctx
    where i.codigo_cliente is not null and i.data_emissao > ctx.hoje - 180
    group by 1, 2
  ) x
  group by 1
),
volume as (
  select i.codigo_produto,
         sum(i.qtd) filter (where i.data_emissao > ctx.hoje - 90) as qtd_90d,
         count(distinct i.venda_id) filter (where i.data_emissao > ctx.hoje - 90) as vendas_90d,
         sum(i.qtd) filter (where i.data_emissao > ctx.hoje - 180)::numeric
           / nullif(count(distinct i.venda_id) filter (where i.data_emissao > ctx.hoje - 180), 0) as un_por_compra,
         count(distinct i.codigo_cliente) as clientes_12m
  from itens i cross join ctx
  group by i.codigo_produto
),
-- ---------- elasticidade ----------
semanal as (   -- produtos do acervo (o grupo é estimado com eles), semanas completas
  select i.codigo_produto,
         date_trunc('week', i.data_emissao)::date as semana,
         sum(i.qtd) as qtd,
         sum(i.valor) / sum(i.qtd) as preco
  from itens i cross join ctx
  where i.valor > 0
    and i.data_emissao < date_trunc('week', ctx.hoje)::date
  group by 1, 2
),
mediana as (
  select codigo_produto, percentile_cont(0.5) within group (order by preco) as med
  from semanal
  group by 1
),
semanal_limpo as (
  select s.codigo_produto,
         upper(coalesce(pc.grupo, '')) as grupo,
         ln(s.qtd)::float8 as lq,
         ln(s.preco)::float8 as lp
  from semanal s
  join mediana m on m.codigo_produto = s.codigo_produto
  join produto_catalogo pc on pc.codigo = s.codigo_produto
  where s.preco between 0.5 * m.med and 1.5 * m.med
),
elast_produto as (
  select codigo_produto,
         count(*) as semanas,
         -regr_slope(lq, lp) as e_prod,
         coalesce(regr_sxx(lq, lp), 0) as sxx
  from semanal_limpo
  group by 1
),
centrado as (
  select grupo,
         lq - avg(lq) over (partition by codigo_produto) as dq,
         lp - avg(lp) over (partition by codigo_produto) as dp
  from semanal_limpo
),
elast_grupo as (
  select grupo,
         -regr_slope(dq, dp) as e_grupo,
         coalesce(regr_sxx(dq, dp), 0) as sxx
  from centrado
  group by 1
),
elasticidade as (
  select x.codigo_produto, x.semanas, x.e_prod,
         greatest(p.elast_min, least(p.elast_max,
           (x.sxx_prod * coalesce(x.e_prod, 0) + p.confianca_k * x.e_prior)
             / (x.sxx_prod + p.confianca_k)
         ))::numeric as elasticidade
  from (
    select ap.codigo_produto, ep.semanas, ep.e_prod,
           case when ep.e_prod is null then 0 else ep.sxx end as sxx_prod,
           -- grupo puxado pro padrão conforme a variação de preço que o grupo teve
           (coalesce(eg.sxx, 0) * coalesce(greatest(p.elast_min, least(p.elast_max, eg.e_grupo)), p.elast_padrao)
              + p.confianca_k * p.elast_padrao)
             / (coalesce(eg.sxx, 0) + p.confianca_k) as e_prior
    from aprovados ap
    join produto_catalogo pc on pc.codigo = ap.codigo_produto
    left join elast_produto ep on ep.codigo_produto = ap.codigo_produto
    left join elast_grupo eg on eg.grupo = upper(coalesce(pc.grupo, ''))
    cross join parametros p
  ) x
  cross join parametros p
),
-- ---------- seleção (igual ao motor atual) ----------
base as (
  select
    pc.codigo, pc.nome, upper(trim(pc.nome)) as nome_chave,
    pp.preco_praticado as praticado,
    coalesce(pcm.custo_unitario, pc.custo_medio) as custo,
    pc.estoque_atual,
    upper(coalesce(pc.grupo, '')) as grupo,
    upper(coalesce(pc.grupo, '')) ~ '^(ETICO|GENERICO|SIMILAR)' as medicamento,
    upper(pc.nome) ~ '(LOSARTAN|ANLODIP|ATENOLOL|ENALAPRIL|CAPTOPRIL|HIDROCLOROT|CLORTALID|INDAPAM|PROPRANOL|CARVEDIL|METOPROL|BISOPROL|NEBIVOL|VALSART|OLMESART|TELMISART|CANDESART|IRBESART|NIFEDIP|ESPIRONOL|FUROSEM|METFORMIN|GLIBENCL|GLICLAZ|GLIMEPIR|SITAGLIP|VILDAGLIP|LINAGLIP|DAPAGLIF|EMPAGLIF|INSULIN|SINVAST|ROSUVAST|ATORVAST|PRAVAST|CIPROFIB|FENOFIB|EZETIM|LEVOTIROX|PURAN|SYNTHROID|EUTHYROX|CLOPIDOG|RIVAROXA|APIXAB|VARFAR|DIGOXIN|AMIODAR|ALOPURIN|TANSULOS|FINASTER|DESOGEST|LEVONORG|ETINILEST|DROSPIREN|GESTODEN|CIPROTER)' as uso_continuo_nome,
    coalesce(100.0 * r.recorrentes / nullif(r.clientes, 0), 0) as pct_recorrentes,
    coalesce(v.qtd_90d, 0) as qtd_90d,
    coalesce(v.vendas_90d, 0) as vendas_90d,
    coalesce(v.un_por_compra, 0) as un_por_compra,
    coalesce(v.clientes_12m, 0) as clientes,
    100 * (pp.preco_praticado - coalesce(pcm.custo_unitario, pc.custo_medio)) / pp.preco_praticado as margem_pct,
    coalesce(el.elasticidade, p.elast_padrao) as elasticidade,
    el.e_prod,
    el.semanas,
    ap.do_acervo
  from aprovados ap
  join produto_catalogo pc on pc.codigo = ap.codigo_produto
  join praticado pp on pp.codigo_produto = pc.codigo
  left join produto_custo_manual pcm on pcm.codigo_produto = pc.codigo
  left join elasticidade el on el.codigo_produto = pc.codigo
  left join recorrencia r on r.codigo_produto = pc.codigo
  left join volume v on v.codigo_produto = pc.codigo
  cross join parametros p
  where pc.estoque_atual > 0
    and coalesce(pcm.custo_unitario, pc.custo_medio) > 0
    and pp.preco_praticado > coalesce(pcm.custo_unitario, pc.custo_medio)
    and coalesce(v.clientes_12m, 0) >= p.min_clientes
    and coalesce(v.vendas_90d, 0) >= p.min_vendas_90d
    and pc.estoque_atual >= greatest(coalesce(v.qtd_90d, 0) / 90.0 * p.dias_campanha * p.cobertura_estoque, p.estoque_minimo_abs)
),
classificado as (
  select b.*,
    case
      when b.grupo ~ 'CONTROLAD|ANTIMICROB' then null
      when b.medicamento and (b.uso_continuo_nome or b.pct_recorrentes >= 30) then null
      when b.margem_pct < 30 then null
      when b.medicamento and b.margem_pct >= 50 and b.vendas_90d >= 30 then 'chamariz'
      when b.margem_pct >= 40 and b.praticado <= 40
           and (b.vendas_90d >= 40 or b.un_por_compra >= 1.5) then 'kit'
      when not b.medicamento then 'perfumaria'
      else 'mip'
    end as papel
  from base b
),
-- ---------- preço ----------
limites as (
  select c.*, cfg.alvo_volume, cfg.valor_trafego,
    1 - power(1 + cfg.alvo_volume, -1 / c.elasticidade) as d_alvo,
    least(cfg.teto, 1 - c.custo / ((1 - p.margem_minima_resultante) * c.praticado)) as d_max
  from classificado c
  join cfg_papel cfg on cfg.papel = c.papel
  cross join parametros p
),
escolha as (
  select l.*, greatest(p.desconto_minimo, least(l.d_alvo, l.d_max)) as d_escolhido
  from limites l cross join parametros p
  where l.d_max >= p.desconto_minimo           -- nem 5% cabe na margem: fica fora
),
kit as (
  select e.*,
    case when e.papel <> 'kit' then null
         when e.d_escolhido >= 0.30 and e.d_max >= 1 / 3.0 then 3
         else 2 end as kit_qtd,
    case when e.papel <> 'kit' then null
         when e.d_escolhido >= 0.30 and e.d_max >= 1 / 3.0 then 100
         else least(floor(200 * e.d_max / 5) * 5, greatest(10, round(200 * e.d_escolhido / 5) * 5)) end as kit_pct_item,
    e.praticado * (1 - e.d_escolhido) as preco_alvo
  from escolha e
),
com_preco as (
  select k.*,
    case
      when k.kit_qtd is not null then k.praticado * (1 - (k.kit_pct_item / 100.0) / k.kit_qtd)
      -- primeiro preço terminado em 9 >= alvo (10,50 -> 10,59, nunca 10,49:
      -- passava do teto, achado 25/11/2026); se aí sobrar menos de 5%, desce 0,10
      when 1 - (ceil((k.preco_alvo + 0.01) * 10) / 10 - 0.01) / k.praticado >= p.desconto_minimo
        then ceil((k.preco_alvo + 0.01) * 10) / 10 - 0.01
      else ceil((k.preco_alvo + 0.01) * 10) / 10 - 0.11
    end as preco_promocional
  from kit k cross join parametros p
),
avaliado as (
  select cp.*,
    100 * (1 - cp.preco_promocional / cp.praticado) as desconto_pct,
    power(cp.preco_promocional / cp.praticado, -cp.elasticidade) - 1 as lift_esperado,
    cp.qtd_90d / 90.0 * p.dias_campanha as qtd_normal_periodo
  from com_preco cp cross join parametros p
  where cp.preco_promocional > cp.custo
),
pontuado as (
  select a.*,
    a.qtd_normal_periodo * a.lift_esperado as unid_extra,
    a.qtd_normal_periodo * (1 + a.lift_esperado) * (a.preco_promocional - a.custo)
      - a.qtd_normal_periodo * (a.praticado - a.custo) as lucro_incremental
  from avaliado a
),
resultado as (
  select pt.*,
    pt.lucro_incremental + pt.valor_trafego * pt.unid_extra * (pt.praticado - pt.custo) as pontuacao
  from pontuado pt
),
sem_duplicata as (   -- mesmo produto com 2 códigos: fica o de melhor pontuação
  select distinct on (nome_chave) * from resultado
  order by nome_chave, pontuacao desc
),
ranqueado as (
  select s.*, row_number() over (partition by s.papel order by s.pontuacao desc) as rn
  from sem_duplicata s
  -- pontuação <= 0: o desconto custa mais margem do que traz de volume e
  -- tráfego (produto que não reage a preço). Fica fora, mesmo que a cota
  -- do papel não feche (achado 25/11/2026: Dorflex, Nimesulida e
  -- Gillette entravam só pra completar a cota).
  where s.pontuacao > 0
),
escolhidos as (   -- cota do cartaz + 1 de controle a cada 4
  select r.*, q.qtd
  from ranqueado r
  join cfg_papel q on q.papel = r.papel
  where r.rn <= q.qtd + q.qtd / 4
),
sorteio as (   -- controle sorteado de novo a cada mês (antes md5 só do código:
               -- os mesmos produtos, ex. Dipirona, caíam no controle todo mês)
  select e.*,
    row_number() over (partition by e.papel order by md5(e.codigo::text || to_char(ctx.hoje, 'YYYYMM'))) <= e.qtd / 4 as controle
  from escolhidos e cross join ctx
)
select
  s.papel,
  case when s.controle then 'controle' else 'cartaz' end as braco,
  s.codigo,
  s.nome,
  case when s.do_acervo then 'já aprovado antes' else 'NOVO' end as origem,
  round(s.praticado, 2)                    as preco_normal,
  round(s.custo, 2)                        as custo,
  round(s.margem_pct, 1)                   as margem_hoje_pct,
  round(s.elasticidade, 2)                 as elasticidade,
  round(s.e_prod::numeric, 2)              as elasticidade_so_produto,
  s.semanas                                as semanas_com_venda,
  round(100 * s.d_alvo, 1)                 as desc_pela_elasticidade,
  round(100 * s.d_max, 1)                  as desc_max_margem,
  round(s.desconto_pct, 1)                 as desconto_pct,
  round(s.preco_promocional, 2)            as preco_promocional,
  case when s.kit_qtd = 3 then 'Compre 3, pague 2'
       when s.kit_qtd = 2 then s.kit_pct_item::int || '% no 2º item' end as oferta_kit,
  round(100 * (s.preco_promocional - s.custo) / s.preco_promocional, 1) as margem_promo_pct,
  round(100 * s.lift_esperado, 0)          as volume_extra_esperado_pct,
  round(s.unid_extra, 1)                   as unidades_extras_15d,
  round(s.lucro_incremental, 2)            as lucro_incremental_15d,
  round(s.pontuacao, 2)                    as pontuacao
from sorteio s
order by s.papel, s.desconto_pct desc;
