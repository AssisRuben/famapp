-- [21/12/2026] Assistente de kits: campanha montada por ele nasce como
-- 'proposta' (mesmo ciclo de aprovação do motor) com origem 'agente',
-- pra aparecer em Campanhas como "Proposta do assistente".
alter table campanhas drop constraint if exists campanhas_origem_check;
alter table campanhas
  add constraint campanhas_origem_check check (origem = any (array['manual', 'motor', 'agente']));
