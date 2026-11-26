-- ============================================================================
-- Desfaz a 020-nucleo.sql (ETAPA 2) — volta ao comportamento da etapa 1.
-- ============================================================================
-- Como usar:
--   1. rode ESTE arquivo;
--   2. rode de novo a migracao-mercadopago.sql (ela recria checkout(),
--      settle_order(), gateway_*() e cancel_stale_pix() na versão antiga).
--
-- Os dados das tabelas novas (orders, reservations, events...) ficam como
-- estão, só param de ser atualizados. status/reserved das peças estavam
-- sendo mantidos em dia pela 020, então o modelo antigo continua correto.
-- Se depois rodar a 020 de novo, ela completa o que faltar.
-- ============================================================================

BEGIN;

-- Sem estas duas travas, as funções antigas voltam a mexer em status/reserved
-- diretamente (com elas, o sync sobrescreveria status a partir de state).
DROP TRIGGER IF EXISTS products_sync_legacy ON public.products;
DROP TRIGGER IF EXISTS products_guard_state ON public.products;

-- Funções que só existem na 020 (as de mesmo nome das antigas são recriadas
-- pela migracao-mercadopago.sql no passo 2).
DROP FUNCTION IF EXISTS public.handle_late_payment(text, uuid, text, numeric);
DROP FUNCTION IF EXISTS public.expire_due(int, uuid[]);
DROP FUNCTION IF EXISTS public.release_product(uuid, text);
DROP FUNCTION IF EXISTS public.product_sold(uuid, uuid);
DROP FUNCTION IF EXISTS public.products_sync_legacy();
DROP FUNCTION IF EXISTS public.products_guard_state();

COMMIT;

-- cancel_stale_pix() da 020 é LANGUAGE sql e a antiga é plpgsql: o CREATE OR
-- REPLACE da migracao-mercadopago.sql troca a linguagem sem problema (o tipo
-- de retorno, int, é o mesmo). Testado em database/tests/nucleo.test.mjs.
