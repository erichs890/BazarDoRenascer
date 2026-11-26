-- ============================================================================
-- 020 — Núcleo do novo modelo de pedidos e reservas (ETAPA 2)
-- ============================================================================
-- Desenho: docs/design/carrinho-reservas-fila.md (seções 4, 6, 8, 9 e 12).
--
-- O que muda:
--   * products.state passa a ser a FONTE DA VERDADE do estado da peça
--     (available | held | sold | withdrawn). status/reserved continuam
--     existindo, mantidos por trigger, para o front atual não quebrar.
--   * Todo pedido (venda ou doação) ganha uma linha em orders, e toda peça de
--     pedido pendente ganha uma reserva com prazo (reservations).
--   * checkout(), donate(), settle_order(), settle_donation(), gateway_attach(),
--     gateway_hold(), gateway_settle(), set_order_status() e cancel_stale_pix()
--     mantêm a MESMA ASSINATURA (Edge Functions e front atuais seguem iguais),
--     mas passam a operar sobre o modelo novo.
--   * Reserva que cai com fila de espera vira OFERTA para o próximo (a fila
--     em si só ganha interface na etapa 3/4).
--   * Pagou depois de expirar: honra a venda se as peças estão livres; senão
--     marca para estorno (outbox) — decisões D4/D11.
--   * Expiração a cada 30 s (ou 1 min, se o pg_cron for antigo), mais
--     expiração preguiçosa no checkout.
--
-- Pré-requisito: 010-estados-base.sql.
-- Tudo roda numa transação: se qualquer passo falhar, NADA muda.
-- Seguro rodar mais de uma vez.
-- Para desfazer: 020-nucleo-rollback.sql + migracao-mercadopago.sql.
-- ============================================================================

BEGIN;

-- Libera, só nesta transação, as travas de peça vendida/reservada.
SELECT set_config('app.liberando_peca', 'on', true);

-- Transição que faltou na 010: admin cancelando pedido em análise (Pix manual
-- ou boleto). Cartão em análise o set_order_status recusa antes.
INSERT INTO public.order_transitions (from_status, to_status)
VALUES ('in_review', 'cancelled') ON CONFLICT DO NOTHING;


-- ============================================================================
-- 1. Utilitários internos (só service_role / outras funções)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.log_event(
  p_actor text, p_actor_id uuid, p_entity text, p_entity_id uuid, p_type text,
  p_from text DEFAULT NULL, p_to text DEFAULT NULL, p_payload jsonb DEFAULT '{}'
) RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  INSERT INTO public.events (actor, actor_id, entity, entity_id, type, from_state, to_state, payload)
  VALUES (p_actor, p_actor_id, p_entity, p_entity_id, p_type, p_from, p_to, coalesce(p_payload, '{}'));
$$;

CREATE OR REPLACE FUNCTION public.notify_user(p_user uuid, p_type text, p_payload jsonb DEFAULT '{}')
RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  INSERT INTO public.notifications (user_id, type, payload)
  SELECT p_user, p_type, coalesce(p_payload, '{}') WHERE p_user IS NOT NULL;
$$;

-- Efeito externo para o worker (etapa 3). dedupe_key garante "uma vez só".
CREATE OR REPLACE FUNCTION public.enqueue(p_kind text, p_dedupe text, p_payload jsonb)
RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  INSERT INTO public.outbox (kind, dedupe_key, payload) VALUES (p_kind, p_dedupe, p_payload)
  ON CONFLICT (dedupe_key) DO NOTHING;
$$;

CREATE OR REPLACE FUNCTION public.settings()
RETURNS public.shop_settings LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT * FROM public.shop_settings WHERE id;
$$;

-- Prazo de um pedido ANTIGO (antes da 020), com as mesmas regras que o
-- cancel_stale_pix aplicava — para a migração não encurtar prazo de ninguém.
CREATE OR REPLACE FUNCTION public.legacy_deadline(
  p_payment public.payment_method, p_ref text, p_hold timestamptz, p_created timestamptz
) RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN p_ref IS NULL AND p_payment = 'Pix' THEN NULL                 -- Pix manual: o admin decide
    WHEN p_ref IS NULL                       THEN p_created + interval '3 days'
    WHEN p_ref LIKE 'pref:%'                 THEN coalesce(p_hold, p_created + interval '2 hours')
    WHEN p_payment = 'Pix'                   THEN p_created + interval '2 hours'
    ELSE                                          p_created + interval '3 days'
  END;
$$;

