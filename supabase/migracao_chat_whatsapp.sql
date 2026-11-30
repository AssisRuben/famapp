-- ============================================================
-- CHAT WHATSAPP — etapa 1: texto (30/11/2026). Idempotente.
--
-- Fluxo:
--   RECEBER  Evolution -> webhook n8n (chat_whatsapp_receber) ->
--            chat_processar_eventos() -> Realtime -> app
--   ENVIAR   app -> chat_enviar_texto() grava "pendente" -> trigger
--            chama o n8n (pg_net) -> chat_whatsapp_enviar reivindica,
--            manda pela Evolution e confirma.
--
-- REGRA CENTRAL (decisão do usuário, 30/11/2026): só se RESPONDE.
-- Conversa só nasce de mensagem do cliente, e o envio só é aceito até
-- chat_config.dias_resposta dias depois da última mensagem DELE. A
-- checagem mora em chat_enviar_texto/chat_reenviar — o app não tem
-- permissão de INSERT/UPDATE direto em nenhuma tabela do chat.
--
-- Visibilidade (decisão do usuário, 30/11/2026): todo usuário com perfil
-- vê e atende TODAS as conversas. "responsavel" é só etiqueta de quem
-- está atendendo.
--
-- Instância: "Assis Rubens" (decisão do usuário, 30/11/2026) — já sai
-- preenchida por esta migração.
--
-- DEPOIS DE RODAR, preencher (valores só no SQL Editor, nunca no repo):
--   update chat_segredos set
--     n8n_url = 'https://SEU-N8N/webhook/chat-whatsapp-enviar',
--     n8n_segredo = 'MESMO_VALOR_DA_CREDENCIAL_NO_N8N';
-- ============================================================

-- Já com a etapa 2 (migracao_chat_midia.sql), rodar este arquivo de novo
-- desfaria as funções dela: para aqui.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'chat_mensagens' and column_name = 'midia_path') then
    raise exception 'A etapa 2 (mídia) já está instalada. Rode migracao_chat_midia.sql, não este arquivo.';
  end if;
end $$;

create extension if not exists pg_net;

-- ---------- TABELAS ----------

create table if not exists chat_config (
  id integer primary key default 1 check (id = 1),
  -- Nome da instância na Evolution. Eventos de qualquer OUTRA instância
  -- são ignorados.
  -- Enquanto for null, nada entra e nada sai.
  instancia text,
  dias_resposta integer not null default 30 check (dias_resposta > 0),
  conexao text not null default 'desconhecida',
  conexao_em timestamptz,
  fora_desde timestamptz,
  alerta_enviado_em timestamptz
);
insert into chat_config (id) values (1) on conflict (id) do nothing;
-- "evolution_exchange" é o clientName do servidor, não uma instância:
-- corrige se alguém já tiver preenchido com ele.
update chat_config set instancia = 'Assis Rubens'
where id = 1 and (instancia is null or instancia = 'evolution_exchange');

-- RLS ligada e NENHUMA policy: o app nunca lê isto.
create table if not exists chat_segredos (
  id integer primary key default 1 check (id = 1),
  n8n_url text,
  n8n_segredo text
);
insert into chat_segredos (id) values (1) on conflict (id) do nothing;

create table if not exists chat_conversas (
  id bigserial primary key,
  -- O WhatsApp identifica a pessoa pelo telefone (jid) OU por um id
  -- interno (lid), às vezes só um dos dois. Guarda o que vier.
  jid text unique,
  lid text unique,
  telefone text,
  nome_whatsapp text,
  codigo_cliente integer references clientes(codigo),
  -- true = alguém vinculou/desvinculou à mão; o automático não mexe mais
  vinculo_manual boolean not null default false,
  responsavel uuid references auth.users(id) on delete set null,
  situacao text not null default 'aberta' check (situacao in ('aberta', 'resolvida')),
  ultima_msg_cliente_em timestamptz,
  ultima_msg_em timestamptz,
  ultima_msg_texto text,
  ultima_msg_direcao text,
  nao_lidas integer not null default 0,
  criado_em timestamptz not null default now(),
  check (jid is not null or lid is not null)
);
create index if not exists idx_chat_conversas_ultima on chat_conversas (ultima_msg_em desc);

