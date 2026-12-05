-- ============================================================
-- CHAT WHATSAPP — mensagens seguidas saem mais rápido (03/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_midia.sql e ANTES de mexer
-- no workflow "Enviar" do n8n.
--
-- Antes: o n8n manda 1 mensagem por conversa de cada vez e, para a
-- próxima da mesma conversa, o banco acorda o n8n de novo (pg_net ->
-- webhook -> execução nova -> reivindicar). Agora, depois de confirmar
-- uma rodada de textos, o próprio workflow pede a próxima rodada com
-- chat_reivindicar_textos(), sem sair da execução.
--
-- A ordem continua garantida do mesmo jeito: no máximo 1 mensagem
-- "enviando" por conversa, e só a PRIMEIRA da fila de cada conversa.
--
-- Só ACRESCENTA uma função: o workflow atual continua funcionando igual
-- enquanto não for alterado.
-- ============================================================

-- Igual à parte de reivindicar de chat_reivindicar_envios
-- (migracao_chat_midia.sql), com duas diferenças:
--  - só pega a conversa cuja PRÓXIMA mensagem da fila é texto. Um áudio
--    ou foto na frente segura os textos de trás (ordem); ele sai pelo
--    caminho normal do workflow.
--  - sem a faxina (pendente velha / enviando sem resposta): ela continua
--    em chat_reivindicar_envios, que roda no início de toda execução.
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
    returning m.id, coalesce(c.jid, c.lid) as numero, m.texto, m.tipo, m.midia_path, m.midia_mime, m.midia_nome
  )
  select jsonb_agg(jsonb_build_object('id', id, 'numero', numero, 'texto', texto, 'tipo', tipo, 'path', midia_path,
    'mime', midia_mime, 'nome', midia_nome) order by id) into v from pegas;
  return jsonb_build_object('instancia', cfg.instancia, 'itens', coalesce(v, '[]'::jsonb));
end $$;

-- Só o n8n (usuário postgres) chama; o app não.
revoke execute on function chat_reivindicar_textos() from public, anon, authenticated;
