-- ============================================================================
-- Desfaz a 010-estados-base.sql (ETAPA 1).
-- ============================================================================
-- Só use ANTES de rodar a 020-nucleo.sql: depois dela, estas tabelas passam a
-- ter dados reais (pedidos, reservas, fila) e apagá-las perde histórico.
-- Nada do sistema atual depende destes objetos, então remover não quebra o app.
-- ============================================================================

BEGIN;

DO $$
DECLARE t text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH t IN ARRAY ARRAY['products', 'orders', 'reservations', 'waitlist', 'cart_items', 'notifications'] LOOP
      IF EXISTS (SELECT 1 FROM pg_publication_tables
                  WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime DROP TABLE public.%I', t);
      END IF;
    END LOOP;
  END IF;
END $$;

DROP TABLE IF EXISTS public.notifications;
DROP TABLE IF EXISTS public.outbox;
DROP TABLE IF EXISTS public.events;
DROP TABLE IF EXISTS public.waitlist;
DROP TABLE IF EXISTS public.cart_items;
DROP TABLE IF EXISTS public.reservations;
DROP TABLE IF EXISTS public.order_transitions;
DROP TABLE IF EXISTS public.orders;
DROP TABLE IF EXISTS public.shop_settings;

DROP INDEX IF EXISTS public.products_state_idx;
ALTER TABLE public.products DROP COLUMN IF EXISTS waitlist_size;
ALTER TABLE public.products DROP COLUMN IF EXISTS state_until;
ALTER TABLE public.products DROP COLUMN IF EXISTS state;

DROP TYPE IF EXISTS public.waitlist_status;
DROP TYPE IF EXISTS public.order_status;
DROP TYPE IF EXISTS public.reservation_phase;
DROP TYPE IF EXISTS public.reservation_status;
DROP TYPE IF EXISTS public.product_state;

COMMIT;