create table if not exists chat_mensagens (
  id bigserial primary key,
  conversa_id bigint not null references chat_conversas(id) on delete cascade,
  direcao text not null check (direcao in ('recebida', 'enviada')),
  tipo text not null default 'texto'
    check (tipo in ('texto', 'imagem', 'audio', 'video', 'documento', 'figurinha', 'localizacao', 'contato', 'outro')),
  texto text,
  wa_id text,
  status text not null
    check (status in ('recebida', 'pendente', 'enviando', 'enviada', 'entregue', 'lida', 'falhou')),
  erro text,
  -- null em mensagem enviada = saiu pelo celular da loja, não pelo app
  autor uuid references auth.users(id) on delete set null,
  status_em timestamptz not null default now(),
  criado_em timestamptz not null default now()
);
create unique index if not exists uq_chat_mensagens_wa on chat_mensagens (wa_id) where wa_id is not null;
create index if not exists idx_chat_mensagens_conversa on chat_mensagens (conversa_id, criado_em desc, id desc);
create index if not exists idx_chat_mensagens_fila on chat_mensagens (conversa_id, id)
  where status in ('pendente', 'enviando');

-- Confirmação de entrega que chegou ANTES do n8n gravar o wa_id.
create table if not exists chat_acks_orfaos (
  wa_id text primary key,
  status text not null,
  criado_em timestamptz not null default now()
);

-- LGPD: quem abriu qual conversa, e quando.
create table if not exists chat_acessos (
  id bigserial primary key,
  conversa_id bigint not null references chat_conversas(id) on delete cascade,
  usuario uuid references auth.users(id) on delete set null,
  acessado_em timestamptz not null default now()
);

-- ---------- RLS ----------

alter table chat_config enable row level security;
alter table chat_segredos enable row level security;
alter table chat_conversas enable row level security;
alter table chat_mensagens enable row level security;
alter table chat_acks_orfaos enable row level security;
alter table chat_acessos enable row level security;

revoke all on chat_segredos, chat_acks_orfaos from anon, authenticated;
revoke all on chat_config, chat_conversas, chat_mensagens, chat_acessos from anon;
revoke insert, update, delete, truncate on chat_config, chat_conversas, chat_mensagens, chat_acessos from authenticated;

drop policy if exists "chat_config: autenticados leem" on chat_config;
create policy "chat_config: autenticados leem"
on chat_config for select
using (exists (select 1 from profiles p where p.id = auth.uid()));

drop policy if exists "chat_conversas: fila, responsavel ou gestor" on chat_conversas;
drop policy if exists "chat_conversas: autenticados leem" on chat_conversas;
create policy "chat_conversas: autenticados leem"
on chat_conversas for select
using (exists (select 1 from profiles p where p.id = auth.uid()));

-- Herda a visibilidade da conversa (a RLS dela vale dentro do exists).
drop policy if exists "chat_mensagens: de conversa visivel" on chat_mensagens;
create policy "chat_mensagens: de conversa visivel"
on chat_mensagens for select
using (exists (select 1 from chat_conversas c where c.id = conversa_id));

drop policy if exists "chat_acessos: gestor le" on chat_acessos;
create policy "chat_acessos: gestor le"
on chat_acessos for select
using (exists (select 1 from profiles p where p.id = auth.uid() and p.role = 'gestor'));

-- ---------- FUNÇÕES DE APOIO ----------

-- DDD + últimos 8 dígitos: casa "5585988887777", "85988887777",
-- "558588887777" (WhatsApp sem o 9º dígito) e "988887777" (cadastro
-- antigo sem DDD, assume 85 — mesma regra de app/src/lib/whatsapp.ts).
create or replace function chat_chave_telefone(p text)
returns text language plpgsql immutable as $$
declare d text := ltrim(regexp_replace(coalesce(p, ''), '\D', '', 'g'), '0');
begin
  if length(d) in (12, 13) and left(d, 2) = '55' then d := substr(d, 3); end if;
  if length(d) in (8, 9) then d := '85' || d; end if;
  if length(d) not in (10, 11) then return null; end if;
  return left(d, 2) || right(d, 8);
