-- [21/12/2026] "Nome no cartaz": texto legível pro cliente no lugar do
-- nome abreviado do Trier (ex.: "ABS DIANA MAX NOT SUA AB 8UN" vira
-- "Absorvente Diana Max Noturno com abas 8 un").
--
-- Por PRODUTO, não por campanha: escreve uma vez e toda campanha
-- seguinte já sai com o nome bom. Sem linha aqui = cartaz usa o nome do
-- Trier, como antes. Kit de vários produtos não usa esta tabela — o nome
-- dele vai em campanha_kits.nome, que já existia e estava sempre null.
create table if not exists produto_nome_cartaz (
  codigo_produto integer primary key,
  nome text not null check (length(btrim(nome)) between 1 and 80),
  atualizado_em timestamptz not null default now(),
  atualizado_por uuid default auth.uid()
);

alter table produto_nome_cartaz enable row level security;

-- Mesmo critério das tabelas de campanha: só gestor lê e grava.
drop policy if exists "produto_nome_cartaz: gestor tudo" on produto_nome_cartaz;
create policy "produto_nome_cartaz: gestor tudo" on produto_nome_cartaz
  for all
  using (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'))
  with check (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'));
