-- ============================================================================
-- 040 — Agenda o worker da outbox (estornos, cancelamentos) (ETAPA 3)
-- ============================================================================
-- O banco chama a Edge Function mp-outbox a cada minuto, MAS só quando há
-- tarefa pronta (sem tarefa, nenhuma requisição sai).
--
-- Antes de rodar:
--   1. Gere um segredo longo e aleatório (ex.: em https://1password.com/password-generator
--      ou `openssl rand -hex 32`) e grave nos secrets das Edge Functions:
--        npx supabase secrets set OUTBOX_SECRET=<segredo>
--   2. Publique as funções: npm run deploy:pagamentos
--   3. Database → Extensions: ative pg_net (e pg_cron, se ainda não estiver).
--   4. Troque os DOIS valores marcados com <...> no passo 1 abaixo e rode.
--
-- O segredo e a URL ficam no Supabase Vault (criptografados), não no código.
-- Seguro rodar mais de uma vez.
-- ============================================================================

-- 1. Segredos no Vault (troque os valores; rode só este bloco se precisar trocar depois)
DO $$
DECLARE
  url    text := 'https://<SEU-PROJECT-REF>.supabase.co';
  secret text := '<O MESMO OUTBOX_SECRET DO PASSO 1>';
BEGIN
  IF url LIKE '%<%' OR secret LIKE '%<%' THEN
    RAISE EXCEPTION 'Troque a URL e o segredo no topo do bloco antes de rodar';
  END IF;
  DELETE FROM vault.secrets WHERE name IN ('bazar_project_url', 'bazar_outbox_secret');
  PERFORM vault.create_secret(url, 'bazar_project_url', 'URL do projeto (worker da outbox)');
  PERFORM vault.create_secret(secret, 'bazar_outbox_secret', 'Igual ao secret OUTBOX_SECRET da Edge Function mp-outbox');
END $$;

-- 2. Agendamento
CREATE EXTENSION IF NOT EXISTS pg_net;

SELECT cron.schedule(
  'bazar-outbox',
  '* * * * *',
  $job$
  SELECT net.http_post(
    url     := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'bazar_project_url') || '/functions/v1/mp-outbox',
    headers := jsonb_build_object(
                 'Content-Type', 'application/json',
                 'x-outbox-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'bazar_outbox_secret')),
    body    := '{}'::jsonb)
  WHERE EXISTS (SELECT 1 FROM public.outbox
                 WHERE status IN ('pending', 'running') AND next_attempt_at <= now());
  $job$
);

-- 3. Verificação
SELECT jobname, schedule FROM cron.job WHERE jobname IN ('bazar-outbox', 'bazar-cancela-pix-vencido');
-- Depois de ter alguma tarefa (ex.: desistir de um Pix já gerado), confira a
-- resposta do worker aqui (status 200 e o texto "N/N tarefas"):
-- SELECT id, status_code, content FROM net._http_response ORDER BY id DESC LIMIT 5;

-- Para desligar: SELECT cron.unschedule('bazar-outbox');
