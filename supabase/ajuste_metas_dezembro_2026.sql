-- ============================================================
-- Ajuste das metas de dezembro/2026: Terezinha 16.900 -> 17.900 e
-- Wanessa 16.000 -> 15.000. Equipe continua em R$ 100.000.
-- Semanas na mesma proporção de antes. Mexe só nessas duas pessoas.
-- Um bloco só: se algo não conferir, nada é gravado. Seguro rodar de novo.
-- (metas_dezembro_2026.sql já está com estes valores.)
-- ============================================================
do $$
declare
  v_linhas integer;
begin
  update metas m
  set valor_meta = x.valor, updated_at = now()
  from (values
    (5,  null::integer, 17900), (5,  1, 6752), (5,  2, 5984), (5,  3, 5164), (5,  4, 0),    -- Terezinha
    (23, null::integer, 15000), (23, 1, 3825), (23, 2, 3390), (23, 3, 3390), (23, 4, 4395)  -- Wanessa
  ) as x(vendedor, semana, valor)
  where m.ano = 2026 and m.mes = 12
    and m.codigo_vendedor = x.vendedor
    and m.semana is not distinct from x.semana;
  get diagnostics v_linhas = row_count;

  if v_linhas <> 10 then
    raise exception 'Esperava 10 metas, achou % — nada foi gravado.', v_linhas;
  end if;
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
