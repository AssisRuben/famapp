-- ============================================================
-- CHAT WHATSAPP — etapa 2: voz, foto e arquivos (30/11/2026). Idempotente.
-- Rodar DEPOIS de migracao_chat_whatsapp.sql.
--
-- ENVIAR   voz, foto (JPG/PNG) e PDF: app -> Storage (bucket privado
--          "chat") -> chat_enviar_midia() -> mesma fila do texto -> n8n
--          assina um link temporário e manda pela Evolution.
-- RECEBER  voz, foto, vídeo, documento e figurinha entram com
--          midia_status = 'pendente' -> n8n baixa da Evolution, guarda no
--          Storage e confirma -> app abre.
--
-- A regra de só responder (prazo) vale igual: chat_exigir_prazo.
-- ============================================================

-- Com migracao_chat_distribuicao.sql instalada, rodar este arquivo de novo
-- tiraria a distribuição da chegada de mensagem: para aqui.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'chat_config' and column_name = 'repasse_min') then
    raise exception 'A distribuição já está instalada. Rode migracao_chat_distribuicao.sql, não este arquivo.';
  end if;
end $$;

-- ---------- COLUNAS ----------
alter table chat_mensagens add column if not exists midia_path text;
alter table chat_mensagens add column if not exists midia_segundos integer;
alter table chat_mensagens add column if not exists midia_mime text;
alter table chat_mensagens add column if not exists midia_nome text;
-- null = sem mídia; 'repetir' = falhou, o agendamento tenta de novo
alter table chat_mensagens add column if not exists midia_status text;
alter table chat_mensagens add column if not exists midia_tentativas integer not null default 0;
alter table chat_mensagens add column if not exists midia_em timestamptz;
alter table chat_mensagens drop constraint if exists chat_mensagens_midia_status_check;
alter table chat_mensagens add constraint chat_mensagens_midia_status_check
  check (midia_status in ('pendente', 'baixando', 'repetir', 'pronta', 'falhou', 'apagada'));
create index if not exists idx_chat_mensagens_midia on chat_mensagens (id)
  where midia_status in ('pendente', 'baixando', 'repetir');

-- ---------- STORAGE ----------
-- Privado, 16 MB por arquivo. Todo usuário com perfil ouve (todos veem
-- tudo), cada um só grava na própria pasta, e ninguém altera nem apaga.
insert into storage.buckets (id, name, public, file_size_limit)
values ('chat', 'chat', false, 16777216)
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

drop policy if exists "chat storage: usuarios autenticados leem" on storage.objects;
create policy "chat storage: usuarios autenticados leem"
on storage.objects for select
using (bucket_id = 'chat' and exists (select 1 from profiles p where p.id = auth.uid()));

drop policy if exists "chat storage: insere na propria pasta" on storage.objects;
create policy "chat storage: insere na propria pasta"
on storage.objects for insert
with check (
  bucket_id = 'chat'
  and name like 'enviadas/' || auth.uid()::text || '/%'
  and exists (select 1 from profiles p where p.id = auth.uid())
);

-- ---------- AVISO AO n8n ----------
-- Workflow próprio (chat-whatsapp-midia): o download não espera os
-- envios. Endereço derivado do de envio, sem configuração nova.
create or replace function chat_avisar_midia()
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare s chat_segredos;
begin
  select * into s from chat_segredos where id = 1;
  if s.n8n_url is null or s.n8n_segredo is null then return; end if;
  perform net.http_post(
    url := replace(s.n8n_url, 'chat-whatsapp-enviar', 'chat-whatsapp-midia'),
    body := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-chat-secret', s.n8n_segredo),
    timeout_milliseconds := 5000
  );
exception when others then
  raise warning 'chat_avisar_midia: %', sqlerrm;
end $$;

create or replace function chat_trg_midia()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform chat_avisar_midia();
  return null;
end $$;

drop trigger if exists chat_midia_pendente on chat_mensagens;
create trigger chat_midia_pendente
after insert or update of midia_status on chat_mensagens
for each row when (new.midia_status = 'pendente')
execute function chat_trg_midia();

create or replace function chat_tem_midia(p_tipo text)
returns boolean language sql immutable as $$
  select p_tipo in ('audio', 'imagem', 'video', 'documento', 'figurinha')
$$;

-- ---------- LADO DO n8n ----------

