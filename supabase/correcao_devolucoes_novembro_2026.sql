-- ============================================================
-- Devoluções de novembro/2026 fora do cartão (dinheiro, crediário e
-- convênio) que o coletor não viu: ele só lê devolução em
-- /parcelas-cartao/estorno-v1 (parcelas de CARTÃO).
--
-- Fonte: Trier, "Relação de Vendas — DEVOLUÇÕES", 01 a 30/11/2026
-- (gerado em 01/12/2026 10:30). Venda original achada por cliente +
-- vendedor + valor. Sem dado de cliente neste arquivo.
--
-- Falta 1 de 14: devolução 765262 (02/11, crediário, vendedor 4,
-- R$ 59,90) — venda original não identificada, fica de fora.
--
-- Usa fn_registrar_devolucao (mesmo mês: marca 'D'; outro mês: lança
-- negativo em novembro). Se algo não sair como o esperado, desfaz tudo
-- (um bloco só: ou grava as 13, ou nenhuma).
-- Seguro rodar de novo.
-- ============================================================
do $$
declare
  r record;
  v_total numeric;
  v_vend integer;
  v_res text;
begin
  for r in
    select * from (values
      (763801, 765519, date '2026-11-04',  59.90, 23, 'outro mes'),
      (764697, 765744, '2026-11-05',  83.56,  5, 'outro mes'),
      (764834, 765967, '2026-11-06',   8.50, 23, 'outro mes'),
      (766005, 766078, '2026-11-06',  11.24, 23, 'mesmo mes'),
      (765753, 766230, '2026-11-07', 533.33,  5, 'mesmo mes'),
      (767563, 767876, '2026-11-16',  54.71,  5, 'mesmo mes'),
      (768152, 768165, '2026-11-18',  39.90, 23, 'mesmo mes'),
      (768192, 768222, '2026-11-18',  12.00, 27, 'mesmo mes'),
      (768485, 768516, '2026-11-20',  90.48, 14, 'mesmo mes'),
      (768476, 768598, '2026-11-20',  45.00, 14, 'mesmo mes'),
      (766973, 768852, '2026-11-22', 113.98, 23, 'mesmo mes'),
      (769363, 769504, '2026-11-26',  21.16, 14, 'mesmo mes'),
      (770003, 770025, '2026-11-29',  30.75, 23, 'mesmo mes')
    ) as x(origem, devolucao, data_dev, total, vendedor, esperado)
    order by devolucao
  loop
    -- a venda original precisa ter o mesmo vendedor e o mesmo valor
    select v.codigo_vendedor, sum(vi.valor_total_liquido)
      into v_vend, v_total
    from vendas v join venda_itens vi on vi.venda_id = v.id
    where v.numero_nota = r.origem and v.cod_filial = 1 and v.numero_nota_origem is null
    group by v.id, v.codigo_vendedor;

    if v_vend is distinct from r.vendedor or v_total is distinct from r.total then
      raise exception 'Nota % não confere (vendedor %, total %) — nada foi gravado.', r.origem, v_vend, v_total;
    end if;

    v_res := fn_registrar_devolucao(r.origem, r.devolucao, r.data_dev, r.total, v_total);
    if v_res not like r.esperado || '%' then
      raise exception 'Devolução %: % — nada foi gravado.', r.devolucao, v_res;
    end if;
  end loop;
end
$$;

-- Conferência com a Trier (256.544,20): deve dar 256.604,10, ou seja,
-- só os R$ 59,90 da devolução 765262 de diferença.
select sum(vi.valor_total_liquido) as faturamento_novembro
from vendas v join venda_itens vi on vi.venda_id = v.id
where v.tipo_cancelamento is null
  and v.data_emissao between date '2026-11-01' and date '2026-11-30';

-- DEPOIS de conferir, refechar a comissão (rodar separado):
-- select fechar_comissoes_mes(2026, 11);
