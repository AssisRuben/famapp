-- Venda adicional 16 a 31/12/2026 — complemento (pedido do gestor, 16/12/2026).
-- Acrescenta produtos à campanha criada por
-- carga_venda_adicional_dezembro_16a31_2026.sql (rodar aquela antes):
-- 9 no 1º pedido (16/12) e 15 no 2º (17/12; Dove 11402 e Babysec XG 22247
-- também vieram, mas já estavam na carga). Pode rodar de novo sem duplicar:
-- quem já rodou com os 9 roda de novo e só entram os 15.
do $$
begin
  if not exists (select 1 from campanhas_venda_adicional
                 where nome = 'Venda adicional 16 a 31/12' and data_inicio = date '2026-12-16') then
    raise exception 'Rode antes carga_venda_adicional_dezembro_16a31_2026.sql — nada foi alterado.';
  end if;
end
$$;

with va as (
  select id from campanhas_venda_adicional
  where nome = 'Venda adicional 16 a 31/12' and data_inicio = date '2026-12-16'
),
produtos(codigo) as (values
  (25996),  -- Fralda Huggies Pants Proteção M 52un
  (25995),  -- Fralda Huggies Pants Proteção G 46un
  (25997),  -- Fralda Huggies Pants Proteção XG 42un
  (26037),  -- Fralda Huggies Pants Proteção XXXG 34un
  (9109),   -- Dipirona 1g 10 comprimidos
  (15824),  -- Aparelho de barbear Gillette Prestobarba 3 Body 2un
  (1687),   -- Rosuvastatina 20mg 30 comprimidos
  (10710),  -- Rosuvastatina 20mg 30 comprimidos (outro fabricante)
  (26718),  -- Rosuvastatina 20mg 30 comprimidos (outro fabricante)
  -- 2º pedido (17/12/2026)
  (6871),   -- Nimesulida 100mg 12 comprimidos (Neo Química)
  (12468),  -- Dexclorfeniramina + Betametasona xarope 120ml (Cimed)
  (5400),   -- Nistatina + Óxido de Zinco pomada 60g
  (23351),  -- Vitacon C laranja 10 comprimidos efervescentes
  (26643),  -- Convi AZ 60 cápsulas
  (26641),  -- Convi Kids 240ml
  (26642),  -- Convi Ômega 3 120 cápsulas
  (24261),  -- Ninnar Melatonina maracujá gotas 30ml
  (22420),  -- Melatonum Max menta gotas 30ml
  (24354),  -- Melatonum Complete 30 cápsulas
  (26438),  -- Lenço umedecido Baby Star 100un
  (26675),  -- Gelo-flan bálsamo aerossol 60ml
  (9607),   -- Mentos chiclete Fresh Mint pote 56g
  (26818),  -- Mentos chiclete Melancia 56g
  (23886)   -- Roupa íntima Confort Pants P/M 16un
)
insert into campanha_venda_adicional_produtos (campanha_id, codigo_produto)
select va.id, p.codigo
from va, produtos p
join produto_catalogo pc on pc.codigo = p.codigo
on conflict (campanha_id, codigo_produto) do nothing;

-- Conferência: devem aparecer 31 produtos (7 da carga + 24 deste complemento)
select p.codigo_produto, pc.nome as produto
from campanhas_venda_adicional c
join campanha_venda_adicional_produtos p on p.campanha_id = c.id
join produto_catalogo pc on pc.codigo = p.codigo_produto
where c.nome = 'Venda adicional 16 a 31/12' and c.data_inicio = date '2026-12-16'
order by pc.nome;
