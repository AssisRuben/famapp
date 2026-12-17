-- ============================================================
-- Carteira da Aline (vendedora 28): retira 8 clientes de menor potencial
-- para fechar 50 (pedido do gestor, 17/12/2026; análise em
-- supabase/analise_carteira_aline.sql).
--   - Raquel Juracy: só o cadastro DUPLICADO, o que não tem compra desde
--     17/06 (o outro, com R$ 361,62, fica);
--   - 5 sem nenhuma compra em 6 meses;
--   - Sandra Suely Carlos (R$ 8,24, última em 22/09);
--   - Luana Oliveira (iFood) (uma compra só, em 22/08).
-- Tira só da carteira: cliente, vendas e contatos não são tocados.
-- Tudo ou nada: se não achar exatamente os 8, nada é apagado.
-- ============================================================
drop table if exists tmp_retirar;
begin;

create temporary table tmp_retirar as
with alvo(nome) as (values
  ('KELLY MATOS'),
  ('LUIZ FIRMINO LIMA'),
  ('FRANCISCO ELDON MONTE DA SILVA'),
  ('MARIA DO CARMO CORDULINO PINTO'),
  ('MICHELE CARNEIRO RODRIGUES'),
  ('SANDRA SUELY CARLOS'),
  ('LUANA OLIVEIRA (IFOOD)'),
  ('RAQUEL JURACY')
)
select cc.id, cc.codigo_cliente, c.nome
from carteira_clientes cc
join clientes c on c.codigo = cc.codigo_cliente
join alvo a on upper(trim(c.nome)) = a.nome
where cc.codigo_vendedor = 28
  -- Raquel: só o cadastro sem compra nos últimos 6 meses
  and (a.nome <> 'RAQUEL JURACY' or not exists (
    select 1 from vendas v
    where v.codigo_cliente = cc.codigo_cliente and v.tipo_cancelamento is null
      and v.data_emissao >= date '2026-06-17'
  ));

do $$
declare n int; nomes text;
begin
  select count(*), string_agg(nome, ', ' order by nome) into n, nomes from tmp_retirar;
  if n <> 8 then
    raise exception 'Esperava 8 clientes, achei % (%). Nada foi apagado.', n, coalesce(nomes, 'nenhum');
  end if;
end $$;

delete from carteira_clientes where id in (select id from tmp_retirar);

commit;

-- Conferência: tamanho da carteira depois (esperado: 50)
select (select count(*) from carteira_clientes where codigo_vendedor = 28) as carteira_agora,
       (select string_agg(nome || ' (' || codigo_cliente || ')', ', ' order by nome) from tmp_retirar) as retirados;
