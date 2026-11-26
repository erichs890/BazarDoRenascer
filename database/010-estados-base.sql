-- ============================================================================
-- 010 — Base do novo modelo de carrinho, reservas, fila e pedidos (ETAPA 1)
-- ============================================================================
-- Desenho: docs/design/carrinho-reservas-fila.md
--
-- PURAMENTE ADITIVA. Cria tipos, tabelas, índices, RLS, grants e a publicação
-- do Realtime. NÃO cria trigger, NÃO muda função existente e NÃO toca em dado
-- existente: o app continua funcionando exatamente como antes. Tudo aqui só
-- passa a ser usado a partir da etapa 2 (020-nucleo.sql).
--
-- Pré-requisito: schema.sql + migracao-mercadopago.sql.
-- Rode no SQL Editor. Seguro rodar mais de uma vez.
-- Para desfazer: 010-estados-base-rollback.sql.
-- ============================================================================

BEGIN;

-- 1. Tipos -------------------------------------------------------------------
DO $$ BEGIN
  CREATE TYPE public.product_state AS ENUM ('available', 'held', 'sold', 'withdrawn');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE public.reservation_status AS ENUM ('active', 'converted', 'expired', 'released', 'cancelled');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  -- offer: oferta da fila · checkout: escolhendo a forma de pagamento
  -- awaiting_payment: cobrança emitida · in_review: boleto/Pix gerado no Pro/cartão em análise
  CREATE TYPE public.reservation_phase AS ENUM ('offer', 'checkout', 'awaiting_payment', 'in_review');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE public.order_status AS ENUM (
    'awaiting_payment', 'in_review', 'paid', 'expired', 'rejected', 'cancelled',
    'paid_after_expiry', 'refund_pending', 'refunded', 'charged_back');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
  CREATE TYPE public.waitlist_status AS ENUM (
    'waiting', 'offered', 'accepted', 'declined', 'expired', 'left', 'cancelled');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;


-- 2. Configuração (uma linha só) ---------------------------------------------
-- Todos os prazos e limites moram aqui (decisões D2/D3 aprovadas). Os CHECKs
-- impedem valor absurdo vindo da tela do admin.
CREATE TABLE IF NOT EXISTS public.shop_settings (
  id                      boolean PRIMARY KEY DEFAULT true CHECK (id),
  ttl_offer               interval NOT NULL DEFAULT '15 minutes' CHECK (ttl_offer BETWEEN '1 minute' AND '2 hours'),
  ttl_checkout            interval NOT NULL DEFAULT '10 minutes' CHECK (ttl_checkout BETWEEN '1 minute' AND '1 hour'),
  ttl_pix                 interval NOT NULL DEFAULT '30 minutes' CHECK (ttl_pix BETWEEN '5 minutes' AND '1 day'),
  ttl_pro                 interval NOT NULL DEFAULT '60 minutes' CHECK (ttl_pro BETWEEN '10 minutes' AND '1 day'),
  ttl_card_review         interval NOT NULL DEFAULT '3 days' CHECK (ttl_card_review BETWEEN '1 hour' AND '7 days'),
  boleto_days             int      NOT NULL DEFAULT 3 CHECK (boleto_days BETWEEN 1 AND 30),
  boleto_grace            interval NOT NULL DEFAULT '4 days' CHECK (boleto_grace BETWEEN '0' AND '10 days'),
  provider_margin         interval NOT NULL DEFAULT '2 minutes' CHECK (provider_margin BETWEEN '0' AND '10 minutes'),
  max_active_reservations int      NOT NULL DEFAULT 10 CHECK (max_active_reservations BETWEEN 1 AND 50),
  max_items_per_order     int      NOT NULL DEFAULT 10 CHECK (max_items_per_order BETWEEN 1 AND 50),
  max_cart_items          int      NOT NULL DEFAULT 30 CHECK (max_cart_items BETWEEN 1 AND 100),
  max_waitlist            int      NOT NULL DEFAULT 20 CHECK (max_waitlist BETWEEN 1 AND 200),
  cooldown_expirations    int      NOT NULL DEFAULT 3 CHECK (cooldown_expirations BETWEEN 1 AND 20),
  cooldown_window         interval NOT NULL DEFAULT '24 hours' CHECK (cooldown_window BETWEEN '1 hour' AND '7 days'),
  cooldown_for            interval NOT NULL DEFAULT '2 hours' CHECK (cooldown_for BETWEEN '0' AND '7 days'),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  updated_by              uuid REFERENCES public.profiles(id) ON DELETE SET NULL
);
INSERT INTO public.shop_settings (id) VALUES (true) ON CONFLICT (id) DO NOTHING;