end $$;

create or replace function chat_rotulo(p_tipo text, p_texto text)
returns text language sql immutable as $$
  select case
    when p_tipo = 'texto' then coalesce(p_texto, '')
    else (case p_tipo
      when 'imagem' then '📷 Imagem'
      when 'audio' then '🎤 Áudio'
      when 'video' then '🎬 Vídeo'
      when 'documento' then '📄 Documento'
      when 'figurinha' then '🙂 Figurinha'
      when 'localizacao' then '📍 Localização'
      when 'contato' then '👤 Contato'
      else 'Mensagem' end) || coalesce(': ' || nullif(p_texto, ''), '')
  end
$$;

-- Definer porque as views abaixo rodam como dono (precisam do nome do
-- responsável, e profiles só deixa cada um ler o próprio).
create or replace function chat_pode_ver()
returns boolean language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from profiles p where p.id = auth.uid())
$$;

-- Trava global: serializa quem mexe na fila/conversas pelo lado do n8n
-- (volume baixo; evita duplicar conversa nova e envio em dobro).
create or replace function chat_travar()
returns void language sql as $$ select pg_advisory_xact_lock(727274) $$;

-- Só acorda o n8n; a mensagem em si não viaja aqui. Falha nunca pode
-- derrubar a gravação — o agendamento de 1 min do n8n é a rede.
create or replace function chat_avisar_n8n()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare s chat_segredos;
begin
  select * into s from chat_segredos where id = 1;
  if s.n8n_url is null or s.n8n_segredo is null then return; end if;
  perform net.http_post(
    url := s.n8n_url,
    body := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-chat-secret', s.n8n_segredo),
    timeout_milliseconds := 5000
  );
exception when others then
  raise warning 'chat_avisar_n8n: %', sqlerrm;
end $$;

create or replace function chat_trg_pendente()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform chat_avisar_n8n();
  return null;
end $$;

drop trigger if exists chat_mensagem_pendente on chat_mensagens;
create trigger chat_mensagem_pendente
after insert or update of status on chat_mensagens
for each row when (new.status = 'pendente')
execute function chat_trg_pendente();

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
  end if;
end $$;

create or replace function chat_posicao_status(p text)
returns integer language sql immutable as $$
  select case p when 'pendente' then 0 when 'enviando' then 1 when 'falhou' then 1
                when 'enviada' then 2 when 'entregue' then 3 when 'lida' then 4 else 0 end
$$;

-- ---------- LADO DO n8n (sem acesso pelo app) ----------

