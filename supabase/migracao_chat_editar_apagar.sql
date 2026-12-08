-- ============================================================
-- CHAT WHATSAPP — editar e apagar mensagem enviada (08/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_responder.sql.
--
-- Pedido do usuário (08/12/2026): editar e apagar mensagem já enviada
-- por até 10 minutos. Decisões dele:
--   * TODOS podem editar e apagar qualquer mensagem enviada (não só a
--     própria).
--   * Apagada: a equipe vê "Mensagem apagada"; o texto original fica
--     guardado e só o GESTOR vê.
--   * Editada: o balão mostra "Editada"; o texto anterior fica guardado
--     e só o GESTOR vê.
--
-- Como funciona:
--   app -> chat_editar_mensagem / chat_apagar_mensagem: confere o prazo
--   (10 min desde criado_em, sempre antes do envio de fato, então fica
--   dentro dos 15 min de edição do WhatsApp), muda o balão na hora e põe
--   o pedido em chat_acoes -> avisa o n8n (workflow "Chat WhatsApp -
--   Editar e apagar") -> Evolution (/chat/updateMessage e
--   /chat/deleteMessageForEveryone) -> chat_confirmar_acoes.
--   Se o WhatsApp recusar, o balão VOLTA ao que era e mostra o motivo.
--
--   Mensagem que ainda não saiu (pendente, ou falhou sem chegar ao
--   WhatsApp): muda só aqui, sem passar pela Evolution. "Enviando" (a
--   caminho): pede para tentar de novo em alguns segundos.
--
--   Editar: só texto (foto/áudio/PDF só podem ser apagados).
--
-- O texto anterior mora em chat_acoes (RLS: só gestor lê). Na mensagem
-- apagada, chat_mensagens.texto fica null: quem não é gestor não acha o
-- original nem lendo a tabela direto.
--
-- DEPOIS DE RODAR: importar coletor/chat_whatsapp_editar_apagar.n8n.json
-- num workflow NOVO, conferir as credenciais e ativar (passo a passo em
-- coletor/README.md). A URL do aviso já sai preenchida a partir da do
-- Enviar (troca o fim por chat-whatsapp-acoes).
-- ============================================================

alter table chat_mensagens add column if not exists editada_em timestamptz;
alter table chat_mensagens add column if not exists apagada_em timestamptz;
-- Situação da última edição/apagamento no WhatsApp; null = nada pendente.
alter table chat_mensagens add column if not exists acao_status text;
alter table chat_mensagens add column if not exists acao_erro text;
alter table chat_mensagens drop constraint if exists chat_mensagens_acao_status_check;
alter table chat_mensagens add constraint chat_mensagens_acao_status_check
  check (acao_status is null or acao_status in ('pendente', 'enviando', 'falhou'));

-- Fila para o n8n e histórico para o gestor (uma linha por edição/apagamento).
create table if not exists chat_acoes (
  id bigserial primary key,
  mensagem_id bigint not null references chat_mensagens(id) on delete cascade,
  acao text not null check (acao in ('editar', 'apagar')),
  texto_antes text,
  texto_novo text,
  usuario uuid references auth.users(id) on delete set null,
  -- false = a mensagem ainda não tinha saído: mudou só no banco
  pelo_whatsapp boolean not null,
  status text not null check (status in ('pendente', 'enviando', 'feita', 'falhou')),
  erro text,
  criado_em timestamptz not null default now(),
  status_em timestamptz not null default now()
);
create index if not exists idx_chat_acoes_mensagem on chat_acoes (mensagem_id, id);
create index if not exists idx_chat_acoes_fila on chat_acoes (id) where status in ('pendente', 'enviando');

alter table chat_acoes enable row level security;
revoke all on chat_acoes from anon;
revoke insert, update, delete, truncate on chat_acoes from authenticated;
grant select on chat_acoes to authenticated;
drop policy if exists "chat_acoes: gestor le" on chat_acoes;
create policy "chat_acoes: gestor le"
on chat_acoes for select
using (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'));

-- Webhook do workflow novo. Sai do do Enviar trocando só o fim do caminho
-- (mesmo n8n, mesmo segredo); dá para trocar à mão se o n8n for outro.
alter table chat_segredos add column if not exists n8n_url_acoes text;
update chat_segredos
set n8n_url_acoes = regexp_replace(n8n_url, '/[^/]*$', '/chat-whatsapp-acoes')
where id = 1 and n8n_url_acoes is null and n8n_url is not null;

-- ---------- APOIO ----------

create or replace function chat_prazo_mexer()
returns interval language sql immutable as $$ select interval '10 minutes' $$;

create or replace function chat_sou_gestor()
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor')
$$;

create or replace function chat_avisar_acoes()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare s chat_segredos;
begin
  select * into s from chat_segredos where id = 1;
  if s.n8n_url_acoes is null or s.n8n_segredo is null then return; end if;
  perform net.http_post(
    url := s.n8n_url_acoes,
    body := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-chat-secret', s.n8n_segredo),
    timeout_milliseconds := 5000
  );
exception when others then
  raise warning 'chat_avisar_acoes: %', sqlerrm;
end $$;

-- Se for a última mensagem da conversa, a prévia da lista acompanha.
create or replace function chat_atualizar_previa(p_mensagem bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare m chat_mensagens;
begin
  select * into m from chat_mensagens where id = p_mensagem;
  if m.id is null then return; end if;
  if exists (select 1 from chat_mensagens o
             where o.conversa_id = m.conversa_id and (o.criado_em, o.id) > (m.criado_em, m.id)) then
    return;
  end if;
  update chat_conversas set ultima_msg_texto = case
      when m.apagada_em is not null then '🚫 Mensagem apagada'
      else left(chat_rotulo(m.tipo, m.texto), 160) end
  where id = m.conversa_id;
end $$;

-- Trava a mensagem e confere o que vale para editar e apagar.
create or replace function chat_mensagem_mexivel(p_mensagem bigint)
returns chat_mensagens language plpgsql security definer set search_path = public, pg_temp as $$
declare m chat_mensagens;
begin
  -- mesma trava do n8n: a mensagem não muda de status no meio
  perform chat_travar();
  select * into m from chat_mensagens where id = p_mensagem for update;
  if m.id is null or not chat_pode_ver() then raise exception 'Mensagem não encontrada.'; end if;
  perform chat_conversa_visivel(m.conversa_id);
  if m.direcao <> 'enviada' then raise exception 'Só dá para mexer em mensagem enviada pela loja.'; end if;
  if m.apagada_em is not null then raise exception 'Essa mensagem já foi apagada.'; end if;
  if m.criado_em < now() - chat_prazo_mexer() then
    raise exception 'Passou o prazo de 10 minutos.';
  end if;
  if m.acao_status in ('pendente', 'enviando') then
    raise exception 'A alteração anterior ainda está chegando ao WhatsApp. Tente de novo em alguns segundos.';
  end if;
  if m.wa_id is null and m.status not in ('pendente', 'falhou') then
    raise exception 'A mensagem ainda está saindo. Tente de novo em alguns segundos.';
  end if;
  return m;
end $$;

-- ---------- LADO DO APP ----------

create or replace function chat_editar_mensagem(p_mensagem bigint, p_texto text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare m chat_mensagens; v_texto text := btrim(coalesce(p_texto, ''), E' \n\r\t'); v_whats boolean;
begin
  if v_texto = '' then raise exception 'Escreva a mensagem.'; end if;
  if length(v_texto) > 4000 then raise exception 'Mensagem muito longa (máximo de 4.000 caracteres).'; end if;
  m := chat_mensagem_mexivel(p_mensagem);
  if m.tipo <> 'texto' then raise exception 'Só dá para editar mensagem de texto.'; end if;
  if v_texto = m.texto then return; end if;

  v_whats := m.wa_id is not null;
  insert into chat_acoes (mensagem_id, acao, texto_antes, texto_novo, usuario, pelo_whatsapp, status)
  values (m.id, 'editar', m.texto, v_texto, auth.uid(), v_whats, case when v_whats then 'pendente' else 'feita' end);

  -- Antes de sair, o cliente nunca viu o texto anterior: não vira "Editada".
  update chat_mensagens set
    texto = v_texto, acao_erro = null,
    editada_em = case when v_whats then now() else editada_em end,
    acao_status = case when v_whats then 'pendente' end
  where id = m.id;
  perform chat_atualizar_previa(m.id);
  if v_whats then perform chat_avisar_acoes(); end if;
end $$;

create or replace function chat_apagar_mensagem(p_mensagem bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare m chat_mensagens; v_whats boolean;
begin
  m := chat_mensagem_mexivel(p_mensagem);
  v_whats := m.wa_id is not null;
  insert into chat_acoes (mensagem_id, acao, texto_antes, usuario, pelo_whatsapp, status)
  values (m.id, 'apagar', m.texto, auth.uid(), v_whats, case when v_whats then 'pendente' else 'feita' end);

  update chat_mensagens set
    texto = null, apagada_em = now(), acao_erro = null,
    acao_status = case when v_whats then 'pendente' end,
    -- ainda não saiu: "falhou" tira da fila de envio (chat_reenviar barra apagada)
    status = case when v_whats then status else 'falhou' end,
    erro = case when v_whats then erro end
  where id = m.id;
  perform chat_atualizar_previa(m.id);
  if v_whats then perform chat_avisar_acoes(); end if;
end $$;

-- Igual à de migracao_chat_whatsapp.sql, mais: apagada não volta.
create or replace function chat_reenviar(p_mensagem bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_conv bigint;
begin
  select conversa_id into v_conv from chat_mensagens where id = p_mensagem;
  c := chat_conversa_visivel(v_conv);
  perform chat_exigir_prazo(c);
  update chat_mensagens set status = 'pendente', status_em = now(), erro = null, wa_id = null
  where id = p_mensagem and status = 'falhou' and direcao = 'enviada' and apagada_em is null;
  if not found then raise exception 'Essa mensagem não está mais com falha.'; end if;
end $$;

-- ---------- LADO DO n8n (sem acesso pelo app) ----------

-- WhatsApp recusou (ou não respondeu): o balão volta a ser o que era.
create or replace function chat_falhar_acao(p_acao bigint, p_erro text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare a chat_acoes;
begin
  update chat_acoes set status = 'falhou', status_em = now(), erro = left(p_erro, 300)
  where id = p_acao and status in ('pendente', 'enviando')
  returning * into a;
  if a.id is null then return; end if;

  if a.acao = 'editar' then
    update chat_mensagens m set
      texto = a.texto_antes,
      -- "Editada" só se uma edição anterior chegou de fato
      editada_em = (select max(x.status_em) from chat_acoes x
                    where x.mensagem_id = m.id and x.acao = 'editar' and x.pelo_whatsapp and x.status = 'feita'),
      acao_status = 'falhou',
      acao_erro = 'O WhatsApp não aceitou a edição; o texto voltou ao anterior. ' || left(p_erro, 200)
    where m.id = a.mensagem_id;
  else
    update chat_mensagens set
      texto = a.texto_antes, apagada_em = null, acao_status = 'falhou',
      acao_erro = 'O WhatsApp não apagou a mensagem. ' || left(p_erro, 200)
    where id = a.mensagem_id;
  end if;
  perform chat_atualizar_previa(a.mensagem_id);
end $$;

-- Devolve {instancia, itens:[{id, acao, numero, wa_id, texto}]}.
create or replace function chat_reivindicar_acoes()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb; r record;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;

  -- n8n fora: o WhatsApp só aceita editar até 15 min; não insiste.
  for r in select id from chat_acoes where status = 'pendente' and criado_em < now() - interval '3 minutes' loop
    perform chat_falhar_acao(r.id, 'O n8n não respondeu a tempo.');
  end loop;
  -- Foi para a Evolution e não voltou: pode ter chegado.
  for r in select id from chat_acoes where status = 'enviando' and status_em < now() - interval '2 minutes' loop
    perform chat_falhar_acao(r.id, 'Sem confirmação do WhatsApp. Confira no celular da loja.');
  end loop;

  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with alvo as (
    select a.id from chat_acoes a where a.status = 'pendente' order by a.id limit 10
  ), pegas as (
    update chat_acoes a set status = 'enviando', status_em = now()
    from alvo, chat_mensagens m, chat_conversas c
    where a.id = alvo.id and m.id = a.mensagem_id and c.id = m.conversa_id
    returning a.id, a.acao, a.mensagem_id, coalesce(c.jid, c.lid) as numero, m.wa_id, a.texto_novo
  ), marcadas as (
    update chat_mensagens m set acao_status = 'enviando'
    from pegas where m.id = pegas.mensagem_id
  )
  select jsonb_agg(jsonb_build_object('id', id, 'acao', acao, 'numero', numero, 'wa_id', wa_id, 'texto', texto_novo)
                   order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- [{id, ok, erro}]
create or replace function chat_confirmar_acoes(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare e jsonb; a chat_acoes; n integer := 0;
begin
  perform chat_travar();
  for e in select * from jsonb_array_elements(p) loop
    if coalesce((e->>'ok')::boolean, false) then
      update chat_acoes set status = 'feita', status_em = now(), erro = null
      where id = (e->>'id')::bigint and status = 'enviando'
      returning * into a;
      if a.id is not null then
        update chat_mensagens set acao_status = null, acao_erro = null where id = a.mensagem_id;
      end if;
    else
      perform chat_falhar_acao((e->>'id')::bigint, coalesce(nullif(e->>'erro', ''), 'Falha no WhatsApp.'));
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- VIEW ----------
-- Igual à de migracao_chat_responder.sql, mais as colunas novas no fim.
-- Apagada: sem texto nem arquivo para ninguém; o original só para o gestor
-- (texto_original). Citada apagada: o balão mostra "Mensagem apagada".
create or replace view vw_chat_mensagens as
select
  m.id, m.conversa_id, m.direcao, m.tipo, m.texto, m.status, m.erro, m.autor, m.criado_em,
  case
    when m.direcao = 'recebida' then null
    when m.autor is null then 'Celular da loja'
    else coalesce(vd.nome, 'Gestor(a) da Farmácia')
  end as nome_autor,
  case when m.apagada_em is null then m.midia_path end as midia_path,
  m.midia_segundos, m.midia_status, m.midia_mime, m.midia_nome,
  m.resposta_de,
  case when q.id is not null then q.direcao else m.resposta_direcao end as resposta_direcao,
  case when q.id is not null then q.tipo when m.resposta_previa is not null then 'texto' end as resposta_tipo,
  case when q.id is not null then q.texto else m.resposta_previa end as resposta_texto,
  case
    when q.id is null or q.direcao = 'recebida' then null
    when q.autor is null then 'Celular da loja'
    else coalesce(qv.nome, 'Gestor(a) da Farmácia')
  end as resposta_autor,
  m.editada_em, m.apagada_em, m.acao_status, m.acao_erro,
  case when g.gestor and (m.editada_em is not null or m.apagada_em is not null) then
    (select a.texto_antes from chat_acoes a
     where a.mensagem_id = m.id and a.status <> 'falhou' order by a.id limit 1)
  end as texto_original,
  q.apagada_em is not null as resposta_apagada
from chat_mensagens m
join chat_conversas c on c.id = m.conversa_id
cross join (select chat_sou_gestor() as gestor) g
left join profiles pr on pr.id = m.autor
left join vendedores vd on vd.codigo = pr.codigo_vendedor
left join chat_mensagens q on q.id = m.resposta_de
left join profiles qp on qp.id = q.autor
left join vendedores qv on qv.codigo = qp.codigo_vendedor
where chat_pode_ver();

revoke all on vw_chat_mensagens from anon, authenticated;
grant select on vw_chat_mensagens to authenticated;

-- ---------- PERMISSÕES DE EXECUÇÃO ----------
revoke execute on function chat_prazo_mexer(), chat_sou_gestor(), chat_avisar_acoes(), chat_atualizar_previa(bigint),
  chat_mensagem_mexivel(bigint), chat_editar_mensagem(bigint, text), chat_apagar_mensagem(bigint),
  chat_reenviar(bigint), chat_falhar_acao(bigint, text), chat_reivindicar_acoes(), chat_confirmar_acoes(jsonb)
from public, anon, authenticated;
grant execute on function chat_editar_mensagem(bigint, text), chat_apagar_mensagem(bigint), chat_reenviar(bigint),
  chat_sou_gestor()
to authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select n8n_url_acoes from chat_segredos;   -- deve terminar em /chat-whatsapp-acoes
-- select id, mensagem_id, acao, pelo_whatsapp, status, erro, criado_em from chat_acoes order by id desc limit 20;
