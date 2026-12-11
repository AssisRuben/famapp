-- ============================================================
-- CHAT WHATSAPP — histórico de vínculos conversa ↔ cliente
-- (11/12/2026). Idempotente. Rodar no SQL Editor do Supabase.
--
-- Até aqui chat_conversas só guardava o vínculo atual (codigo_cliente
-- e vinculo_manual): não dava para saber quem vinculou nem quando. Em
-- 11/12/2026 havia 258 conversas vinculadas (248 automáticas, 10
-- manuais), todas sem data — essas ficam sem histórico.
--
-- A partir daqui, cada vínculo, troca ou desvínculo vira uma linha:
--   * manual (alguém tocou e escolheu o cliente): usuario = quem fez;
--   * automático (telefone do cadastro): usuario null, manual = false.
-- Junção de conversas (mesma pessoa vista por lid e por telefone, em
-- chat_processar_eventos) não é vínculo novo e não registra.
--
-- conversa_id sem chave estrangeira de propósito: na junção a conversa
-- duplicada é apagada, e o histórico dela não pode ir junto.
--
-- Conferir depois:
--   select v.em, v.conversa_id, v.codigo_anterior, v.codigo_cliente, v.manual,
--          coalesce(vd.nome, '(automático)') as quem
--   from chat_vinculos v
--   left join profiles p on p.id = v.usuario
--   left join vendedores vd on vd.codigo = p.codigo_vendedor
--   order by v.em desc;
-- ============================================================

create table if not exists chat_vinculos (
  id bigserial primary key,
  conversa_id bigint not null,
  codigo_anterior integer,
  -- null = desvinculou
  codigo_cliente integer,
  manual boolean not null,
  -- null = automático
  usuario uuid references auth.users(id) on delete set null,
  em timestamptz not null default now()
);
create index if not exists idx_chat_vinculos_em on chat_vinculos (em);
create index if not exists idx_chat_vinculos_conversa on chat_vinculos (conversa_id);

-- Só por SQL/funções do banco; o app não lê nem grava direto.
alter table chat_vinculos enable row level security;
revoke all on table chat_vinculos from anon, authenticated;
revoke all on sequence chat_vinculos_id_seq from anon, authenticated;

-- Igual à de migracao_chat_whatsapp.sql, mais o registro.
create or replace function chat_vincular_automatico(p_conversa bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_codigos integer[];
begin
  select * into c from chat_conversas where id = p_conversa;
  if c.codigo_cliente is not null or c.vinculo_manual or chat_chave_telefone(c.telefone) is null then
    return;
  end if;
  select array_agg(x.codigo) into v_codigos
  from (
    select cl.codigo from clientes cl
    where chat_chave_telefone(cl.celular) = chat_chave_telefone(c.telefone)
       or chat_chave_telefone(cl.fone) = chat_chave_telefone(c.telefone)
    limit 2
  ) x;
  -- Telefone de mais de um cadastro (família): não adivinha, deixa pro
  -- vínculo manual — vincular errado exporia o histórico de outra pessoa.
  if array_length(v_codigos, 1) = 1 then
    update chat_conversas set codigo_cliente = v_codigos[1] where id = p_conversa;
    insert into chat_vinculos (conversa_id, codigo_anterior, codigo_cliente, manual, usuario)
    values (p_conversa, null, v_codigos[1], false, null);
  end if;
end $$;

-- Igual à de migracao_chat_whatsapp.sql, mais o registro (só se mudou).
create or replace function chat_vincular_cliente(p_conversa bigint, p_codigo_cliente integer)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set codigo_cliente = p_codigo_cliente, vinculo_manual = true where id = c.id;
  if c.codigo_cliente is distinct from p_codigo_cliente then
    insert into chat_vinculos (conversa_id, codigo_anterior, codigo_cliente, manual, usuario)
    values (c.id, c.codigo_cliente, p_codigo_cliente, true, auth.uid());
  end if;
end $$;

-- create or replace mantém os grants; reforça mesmo assim.
revoke execute on function chat_vincular_automatico(bigint) from public, anon, authenticated;
revoke execute on function chat_vincular_cliente(bigint, integer) from public, anon;
grant execute on function chat_vincular_cliente(bigint, integer) to authenticated;