-- 3. Peça: estado público (sem dono) -----------------------------------------
-- Ficam sem uso até a etapa 2, que faz o backfill a partir de status/reserved
-- na mesma transação em que troca o núcleo.
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS state         public.product_state NOT NULL DEFAULT 'available';
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS state_until   timestamptz;  -- fim da reserva atual ("reservada até 14:30")
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS waitlist_size int NOT NULL DEFAULT 0 CHECK (waitlist_size >= 0);
CREATE INDEX IF NOT EXISTS products_state_idx ON public.products (state);


-- 4. Pedido (vendas e doações) ----------------------------------------------
-- id = sales.order_id / donations.id já existentes (o backfill da etapa 2
-- reaproveita os mesmos ids, então links e referências antigas continuam).
CREATE TABLE IF NOT EXISTS public.orders (
  id                     uuid PRIMARY KEY,
  kind                   text NOT NULL CHECK (kind IN ('sale', 'donation')),
  user_id                uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  anonymous              boolean NOT NULL DEFAULT false,  -- doação anônima: o dono ainda vê (corrige o problema 21)
  status                 public.order_status NOT NULL,
  payment_method         public.payment_method NOT NULL,
  amount                 numeric(10,2) NOT NULL CHECK (amount > 0),
  provider               text NOT NULL DEFAULT 'mercadopago' CHECK (provider IN ('mercadopago', 'manual')),
  provider_payment_id    text,
  provider_preference_id text,
  checkout_url           text,     -- retomar o Checkout Pro de qualquer aparelho
  pix_code               text,     -- retomar o Pix (o QR é gerado no cliente)
  expires_at             timestamptz,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS orders_payment_uq ON public.orders (provider_payment_id) WHERE provider_payment_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS orders_user_idx ON public.orders (user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS orders_due_idx  ON public.orders (expires_at) WHERE status IN ('awaiting_payment', 'in_review');

-- Transições válidas do pedido (desenho, seção 4.3). Só order_transition()
-- (etapa 2) muda orders.status, e ela recusa o que não estiver aqui.
CREATE TABLE IF NOT EXISTS public.order_transitions (
  from_status public.order_status NOT NULL,
  to_status   public.order_status NOT NULL,
  PRIMARY KEY (from_status, to_status)
);
INSERT INTO public.order_transitions (from_status, to_status) VALUES
  ('awaiting_payment',  'in_review'),
  ('awaiting_payment',  'paid'),
  ('awaiting_payment',  'expired'),
  ('awaiting_payment',  'rejected'),
  ('awaiting_payment',  'cancelled'),
  ('in_review',         'paid'),
  ('in_review',         'expired'),
  ('in_review',         'rejected'),
  ('expired',           'paid_after_expiry'),
  ('cancelled',         'paid_after_expiry'),
  ('rejected',          'paid_after_expiry'),
  ('paid_after_expiry', 'paid'),
  ('paid_after_expiry', 'refund_pending'),
  ('refund_pending',    'refunded'),
  ('paid',              'refunded'),
  ('paid',              'charged_back')
ON CONFLICT DO NOTHING;


-- 5. Reserva (por peça) ------------------------------------------------------
-- ON DELETE CASCADE: peça que nunca foi vendida pode ser apagada pelo admin
-- mesmo tendo reservas antigas; peça vendida já é protegida pelo trigger.
CREATE TABLE IF NOT EXISTS public.reservations (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES public.profiles(id),
  order_id   uuid REFERENCES public.orders(id),          -- NULL nas fases offer/checkout
  status     public.reservation_status NOT NULL DEFAULT 'active',
  phase      public.reservation_phase NOT NULL,
  source     text NOT NULL CHECK (source IN ('checkout', 'waitlist', 'admin')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  ended_at   timestamptz,
  CHECK ((status = 'active') = (ended_at IS NULL))
);
-- A invariante central: no máximo UMA reserva ativa por peça.
CREATE UNIQUE INDEX IF NOT EXISTS reservations_one_active ON public.reservations (product_id) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS reservations_due_idx   ON public.reservations (expires_at) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS reservations_user_idx  ON public.reservations (user_id) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS reservations_order_idx ON public.reservations (order_id) WHERE order_id IS NOT NULL;


-- 6. Carrinho no servidor (só intenção — decisão D1) -------------------------
CREATE TABLE IF NOT EXISTS public.cart_items (
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  added_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, product_id)
);
CREATE INDEX IF NOT EXISTS cart_items_product_idx ON public.cart_items (product_id);


-- 7. Fila de espera ----------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.waitlist (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status     public.waitlist_status NOT NULL DEFAULT 'waiting',
  joined_at  timestamptz NOT NULL DEFAULT clock_timestamp(),
  offered_at timestamptz,
  ended_at   timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS waitlist_one_per_user ON public.waitlist (product_id, user_id) WHERE status IN ('waiting', 'offered');
CREATE INDEX IF NOT EXISTS waitlist_next_idx ON public.waitlist (product_id, joined_at, id) WHERE status = 'waiting';
CREATE INDEX IF NOT EXISTS waitlist_user_idx ON public.waitlist (user_id) WHERE status IN ('waiting', 'offered');


-- 8. Auditoria (append-only) -------------------------------------------------
CREATE TABLE IF NOT EXISTS public.events (
  id         bigserial PRIMARY KEY,
  at         timestamptz NOT NULL DEFAULT now(),
  actor      text NOT NULL CHECK (actor IN ('user', 'admin', 'system', 'mercadopago')),
  actor_id   uuid,
  entity     text NOT NULL CHECK (entity IN ('product', 'order', 'reservation', 'waitlist', 'cart', 'settings')),
  entity_id  uuid NOT NULL,
  type       text NOT NULL,
  from_state text,
  to_state   text,
  payload    jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX IF NOT EXISTS events_entity_idx ON public.events (entity, entity_id, at);
CREATE INDEX IF NOT EXISTS events_at_idx     ON public.events (at DESC);


-- 9. Outbox (efeitos externos, executados fora da transação) ------------------
CREATE TABLE IF NOT EXISTS public.outbox (
  id              bigserial PRIMARY KEY,
  kind            text NOT NULL CHECK (kind IN ('mp_refund', 'mp_cancel_payment', 'mp_reconcile', 'notify')),
  dedupe_key      text UNIQUE,                 -- ex.: 'refund:<payment_id>' — efeito nunca duplica
  payload         jsonb NOT NULL,
  status          text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'running', 'done', 'failed')),
  attempts        int NOT NULL DEFAULT 0,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error      text,
  created_at      timestamptz NOT NULL DEFAULT now(),
  done_at         timestamptz
);
CREATE INDEX IF NOT EXISTS outbox_ready_idx ON public.outbox (next_attempt_at) WHERE status = 'pending';


-- 10. Avisos dentro do app ---------------------------------------------------
CREATE TABLE IF NOT EXISTS public.notifications (
  id         bigserial PRIMARY KEY,
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  type       text NOT NULL,          -- offer, reservation_expiring, sold, refund...
  payload    jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at    timestamptz
);
CREATE INDEX IF NOT EXISTS notifications_unread_idx ON public.notifications (user_id, created_at DESC) WHERE read_at IS NULL;


-- 11. RLS e grants -----------------------------------------------------------
-- Regra do projeto: cliente NUNCA escreve nestas tabelas. Toda escrita será
-- por RPC SECURITY DEFINER (etapa 2). Aqui só leitura, e só do que é seu.
-- O Supabase dá GRANT ALL em tabela nova para anon/authenticated por padrão:
-- o REVOKE abaixo é a primeira barreira, o RLS sem policy de escrita a segunda.
ALTER TABLE public.shop_settings     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_transitions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reservations      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cart_items        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.waitlist          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.events            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.outbox            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications     ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.shop_settings, public.orders, public.order_transitions, public.reservations,
              public.cart_items, public.waitlist, public.events, public.outbox, public.notifications
  FROM anon, authenticated, public;
REVOKE ALL ON SEQUENCE public.events_id_seq, public.outbox_id_seq, public.notifications_id_seq
  FROM anon, authenticated, public;

GRANT SELECT ON public.shop_settings, public.orders, public.order_transitions, public.reservations,
                public.cart_items, public.waitlist, public.events, public.outbox, public.notifications
  TO authenticated;
GRANT ALL ON public.shop_settings, public.orders, public.order_transitions, public.reservations,
             public.cart_items, public.waitlist, public.events, public.outbox, public.notifications
  TO service_role;
GRANT USAGE, SELECT ON SEQUENCE public.events_id_seq, public.outbox_id_seq, public.notifications_id_seq
  TO service_role;

DROP POLICY IF EXISTS shop_settings_select ON public.shop_settings;
DROP POLICY IF EXISTS order_transitions_select ON public.order_transitions;
DROP POLICY IF EXISTS orders_select        ON public.orders;
DROP POLICY IF EXISTS reservations_select  ON public.reservations;
DROP POLICY IF EXISTS cart_items_select    ON public.cart_items;
DROP POLICY IF EXISTS waitlist_select      ON public.waitlist;
DROP POLICY IF EXISTS events_select        ON public.events;
DROP POLICY IF EXISTS outbox_select        ON public.outbox;
DROP POLICY IF EXISTS notifications_select ON public.notifications;

-- Prazos e limites são públicos para quem está logado (a tela mostra "você tem 10 min").
CREATE POLICY shop_settings_select     ON public.shop_settings     FOR SELECT TO authenticated USING (true);
CREATE POLICY order_transitions_select ON public.order_transitions FOR SELECT TO authenticated USING (true);
-- Dono ou admin.
CREATE POLICY orders_select       ON public.orders       FOR SELECT TO authenticated USING (user_id = auth.uid() OR public.is_admin());
CREATE POLICY reservations_select ON public.reservations FOR SELECT TO authenticated USING (user_id = auth.uid() OR public.is_admin());
CREATE POLICY waitlist_select     ON public.waitlist     FOR SELECT TO authenticated USING (user_id = auth.uid() OR public.is_admin());
-- Só o dono (o admin não precisa ver carrinho nem avisos de ninguém).
CREATE POLICY cart_items_select    ON public.cart_items    FOR SELECT TO authenticated USING (user_id = auth.uid());
CREATE POLICY notifications_select ON public.notifications FOR SELECT TO authenticated USING (user_id = auth.uid());
-- Só admin.
CREATE POLICY events_select ON public.events FOR SELECT TO authenticated USING (public.is_admin());
CREATE POLICY outbox_select ON public.outbox FOR SELECT TO authenticated USING (public.is_admin());


-- 12. Realtime ---------------------------------------------------------------
-- postgres_changes respeita o RLS acima: cada um recebe só as próprias linhas.
-- products é público (já é legível por anon) e só tem estado, nunca dono.
DO $$
DECLARE t text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    RAISE NOTICE 'Publicação supabase_realtime não existe — pulei o Realtime.';
    RETURN;
  END IF;
  FOREACH t IN ARRAY ARRAY['products', 'orders', 'reservations', 'waitlist', 'cart_items', 'notifications'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END $$;

COMMIT;


-- 13. Verificação (só leitura) -----------------------------------------------
-- Tabelas novas: devem aparecer as 9, todas com rls = true.
SELECT c.relname AS tabela, c.relrowsecurity AS rls
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE n.nspname = 'public'
   AND c.relname IN ('shop_settings', 'orders', 'order_transitions', 'reservations',
                     'cart_items', 'waitlist', 'events', 'outbox', 'notifications')
 ORDER BY 1;

-- anon não pode ter NENHUM privilégio nas tabelas novas (deve voltar 0 linhas).
SELECT table_name, privilege_type
  FROM information_schema.role_table_grants
 WHERE grantee = 'anon' AND table_schema = 'public'
   AND table_name IN ('shop_settings', 'orders', 'order_transitions', 'reservations',
                      'cart_items', 'waitlist', 'events', 'outbox', 'notifications');

-- Realtime: devem aparecer as 6 tabelas.
SELECT tablename FROM pg_publication_tables
 WHERE pubname = 'supabase_realtime' AND schemaname = 'public' ORDER BY 1;

-- Extensões que a etapa 2/3 vai usar: pg_cron (expiração a cada 30 s exige
-- versão >= 1.5) e pg_net (worker da outbox). Me mande o resultado desta linha.
SELECT extname, extversion FROM pg_extension WHERE extname IN ('pg_cron', 'pg_net');

-- Configuração padrão.
SELECT * FROM public.shop_settings;