-- Igual à etapa 1, mais: mídia nova entra na fila de download e o eco
-- do que o app mandou casa também quando não tem texto.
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
      -- só se houver novidade: UPDATE à toa vira evento e recarga no app
      update chat_conversas set
        jid = coalesce(jid, v_jid), lid = coalesce(lid, v_lid),
        telefone = coalesce(telefone, split_part(v_jid, '@', 1))
      where id = v_conv
        and ((jid is null and v_jid is not null) or (lid is null and v_lid is not null)
             or (telefone is null and v_jid is not null));
    end if;

    v_msg := null;
    if v_mim then
      -- Eco do que o próprio app acabou de mandar, chegando antes da
      -- confirmação do n8n: casa em vez de duplicar o balão.
      select id into v_msg from chat_mensagens
      where conversa_id = v_conv and status = 'enviando' and wa_id is null
        and tipo = v_tipo and texto is not distinct from v_texto
      order by id limit 1;
    end if;

    if v_msg is not null then
      update chat_mensagens set wa_id = v_wa, status = 'enviada', status_em = now() where id = v_msg;
      n := n + 1; continue;
    end if;

    insert into chat_mensagens (conversa_id, direcao, tipo, texto, wa_id, status, criado_em, midia_status)
    values (v_conv, case when v_mim then 'enviada' else 'recebida' end, v_tipo, v_texto, v_wa,
            case when v_mim then 'enviada' else 'recebida' end, v_ts,
            case when chat_tem_midia(v_tipo) then 'pendente' end);

    update chat_conversas set
      nome_whatsapp = case when v_mim then nome_whatsapp else coalesce(nullif(e->>'nome', ''), nome_whatsapp) end,
      ultima_msg_cliente_em = case when v_mim then ultima_msg_cliente_em else greatest(ultima_msg_cliente_em, v_ts) end,
      situacao = case when v_mim then situacao else 'aberta' end,
      -- respondeu pelo celular da loja = já foi lido
      nao_lidas = case when v_mim then 0 else nao_lidas + 1 end,
      -- mensagem atrasada (reconexão) não toma o lugar da mais nova
      ultima_msg_em = greatest(ultima_msg_em, v_ts),
      ultima_msg_texto = case when ultima_msg_em is null or ultima_msg_em <= v_ts
        then left(chat_rotulo(v_tipo, v_texto), 160) else ultima_msg_texto end,
      ultima_msg_direcao = case when ultima_msg_em is null or ultima_msg_em <= v_ts
        then (case when v_mim then 'enviada' else 'recebida' end) else ultima_msg_direcao end
    where id = v_conv;

    if not v_mim then perform chat_vincular_automatico(v_conv); end if;
    n := n + 1;
  end loop;
  return n;
end $$;

