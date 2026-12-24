-- ============================================================
-- Fila vazia sem trava no chat + recálculo da recompra só com as diferenças
-- (23/12/2026, depois do incidente do banco). Script feito por outra
-- ferramenta, conferido contra migracao_chat_dois_numeros.sql e
-- migracao_recompra_pre_calculada.sql.
--
-- 1) chat_reivindicar_envios/textos/midias/acoes: sem nada na fila (nem
--    item travado), respondem na hora sem pegar chat_travar().
-- 2) fn_recalcular_clientes_produtos (n8n; era a cada 30 min, desde 23/12 às 1h e 14h): em vez de apagar e
--    regravar ~104 mil linhas (≈41 MB de log por execução), calcula em
--    tabelas temporárias e grava só o que mudou. calculado_em passa a mudar
--    só nas linhas alteradas (nenhuma tela usa).
--
-- O script edita a versão EM PRODUÇÃO das funções (pg_get_functiondef) e
-- guarda a anterior em manutencao.funcoes_antes. Se algum trecho esperado
-- não aparecer exatamente uma vez, nada é aplicado.
--
-- ATENÇÃO: os arquivos acima ainda têm as versões antigas. Rodar de novo
-- migracao_chat_dois_numeros.sql ou migracao_recompra_pre_calculada.sql
-- desfaz esta correção; depois, rodar este arquivo de novo.
--
-- DESFAZER (volta as funções guardadas):
-- do $$ declare r record; begin
--   for r in select * from manutencao.funcoes_antes loop execute r.definicao; end loop;
-- end $$;
-- ============================================================

begin;
set local lock_timeout = '5s';

create schema if not exists manutencao;
revoke all on schema manutencao from public;
create table if not exists manutencao.funcoes_antes (
  nome text primary key,
  definicao text not null,
  salvo_em timestamptz not null default now()
);

create or replace function pg_temp.trocar(p_def text, p_de text, p_para text) returns text
language plpgsql as $f$
declare n integer := (length(p_def) - length(replace(p_def, p_de, ''))) / length(p_de);
begin
  if n <> 1 then
    raise exception 'Trecho "%" apareceu % vez(es), esperado 1. A funcao mudou: nada foi aplicado.', p_de, n;
  end if;
  return replace(p_def, p_de, p_para);
end $f$;

-- 1) Fila vazia: responde na hora, sem pegar a trava do chat.
do $do$
declare
  r record;
  d text;
begin
  for r in
    select * from (values
      ('chat_reivindicar_acoes',  $q$select 1 from chat_acoes where status in ('pendente', 'enviando')$q$),
      ('chat_reivindicar_envios', $q$select 1 from chat_mensagens where status in ('pendente', 'enviando')$q$),
      ('chat_reivindicar_textos', $q$select 1 from chat_mensagens where status in ('pendente', 'enviando')$q$),
      ('chat_reivindicar_midias', $q$select 1 from chat_mensagens where midia_status in ('pendente', 'baixando', 'repetir')$q$)
    ) as t(nome, fila)
  loop
    d := pg_get_functiondef(('public.' || r.nome || '()')::regprocedure);
    if position('sem trabalho: nem pega a trava' in d) > 0 then
      raise notice '% ja estava corrigida', r.nome;
      continue;
    end if;
    insert into manutencao.funcoes_antes (nome, definicao) values (r.nome, d)
      on conflict (nome) do nothing;
    execute pg_temp.trocar(d, 'perform chat_travar();',
      E'-- sem trabalho: nem pega a trava\n  if not exists (' || r.fila || E') then\n'
      || E'    return jsonb_build_object(''instancia'', (select instancia from chat_config where id = 1), ''itens'', ''[]''::jsonb);\n'
      || E'  end if;\n  perform chat_travar();');
  end loop;
end $do$;

-- 2) Recalculo de clientes x produtos: grava so o que mudou,
--    em vez de apagar e regravar as duas tabelas inteiras.
do $do$
declare
  d text := pg_get_functiondef('public.fn_recalcular_clientes_produtos()'::regprocedure);
begin
  if position('tmp_habito' in d) > 0 then
    raise notice 'fn_recalcular_clientes_produtos ja estava corrigida';
    return;
  end if;
  insert into manutencao.funcoes_antes (nome, definicao)
    values ('fn_recalcular_clientes_produtos', d) on conflict (nome) do nothing;

  d := pg_temp.trocar(d, 'delete from cliente_produto_habito;',
    'create temporary table tmp_habito (like cliente_produto_habito including defaults) on commit drop;');
  d := pg_temp.trocar(d, 'insert into cliente_produto_habito (', 'insert into tmp_habito (');
  d := pg_temp.trocar(d, 'delete from cliente_produto_vendedor;',
    'create temporary table tmp_vendedor (like cliente_produto_vendedor including defaults) on commit drop;');
  d := pg_temp.trocar(d, 'insert into cliente_produto_vendedor (', 'insert into tmp_vendedor (');
  d := pg_temp.trocar(d, 'return n;', $novo$analyze tmp_habito;
  analyze tmp_vendedor;

  -- grava so a diferenca
  delete from cliente_produto_habito h
  where not exists (
    select 1 from tmp_habito t
    where t.codigo_cliente = h.codigo_cliente and t.chave_grupo = h.chave_grupo);

  insert into cliente_produto_habito as h (
    codigo_cliente, chave_grupo, codigo_produto, nome_produto, categoria, grupo,
    exige_receita, qtd_compras, ultima_compra, mediana_dias)
  select t.codigo_cliente, t.chave_grupo, t.codigo_produto, t.nome_produto, t.categoria, t.grupo,
    t.exige_receita, t.qtd_compras, t.ultima_compra, t.mediana_dias
  from tmp_habito t
  left join cliente_produto_habito a
    on a.codigo_cliente = t.codigo_cliente and a.chave_grupo = t.chave_grupo
  where a.codigo_cliente is null
     or (a.codigo_produto, a.nome_produto, a.categoria, a.grupo, a.exige_receita,
         a.qtd_compras, a.ultima_compra, a.mediana_dias)
        is distinct from
        (t.codigo_produto, t.nome_produto, t.categoria, t.grupo, t.exige_receita,
         t.qtd_compras, t.ultima_compra, t.mediana_dias)
  on conflict (codigo_cliente, chave_grupo) do update set
    codigo_produto = excluded.codigo_produto, nome_produto = excluded.nome_produto,
    categoria = excluded.categoria, grupo = excluded.grupo,
    exige_receita = excluded.exige_receita, qtd_compras = excluded.qtd_compras,
    ultima_compra = excluded.ultima_compra, mediana_dias = excluded.mediana_dias,
    calculado_em = now();

  delete from cliente_produto_vendedor v
  where not exists (
    select 1 from tmp_vendedor t
    where t.codigo_vendedor = v.codigo_vendedor and t.codigo_cliente = v.codigo_cliente
      and t.chave_grupo = v.chave_grupo);

  insert into cliente_produto_vendedor (codigo_vendedor, codigo_cliente, chave_grupo)
  select t.codigo_vendedor, t.codigo_cliente, t.chave_grupo
  from tmp_vendedor t
  where not exists (
    select 1 from cliente_produto_vendedor v
    where v.codigo_vendedor = t.codigo_vendedor and v.codigo_cliente = t.codigo_cliente
      and v.chave_grupo = t.chave_grupo);

  return n;$novo$);
  execute d;
end $do$;

commit;
