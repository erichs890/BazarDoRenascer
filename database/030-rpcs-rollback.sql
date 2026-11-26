-- ============================================================================
-- Desfaz a 030-rpcs.sql (ETAPA 3, parte do banco).
-- ============================================================================
-- Como usar:
--   1. rode ESTE arquivo (remove as funções novas);
--   2. rode de novo a 020-nucleo.sql (volta o checkout() da etapa 2; ela é
--      idempotente e não mexe nos dados).
-- Antes, volte as Edge Functions para a versão anterior: as novas chamam
-- gateway_details, gateway_review, gateway_refund e outbox_*.
-- ============================================================================

BEGIN;
DROP FUNCTION IF EXISTS public.cart_add(uuid);
DROP FUNCTION IF EXISTS public.cart_remove(uuid);
DROP FUNCTION IF EXISTS public.cart_merge(uuid[]);
DROP FUNCTION IF EXISTS public.waitlist_join(uuid);
DROP FUNCTION IF EXISTS public.waitlist_leave(uuid);
DROP FUNCTION IF EXISTS public.my_waitlist();
DROP FUNCTION IF EXISTS public.accept_offer(uuid);
DROP FUNCTION IF EXISTS public.decline_offer(uuid);
DROP FUNCTION IF EXISTS public.release_my_reservation(uuid);
DROP FUNCTION IF EXISTS public.cancel_my_order(uuid, boolean);
DROP FUNCTION IF EXISTS public.mark_notifications_read(bigint[]);
DROP FUNCTION IF EXISTS public.admin_extend_reservation(uuid, int, text);
DROP FUNCTION IF EXISTS public.admin_cancel_reservation(uuid, text);
DROP FUNCTION IF EXISTS public.admin_remove_from_waitlist(uuid, text);
DROP FUNCTION IF EXISTS public.admin_withdraw_product(uuid, text);
DROP FUNCTION IF EXISTS public.admin_retry_outbox(bigint);
DROP FUNCTION IF EXISTS public.admin_update_settings(jsonb);
DROP FUNCTION IF EXISTS public.gateway_ttls();
DROP FUNCTION IF EXISTS public.gateway_details(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.gateway_review(text, uuid, timestamptz);
DROP FUNCTION IF EXISTS public.gateway_refund(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.outbox_claim(int);
DROP FUNCTION IF EXISTS public.outbox_done(bigint, boolean, text);
DROP FUNCTION IF EXISTS public.waitlist_position(uuid, uuid);
DROP FUNCTION IF EXISTS public.refresh_waitlist_size(uuid);
DROP FUNCTION IF EXISTS public.require_admin();
COMMIT;
