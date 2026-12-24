-- ============================================================
-- CHAT WHATSAPP — trava global com tempo-limite (23/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_whatsapp.sql.
--
-- Incidente de 23/12/2026 (~21h): o banco ficou lento, chat_reivindicar_envios
-- segurou a trava 727274 por até 92 s e mais de 10 chamadas ficaram na fila
-- esperando (até 117 s). Cada uma prendia uma conexão; o pool esgotou e
-- caíram a API, o login e o Realtime.
--
-- chat_travar() é chamada por ~30 funções (n8n e telas do app). Antes ela
-- esperava a trava para sempre. Agora espera no máximo 10 s e dá erro:
--   * n8n: a execução falha e o agendamento de 1 min tenta de novo;
--   * app: a ação mostra erro e o atendente tenta de novo.
-- Melhor um erro rápido do que conexões presas até derrubar o projeto.
--
-- Só o tempo da espera pela trava muda; o resto da função chamadora volta ao
-- lock_timeout que estava antes.
-- ============================================================

create or replace function chat_travar()
returns void language plpgsql as $$
declare v_antes text := current_setting('lock_timeout');
begin
  perform set_config('lock_timeout', '10s', true);
  perform pg_advisory_xact_lock(727274);
  perform set_config('lock_timeout', v_antes, true);
end $$;

-- ---------- VERIFICAÇÃO (opcional, só leitura) ----------
-- quem está esperando a trava agora:
-- select pid, now() - query_start as tempo, left(query, 120)
-- from pg_stat_activity where wait_event_type = 'Lock' and wait_event = 'advisory';
