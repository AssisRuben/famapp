-- ============================================================
-- CHAT WHATSAPP — transcrição dos áudios (02/12/2026), só para análise.
-- Idempotente. Rodar DEPOIS de migracao_chat_midia.sql.
--
-- Decisão do usuário (02/12/2026): transcrever os áudios para avaliar o
-- atendimento, SEM mostrar no chat por enquanto. Por isso o texto fica
-- numa tabela à parte, sem acesso pelo app (nem leitura): só o n8n e o
-- SQL Editor.
--
-- Como funciona: o workflow "Chat WhatsApp - Transcrição"
-- (coletor/chat_whatsapp_transcricao.n8n.json), a cada 5 minutos, pega
-- até 20 áudios guardados no Storage (recebidos e enviados), baixa, manda
-- para a OpenAI e grava o texto. Áudios antigos que ainda estão no
-- Storage (90 dias) também entram, dos mais novos para os mais antigos.
-- Fora: envio que falhou e conversa marcada "Não é atendimento".
-- Até 3 tentativas por áudio.
--
-- O texto fica mesmo depois que o arquivo é apagado (90 dias): é a base
-- das análises. Some junto com a mensagem.
-- ============================================================

do $$
begin
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'chat_mensagens' and column_name = 'midia_path'
  ) then
    raise exception 'Rode antes migracao_chat_midia.sql.';
  end if;
end $$;

create table if not exists chat_transcricoes (
  mensagem_id bigint primary key references chat_mensagens(id) on delete cascade,
  status text not null check (status in ('processando', 'feita', 'falhou')),
  texto text,
  tentativas integer not null default 0,
  erro text,
  modelo text,
  criado_em timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

-- sem policy: o app não lê nem escreve
alter table chat_transcricoes enable row level security;
revoke all on chat_transcricoes from anon, authenticated;

-- ---------- LADO DO n8n ----------

-- Marca até p_limite áudios como "processando" e devolve
-- [{id, path, arquivo}]. "arquivo" é o nome com a extensão que a OpenAI
-- aceita; a voz do app no Android (AAC ADTS, sem extensão aceita) vai
-- como .m4a — conferir no primeiro teste (README).
create or replace function chat_transcricoes_reivindicar(p_limite integer default 20)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare v jsonb;
begin
  perform pg_advisory_xact_lock(727276);
  with alvo as (
    select m.id, m.midia_path, split_part(lower(coalesce(m.midia_mime, '')), ';', 1) as mime
    from chat_mensagens m
    join chat_conversas c on c.id = m.conversa_id
    left join chat_transcricoes t on t.mensagem_id = m.id
    where m.tipo = 'audio' and m.midia_status = 'pronta' and m.midia_path is not null
      and m.status <> 'falhou' and not c.nao_atendimento
      and coalesce(t.tentativas, 0) < 3
      and (
        t.mensagem_id is null
        -- n8n caiu no meio
        or (t.status = 'processando' and t.atualizado_em < now() - interval '15 minutes')
        or (t.status = 'falhou' and t.atualizado_em < now() - interval '30 minutes')
      )
    order by m.id desc
    limit least(greatest(coalesce(p_limite, 20), 1), 50)
  ), marcados as (
    insert into chat_transcricoes as t (mensagem_id, status, tentativas)
    select a.id, 'processando', 1 from alvo a
    on conflict (mensagem_id) do update
      set status = 'processando', tentativas = t.tentativas + 1, erro = null, atualizado_em = now()
    returning t.mensagem_id
  )
  select jsonb_agg(jsonb_build_object(
    'id', a.id,
    'path', a.midia_path,
    'arquivo', a.id || '.' || case a.mime
      when 'audio/ogg' then 'ogg' when 'audio/opus' then 'ogg'
      when 'audio/webm' then 'webm'
      when 'audio/mpeg' then 'mp3' when 'audio/mp3' then 'mp3'
      when 'audio/wav' then 'wav' when 'audio/x-wav' then 'wav'
      when 'audio/flac' then 'flac'
      else 'm4a' end
  ) order by a.id desc) into v
  from alvo a join marcados k on k.mensagem_id = a.id;
  return coalesce(v, '[]'::jsonb);
end $$;

-- Resultado: [{id, ok, texto?, erro?, definitivo?, nao_conta?, modelo?}].
-- Só grava em quem ainda está "processando" (resposta atrasada não passa
-- por cima de uma nova tentativa já concluída).
--   definitivo = problema do arquivo (formato recusado, não existe): não tenta mais;
--   nao_conta  = problema do serviço (chave, limite de uso, fora do ar):
--                tenta de novo em 30 min sem gastar tentativa, senão uma
--                queda da OpenAI esgotaria os áudios da fila.
create or replace function chat_transcricoes_gravar(p jsonb)
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare e jsonb; v_ok boolean; n integer := 0;
begin
  for e in select * from jsonb_array_elements(coalesce(p, '[]'::jsonb)) loop
    v_ok := coalesce((e->>'ok')::boolean, false);
    update chat_transcricoes set
      status = case when v_ok then 'feita' else 'falhou' end,
      texto = case when v_ok then left(btrim(coalesce(e->>'texto', '')), 20000) else texto end,
      erro = case when v_ok then null else left(coalesce(e->>'erro', 'Falha sem detalhe.'), 500) end,
      tentativas = case
        when v_ok then tentativas
        when coalesce((e->>'definitivo')::boolean, false) then 3
        when coalesce((e->>'nao_conta')::boolean, false) then greatest(tentativas - 1, 0)
        else tentativas end,
      modelo = coalesce(nullif(e->>'modelo', ''), modelo),
      atualizado_em = now()
    where mensagem_id = (e->>'id')::bigint and status = 'processando';
    if found then n := n + 1; end if;
  end loop;
  return n;
end $$;

revoke execute on function chat_transcricoes_reivindicar(integer), chat_transcricoes_gravar(jsonb)
from public, anon, authenticated;

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- andamento:
-- select status, count(*), max(atualizado_em) from chat_transcricoes group by status;
-- últimas transcrições, com a conversa:
-- select m.criado_em at time zone 'America/Fortaleza' as quando, m.direcao, m.midia_segundos,
--        coalesce(cl.nome, c.nome_whatsapp) as cliente, t.texto
-- from chat_transcricoes t
-- join chat_mensagens m on m.id = t.mensagem_id
-- join chat_conversas c on c.id = m.conversa_id
-- left join clientes cl on cl.codigo = c.codigo_cliente
-- where t.status = 'feita' order by m.criado_em desc limit 20;
-- falhas:
-- select mensagem_id, tentativas, erro from chat_transcricoes where status = 'falhou' order by atualizado_em desc;
