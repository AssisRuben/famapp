-- ============================================================
-- Vendas complementares: semanas de 05/12/2026 a 01/01/2027.
-- Rodar no SQL Editor do projeto Supabase real.
--
-- Continua da última cadastrada (28/11 a 04/12), com a mesma regra das
-- semanas de outubro e novembro: sábado a sexta, mínimo de R$ 1.200,
-- 10 itens e 60 clientes ofertados na semana (10 por dia de referência),
-- prêmio 200/150/100.
--
-- Seguro rodar de novo: se já houver semana nesse período, para com erro
-- e não grava nada.
-- ============================================================
begin;

do $$
begin
  if exists (
    select 1 from campanhas_complementares
    where data_inicio <= date '2027-01-01' and data_fim >= date '2026-12-05'
  ) then
    raise exception 'Já existe semana de complementares entre 05/12 e 01/01 — nada foi gravado.';
  end if;
end
$$;

insert into campanhas_complementares
  (data_inicio, data_fim, valor_minimo, quantidade_minima,
   meta_clientes_ofertados_dia, ofertas_minimas_periodo, premiacao_ranking)
select s.ini, s.ini + 6, 1200, 10, 10, 60,
       '[{"posicao":1,"valor":200},{"posicao":2,"valor":150},{"posicao":3,"valor":100}]'::jsonb
from (values
  (date '2026-12-05'),  -- 05/12 a 11/12
  (date '2026-12-12'),  -- 12/12 a 18/12
  (date '2026-12-19'),  -- 19/12 a 25/12
  (date '2026-12-26')   -- 26/12 a 01/01
) as s(ini);

commit;

-- Conferência: 28/11 (já existia) + 4 novas, sem buraco entre elas
select id, data_inicio, data_fim, valor_minimo, quantidade_minima,
       meta_clientes_ofertados_dia, ofertas_minimas_periodo, premiacao_ranking
from campanhas_complementares
where data_fim >= date '2026-12-04'
order by data_inicio;