-- Garante a linha em orders (e as reservas, se pendente) para um pedido que
-- nasceu no modelo antigo. Idempotente: se já existe, não faz nada.
CREATE OR REPLACE FUNCTION public.ensure_order(p_kind text, p_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.orders WHERE id = p_id) THEN RETURN; END IF;

  IF p_kind = 'sale' THEN
    INSERT INTO public.orders (id, kind, user_id, status, payment_method, amount, provider,
                               provider_payment_id, provider_preference_id, expires_at, created_at)
    SELECT g.order_id, 'sale', g.buyer,
           CASE g.st WHEN 'paid' THEN 'paid'::public.order_status
                     WHEN 'cancelled' THEN 'cancelled'::public.order_status
                     ELSE CASE WHEN g.hold IS NOT NULL THEN 'in_review'::public.order_status
                               ELSE 'awaiting_payment'::public.order_status END END,
           g.payment, g.amt,
           CASE WHEN g.ref IS NULL THEN 'manual' ELSE 'mercadopago' END,
           CASE WHEN g.ref NOT LIKE 'pref:%' THEN g.ref END,
           CASE WHEN g.ref LIKE 'pref:%' THEN substr(g.ref, 6) END,
           CASE WHEN g.st = 'pending' THEN public.legacy_deadline(g.payment, g.ref, g.hold, g.created) END,
           g.created
      FROM (SELECT order_id,
                   (array_agg(buyer_id))[1]       AS buyer,
                   (array_agg(payment))[1]        AS payment,
                   (array_agg(payment_status))[1] AS st,
                   sum(amount)                    AS amt,
                   min(sold_at)                   AS created,
                   max(provider_ref)              AS ref,
                   max(provider_hold_until)       AS hold
              FROM public.sales WHERE order_id = p_id GROUP BY order_id) g
    ON CONFLICT (id) DO NOTHING;

    -- Peças do pedido pendente: reserva ativa com o mesmo prazo do pedido.
    INSERT INTO public.reservations (product_id, user_id, order_id, status, phase, source, expires_at)
    SELECT s.product_id, s.buyer_id, s.order_id, 'active',
           CASE WHEN o.status = 'in_review' THEN 'in_review'::public.reservation_phase
                ELSE 'awaiting_payment'::public.reservation_phase END,
           'checkout', coalesce(o.expires_at, 'infinity')
      FROM public.sales s JOIN public.orders o ON o.id = s.order_id
     WHERE s.order_id = p_id AND s.payment_status = 'pending'
    ON CONFLICT DO NOTHING;

  ELSIF p_kind = 'donation' THEN
    INSERT INTO public.orders (id, kind, user_id, anonymous, status, payment_method, amount, provider,
                               provider_payment_id, provider_preference_id, expires_at, created_at)
    SELECT d.id, 'donation', d.donor_id, d.donor_id IS NULL,
           CASE d.payment_status WHEN 'paid' THEN 'paid'::public.order_status
                                 WHEN 'cancelled' THEN 'cancelled'::public.order_status
                                 ELSE CASE WHEN d.provider_hold_until IS NOT NULL THEN 'in_review'::public.order_status
                                           ELSE 'awaiting_payment'::public.order_status END END,
           d.payment, d.amount,
           CASE WHEN d.provider_ref IS NULL THEN 'manual' ELSE 'mercadopago' END,
           CASE WHEN d.provider_ref NOT LIKE 'pref:%' THEN d.provider_ref END,
           CASE WHEN d.provider_ref LIKE 'pref:%' THEN substr(d.provider_ref, 6) END,
           CASE WHEN d.payment_status = 'pending'
                THEN public.legacy_deadline(d.payment, d.provider_ref, d.provider_hold_until, d.donated_at) END,
           d.donated_at
      FROM public.donations d WHERE d.id = p_id
    ON CONFLICT (id) DO NOTHING;
  END IF;
END $$;

-- Única porta para mudar orders.status. Recusa transição que não está em
-- order_transitions (P0001). Mesma transição duas vezes = não faz nada.
CREATE OR REPLACE FUNCTION public.order_transition(
  p_order uuid, p_to public.order_status, p_actor text, p_actor_id uuid, p_payload jsonb DEFAULT '{}'
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE cur public.order_status;
BEGIN
  SELECT status INTO cur FROM public.orders WHERE id = p_order FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pedido não encontrado' USING ERRCODE = 'P0001'; END IF;
  IF cur = p_to THEN RETURN; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_transitions WHERE from_status = cur AND to_status = p_to) THEN
    RAISE EXCEPTION 'Transição de pedido inválida: % → %', cur, p_to USING ERRCODE = 'P0001';
  END IF;
  UPDATE public.orders SET status = p_to, updated_at = now() WHERE id = p_order;
  PERFORM public.log_event(p_actor, p_actor_id, 'order', p_order, 'status', cur::text, p_to::text, p_payload);
END $$;

