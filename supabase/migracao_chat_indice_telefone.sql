-- ============================================================
-- CHAT WHATSAPP — índice para achar o cliente pelo telefone (23/12/2026).
-- Idempotente. Rodar DEPOIS de migracao_chat_vinculos.sql.
--
-- Achado do incidente de 23/12/2026: chat_processar_eventos levava ~700 ms
-- por chamada com o banco calmo, sempre segurando a trava global
-- chat_travar(). A cada mensagem de cliente ainda sem vínculo,
-- chat_vincular_automatico lia a tabela clientes INTEIRA, chamando
-- chat_chave_telefone() (com regex) duas vezes por linha. Sem índice, cada
-- mensagem custava uma varredura completa, e no plano Nano isso ainda tira
-- da memória o que as outras consultas precisam.
--
-- Com os dois índices, a busca vira consulta direta (BitmapOr nos dois).
-- chat_chave_telefone é immutable e só usa funções do pg_catalog, então
-- pode entrar em índice.
--
-- Criar o índice trava escrita em clientes por alguns segundos (o
-- coletor espera). Rodar fora do horário de importação.
-- ============================================================

-- ANTES (opcional, só leitura): tempo de uma busca que não acha ninguém,
-- o pior caso, que lê a tabela toda.
-- explain analyze
-- select codigo from clientes
-- where chat_chave_telefone(celular) = '8500000000' or chat_chave_telefone(fone) = '8500000000'
-- limit 2;

create index if not exists idx_clientes_chave_celular on clientes (chat_chave_telefone(celular));
create index if not exists idx_clientes_chave_fone on clientes (chat_chave_telefone(fone));
analyze clientes;

-- DEPOIS: rodar o mesmo explain analyze. Tem que aparecer
-- "Bitmap Index Scan on idx_clientes_chave_celular" e tempo em ms de um dígito.
