-- ============================================================
-- CHAT WHATSAPP — respostas rápidas com "/" (05/12/2026). Idempotente.
--
-- No campo da conversa, digitar "/" abre a lista e "/ob" filtra:
--   /ob      -> "Obrigado, foi um prazer te atender."
--   /wanessa -> "Bom dia, aqui é Wanessa e vou fazer seu atendimento."
--
-- Dois tipos (decisão do usuário, 05/12/2026):
--   DA LOJA   dono null: o gestor cadastra, todo mundo usa.
--   PESSOAL   dono = quem criou: só a própria pessoa vê e usa.
-- Pessoal e da loja podem ter o mesmo atalho; na lista a pessoal vem
-- primeiro.
--
-- O texto aceita {cliente} (primeiro nome) e {vendedor} (quem atende):
-- a troca é feita no app, ao escolher, e o vendedor vê o texto final
-- no campo antes de enviar.
--
-- O app só LÊ a tabela; grava por chat_salvar_resposta/chat_apagar_resposta.
-- ============================================================

create table if not exists chat_respostas_rapidas (
  id bigserial primary key,
  -- sem a "/", minúsculo e sem acento (o app normaliza)
  atalho text not null check (atalho ~ '^[a-z0-9_-]{1,30}$'),
  texto text not null check (length(btrim(texto)) between 1 and 4000),
  -- null = da loja
  dono uuid references auth.users(id) on delete cascade,
  criado_por uuid references auth.users(id) on delete set null,
  atualizado_em timestamptz not null default now()
);
create unique index if not exists uq_chat_respostas_loja
  on chat_respostas_rapidas (atalho) where dono is null;
create unique index if not exists uq_chat_respostas_pessoal
  on chat_respostas_rapidas (dono, atalho) where dono is not null;

alter table chat_respostas_rapidas enable row level security;
revoke all on chat_respostas_rapidas from anon;
revoke insert, update, delete, truncate on chat_respostas_rapidas from authenticated;
grant select on chat_respostas_rapidas to authenticated;

drop policy if exists "chat_respostas_rapidas: da loja ou proprias" on chat_respostas_rapidas;
create policy "chat_respostas_rapidas: da loja ou proprias"
on chat_respostas_rapidas for select
using ((dono is null and chat_pode_ver()) or dono = auth.uid());

-- p_id null = nova. p_da_loja só vale na criação (depois o dono não muda).
create or replace function chat_salvar_resposta(p_id bigint, p_atalho text, p_texto text, p_da_loja boolean)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_gestor boolean;
  v_atalho text := lower(btrim(ltrim(btrim(coalesce(p_atalho, '')), '/')));
  v_texto text := btrim(coalesce(p_texto, ''), E' \n\r\t');
  r chat_respostas_rapidas;
  v_id bigint;
begin
  if not chat_pode_ver() then raise exception 'Usuário sem perfil.'; end if;
  select role = 'gestor' into v_gestor from profiles where id = auth.uid();
  if v_atalho !~ '^[a-z0-9_-]{1,30}$' then
    raise exception 'Atalho inválido: use só letras sem acento, números, "-" ou "_" (até 30).';
  end if;
  if v_texto = '' then raise exception 'Escreva a mensagem.'; end if;
  if length(v_texto) > 4000 then raise exception 'Mensagem muito longa (máximo de 4.000 caracteres).'; end if;

  begin
    if p_id is null then
      if p_da_loja and not v_gestor then
        raise exception 'Só o gestor cadastra respostas da loja.';
      end if;
      insert into chat_respostas_rapidas (atalho, texto, dono, criado_por)
      values (v_atalho, v_texto, case when p_da_loja then null else auth.uid() end, auth.uid())
      returning id into v_id;
      return v_id;
    end if;

    select * into r from chat_respostas_rapidas where id = p_id for update;
    if r.id is null or not (r.dono = auth.uid() or (r.dono is null and v_gestor)) then
      raise exception 'Resposta não encontrada.';
    end if;
    update chat_respostas_rapidas set atalho = v_atalho, texto = v_texto, atualizado_em = now()
    where id = r.id;
    return r.id;
  exception when unique_violation then
    raise exception 'Já existe uma resposta com o atalho /%.', v_atalho;
  end;
end $$;

create or replace function chat_apagar_resposta(p_id bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_gestor boolean;
begin
  select role = 'gestor' into v_gestor from profiles where id = auth.uid();
  delete from chat_respostas_rapidas
  where id = p_id and (dono = auth.uid() or (dono is null and coalesce(v_gestor, false)));
  if not found then raise exception 'Resposta não encontrada.'; end if;
end $$;

revoke execute on function chat_salvar_resposta(bigint, text, text, boolean), chat_apagar_resposta(bigint)
from public, anon, authenticated;
grant execute on function chat_salvar_resposta(bigint, text, text, boolean), chat_apagar_resposta(bigint)
to authenticated;

-- Primeira resposta da loja, do exemplo do usuário.
insert into chat_respostas_rapidas (atalho, texto, dono)
values ('ob', 'Obrigado, foi um prazer te atender.', null)
on conflict do nothing;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select atalho, texto, dono is null as da_loja from chat_respostas_rapidas order by dono nulls first, atalho;