-- Peça vendida de vez: sai das filas (com aviso) e de TODOS os carrinhos.
CREATE OR REPLACE FUNCTION public.product_sold(p_product uuid, p_order uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE w record;
BEGIN
  PERFORM set_config('app.liberando_peca', 'on', true);
  UPDATE public.products SET state = 'sold', state_until = NULL, waitlist_size = 0 WHERE id = p_product;

  FOR w IN UPDATE public.waitlist SET status = 'cancelled', ended_at = now()
            WHERE product_id = p_product AND status IN ('waiting', 'offered')
        RETURNING user_id LOOP
    PERFORM public.notify_user(w.user_id, 'waitlist_sold', jsonb_build_object('product_id', p_product));
  END LOOP;

  DELETE FROM public.cart_items WHERE product_id = p_product;
  PERFORM public.log_event('system', NULL, 'product', p_product, 'sold', 'held', 'sold',
                           jsonb_build_object('order_id', p_order));
END $$;

-- Reserva acabou: a peça vai para o próximo da fila (como OFERTA) ou volta à
-- vitrine. Quem chama já encerrou a reserva anterior. Nunca mexe em peça
-- vendida ou retirada.
CREATE OR REPLACE FUNCTION public.release_product(p_product uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  p public.products%ROWTYPE;
  w public.waitlist%ROWTYPE;
  s public.shop_settings;
  until timestamptz;
BEGIN
  PERFORM set_config('app.liberando_peca', 'on', true);
  SELECT * INTO p FROM public.products WHERE id = p_product FOR UPDATE;
  IF NOT FOUND OR p.state <> 'held' THEN RETURN; END IF;
  -- Ainda tem dono (outra reserva ativa): nada a liberar.
  IF EXISTS (SELECT 1 FROM public.reservations WHERE product_id = p_product AND status = 'active') THEN RETURN; END IF;

  SELECT * INTO w FROM public.waitlist
   WHERE product_id = p_product AND status = 'waiting'
   ORDER BY joined_at, id LIMIT 1 FOR UPDATE SKIP LOCKED;

  IF FOUND THEN
    s := public.settings();
    until := now() + s.ttl_offer;
    INSERT INTO public.reservations (product_id, user_id, status, phase, source, expires_at)
    VALUES (p_product, w.user_id, 'active', 'offer', 'waitlist', until);
    UPDATE public.waitlist SET status = 'offered', offered_at = now() WHERE id = w.id;
    UPDATE public.products
       SET state_until = until,
           waitlist_size = (SELECT count(*) FROM public.waitlist WHERE product_id = p_product AND status = 'waiting')
     WHERE id = p_product;
    PERFORM public.notify_user(w.user_id, 'waitlist_offer',
                               jsonb_build_object('product_id', p_product, 'expires_at', until));
    PERFORM public.log_event('system', NULL, 'product', p_product, 'offered', 'held', 'held',
                             jsonb_build_object('user_id', w.user_id, 'reason', p_reason, 'expires_at', until));
  ELSE
    UPDATE public.products SET state = 'available', state_until = NULL, waitlist_size = 0 WHERE id = p_product;
    PERFORM public.log_event('system', NULL, 'product', p_product, 'released', 'held', 'available',
                             jsonb_build_object('reason', p_reason));
  END IF;
END $$;


-- ============================================================================
-- 2. Migração dos dados existentes
-- ============================================================================
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT DISTINCT order_id FROM public.sales LOOP
    PERFORM public.ensure_order('sale', r.order_id);
  END LOOP;
  FOR r IN SELECT id FROM public.donations LOOP
    PERFORM public.ensure_order('donation', r.id);
  END LOOP;

  -- Estado da peça a partir do modelo antigo + reservas recém-criadas.
  -- (apelido rv, não r: r é a variável do laço acima e o plpgsql confundiria)
  UPDATE public.products p
     SET state = CASE
           WHEN EXISTS (SELECT 1 FROM public.reservations rv WHERE rv.product_id = p.id AND rv.status = 'active') THEN 'held'
           WHEN p.status = 'sold' THEN 'sold'
           ELSE 'available' END::public.product_state,
         state_until = (SELECT nullif(min(rv.expires_at), 'infinity')
                          FROM public.reservations rv WHERE rv.product_id = p.id AND rv.status = 'active');
END $$;


-- ============================================================================
-- 3. Travas da peça
-- ============================================================================
-- (a) Estado só muda por função do sistema (flag de transação). Admin edita
--     nome/preço/foto à vontade, mas não "desreserva" nem "vende" na mão.
CREATE OR REPLACE FUNCTION public.products_guard_state()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF current_setting('app.liberando_peca', true) = 'on' THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.state := 'available'; NEW.state_until := NULL; NEW.waitlist_size := 0;
    RETURN NEW;
  END IF;
  IF NEW.state IS DISTINCT FROM OLD.state
     OR NEW.state_until IS DISTINCT FROM OLD.state_until
     OR NEW.waitlist_size IS DISTINCT FROM OLD.waitlist_size THEN
    RAISE EXCEPTION 'O estado da peça só muda pelo sistema' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;

-- (b) Compatibilidade: status/reserved espelham o state (o front atual lê esses).
CREATE OR REPLACE FUNCTION public.products_sync_legacy()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  NEW.status   := CASE WHEN NEW.state = 'available' THEN 'available' ELSE 'sold' END::public.product_status;
  NEW.reserved := NEW.state = 'held';
  RETURN NEW;
END $$;

-- Ordem dos BEFORE triggers é alfabética: guard → protect_sold → sync → updated_at.
DROP TRIGGER IF EXISTS products_guard_state ON public.products;
CREATE TRIGGER products_guard_state BEFORE INSERT OR UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.products_guard_state();
DROP TRIGGER IF EXISTS products_sync_legacy ON public.products;
CREATE TRIGGER products_sync_legacy BEFORE INSERT OR UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.products_sync_legacy();

-- Garante status/reserved coerentes já agora (o UPDATE dispara o sync).
UPDATE public.products SET state = state;


-- ============================================================================
-- 4. Confirmação e cancelamento (núcleo, mesma assinatura de antes)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.settle_order(p_order_id uuid, p_status public.payment_status, p_by uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  n int;
  r record;
  pref text;
  target public.order_status;
  actor text := CASE WHEN p_by IS NULL THEN 'system' ELSE 'admin' END;
  -- Só a varredura de prazo (expire_due) liga esta flag. Sem ela, um
  -- cancelamento do sistema é recusa do Mercado Pago, não abandono — e não
  -- conta para o anti-abuso do checkout.
  prazo boolean := current_setting('app.motivo', true) = 'prazo';
BEGIN
  IF p_status = 'pending' THEN RAISE EXCEPTION 'Status inválido' USING ERRCODE = '22023'; END IF;
  PERFORM set_config('app.liberando_peca', 'on', true);
  PERFORM public.ensure_order('sale', p_order_id);
  PERFORM 1 FROM public.orders WHERE id = p_order_id FOR UPDATE;

  UPDATE public.sales
     SET payment_status = p_status, confirmed_at = now(), confirmed_by = p_by
   WHERE order_id = p_order_id AND payment_status = 'pending';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 0 THEN RAISE EXCEPTION 'Pedido não encontrado ou já resolvido' USING ERRCODE = 'P0001'; END IF;

  IF p_status = 'paid' THEN
    PERFORM public.order_transition(p_order_id, 'paid', actor, p_by);
    SELECT max(provider_ref) INTO pref FROM public.sales WHERE order_id = p_order_id;
    UPDATE public.orders
       SET provider_payment_id = CASE WHEN pref NOT LIKE 'pref:%' THEN pref ELSE provider_payment_id END,
           expires_at = NULL, updated_at = now()
     WHERE id = p_order_id;
    UPDATE public.reservations SET status = 'converted', ended_at = now()
     WHERE order_id = p_order_id AND status = 'active';
    FOR r IN SELECT product_id FROM public.sales WHERE order_id = p_order_id LOOP
      PERFORM public.product_sold(r.product_id, p_order_id);
    END LOOP;
  ELSE
    -- admin = cancelled · prazo vencido = expired · recusa do Mercado Pago = rejected
    target := CASE WHEN p_by IS NOT NULL THEN 'cancelled'
                   WHEN prazo THEN 'expired'
                   ELSE 'rejected' END;
    PERFORM public.order_transition(p_order_id, target, actor, p_by);
    UPDATE public.orders SET expires_at = NULL, updated_at = now() WHERE id = p_order_id;
    UPDATE public.reservations
       SET status = CASE WHEN target = 'expired' THEN 'expired' ELSE 'cancelled' END::public.reservation_status,
           ended_at = now()
     WHERE order_id = p_order_id AND status = 'active';
    FOR r IN SELECT product_id FROM public.sales WHERE order_id = p_order_id LOOP
      PERFORM public.release_product(r.product_id, target::text);
    END LOOP;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.settle_donation(p_donation_id uuid, p_status public.payment_status, p_by uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  n int;
  pref text;
  actor text := CASE WHEN p_by IS NULL THEN 'system' ELSE 'admin' END;
  prazo boolean := current_setting('app.motivo', true) = 'prazo';
BEGIN
  IF p_status = 'pending' THEN RAISE EXCEPTION 'Status inválido' USING ERRCODE = '22023'; END IF;
  PERFORM public.ensure_order('donation', p_donation_id);
  PERFORM 1 FROM public.orders WHERE id = p_donation_id FOR UPDATE;

  UPDATE public.donations
     SET payment_status = p_status, confirmed_at = now(), confirmed_by = p_by
   WHERE id = p_donation_id AND payment_status = 'pending'
  RETURNING provider_ref INTO pref;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 0 THEN RAISE EXCEPTION 'Pedido não encontrado ou já resolvido' USING ERRCODE = 'P0001'; END IF;

  IF p_status = 'paid' THEN
    PERFORM public.order_transition(p_donation_id, 'paid', actor, p_by);
    UPDATE public.orders
       SET provider_payment_id = CASE WHEN pref NOT LIKE 'pref:%' THEN pref ELSE provider_payment_id END,
           expires_at = NULL, updated_at = now()
     WHERE id = p_donation_id;
  ELSE
    PERFORM public.order_transition(p_donation_id,
      CASE WHEN p_by IS NOT NULL THEN 'cancelled' WHEN prazo THEN 'expired' ELSE 'rejected' END::public.order_status,
      actor, p_by);
    UPDATE public.orders SET expires_at = NULL, updated_at = now() WHERE id = p_donation_id;
  END IF;
END $$;

-- Admin. Cartão do Mercado Pago não se confirma na mão: quem decide é o
-- Mercado Pago (corrige o problema 22).
CREATE OR REPLACE FUNCTION public.set_order_status(p_order_id uuid, p_status public.payment_status)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Apenas administradores' USING ERRCODE = '42501'; END IF;
  PERFORM public.ensure_order('sale', p_order_id);
  IF p_status = 'paid' AND EXISTS (SELECT 1 FROM public.orders WHERE id = p_order_id
       AND provider = 'mercadopago' AND payment_method = 'Cartão de crédito') THEN
    RAISE EXCEPTION 'Pagamento com cartão é confirmado pelo Mercado Pago' USING ERRCODE = 'P0001';
  END IF;
  PERFORM public.settle_order(p_order_id, p_status, auth.uid());
END $$;

CREATE OR REPLACE FUNCTION public.set_donation_status(p_donation_id uuid, p_status public.payment_status)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Apenas administradores' USING ERRCODE = '42501'; END IF;
  PERFORM public.ensure_order('donation', p_donation_id);
  IF p_status = 'paid' AND EXISTS (SELECT 1 FROM public.orders WHERE id = p_donation_id
       AND provider = 'mercadopago' AND payment_method = 'Cartão de crédito') THEN
    RAISE EXCEPTION 'Pagamento com cartão é confirmado pelo Mercado Pago' USING ERRCODE = 'P0001';
  END IF;
  PERFORM public.settle_donation(p_donation_id, p_status, auth.uid());
END $$;


-- ============================================================================
-- 5. Pagou depois de expirar (D4/D11)
-- ============================================================================
-- Honra a venda se TODAS as peças ainda estão livres (disponíveis, ou só com
-- oferta da fila / checkout em andamento de outra pessoa). Senão, estorno.
-- Devolve 'ok' (honrado), 'already', 'amount_mismatch' ou 'paid_after_cancel'
-- (estorno pendente — o webhook já loga como ATENÇÃO).
CREATE OR REPLACE FUNCTION public.handle_late_payment(
  p_kind text, p_ref uuid, p_provider_ref text, p_amount numeric
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  o public.orders%ROWTYPE;
  r record;
  livre boolean := true;
BEGIN
  PERFORM set_config('app.liberando_peca', 'on', true);
  PERFORM public.ensure_order(p_kind, p_ref);
  SELECT * INTO o FROM public.orders WHERE id = p_ref FOR UPDATE;
  IF NOT FOUND THEN RETURN 'unknown'; END IF;
  IF o.status NOT IN ('expired', 'cancelled', 'rejected') THEN RETURN 'already'; END IF;
  IF round(p_amount, 2) <> round(o.amount, 2) THEN
    PERFORM public.log_event('mercadopago', NULL, 'order', p_ref, 'amount_mismatch', o.status::text, NULL,
                             jsonb_build_object('payment_id', p_provider_ref, 'amount', p_amount));
    RETURN 'amount_mismatch';
  END IF;

  PERFORM public.order_transition(p_ref, 'paid_after_expiry', 'mercadopago', NULL,
                                  jsonb_build_object('payment_id', p_provider_ref));
  UPDATE public.orders SET provider_payment_id = p_provider_ref, updated_at = now() WHERE id = p_ref;

  IF p_kind = 'donation' THEN
    UPDATE public.donations SET payment_status = 'paid', confirmed_at = now(), provider_ref = p_provider_ref
     WHERE id = p_ref;
    PERFORM public.order_transition(p_ref, 'paid', 'mercadopago', NULL);
    RETURN 'ok';
  END IF;

  -- Venda: as peças ainda estão livres?
  FOR r IN SELECT p.id, p.state, res.phase
             FROM public.sales s
             JOIN public.products p ON p.id = s.product_id
             LEFT JOIN public.reservations res ON res.product_id = p.id AND res.status = 'active'
            WHERE s.order_id = p_ref
            FOR UPDATE OF p LOOP
    IF NOT (r.state = 'available' OR (r.state = 'held' AND r.phase IN ('offer', 'checkout'))) THEN
      livre := false;
    END IF;
  END LOOP;

  IF livre THEN
    -- Quem estava com oferta/checkout dessas peças perde a vez (com aviso).
    FOR r IN UPDATE public.reservations res SET status = 'cancelled', ended_at = now()
              WHERE res.status = 'active'
                AND res.product_id IN (SELECT product_id FROM public.sales WHERE order_id = p_ref)
          RETURNING res.user_id, res.product_id, res.phase LOOP
      IF r.phase = 'offer' THEN
        UPDATE public.waitlist SET status = 'cancelled', ended_at = now()
         WHERE product_id = r.product_id AND user_id = r.user_id AND status = 'offered';
      END IF;
      PERFORM public.notify_user(r.user_id, 'reservation_lost', jsonb_build_object('product_id', r.product_id));
    END LOOP;

    UPDATE public.sales SET payment_status = 'paid', confirmed_at = now(), provider_ref = p_provider_ref
     WHERE order_id = p_ref;
    FOR r IN SELECT product_id FROM public.sales WHERE order_id = p_ref LOOP
      PERFORM public.product_sold(r.product_id, p_ref);
    END LOOP;
    PERFORM public.order_transition(p_ref, 'paid', 'mercadopago', NULL, '{"late": true}');
    PERFORM public.notify_user(o.user_id, 'paid', jsonb_build_object('order_id', p_ref));
    RETURN 'ok';
  END IF;

  -- Alguma peça já é de outra pessoa: estorno do pedido inteiro (D11).
  PERFORM public.order_transition(p_ref, 'refund_pending', 'system', NULL);
  PERFORM public.enqueue('mp_refund', 'refund:' || p_provider_ref,
                         jsonb_build_object('payment_id', p_provider_ref, 'order_id', p_ref, 'amount', p_amount));
  PERFORM public.notify_user(o.user_id, 'refund_pending', jsonb_build_object('order_id', p_ref));
  RETURN 'paid_after_cancel';
END $$;


-- ============================================================================
-- 6. Gateway (mesma assinatura; Edge Functions atuais seguem iguais)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.gateway_attach(p_kind text, p_ref uuid, p_provider_ref text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  s public.shop_settings := public.settings();
  e timestamptz;
BEGIN
  IF p_kind = 'sale' THEN
    UPDATE public.sales SET provider_ref = p_provider_ref
     WHERE order_id = p_ref AND payment_status = 'pending';
  ELSIF p_kind = 'donation' THEN
    UPDATE public.donations SET provider_ref = p_provider_ref
     WHERE id = p_ref AND payment_status = 'pending';
  ELSE
    RAISE EXCEPTION 'Tipo inválido' USING ERRCODE = '22023';
  END IF;

  PERFORM public.ensure_order(p_kind, p_ref);
  -- O prazo do pedido passa a ser o do Mercado Pago (Pix, Checkout Pro ou cartão).
  UPDATE public.orders
     SET provider = 'mercadopago',
         provider_preference_id = CASE WHEN p_provider_ref LIKE 'pref:%' THEN substr(p_provider_ref, 6)
                                       ELSE provider_preference_id END,
         provider_payment_id    = CASE WHEN p_provider_ref NOT LIKE 'pref:%' THEN p_provider_ref
                                       ELSE provider_payment_id END,
         expires_at = now() + CASE WHEN p_provider_ref LIKE 'pref:%' THEN s.ttl_pro
                                   WHEN payment_method = 'Pix'       THEN s.ttl_pix
                                   ELSE s.ttl_card_review END,
         updated_at = now()
   WHERE id = p_ref AND status = 'awaiting_payment'
  RETURNING expires_at INTO e;

  IF e IS NOT NULL AND p_kind = 'sale' THEN
    PERFORM set_config('app.liberando_peca', 'on', true);
    UPDATE public.reservations SET expires_at = e WHERE order_id = p_ref AND status = 'active';
    UPDATE public.products SET state_until = e
     WHERE id IN (SELECT product_id FROM public.reservations WHERE order_id = p_ref AND status = 'active');
  END IF;
END $$;

-- Checkout Pro: boleto emitido / Pix gerado / cartão em análise.
CREATE OR REPLACE FUNCTION public.gateway_hold(p_kind text, p_ref uuid, p_until timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE e timestamptz;
BEGIN
  IF p_kind = 'sale' THEN
    UPDATE public.sales SET provider_hold_until = greatest(provider_hold_until, p_until)
     WHERE order_id = p_ref AND payment_status = 'pending' AND provider_ref LIKE 'pref:%';
  ELSIF p_kind = 'donation' THEN
    UPDATE public.donations SET provider_hold_until = greatest(provider_hold_until, p_until)
     WHERE id = p_ref AND payment_status = 'pending' AND provider_ref LIKE 'pref:%';
  ELSE
    RETURN;
  END IF;
  IF NOT FOUND THEN RETURN; END IF;

  PERFORM public.ensure_order(p_kind, p_ref);
  IF EXISTS (SELECT 1 FROM public.orders WHERE id = p_ref AND status = 'awaiting_payment') THEN
    PERFORM public.order_transition(p_ref, 'in_review', 'mercadopago', NULL,
                                    jsonb_build_object('until', p_until));
  END IF;
  UPDATE public.orders SET expires_at = greatest(expires_at, p_until), updated_at = now()
   WHERE id = p_ref AND status = 'in_review'
  RETURNING expires_at INTO e;

  IF e IS NOT NULL AND p_kind = 'sale' THEN
    PERFORM set_config('app.liberando_peca', 'on', true);
    UPDATE public.reservations SET phase = 'in_review', expires_at = e
     WHERE order_id = p_ref AND status = 'active';
    UPDATE public.products SET state_until = e
     WHERE id IN (SELECT product_id FROM public.reservations WHERE order_id = p_ref AND status = 'active');
  END IF;
END $$;

-- Mesma lógica e mesmos códigos de retorno de antes, com duas novidades:
-- trava o pedido ANTES de ler (webhook × expiração não se atropelam) e
-- pagamento tardio vai para handle_late_payment em vez de só logar.
CREATE OR REPLACE FUNCTION public.gateway_settle(
  p_kind text, p_ref uuid, p_provider_ref text, p_status public.payment_status, p_amount numeric
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  cur_ref    text;
  cur_status public.payment_status;
  expected   numeric;
BEGIN
  IF p_status = 'pending' THEN RAISE EXCEPTION 'Status inválido' USING ERRCODE = '22023'; END IF;
  IF p_kind NOT IN ('sale', 'donation') THEN RETURN 'unknown'; END IF;

  PERFORM public.ensure_order(p_kind, p_ref);
  PERFORM 1 FROM public.orders WHERE id = p_ref FOR UPDATE;

  IF p_kind = 'sale' THEN
    SELECT max(provider_ref), (array_agg(payment_status))[1], sum(amount)
      INTO cur_ref, cur_status, expected
      FROM public.sales WHERE order_id = p_ref;
  ELSE
    SELECT provider_ref, payment_status, amount INTO cur_ref, cur_status, expected
      FROM public.donations WHERE id = p_ref;
  END IF;
  IF cur_status IS NULL THEN RETURN 'unknown'; END IF;

  -- Checkout Pro: vale qualquer pagamento com esta external_reference; recusa
  -- não cancela (dá para tentar outro cartão na mesma página).
  IF cur_ref LIKE 'pref:%' AND cur_status = 'pending' THEN
    IF p_status = 'cancelled' THEN RETURN 'ignored'; END IF;
    IF round(p_amount, 2) <> round(expected, 2) THEN RETURN 'amount_mismatch'; END IF;
    IF p_kind = 'sale' THEN
      UPDATE public.sales SET provider_ref = p_provider_ref WHERE order_id = p_ref;
      PERFORM public.settle_order(p_ref, 'paid', NULL);
    ELSE
      UPDATE public.donations SET provider_ref = p_provider_ref WHERE id = p_ref;
      PERFORM public.settle_donation(p_ref, 'paid', NULL);
    END IF;
    RETURN 'ok';
  END IF;
  IF cur_ref LIKE 'pref:%' THEN
    IF cur_status = 'cancelled' AND p_status = 'paid' THEN
      RETURN public.handle_late_payment(p_kind, p_ref, p_provider_ref, p_amount);
    END IF;
    RETURN 'already';
  END IF;

  -- Órfão (cobrou, mas não gravou o id): adota este pagamento.
  IF cur_ref IS NULL AND p_provider_ref IS NOT NULL AND cur_status = 'pending' THEN
    IF p_kind = 'sale' THEN
      UPDATE public.sales SET provider_ref = p_provider_ref
       WHERE order_id = p_ref AND payment_status = 'pending' AND provider_ref IS NULL;
    ELSE
      UPDATE public.donations SET provider_ref = p_provider_ref
       WHERE id = p_ref AND payment_status = 'pending' AND provider_ref IS NULL;
    END IF;
    cur_ref := p_provider_ref;
  END IF;

  IF cur_ref IS DISTINCT FROM p_provider_ref THEN RETURN 'ref_mismatch'; END IF;

  IF cur_status <> 'pending' THEN
    IF cur_status = 'cancelled' AND p_status = 'paid' THEN
      RETURN public.handle_late_payment(p_kind, p_ref, p_provider_ref, p_amount);
    END IF;
    RETURN 'already';
  END IF;

  IF p_status = 'paid' AND round(p_amount, 2) <> round(expected, 2) THEN RETURN 'amount_mismatch'; END IF;

  IF p_kind = 'sale' THEN
    PERFORM public.settle_order(p_ref, p_status, NULL);
  ELSE
    PERFORM public.settle_donation(p_ref, p_status, NULL);
  END IF;
  RETURN 'ok';
END $$;


-- ============================================================================
-- 7. Expiração
-- ============================================================================
-- p_products restringe a varredura a pedidos/ofertas dessas peças (expiração
-- preguiçosa, usada pelo checkout). NULL = varre tudo (cron).
CREATE OR REPLACE FUNCTION public.expire_due(p_max int DEFAULT 200, p_products uuid[] DEFAULT NULL)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE r record; n int := 0;
BEGIN
  PERFORM set_config('app.liberando_peca', 'on', true);

  -- Pedidos vencidos.
  FOR r IN SELECT o.id, o.kind FROM public.orders o
            WHERE o.status IN ('awaiting_payment', 'in_review')
              AND o.expires_at < now()
              AND (p_products IS NULL OR o.id IN (SELECT order_id FROM public.reservations
                                                   WHERE product_id = ANY(p_products) AND status = 'active'))
            ORDER BY o.expires_at LIMIT p_max
            FOR UPDATE SKIP LOCKED LOOP
    BEGIN
      PERFORM set_config('app.motivo', 'prazo', true);
      IF r.kind = 'sale' THEN
        PERFORM public.settle_order(r.id, 'cancelled', NULL);
      ELSE
        PERFORM public.settle_donation(r.id, 'cancelled', NULL);
      END IF;
      PERFORM set_config('app.motivo', '', true);
      n := n + 1;
    EXCEPTION WHEN OTHERS THEN
      PERFORM set_config('app.motivo', '', true);
      RAISE WARNING 'expire_due: pedido % não expirou: %', r.id, SQLERRM;
    END;
  END LOOP;

  -- Reservas sem pedido (oferta da fila, checkout ainda sem cobrança).
  FOR r IN SELECT id, product_id, user_id, phase FROM public.reservations
            WHERE status = 'active' AND order_id IS NULL AND expires_at < now()
              AND (p_products IS NULL OR product_id = ANY(p_products))
            ORDER BY expires_at LIMIT p_max
            FOR UPDATE SKIP LOCKED LOOP
    UPDATE public.reservations SET status = 'expired', ended_at = now() WHERE id = r.id;
    IF r.phase = 'offer' THEN
      UPDATE public.waitlist SET status = 'expired', ended_at = now()
       WHERE product_id = r.product_id AND user_id = r.user_id AND status = 'offered';
    END IF;
    PERFORM public.log_event('system', NULL, 'reservation', r.id, 'expired', r.phase::text, 'expired');
    PERFORM public.release_product(r.product_id, 'expired');
    n := n + 1;
  END LOOP;

  RETURN n;
END $$;

-- Nome antigo, chamado pelo pg_cron: agora é a varredura completa.
CREATE OR REPLACE FUNCTION public.cancel_stale_pix()
RETURNS int LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT public.expire_due(200, NULL);
$$;


-- ============================================================================
-- 8. checkout() e donate() — mesma assinatura, modelo novo
-- ============================================================================
CREATE OR REPLACE FUNCTION public.checkout(product_ids uuid[], payment public.payment_method)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  uid   uuid := auth.uid();
  oid   uuid := gen_random_uuid();
  s     public.shop_settings := public.settings();
  ids   uuid[] := '{}';
  total numeric := 0;
  r     record;
  wanted int;
  e     timestamptz;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  SELECT count(DISTINCT x) INTO wanted FROM unnest(product_ids) x;
  IF product_ids IS NULL OR wanted = 0 THEN
    RAISE EXCEPTION 'Carrinho inválido' USING ERRCODE = '22023';
  END IF;
  IF wanted > s.max_items_per_order THEN
    RAISE EXCEPTION 'Máximo de % peças por pedido', s.max_items_per_order USING ERRCODE = 'P0001';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.addresses WHERE user_id = uid) THEN
    RAISE EXCEPTION 'Endereço de entrega obrigatório' USING ERRCODE = '23514';
  END IF;

  -- Anti-abuso (D3): quem deixa reservas vencerem demais espera um pouco.
  IF (SELECT count(*) FROM public.reservations
       WHERE user_id = uid AND status = 'expired' AND phase <> 'offer'
         AND ended_at > now() - s.cooldown_window) >= s.cooldown_expirations
     AND (SELECT max(ended_at) FROM public.reservations
           WHERE user_id = uid AND status = 'expired' AND phase <> 'offer') > now() - s.cooldown_for THEN
    RAISE EXCEPTION 'Muitas reservas expiraram sem pagamento. Tente de novo mais tarde.' USING ERRCODE = 'P0001';
  END IF;
  IF (SELECT count(*) FROM public.reservations WHERE user_id = uid AND status = 'active') + wanted
     > s.max_active_reservations THEN
    RAISE EXCEPTION 'Você já tem muitas peças reservadas. Conclua ou cancele um pagamento antes.' USING ERRCODE = 'P0001';
  END IF;

  -- Expiração preguiçosa: reserva vencida nessas peças não barra ninguém.
  PERFORM public.expire_due(50, product_ids);

  PERFORM set_config('app.liberando_peca', 'on', true);
  FOR r IN SELECT id, price FROM public.products
            WHERE id = ANY(product_ids) AND state = 'available'
            FOR UPDATE SKIP LOCKED LOOP
    ids := ids || r.id;
    total := total + r.price;
  END LOOP;
  IF cardinality(ids) <> wanted THEN
    -- NÃO usar ERRCODE 40001/40P01: o PostgREST retentaria para sempre.
    RAISE EXCEPTION 'Uma ou mais peças não estão mais disponíveis' USING ERRCODE = 'P0001';
  END IF;

  -- Sem gateway vinculado o pedido é "manual" (Pix estático, o admin decide).
  -- A Edge Function troca para mercadopago e põe o prazo no gateway_attach.
  e := CASE WHEN payment = 'Pix' THEN NULL ELSE now() + s.ttl_card_review END;
  INSERT INTO public.orders (id, kind, user_id, status, payment_method, amount, provider, expires_at)
  VALUES (oid, 'sale', uid, 'awaiting_payment', payment, total, 'manual', e);

  UPDATE public.products SET state = 'held', state_until = e WHERE id = ANY(ids);
  INSERT INTO public.sales (order_id, product_id, buyer_id, amount, payment, payment_status)
  SELECT oid, p.id, uid, p.price, payment, 'pending' FROM public.products p WHERE p.id = ANY(ids);
  INSERT INTO public.reservations (product_id, user_id, order_id, status, phase, source, expires_at)
  SELECT x, uid, oid, 'active', 'awaiting_payment', 'checkout', coalesce(e, 'infinity') FROM unnest(ids) x;
  DELETE FROM public.waitlist WHERE user_id = uid AND product_id = ANY(ids) AND status = 'waiting';

  PERFORM public.log_event('user', uid, 'order', oid, 'created', NULL, 'awaiting_payment',
                           jsonb_build_object('products', to_jsonb(ids), 'payment', payment, 'amount', total));
  RETURN oid;
END $$;

CREATE OR REPLACE FUNCTION public.donate(amount numeric, payment public.payment_method, anonymous boolean DEFAULT false)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE uid uuid := auth.uid(); did uuid; dname text; s public.shop_settings := public.settings();
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  IF amount IS NULL OR amount <= 0 OR amount > 100000 THEN RAISE EXCEPTION 'Valor inválido' USING ERRCODE = '22023'; END IF;
  SELECT name INTO dname FROM public.profiles WHERE id = uid;
  INSERT INTO public.donations (donor_id, donor_name, amount, payment, payment_status)
  VALUES (CASE WHEN anonymous THEN NULL ELSE uid END,
          CASE WHEN anonymous THEN 'Anônimo' ELSE dname END,
          round(amount, 2), payment, 'pending'::public.payment_status)
  RETURNING id INTO did;

  -- O pedido guarda o dono mesmo na doação anônima (corrige o problema 21);
  -- o nome continua anônimo para o painel.
  INSERT INTO public.orders (id, kind, user_id, anonymous, status, payment_method, amount, provider, expires_at)
  VALUES (did, 'donation', uid, anonymous, 'awaiting_payment', payment, round(amount, 2), 'manual',
          CASE WHEN payment = 'Pix' THEN NULL ELSE now() + s.ttl_card_review END);
  PERFORM public.log_event('user', uid, 'order', did, 'created', NULL, 'awaiting_payment',
                           jsonb_build_object('kind', 'donation', 'amount', amount));
  RETURN did;
END $$;


-- ============================================================================
-- 9. Permissões
-- ============================================================================
-- Internas: ninguém da API pública executa.
REVOKE ALL ON FUNCTION public.log_event(text, uuid, text, uuid, text, text, text, jsonb) FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.notify_user(uuid, text, jsonb)                              FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.enqueue(text, text, jsonb)                                  FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.settings()                                                  FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.ensure_order(text, uuid)                                    FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.order_transition(uuid, public.order_status, text, uuid, jsonb) FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.product_sold(uuid, uuid)                                    FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.release_product(uuid, text)                                 FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.handle_late_payment(text, uuid, text, numeric)              FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.expire_due(int, uuid[])                                     FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.settle_order(uuid, public.payment_status, uuid)             FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.settle_donation(uuid, public.payment_status, uuid)          FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.gateway_attach(text, uuid, text)                            FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.gateway_hold(text, uuid, timestamptz)                       FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.gateway_settle(text, uuid, text, public.payment_status, numeric) FROM anon, authenticated, public;
REVOKE ALL ON FUNCTION public.cancel_stale_pix()                                          FROM anon, authenticated, public;

GRANT EXECUTE ON FUNCTION public.expire_due(int, uuid[])                                     TO service_role;
GRANT EXECUTE ON FUNCTION public.handle_late_payment(text, uuid, text, numeric)              TO service_role;
GRANT EXECUTE ON FUNCTION public.gateway_attach(text, uuid, text)                            TO service_role;
GRANT EXECUTE ON FUNCTION public.gateway_hold(text, uuid, timestamptz)                       TO service_role;
GRANT EXECUTE ON FUNCTION public.gateway_settle(text, uuid, text, public.payment_status, numeric) TO service_role;
GRANT EXECUTE ON FUNCTION public.gateway_amount(text, uuid)                                  TO service_role;
GRANT EXECUTE ON FUNCTION public.cancel_stale_pix()                                          TO service_role;

-- Públicas (mesmos grants de antes).
GRANT EXECUTE ON FUNCTION public.checkout(uuid[], public.payment_method)            TO authenticated;
GRANT EXECUTE ON FUNCTION public.donate(numeric, public.payment_method, boolean)    TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_order_status(uuid, public.payment_status)      TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_donation_status(uuid, public.payment_status)   TO authenticated;

COMMIT;


-- ============================================================================
-- 10. Agendamento: a cada 30 s; se o pg_cron for antigo, a cada 1 min
-- ============================================================================
-- Fora da transação de propósito: se o pg_cron faltar, o resto já valeu.
DO $$
BEGIN
  BEGIN
    PERFORM cron.schedule('bazar-cancela-pix-vencido', '30 seconds', 'SELECT public.cancel_stale_pix()');
    RAISE NOTICE 'Expiração agendada a cada 30 segundos.';
  EXCEPTION WHEN OTHERS THEN
    PERFORM cron.schedule('bazar-cancela-pix-vencido', '* * * * *', 'SELECT public.cancel_stale_pix()');
    RAISE NOTICE 'pg_cron sem suporte a segundos (%): expiração a cada 1 minuto.', SQLERRM;
  END;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'pg_cron indisponível (%). Ative em Database → Extensions e rode este bloco de novo.', SQLERRM;
END $$;


-- ============================================================================
-- 11. Verificação (só leitura) — me mande o resultado
-- ============================================================================
-- (a) Todo pedido antigo ganhou linha em orders: as duas colunas devem bater.
SELECT (SELECT count(DISTINCT order_id) FROM public.sales) AS pedidos_venda,
       (SELECT count(*) FROM public.orders WHERE kind = 'sale') AS orders_venda,
       (SELECT count(*) FROM public.donations) AS doacoes,
       (SELECT count(*) FROM public.orders WHERE kind = 'donation') AS orders_doacao;

-- (b) Estado novo × antigo: deve voltar 0 linhas.
SELECT id, name, state, status, reserved FROM public.products
 WHERE status <> CASE WHEN state = 'available' THEN 'available' ELSE 'sold' END::public.product_status
    OR reserved <> (state = 'held');

-- (c) Toda peça "held" tem exatamente uma reserva ativa: deve voltar 0 linhas.
SELECT p.id, p.name, count(r.id) AS reservas_ativas
  FROM public.products p LEFT JOIN public.reservations r ON r.product_id = p.id AND r.status = 'active'
 WHERE p.state = 'held' GROUP BY p.id, p.name HAVING count(r.id) <> 1;

-- (d) Resumo por estado.
SELECT state, count(*) FROM public.products GROUP BY state ORDER BY 1;
SELECT kind, status, count(*) FROM public.orders GROUP BY kind, status ORDER BY 1, 2;

-- (e) Agendamento.
SELECT jobname, schedule FROM cron.job WHERE jobname = 'bazar-cancela-pix-vencido';
