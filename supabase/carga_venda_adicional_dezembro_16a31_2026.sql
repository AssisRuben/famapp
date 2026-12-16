-- Venda adicional 16 a 31/12/2026 (pedido do gestor, 16/12/2026).
-- 7 produtos: fraldas Babysec shorts (M, G, XG, XXG, XXXG), Cimegripe 20
-- cápsulas e desodorante Dove aerosol original 150ml.
-- Ranking por quantidade no período, prêmios 250/150/100. Regras que não
-- vieram no pedido seguem as do encarte (out/nov/dez): só concorre quem
-- vender 11+ ("acima de 10"), quantidade acumulada no período.
-- Só venda adicional: sem preço promocional (não entra em campanhas).
-- Rodar UMA vez (a trava abaixo impede duplicar).
begin;

do $$
begin
  if exists (select 1 from campanhas_venda_adicional
             where nome = 'Venda adicional 16 a 31/12' and data_inicio = date '2026-12-16') then
    raise exception 'Venda adicional 16 a 31/12 já foi cadastrada — nada foi alterado.';
  end if;
end
$$;

with va as (
  insert into campanhas_venda_adicional
    (nome, data_inicio, data_fim, tipo_premiacao, premiacao_ranking, minimo_para_concorrer, criterio_quantidade)
  values (
    'Venda adicional 16 a 31/12', date '2026-12-16', date '2026-12-31', 'ranking',
    '[{"posicao":1,"valor":250},{"posicao":2,"valor":150},{"posicao":3,"valor":100}]'::jsonb,
    11, 'acumulado_periodo'
  )
  returning id
),
produtos(codigo) as (values
  (22471),  -- Fralda Babysec Galinha Pintadinha Shorts M 60un
  (22246),  -- Fralda Babysec Galinha Pintadinha Shorts G 48un
  (22247),  -- Fralda Babysec Galinha Pintadinha Shorts XG 42un
  (23579),  -- Fralda Babysec Galinha Pintadinha Shorts XXG 42un
  (24417),  -- Fralda Babysec Premium Shorts XXXG 32un
  (7299),   -- Cimegripe 20 cápsulas
  (11402)   -- Desodorante Dove aerosol original 150ml
)
insert into campanha_venda_adicional_produtos (campanha_id, codigo_produto)
select va.id, p.codigo
from va, produtos p
join produto_catalogo pc on pc.codigo = p.codigo;

commit;

-- Conferência: devem aparecer os 7 produtos
select c.nome, c.data_inicio, c.data_fim, p.codigo_produto, pc.nome as produto
from campanhas_venda_adicional c
join campanha_venda_adicional_produtos p on p.campanha_id = c.id
join produto_catalogo pc on pc.codigo = p.codigo_produto
where c.nome = 'Venda adicional 16 a 31/12' and c.data_inicio = date '2026-12-16'
order by pc.nome;
