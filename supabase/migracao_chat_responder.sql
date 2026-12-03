-- ============================================================
-- CHAT WHATSAPP — responder em cima de uma mensagem (03/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_distribuicao.sql e
-- migracao_chat_envio_rapido.sql.
--
-- Igual ao WhatsApp: segurar o balão no app -> "Respondendo a ..." ->
-- a mensagem sai citando a outra. E quando o CLIENTE responde em cima de
-- uma mensagem, o balão dele mostra a citada.
--
--  * chat_mensagens.resposta_de: id da mensagem citada.
--  * resposta_previa / resposta_direcao: só quando a citada não está no
--    banco (anterior ao chat): a prévia vem do próprio WhatsApp.
--  * chat_enviar_texto e chat_enviar_midia ganham p_resposta (opcional):
--    o app que ainda não foi atualizado continua funcionando igual.
--  * chat_reivindicar_envios e chat_reivindicar_textos devolvem
--    "resposta": {id (wa_id), de_mim, texto} para o n8n montar o "quoted"
--    da Evolution. Citada ainda sem wa_id = sai sem citar.
--
-- Depois de rodar: n8n "Receber" (Normalizar evento) e "Enviar" (Enviar
-- texto + Montar envio), passo a passo em coletor/README.md.
-- ============================================================

alter table chat_mensagens add column if not exists resposta_de bigint references chat_mensagens(id) on delete set null;
alter table chat_mensagens add column if not exists resposta_previa text;
alter table chat_mensagens add column if not exists resposta_direcao text;
alter table chat_mensagens drop constraint if exists chat_mensagens_resposta_direcao_check;
alter table chat_mensagens add constraint chat_mensagens_resposta_direcao_check
  check (resposta_direcao is null or resposta_direcao in ('recebida', 'enviada'));
create index if not exists idx_chat_mensagens_resposta on chat_mensagens (resposta_de) where resposta_de is not null;

-- ---------- LADO DO n8n ----------

-- Igual à de migracao_chat_distribuicao.sql, mais a resposta citada.
create or replace function chat_processar_eventos(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare
  e jsonb; cfg chat_config; v_jid text; v_lid text; v_ids bigint[]; v_conv bigint;
  v_ts timestamptz; v_wa text; v_mim boolean; v_tipo text; v_texto text; v_msg bigint; n integer := 0;
  v_resp text; v_resp_id bigint;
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

    -- midia_segundos (02/12/2026): duração que o WhatsApp manda no áudio
    -- (audioMessage.seconds, campo "segundos" do Receber); sem ele, o
    -- balão mostrava 0:00 até tocar.
    -- Resposta em cima de outra mensagem (03/12/2026): acha a citada pelo
    -- wa_id. Se ela não está no banco (anterior ao chat, ou de outra
    -- conversa), guarda a prévia que o próprio WhatsApp manda.
    v_resp := nullif(e->>'resposta_id', '');
    v_resp_id := null;
    if v_resp is not null then
      select id into v_resp_id from chat_mensagens where wa_id = v_resp and conversa_id = v_conv;
    end if;

    insert into chat_mensagens (conversa_id, direcao, tipo, texto, wa_id, status, criado_em, midia_status, midia_segundos,
                                resposta_de, resposta_previa, resposta_direcao)
    values (v_conv, case when v_mim then 'enviada' else 'recebida' end, v_tipo, v_texto, v_wa,
            case when v_mim then 'enviada' else 'recebida' end, v_ts,
            case when chat_tem_midia(v_tipo) then 'pendente' end,
            case when v_tipo = 'audio' and e->>'segundos' ~ '^\d{1,6}$'
                 then greatest(1, least((e->>'segundos')::integer, 3600)) end,
            v_resp_id,
            case when v_resp is not null and v_resp_id is null
                 then left(nullif(chat_rotulo(coalesce(nullif(e->>'resposta_tipo', ''), 'texto'), nullif(e->>'resposta_texto', '')), ''), 300) end,
            case when v_resp is not null and v_resp_id is null
                 then case when coalesce((e->>'resposta_do_cliente')::boolean, false) then 'recebida' else 'enviada' end end);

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

    if not v_mim then
      perform chat_vincular_automatico(v_conv);
      -- depois do vínculo: o push já sai com o nome do cadastro
      perform chat_distribuir_conversa(v_conv);
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;


-- Mesma coisa para os dois "reivindicar": a citada vai junto se já tiver
-- saído pelo WhatsApp (tem wa_id).
create or replace function chat_resposta_json(p_id bigint)
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', q.wa_id, 'de_mim', q.direcao = 'enviada',
                            'texto', left(chat_rotulo(q.tipo, q.texto), 300))
  from chat_mensagens q where q.id = p_id and q.wa_id is not null
$$;

-- Igual à de migracao_chat_midia.sql, mais "resposta".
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
    returning m.id, coalesce(c.jid, c.lid) as numero, m.texto, m.tipo, m.midia_path, m.midia_mime, m.midia_nome, m.resposta_de
  )
  select jsonb_agg(jsonb_build_object('id', id, 'numero', numero, 'texto', texto, 'tipo', tipo, 'path', midia_path,
    'mime', midia_mime, 'nome', midia_nome, 'resposta', chat_resposta_json(resposta_de)) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- Igual à de migracao_chat_envio_rapido.sql, mais "resposta".
create or replace function chat_reivindicar_textos()
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare cfg chat_config; v jsonb;
begin
  perform chat_travar();
  select * into cfg from chat_config where id = 1;
  if cfg.instancia is null then return jsonb_build_object('instancia', null, 'itens', '[]'::jsonb); end if;

  with proxima as (
    select distinct on (m.conversa_id) m.id, m.tipo
    from chat_mensagens m
    where m.status = 'pendente'
      and not exists (
        select 1 from chat_mensagens o where o.conversa_id = m.conversa_id and o.status = 'enviando'
      )
    order by m.conversa_id, m.id
  ), alvo as (
    select p.id from proxima p where p.tipo = 'texto' order by p.id limit 5
  ), pegas as (
    update chat_mensagens m set status = 'enviando', status_em = now()
    from alvo, chat_conversas c
    where m.id = alvo.id and c.id = m.conversa_id
    returning m.id, coalesce(c.jid, c.lid) as numero, m.texto, m.tipo, m.midia_path, m.midia_mime, m.midia_nome, m.resposta_de
  )
  select jsonb_agg(jsonb_build_object('id', id, 'numero', numero, 'texto', texto, 'tipo', tipo, 'path', midia_path,
    'mime', midia_mime, 'nome', midia_nome, 'resposta', chat_resposta_json(resposta_de)) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- ---------- LADO DO APP ----------

-- Citada de outra conversa (ou que não existe): sai sem citar.
create or replace function chat_resposta_valida(p_conversa bigint, p_resposta bigint)
returns bigint language sql stable security definer set search_path = public, pg_temp as $$
  select id from chat_mensagens where id = p_resposta and conversa_id = p_conversa
$$;

-- Assinatura nova: sem o drop, a chamada antiga (2 parâmetros) ficaria
-- ambígua entre as duas versões.
drop function if exists chat_enviar_texto(bigint, text);
create or replace function chat_enviar_texto(p_conversa bigint, p_texto text, p_resposta bigint default null)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare c chat_conversas; v_texto text := btrim(coalesce(p_texto, ''), E' \n\r\t'); v_id bigint;
begin
  if v_texto = '' then raise exception 'Escreva a mensagem.'; end if;
  if length(v_texto) > 4000 then raise exception 'Mensagem muito longa (máximo de 4.000 caracteres).'; end if;
  c := chat_conversa_visivel(p_conversa);
  perform chat_exigir_prazo(c);

  insert into chat_mensagens (conversa_id, direcao, tipo, texto, status, autor, criado_em, resposta_de)
  values (c.id, 'enviada', 'texto', v_texto, 'pendente', auth.uid(), clock_timestamp(), chat_resposta_valida(c.id, p_resposta))
  returning id into v_id;

  -- quem responde primeiro vira o responsável
  update chat_conversas set
    responsavel = coalesce(responsavel, auth.uid()), situacao = 'aberta', nao_lidas = 0,
    ultima_msg_em = clock_timestamp(), ultima_msg_texto = left(v_texto, 160), ultima_msg_direcao = 'enviada'
  where id = c.id;
  return v_id;
end $$;

drop function if exists chat_enviar_midia(bigint, text, text, integer, text);
create or replace function chat_enviar_midia(
  p_conversa bigint, p_path text, p_texto text default null, p_segundos integer default null, p_nome text default null,
  p_resposta bigint default null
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
                              midia_path, midia_segundos, midia_status, midia_mime, midia_nome, resposta_de)
  values (c.id, 'enviada', v_tipo, v_texto, 'pendente', auth.uid(), clock_timestamp(), p_path,
          case when v_tipo = 'audio' then greatest(1, least(coalesce(p_segundos, 1), 3600)) end, 'pronta', v_mime,
          case when v_tipo = 'documento' then coalesce(left(nullif(btrim(p_nome), ''), 120), 'documento.pdf') end,
          chat_resposta_valida(c.id, p_resposta))
  returning id into v_id;

  update chat_conversas set
    responsavel = coalesce(responsavel, auth.uid()), situacao = 'aberta', nao_lidas = 0,
    ultima_msg_em = clock_timestamp(), ultima_msg_texto = left(chat_rotulo(v_tipo, v_texto), 160),
    ultima_msg_direcao = 'enviada'
  where id = c.id;
  return v_id;
end $$;

-- Igual à de migracao_chat_midia.sql, mais a citada no fim (colunas novas
-- só no fim: "create or replace view" não deixa mudar as que existem).
-- Sem chat_rotulo aqui: a view roda as funções com a permissão de quem lê.
create or replace view vw_chat_mensagens as
select
  m.id, m.conversa_id, m.direcao, m.tipo, m.texto, m.status, m.erro, m.autor, m.criado_em,
  case
    when m.direcao = 'recebida' then null
    when m.autor is null then 'Celular da loja'
    else coalesce(vd.nome, 'Gestor(a) da Farmácia')
  end as nome_autor,
  m.midia_path, m.midia_segundos, m.midia_status, m.midia_mime, m.midia_nome,
  m.resposta_de,
  case when q.id is not null then q.direcao else m.resposta_direcao end as resposta_direcao,
  case when q.id is not null then q.tipo when m.resposta_previa is not null then 'texto' end as resposta_tipo,
  case when q.id is not null then q.texto else m.resposta_previa end as resposta_texto,
  case
    when q.id is null or q.direcao = 'recebida' then null
    when q.autor is null then 'Celular da loja'
    else coalesce(qv.nome, 'Gestor(a) da Farmácia')
  end as resposta_autor
from chat_mensagens m
join chat_conversas c on c.id = m.conversa_id
left join profiles pr on pr.id = m.autor
left join vendedores vd on vd.codigo = pr.codigo_vendedor
left join chat_mensagens q on q.id = m.resposta_de
left join profiles qp on qp.id = q.autor
left join vendedores qv on qv.codigo = qp.codigo_vendedor
where chat_pode_ver();

revoke all on vw_chat_mensagens from anon, authenticated;
grant select on vw_chat_mensagens to authenticated;

-- ---------- PERMISSÕES DE EXECUÇÃO ----------
-- Função nova (ou recriada depois do drop) nasce liberada pra todos.
revoke execute on function chat_processar_eventos(jsonb), chat_resposta_json(bigint), chat_reivindicar_envios(),
  chat_reivindicar_textos(), chat_resposta_valida(bigint, bigint),
  chat_enviar_texto(bigint, text, bigint), chat_enviar_midia(bigint, text, text, integer, text, bigint)
from public, anon, authenticated;
grant execute on function chat_enviar_texto(bigint, text, bigint),
  chat_enviar_midia(bigint, text, text, integer, text, bigint) to authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select id, direcao, texto, resposta_de, resposta_previa, resposta_direcao
-- from chat_mensagens where resposta_de is not null or resposta_previa is not null order by id desc limit 10;
