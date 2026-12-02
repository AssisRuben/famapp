-- ============================================================
-- Metas de dezembro/2026 (margem bruta): R$ 100.000 na equipe.
-- Rodar no SQL Editor do projeto Supabase real.
--
-- - Terezinha: férias de 21/12 a 19/01 (volta 20/01); último dia 20/12.
-- - Tiago: mês completo.
-- - Rafaela: cobre a Terezinha a partir de 21/12.
-- - Maryana: cobre a Rafaela a partir de 21/12.
-- - Loja abre 25/12 (31 dias).
--
-- Semanas: 1 (1-7), 2 (8-14), 3 (15-21), 4 (22-31). A soma das semanas
-- de cada vendedor é igual à meta mensal (conferido no fim; se não
-- bater, nada é gravado).
--
-- Idempotente (ON CONFLICT DO UPDATE): seguro rodar de novo, mas
-- sobrescreve meta de dezembro editada depois no app.
-- ============================================================
begin;

insert into metas (codigo_vendedor, ano, mes, semana, valor_meta) values
  (5,  2026, 12, null, 17900), -- Terezinha
  (14, 2026, 12, null, 24000), -- Tiago
  (27, 2026, 12, null, 20400), -- Rafaela
  (23, 2026, 12, null, 15000), -- Wanessa
  (29, 2026, 12, null, 7900),  -- Maryana
  (4,  2026, 12, null, 7800),  -- Simone
  (28, 2026, 12, null, 7000)   -- Aline
on conflict (codigo_vendedor, ano, mes) where semana is null
do update set valor_meta = excluded.valor_meta, updated_at = now();

insert into metas (codigo_vendedor, ano, mes, semana, valor_meta) values
  (5,  2026, 12, 1, 6752), (5,  2026, 12, 2, 5984), (5,  2026, 12, 3, 5164), (5,  2026, 12, 4, 0),    -- Terezinha
  (14, 2026, 12, 1, 6120), (14, 2026, 12, 2, 5424), (14, 2026, 12, 3, 5424), (14, 2026, 12, 4, 7032), -- Tiago
  (27, 2026, 12, 1, 4770), (27, 2026, 12, 2, 4230), (27, 2026, 12, 3, 4400), (27, 2026, 12, 4, 7000), -- Rafaela
  (23, 2026, 12, 1, 3825), (23, 2026, 12, 2, 3390), (23, 2026, 12, 3, 3390), (23, 2026, 12, 4, 4395), -- Wanessa
  (29, 2026, 12, 1, 1400), (29, 2026, 12, 2, 1240), (29, 2026, 12, 3, 1480), (29, 2026, 12, 4, 3780), -- Maryana
  (4,  2026, 12, 1, 1989), (4,  2026, 12, 2, 1763), (4,  2026, 12, 3, 1763), (4,  2026, 12, 4, 2285), -- Simone
  (28, 2026, 12, 1, 1785), (28, 2026, 12, 2, 1582), (28, 2026, 12, 3, 1582), (28, 2026, 12, 4, 2051)  -- Aline
on conflict (codigo_vendedor, ano, mes, semana) where semana is not null
do update set valor_meta = excluded.valor_meta, updated_at = now();

-- trava: total 100.000 e semanas = mês, por vendedor
do $$
begin
  if (select sum(valor_meta) from metas where ano = 2026 and mes = 12 and semana is null) <> 100000 then
    raise exception 'Total mensal diferente de 100.000 — nada foi gravado.';
  end if;
  if exists (
    select 1 from metas where ano = 2026 and mes = 12
    group by codigo_vendedor
    having sum(valor_meta) filter (where semana is null)
      is distinct from sum(valor_meta) filter (where semana is not null)
  ) then
    raise exception 'Soma das semanas diferente da meta mensal — nada foi gravado.';
  end if;
end
$$;

commit;

-- Conferência: 7 linhas, total 100.000
select vd.nome,
       sum(m.valor_meta) filter (where m.semana is null) as mes,
       sum(m.valor_meta) filter (where m.semana = 1) as sem_1,
       sum(m.valor_meta) filter (where m.semana = 2) as sem_2,
       sum(m.valor_meta) filter (where m.semana = 3) as sem_3,
       sum(m.valor_meta) filter (where m.semana = 4) as sem_4
from metas m
join vendedores vd on vd.codigo = m.codigo_vendedor
where m.ano = 2026 and m.mes = 12
group by vd.nome
order by mes desc;
