-- [21/12/2026] "Regras da casa" do assistente de promoções: preferências
-- do gestor que valem em TODA conversa (ex.: "genérico no máximo 15% de
-- desconto", "preço sempre terminando em ,90"). O app junta as regras
-- ativas nas instruções do modelo a cada mensagem — é assim que o
-- assistente "lembra" de uma conversa para outra.
--
-- Regra não afrouxa o piso de margem: o piso é conferido pelo app,
-- regra só pode deixar mais restrito.
create table if not exists agente_regras (
  id uuid primary key default gen_random_uuid(),
  texto text not null check (length(btrim(texto)) between 3 and 300),
  ativa boolean not null default true,
  criado_em timestamptz not null default now(),
  criado_por uuid default auth.uid(),
  atualizado_em timestamptz not null default now()
);

alter table agente_regras enable row level security;

-- Mesmo critério das tabelas de campanha: só gestor lê e grava.
drop policy if exists "agente_regras: gestor tudo" on agente_regras;
create policy "agente_regras: gestor tudo" on agente_regras
  for all
  using (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'))
  with check (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'));