-- Igual à etapa 1, mais tipo e dados do arquivo.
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
    returning m.id, coalesce(c.jid, c.lid) as numero, m.texto, m.tipo, m.midia_path, m.midia_mime, m.midia_nome
  )
  select jsonb_agg(jsonb_build_object('id', id, 'numero', numero, 'texto', texto, 'tipo', tipo, 'path', midia_path,
    'mime', midia_mime, 'nome', midia_nome) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- Até 3 arquivos por vez. Devolve {instancia, itens:[{id, wa_id, conversa_id}]}.
create or replace function chat_reivindicar_midias()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;
  -- download que não voltou (n8n caiu no meio) conta como tentativa
  update chat_mensagens set midia_status = case when midia_tentativas >= 5 then 'falhou' else 'repetir' end, midia_em = now()
  where midia_status = 'baixando' and midia_em < now() - interval '5 minutes';

  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with alvo as (
    select id from chat_mensagens
    where wa_id is not null
      and (midia_status = 'pendente' or (midia_status = 'repetir' and midia_em < now() - interval '1 minute'))
    order by (midia_status = 'pendente') desc, id desc limit 3
  ), pegas as (
    update chat_mensagens m set midia_status = 'baixando', midia_em = now(), midia_tentativas = m.midia_tentativas + 1
    from alvo where m.id = alvo.id
    returning m.id, m.wa_id, m.conversa_id
  )
  select jsonb_agg(jsonb_build_object('id', id, 'wa_id', wa_id, 'conversa_id', conversa_id) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- [{id, ok, path, mime, nome}]; definitivo = não adianta tentar de novo
create or replace function chat_confirmar_midias(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare e jsonb; n integer := 0;
begin
  perform chat_travar();
  for e in select * from jsonb_array_elements(p) loop
    if (e->>'ok')::boolean and nullif(e->>'path', '') is not null then
      update chat_mensagens set midia_status = 'pronta', midia_path = e->>'path', midia_em = now(),
        midia_mime = e->>'mime', midia_nome = left(nullif(e->>'nome', ''), 200)
      where id = (e->>'id')::bigint;
    else
      update chat_mensagens set midia_em = now(),
        midia_status = case when midia_tentativas >= 5 or coalesce((e->>'definitivo')::boolean, false)
          then 'falhou' else 'repetir' end
      where id = (e->>'id')::bigint and midia_status = 'baixando';
    end if;
    n := n + 1;
  end loop;
  if exists (select 1 from chat_mensagens where midia_status = 'pendente') then perform chat_avisar_midia(); end if;
  return n;
end $$;

-- ---------- LADO DO APP ----------

-- O arquivo já tem que estar no Storage, na pasta de quem está logado:
-- ninguém manda arquivo de outra pessoa nem um caminho inventado. O tipo
-- sai da extensão, e só entra o que está na lista.
create or replace function chat_enviar_midia(
  p_conversa bigint, p_path text, p_texto text default null, p_segundos integer default null, p_nome text default null
)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  c chat_conversas; v_id bigint; v_tipo text; v_mime text;
  v_ext text := lower(substring(p_path from '\.([A-Za-z0-9]+)$'));
  v_texto text := nullif(btrim(coalesce(p_texto, ''), E' \n\r\t'), '');
begin
  if p_path is null or p_path !~ ('^enviadas/' || auth.uid()::text || '/[A-Za-z0-9_-]+\.[a-z0-9]{2,5}$') then
    raise exception 'Arquivo inválido.';
  end if;
  select x.tipo, x.mime into v_tipo, v_mime from (values
    ('webm', 'audio', 'audio/webm'), ('ogg', 'audio', 'audio/ogg'), ('aac', 'audio', 'audio/aac'),
    ('m4a', 'audio', 'audio/mp4'), ('jpg', 'imagem', 'image/jpeg'), ('png', 'imagem', 'image/png'),
    ('pdf', 'documento', 'application/pdf')
  ) x(ext, tipo, mime) where x.ext = v_ext;
  if v_tipo is null then raise exception 'Esse tipo de arquivo não pode ser enviado.'; end if;
  if length(v_texto) > 1000 then raise exception 'Legenda muito longa (máximo de 1.000 caracteres).'; end if;
  if v_tipo = 'audio' then v_texto := null; end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'chat' and o.name = p_path) then
    raise exception 'O arquivo não chegou ao servidor. Tente de novo.';
  end if;
  c := chat_conversa_visivel(p_conversa);
  -- O app repete o MESMO caminho ao tentar de novo: se a primeira chamada
  -- já tinha entrado (só a resposta se perdeu), não manda em dobro.
  select id into v_id from chat_mensagens where conversa_id = c.id and midia_path = p_path;
  if v_id is not null then return v_id; end if;
  perform chat_exigir_prazo(c);

  insert into chat_mensagens (conversa_id, direcao, tipo, texto, status, autor, criado_em,
                              midia_path, midia_segundos, midia_status, midia_mime, midia_nome)
  values (c.id, 'enviada', v_tipo, v_texto, 'pendente', auth.uid(), clock_timestamp(), p_path,
          case when v_tipo = 'audio' then greatest(1, least(coalesce(p_segundos, 1), 3600)) end, 'pronta', v_mime,
          case when v_tipo = 'documento' then coalesce(left(nullif(btrim(p_nome), ''), 120), 'documento.pdf') end)
  returning id into v_id;

  update chat_conversas set
    responsavel = coalesce(responsavel, auth.uid()), situacao = 'aberta', nao_lidas = 0,
    ultima_msg_em = clock_timestamp(), ultima_msg_texto = left(chat_rotulo(v_tipo, v_texto), 160),
    ultima_msg_direcao = 'enviada'
  where id = c.id;
  return v_id;
end $$;

-- Download que esgotou as tentativas: deixa a pessoa pedir de novo.
create or replace function chat_baixar_de_novo(p_mensagem bigint)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_conv bigint;
begin
  select conversa_id into v_conv from chat_mensagens where id = p_mensagem;
  perform chat_conversa_visivel(v_conv);
  update chat_mensagens set midia_status = 'pendente', midia_tentativas = 0, midia_em = now()
  where id = p_mensagem and midia_status = 'falhou';
end $$;

create or replace view vw_chat_mensagens as
select
  m.id, m.conversa_id, m.direcao, m.tipo, m.texto, m.status, m.erro, m.autor, m.criado_em,
  case
    when m.direcao = 'recebida' then null
    when m.autor is null then 'Celular da loja'
    else coalesce(vd.nome, 'Gestor(a) da Farmácia')
  end as nome_autor,
  m.midia_path, m.midia_segundos, m.midia_status, m.midia_mime, m.midia_nome
from chat_mensagens m
join chat_conversas c on c.id = m.conversa_id
left join profiles pr on pr.id = m.autor
left join vendedores vd on vd.codigo = pr.codigo_vendedor
where chat_pode_ver();

revoke all on vw_chat_mensagens from anon, authenticated;
grant select on vw_chat_mensagens to authenticated;

-- ---------- PERMISSÕES DE EXECUÇÃO (só as funções desta migração) ----------
revoke execute on function chat_avisar_midia(), chat_trg_midia(), chat_tem_midia(text), chat_processar_eventos(jsonb), chat_reivindicar_envios(), chat_reivindicar_midias(),
  chat_confirmar_midias(jsonb), chat_enviar_midia(bigint, text, text, integer, text), chat_baixar_de_novo(bigint)
from public, anon, authenticated;
grant execute on function chat_enviar_midia(bigint, text, text, integer, text), chat_baixar_de_novo(bigint) to authenticated;

-- ---------- MÍDIAS QUE JÁ CHEGARAM ----------
-- Tenta buscar as dos últimos 7 dias (o WhatsApp não guarda pra sempre).
update chat_mensagens set midia_status = 'pendente', midia_em = now()
where chat_tem_midia(tipo) and midia_status is null and wa_id is not null and criado_em > now() - interval '7 days';

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select id, direcao, status, midia_status, midia_tentativas, midia_path
-- from chat_mensagens where midia_status is not null order by id desc limit 10;
