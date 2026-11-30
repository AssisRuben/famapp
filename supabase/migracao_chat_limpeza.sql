-- ============================================================
-- CHAT WHATSAPP — apaga fotos, áudios e arquivos com mais de 90 dias
-- (decisão do usuário, 30/11/2026). Idempotente. Rodar DEPOIS de
-- migracao_chat_midia.sql.
--
-- Só o ARQUIVO é apagado (bucket privado "chat"); a mensagem, a legenda e
-- o histórico ficam. Quem apaga é o n8n (chat_whatsapp_limpeza), 1x por
-- dia, pela API do Storage — apagar a linha de storage.objects direto
-- deixaria o arquivo órfão ocupando espaço.
-- ============================================================

alter table chat_config add column if not exists dias_midia integer not null default 90 check (dias_midia >= 7);

alter table chat_mensagens drop constraint if exists chat_mensagens_midia_status_check;
alter table chat_mensagens add constraint chat_mensagens_midia_status_check
  check (midia_status in ('pendente', 'baixando', 'repetir', 'pronta', 'falhou', 'apagada'));

-- Olha o Storage e não as mensagens: pega também arquivo que subiu e nunca
-- virou mensagem. Até 500 por vez.
create or replace function chat_midias_vencidas()
returns jsonb language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('paths', coalesce(jsonb_agg(x.name), '[]'::jsonb))
  from (
    select o.name from storage.objects o
    where o.bucket_id = 'chat'
      and o.created_at < now() - make_interval(days => (select dias_midia from chat_config where id = 1))
    order by o.created_at limit 500
  ) x
$$;

-- Confere no próprio Storage: só marca o que realmente sumiu de lá.
create or replace function chat_confirmar_apagadas()
returns integer language plpgsql security definer set search_path = public, pg_temp as $$
declare n integer;
begin
  update chat_mensagens m set midia_status = 'apagada', midia_path = null, midia_em = now()
  where m.midia_path is not null
    and m.criado_em < now() - make_interval(days => (select dias_midia from chat_config where id = 1))
    and not exists (select 1 from storage.objects o where o.bucket_id = 'chat' and o.name = m.midia_path);
  get diagnostics n = row_count;
  return n;
end $$;

revoke execute on function chat_midias_vencidas(), chat_confirmar_apagadas() from public, anon, authenticated;

notify pgrst, 'reload schema';

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- select count(*), pg_size_pretty(sum((metadata->>'size')::bigint)) from storage.objects where bucket_id = 'chat';
-- select jsonb_array_length(chat_midias_vencidas()->'paths') as a_apagar;