create or replace function chat_aplicar_ack(p_wa_id text, p_status text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_status text;
begin
  select status into v_status from chat_mensagens where wa_id = p_wa_id and direcao = 'enviada';
  if v_status is null then
    if exists (select 1 from chat_mensagens where wa_id = p_wa_id) then return; end if;
    delete from chat_acks_orfaos where criado_em < now() - interval '1 day';
    insert into chat_acks_orfaos (wa_id, status) values (p_wa_id, p_status)
    on conflict (wa_id) do update set status = excluded.status
      where chat_posicao_status(excluded.status) > chat_posicao_status(chat_acks_orfaos.status);
    return;
  end if;
  -- só avança; "falhou" não desfaz entrega já confirmada
  if (p_status = 'falhou' and v_status in ('enviando', 'enviada'))
     or (p_status <> 'falhou' and chat_posicao_status(p_status) > chat_posicao_status(v_status)) then
    update chat_mensagens
    set status = p_status, status_em = now(),
        erro = case when p_status = 'falhou' then 'O WhatsApp recusou a mensagem.' end
    where wa_id = p_wa_id;
  end if;
end $$;

-- Um elemento por evento, já normalizado pelo n8n:
--  {evento:'mensagem', instancia, jid, lid, wa_id, de_mim, nome, tipo, texto, ts}
--  {evento:'ack', instancia, wa_id, status}
--  {evento:'conexao', instancia, estado}
-- Idempotente por wa_id (o n8n/Evolution podem repetir o evento).
create or replace function chat_processar_eventos(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare
  e jsonb; cfg chat_config; v_jid text; v_lid text; v_ids bigint[]; v_conv bigint;
  v_ts timestamptz; v_wa text; v_mim boolean; v_tipo text; v_texto text; v_msg bigint; n integer := 0;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;
  if cfg.instancia is null then return 0; end if;

  for e in select * from jsonb_array_elements(p) loop
    if e->>'instancia' is distinct from cfg.instancia then continue; end if;

    if e->>'evento' = 'conexao' then
      perform chat_registrar_conexao(e->>'estado');
      n := n + 1; continue;
    end if;

    v_wa := nullif(e->>'wa_id', '');
    if v_wa is null then continue; end if;

    if e->>'evento' = 'ack' then
      perform chat_aplicar_ack(v_wa, e->>'status');
      n := n + 1; continue;
    end if;
    if e->>'evento' is distinct from 'mensagem' then continue; end if;

    v_jid := nullif(e->>'jid', '');
    v_lid := nullif(e->>'lid', '');
    if v_jid is null and v_lid is null then continue; end if;
    if exists (select 1 from chat_mensagens where wa_id = v_wa) then continue; end if;

    v_mim := coalesce((e->>'de_mim')::boolean, false);
    v_tipo := coalesce(e->>'tipo', 'outro');
    v_texto := nullif(e->>'texto', '');
    v_ts := least(now(), coalesce(to_timestamp((e->>'ts')::double precision), now()));

    select array_agg(id order by (jid is not null) desc, id) into v_ids
    from chat_conversas where jid = v_jid or lid = v_lid;
    v_conv := v_ids[1];

    if v_conv is null then
      -- Quem abre conversa é o cliente: mensagem que partiu do celular
      -- da loja pra alguém que nunca escreveu não entra no chat.
      if v_mim then continue; end if;
      insert into chat_conversas (jid, lid, telefone) values (v_jid, v_lid, split_part(v_jid, '@', 1))
      returning id into v_conv;
    else
      -- Mesma pessoa vista antes só por lid e só por telefone: junta.
      if array_length(v_ids, 1) > 1 then
        update chat_mensagens set conversa_id = v_conv where conversa_id = any (v_ids[2:]);
        update chat_acessos set conversa_id = v_conv where conversa_id = any (v_ids[2:]);
        update chat_conversas c set
          codigo_cliente = coalesce(c.codigo_cliente, o.codigo_cliente),
          vinculo_manual = c.vinculo_manual or o.vinculo_manual,
          responsavel = coalesce(c.responsavel, o.responsavel),
          nao_lidas = c.nao_lidas + o.nao_lidas,
          ultima_msg_cliente_em = greatest(c.ultima_msg_cliente_em, o.ultima_msg_cliente_em)
        from chat_conversas o where c.id = v_conv and o.id = v_ids[2];
        delete from chat_conversas where id = any (v_ids[2:]);
      end if;
      update chat_conversas set
        jid = coalesce(jid, v_jid), lid = coalesce(lid, v_lid),
        telefone = coalesce(telefone, split_part(v_jid, '@', 1))
      where id = v_conv;
    end if;

    v_msg := null;
    if v_mim then
      -- Eco do que o próprio app acabou de mandar, chegando antes da
      -- confirmação do n8n: casa em vez de duplicar o balão.
      select id into v_msg from chat_mensagens
      where conversa_id = v_conv and status = 'enviando' and wa_id is null and texto = v_texto
      order by id limit 1;
    end if;

    if v_msg is not null then
      update chat_mensagens set wa_id = v_wa, status = 'enviada', status_em = now() where id = v_msg;
      n := n + 1; continue;
    end if;

    insert into chat_mensagens (conversa_id, direcao, tipo, texto, wa_id, status, criado_em)
    values (v_conv, case when v_mim then 'enviada' else 'recebida' end, v_tipo, v_texto, v_wa,
            case when v_mim then 'enviada' else 'recebida' end, v_ts);

    update chat_conversas set
      nome_whatsapp = case when v_mim then nome_whatsapp else coalesce(nullif(e->>'nome', ''), nome_whatsapp) end,
      ultima_msg_cliente_em = case when v_mim then ultima_msg_cliente_em else greatest(ultima_msg_cliente_em, v_ts) end,
      situacao = case when v_mim then situacao else 'aberta' end,
      -- respondeu pelo celular da loja = já foi lido
      nao_lidas = case when v_mim then 0 else nao_lidas + 1 end
    where id = v_conv;
    update chat_conversas set
      ultima_msg_em = v_ts,
      ultima_msg_texto = left(chat_rotulo(v_tipo, v_texto), 160),
      ultima_msg_direcao = case when v_mim then 'enviada' else 'recebida' end
    where id = v_conv and (ultima_msg_em is null or ultima_msg_em <= v_ts);

    if not v_mim then perform chat_vincular_automatico(v_conv); end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- Reivindica até 5 mensagens, no máximo 1 por conversa (garante a
-- ordem). Devolve {instancia, itens:[{id, numero, texto}]}.
create or replace function chat_reivindicar_envios()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;

  -- Parada há muito tempo (n8n fora): não manda resposta velha sozinho.
  update chat_mensagens set status = 'falhou', status_em = now(),
    erro = 'Não saiu em 30 minutos.'
  where status = 'pendente' and status_em < now() - interval '30 minutes';

  -- Saiu pra Evolution e não voltou: PODE ter chegado no cliente, então
  -- nunca reenvia sozinho.
  update chat_mensagens set status = 'falhou', status_em = now(),
    erro = 'Sem confirmação do WhatsApp. Confira no celular da loja antes de reenviar.'
  where status = 'enviando' and status_em < now() - interval '5 minutes';

  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with alvo as (
    select x.id from (
      select distinct on (m.conversa_id) m.id
      from chat_mensagens m
      where m.status = 'pendente'
        and not exists (
          select 1 from chat_mensagens o where o.conversa_id = m.conversa_id and o.status = 'enviando'
        )
      order by m.conversa_id, m.id
    ) x order by x.id limit 5
  ), pegas as (
    update chat_mensagens m set status = 'enviando', status_em = now()
    from alvo, chat_conversas c
    where m.id = alvo.id and c.id = m.conversa_id
    returning m.id, coalesce(c.jid, c.lid) as numero, m.texto
  )
  select jsonb_agg(jsonb_build_object('id', id, 'numero', numero, 'texto', texto) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- [{id, ok, wa_id, erro}]
create or replace function chat_confirmar_envios(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare e jsonb; v_id bigint; v_wa text; v_ack text; n integer := 0;
begin
  perform chat_travar();
  for e in select * from jsonb_array_elements(p) loop
    v_id := (e->>'id')::bigint;
    v_wa := nullif(e->>'wa_id', '');
    if (e->>'ok')::boolean and v_wa is not null then
      -- eco que entrou como linha própria: fica a do app (tem o autor)
      delete from chat_mensagens where wa_id = v_wa and id <> v_id;
      update chat_mensagens set
        wa_id = v_wa, erro = null, status_em = now(),
        status = case when chat_posicao_status(status) < 2 then 'enviada' else status end
      where id = v_id;
      select status into v_ack from chat_acks_orfaos where wa_id = v_wa;
      if v_ack is not null then
        delete from chat_acks_orfaos where wa_id = v_wa;
        perform chat_aplicar_ack(v_wa, v_ack);
      end if;
    else
      update chat_mensagens set status = 'falhou', status_em = now(),
        erro = left(coalesce(nullif(e->>'erro', ''), 'Falha ao enviar.'), 300)
      where id = v_id and status = 'enviando';
    end if;
    n := n + 1;
  end loop;
  -- a fila anda: libera a próxima mensagem da mesma conversa
  if exists (select 1 from chat_mensagens where status = 'pendente') then perform chat_avisar_n8n(); end if;
  return n;
end $$;

create or replace function chat_registrar_conexao(p_estado text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update chat_config set
    conexao = coalesce(nullif(p_estado, ''), 'desconhecida'),
    conexao_em = now(),
    fora_desde = case when p_estado = 'open' then null else coalesce(fora_desde, now()) end,
    alerta_enviado_em = case when p_estado = 'open' then null else alerta_enviado_em end
  where id = 1;
end $$;

-- Grava o estado e devolve os push tokens dos gestores UMA vez por
-- queda, só depois de 5 min fora (oscilação curta não vira alarme).
create or replace function chat_verificar_conexao(p_estado text)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare v_avisar boolean; v jsonb;
begin
  perform chat_registrar_conexao(p_estado);
  update chat_config set alerta_enviado_em = now()
  where id = 1 and instancia is not null and fora_desde < now() - interval '5 minutes' and alerta_enviado_em is null
  returning true into v_avisar;
  if v_avisar then
    select jsonb_agg(distinct expo_push_token) into v
    from profiles where role = 'gestor' and expo_push_token is not null;
  end if;
  return jsonb_build_object('tokens', coalesce(v, '[]'::jsonb));
end $$;

-- ---------- LADO DO APP ----------

-- Carrega a conversa travando a linha e barra quem não pode ver.
create or replace function chat_conversa_visivel(p_conversa bigint)
returns chat_conversas language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  select * into c from chat_conversas where id = p_conversa for update;
  if c.id is null or not chat_pode_ver() then
    raise exception 'Conversa não encontrada.';
  end if;
  return c;
end $$;

create or replace function chat_exigir_prazo(c chat_conversas)
returns void language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v_dias integer;
begin
  select dias_resposta into v_dias from chat_config where id = 1;
  if c.ultima_msg_cliente_em is null or c.ultima_msg_cliente_em < now() - make_interval(days => v_dias) then
    raise exception 'Prazo de resposta encerrado. Aguarde um novo contato do cliente.';
  end if;
end $$;

create or replace function chat_enviar_texto(p_conversa bigint, p_texto text)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_texto text := btrim(coalesce(p_texto, ''), E' \n\r\t'); v_id bigint;
begin
  if v_texto = '' then raise exception 'Escreva a mensagem.'; end if;
  if length(v_texto) > 4000 then raise exception 'Mensagem muito longa (máximo de 4.000 caracteres).'; end if;
  c := chat_conversa_visivel(p_conversa);
  perform chat_exigir_prazo(c);

  insert into chat_mensagens (conversa_id, direcao, tipo, texto, status, autor, criado_em)
  values (c.id, 'enviada', 'texto', v_texto, 'pendente', auth.uid(), clock_timestamp())
  returning id into v_id;

  -- quem responde primeiro vira o responsável
  update chat_conversas set
    responsavel = coalesce(responsavel, auth.uid()), situacao = 'aberta', nao_lidas = 0,
    ultima_msg_em = clock_timestamp(), ultima_msg_texto = left(v_texto, 160), ultima_msg_direcao = 'enviada'
  where id = c.id;
  return v_id;
end $$;

create or replace function chat_reenviar(p_mensagem bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_conv bigint;
begin
  select conversa_id into v_conv from chat_mensagens where id = p_mensagem;
  c := chat_conversa_visivel(v_conv);
  perform chat_exigir_prazo(c);
  update chat_mensagens set status = 'pendente', status_em = now(), erro = null, wa_id = null
  where id = p_mensagem and status = 'falhou' and direcao = 'enviada';
  if not found then raise exception 'Essa mensagem não está mais com falha.'; end if;
end $$;

-- Todos veem tudo, mas colega só espiando não apaga o aviso de não lida
-- de quem está atendendo: zera quem é o responsável, ou qualquer um se a
-- conversa está na fila. (Responder zera sempre, ver chat_enviar_texto.)
create or replace function chat_marcar_lida(p_conversa bigint, p_registrar_acesso boolean default false)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  if c.nao_lidas > 0 and coalesce(c.responsavel, auth.uid()) = auth.uid() then
    update chat_conversas set nao_lidas = 0 where id = c.id;
  end if;
  if p_registrar_acesso then insert into chat_acessos (conversa_id, usuario) values (c.id, auth.uid()); end if;
end $$;

create or replace function chat_assumir(p_conversa bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set responsavel = auth.uid(), situacao = 'aberta' where id = c.id;
end $$;

create or replace function chat_liberar(p_conversa bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set responsavel = null where id = c.id;
end $$;

-- Resolver devolve pra fila: se o cliente escrever de novo, qualquer um atende.
create or replace function chat_resolver(p_conversa bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set situacao = 'resolvida', responsavel = null, nao_lidas = 0 where id = c.id;
end $$;

-- p_codigo_cliente null = desvincular
create or replace function chat_vincular_cliente(p_conversa bigint, p_codigo_cliente integer)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas;
begin
  c := chat_conversa_visivel(p_conversa);
  update chat_conversas set codigo_cliente = p_codigo_cliente, vinculo_manual = true where id = c.id;
end $$;

-- ---------- VIEWS (rodam como dono; filtro de acesso no WHERE) ----------

create or replace view vw_chat_conversas as
select
  c.id, c.telefone, c.nome_whatsapp, c.codigo_cliente, cl.nome as nome_cliente,
  c.responsavel,
  case when c.responsavel is not null then coalesce(vd.nome, 'Gestor(a) da Farmácia') end as nome_responsavel,
  c.situacao, c.ultima_msg_em, c.ultima_msg_texto, c.ultima_msg_direcao, c.ultima_msg_cliente_em, c.nao_lidas,
  c.ultima_msg_cliente_em + make_interval(days => cfg.dias_resposta) as responder_ate,
  coalesce(c.ultima_msg_cliente_em >= now() - make_interval(days => cfg.dias_resposta), false) as pode_responder
from chat_conversas c
cross join chat_config cfg
left join clientes cl on cl.codigo = c.codigo_cliente
left join profiles pr on pr.id = c.responsavel
left join vendedores vd on vd.codigo = pr.codigo_vendedor
where chat_pode_ver();

create or replace view vw_chat_mensagens as
select
  m.id, m.conversa_id, m.direcao, m.tipo, m.texto, m.status, m.erro, m.autor, m.criado_em,
  case
    when m.direcao = 'recebida' then null
    when m.autor is null then 'Celular da loja'
    else coalesce(vd.nome, 'Gestor(a) da Farmácia')
  end as nome_autor
from chat_mensagens m
join chat_conversas c on c.id = m.conversa_id
left join profiles pr on pr.id = m.autor
left join vendedores vd on vd.codigo = pr.codigo_vendedor
where chat_pode_ver();

-- versão anterior (só fila/responsável/gestor), se já tiver sido criada
drop function if exists chat_pode_ver(uuid);

revoke all on vw_chat_conversas, vw_chat_mensagens from anon, authenticated;
grant select on vw_chat_conversas, vw_chat_mensagens to authenticated;

-- ---------- PERMISSÕES DE EXECUÇÃO ----------
-- O Supabase libera EXECUTE de toda função nova pra anon/authenticated;
-- aqui fecha tudo e reabre só o que o app usa.
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as assinatura, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'chat\_%'
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f.assinatura);
    if f.proname in ('chat_pode_ver', 'chat_enviar_texto', 'chat_reenviar', 'chat_marcar_lida',
                     'chat_assumir', 'chat_liberar', 'chat_resolver', 'chat_vincular_cliente') then
      execute format('grant execute on function %s to authenticated', f.assinatura);
    end if;
  end loop;
end $$;

-- ---------- REALTIME ----------
do $$
declare t text;
begin
  foreach t in array array['chat_conversas', 'chat_mensagens'] loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t
    ) then
      execute format('alter publication supabase_realtime add table %I', t);
    end if;
  end loop;
end $$;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select * from chat_config;
-- select * from chat_conversas order by ultima_msg_em desc limit 10;
-- select id, direcao, status, erro, texto from chat_mensagens order by id desc limit 20;
