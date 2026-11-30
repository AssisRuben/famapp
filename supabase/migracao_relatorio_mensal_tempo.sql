-- Relatório mensal: erro que aparece de vez em quando (30/11/2026).
--
-- calcular_metricas_mes varre o histórico inteiro de vendas. Pelo app, o
-- Supabase corta consultas demoradas (limite curto do papel
-- "authenticated"), então em hora de banco ocupado dava erro. Aqui só esta
-- função ganha mais tempo; o resto do app continua com o limite padrão.
-- Não muda nenhum número.
alter function calcular_metricas_mes(date, date) set statement_timeout = '55s';

notify pgrst, 'reload schema';
