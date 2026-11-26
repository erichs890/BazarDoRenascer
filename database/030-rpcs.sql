-- ============================================================================
-- 030 — Funções de carrinho, fila, oferta, desistência, admin e worker (ETAPA 3)
-- ============================================================================
-- Desenho: docs/design/carrinho-reservas-fila.md (seções 6, 7, 9 e 11).
--
-- PURAMENTE ADITIVA para o app atual: cria funções novas e estende o
-- checkout() (mesma assinatura) para aceitar peças que já estão reservadas
-- para a própria pessoa (oferta da fila aceita, ou troca de forma de
-- pagamento). Nada que funciona hoje muda de comportamento.
--
-- Pré-requisito: 020-nucleo.sql. Seguro rodar mais de uma vez.
-- Para desfazer: 030-rpcs-rollback.sql.
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. Carrinho no servidor (só intenção — D1)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.cart_add(p_product uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE uid uuid := auth.uid(); s public.shop_settings := public.settings(); st public.product_state;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  SELECT state INTO st FROM public.products WHERE id = p_product;
  IF st IS NULL OR st IN ('sold', 'withdrawn') THEN
    RAISE EXCEPTION 'Esta peça não está mais à venda' USING ERRCODE = 'P0001';
  END IF;
  IF EXISTS (SELECT 1 FROM public.cart_items WHERE user_id = uid AND product_id = p_product) THEN RETURN; END IF;
  IF (SELECT count(*) FROM public.cart_items WHERE user_id = uid) >= s.max_cart_items THEN
    RAISE EXCEPTION 'Seu carrinho está cheio (máximo de % peças)', s.max_cart_items USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO public.cart_items (user_id, product_id) VALUES (uid, p_product) ON CONFLICT DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION public.cart_remove(p_product uuid)
RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  DELETE FROM public.cart_items WHERE user_id = auth.uid() AND product_id = p_product;
$$;

-- Carrinho do visitante → servidor, ao fazer login. Idempotente.
-- Devolve {"added": [...], "skipped": [{"id": ..., "reason": "sold|missing|limit"}]}.
CREATE OR REPLACE FUNCTION public.cart_merge(p_products uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  uid uuid := auth.uid();
  s public.shop_settings := public.settings();
  x uuid;
  st public.product_state;
  added jsonb := '[]';
  skipped jsonb := '[]';
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  FOR x IN SELECT DISTINCT unnest(coalesce(p_products, '{}')) LOOP
    SELECT state INTO st FROM public.products WHERE id = x;
    IF st IS NULL THEN
      skipped := skipped || jsonb_build_object('id', x, 'reason', 'missing');
    ELSIF st IN ('sold', 'withdrawn') THEN
      skipped := skipped || jsonb_build_object('id', x, 'reason', 'sold');
    ELSIF EXISTS (SELECT 1 FROM public.cart_items WHERE user_id = uid AND product_id = x) THEN
      added := added || to_jsonb(x);
    ELSIF (SELECT count(*) FROM public.cart_items WHERE user_id = uid) >= s.max_cart_items THEN
      skipped := skipped || jsonb_build_object('id', x, 'reason', 'limit');
    ELSE
      INSERT INTO public.cart_items (user_id, product_id) VALUES (uid, x) ON CONFLICT DO NOTHING;
      added := added || to_jsonb(x);
    END IF;
  END LOOP;
  RETURN jsonb_build_object('added', added, 'skipped', skipped);
END $$;


-- ============================================================================
-- 2. Fila de espera
-- ============================================================================
-- Posição de uma pessoa na fila de uma peça (1 = próxima). NULL = fora da fila.
CREATE OR REPLACE FUNCTION public.waitlist_position(p_product uuid, p_user uuid)
RETURNS int LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT pos::int FROM (
    SELECT user_id, row_number() OVER (ORDER BY joined_at, id) AS pos
      FROM public.waitlist WHERE product_id = p_product AND status = 'waiting'
  ) t WHERE user_id = p_user;
$$;

CREATE OR REPLACE FUNCTION public.refresh_waitlist_size(p_product uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
  PERFORM set_config('app.liberando_peca', 'on', true);
  UPDATE public.products
     SET waitlist_size = (SELECT count(*) FROM public.waitlist WHERE product_id = p_product AND status = 'waiting')
   WHERE id = p_product;
END $$;

-- Entra na fila de uma peça reservada por outra pessoa. Devolve a posição.
CREATE OR REPLACE FUNCTION public.waitlist_join(p_product uuid)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  uid uuid := auth.uid();
  s public.shop_settings := public.settings();
  st public.product_state;
  owner uuid;
  pos int;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  PERFORM public.expire_due(20, ARRAY[p_product]);

  SELECT state INTO st FROM public.products WHERE id = p_product FOR UPDATE;
  IF st IS NULL OR st IN ('sold', 'withdrawn') THEN
    RAISE EXCEPTION 'Esta peça não está mais à venda' USING ERRCODE = 'P0001';
  END IF;
  IF st = 'available' THEN
    RAISE EXCEPTION 'Esta peça está disponível: dá para comprar agora' USING ERRCODE = 'P0001';
  END IF;
  SELECT user_id INTO owner FROM public.reservations WHERE product_id = p_product AND status = 'active';
  IF owner = uid THEN
    RAISE EXCEPTION 'Esta peça já está reservada para você' USING ERRCODE = 'P0001';
  END IF;

  pos := public.waitlist_position(p_product, uid);
  IF pos IS NOT NULL THEN RETURN pos; END IF;   -- já estava na fila
  IF (SELECT count(*) FROM public.waitlist WHERE product_id = p_product AND status = 'waiting') >= s.max_waitlist THEN
    RAISE EXCEPTION 'A fila desta peça está cheia' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.waitlist (product_id, user_id) VALUES (p_product, uid);
  PERFORM public.refresh_waitlist_size(p_product);
  PERFORM public.log_event('user', uid, 'waitlist', p_product, 'joined', NULL, 'waiting');
  RETURN public.waitlist_position(p_product, uid);
END $$;

CREATE OR REPLACE FUNCTION public.waitlist_leave(p_product uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE uid uuid := auth.uid();
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  -- Com oferta em mãos, sair da fila é recusar a oferta.
  IF EXISTS (SELECT 1 FROM public.waitlist WHERE product_id = p_product AND user_id = uid AND status = 'offered') THEN
    PERFORM public.decline_offer(p_product);
    RETURN;
  END IF;
  UPDATE public.waitlist SET status = 'left', ended_at = now()
   WHERE product_id = p_product AND user_id = uid AND status = 'waiting';
  IF FOUND THEN
    PERFORM public.refresh_waitlist_size(p_product);
    PERFORM public.log_event('user', uid, 'waitlist', p_product, 'left', 'waiting', 'left');
  END IF;
END $$;

-- "Minhas filas": posição e oferta de cada peça em que estou.
CREATE OR REPLACE FUNCTION public.my_waitlist()
RETURNS TABLE (product_id uuid, status public.waitlist_status, joined_at timestamptz,
               queue_position int, offer_expires_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT w.product_id, w.status, w.joined_at,
         CASE WHEN w.status = 'waiting' THEN public.waitlist_position(w.product_id, w.user_id) END,
         (SELECT r.expires_at FROM public.reservations r
           WHERE r.product_id = w.product_id AND r.user_id = w.user_id AND r.status = 'active' AND r.phase = 'offer')
    FROM public.waitlist w
   WHERE w.user_id = auth.uid() AND w.status IN ('waiting', 'offered')
   ORDER BY w.joined_at;
$$;


-- ============================================================================
-- 3. Oferta da fila
-- ============================================================================
-- Aceitar: a oferta vira reserva de checkout (prazo ttl_checkout) — a pessoa
-- tem esse tempo para escolher a forma de pagamento. Devolve o novo prazo.
CREATE OR REPLACE FUNCTION public.accept_offer(p_product uuid)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  uid uuid := auth.uid();
  s public.shop_settings := public.settings();
  res public.reservations%ROWTYPE;
  until timestamptz;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  PERFORM public.expire_due(20, ARRAY[p_product]);
  SELECT * INTO res FROM public.reservations
   WHERE product_id = p_product AND status = 'active' AND user_id = uid AND phase = 'offer' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Esta oferta não está mais disponível' USING ERRCODE = 'P0001'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.addresses WHERE user_id = uid) THEN
    RAISE EXCEPTION 'Endereço de entrega obrigatório' USING ERRCODE = '23514';
  END IF;

  until := now() + s.ttl_checkout;
  UPDATE public.reservations SET phase = 'checkout', source = 'waitlist', expires_at = until WHERE id = res.id;
  UPDATE public.waitlist SET status = 'accepted', ended_at = now()
   WHERE product_id = p_product AND user_id = uid AND status = 'offered';
  PERFORM set_config('app.liberando_peca', 'on', true);
  UPDATE public.products SET state_until = until WHERE id = p_product;
  -- Fica no carrinho para seguir o fluxo normal de compra.
  INSERT INTO public.cart_items (user_id, product_id) VALUES (uid, p_product) ON CONFLICT DO NOTHING;
  PERFORM public.log_event('user', uid, 'reservation', res.id, 'offer_accepted', 'offer', 'checkout');
  RETURN until;
END $$;

CREATE OR REPLACE FUNCTION public.decline_offer(p_product uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE uid uuid := auth.uid(); rid uuid;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  UPDATE public.reservations SET status = 'released', ended_at = now()
   WHERE product_id = p_product AND status = 'active' AND user_id = uid AND phase = 'offer'
  RETURNING id INTO rid;
  IF rid IS NULL THEN RETURN; END IF;
  UPDATE public.waitlist SET status = 'declined', ended_at = now()
   WHERE product_id = p_product AND user_id = uid AND status = 'offered';
  PERFORM public.log_event('user', uid, 'reservation', rid, 'offer_declined', 'offer', 'released');
  PERFORM public.release_product(p_product, 'declined');
END $$;


-- ============================================================================
-- 4. Desistir / trocar forma de pagamento
-- ============================================================================
-- p_keep = true: TROCAR forma de pagamento — o pedido é cancelado, mas as peças
-- continuam reservadas para a pessoa (fase checkout, ttl_checkout) e o
-- checkout() aceita usá-las de novo. p_keep = false: desistir de vez (as peças
-- vão para a fila ou para a vitrine).
-- Pedido em análise (boleto emitido, cartão em análise) não pode ser
-- cancelado pela pessoa: o dinheiro pode estar a caminho.
CREATE OR REPLACE FUNCTION public.cancel_my_order(p_order uuid, p_keep boolean DEFAULT false)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  uid uuid := auth.uid();
  s public.shop_settings := public.settings();
  o public.orders%ROWTYPE;
  r record;
  until timestamptz := now() + s.ttl_checkout;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  SELECT * INTO o FROM public.orders WHERE id = p_order AND user_id = uid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pedido não encontrado' USING ERRCODE = 'P0001'; END IF;
  IF o.status = 'in_review' THEN
    RAISE EXCEPTION 'Este pagamento já está em andamento e não pode ser cancelado' USING ERRCODE = 'P0001';
  END IF;
  IF o.status <> 'awaiting_payment' THEN
    RAISE EXCEPTION 'Pedido não encontrado ou já resolvido' USING ERRCODE = 'P0001';
  END IF;

  PERFORM set_config('app.liberando_peca', 'on', true);
  PERFORM public.order_transition(p_order, 'cancelled', 'user', uid, jsonb_build_object('keep', p_keep));
  UPDATE public.orders SET expires_at = NULL, updated_at = now() WHERE id = p_order;

  -- Cobrança já emitida (Pix): cancela no Mercado Pago para ninguém pagar à toa.
  IF o.provider_payment_id IS NOT NULL THEN
    PERFORM public.enqueue('mp_cancel_payment', 'cancel:' || o.provider_payment_id,
                           jsonb_build_object('payment_id', o.provider_payment_id, 'order_id', p_order));
  END IF;

  IF o.kind = 'donation' THEN
    UPDATE public.donations SET payment_status = 'cancelled', confirmed_at = now(), confirmed_by = uid
     WHERE id = p_order AND payment_status = 'pending';
    RETURN;
  END IF;

  UPDATE public.sales SET payment_status = 'cancelled', confirmed_at = now(), confirmed_by = uid
   WHERE order_id = p_order AND payment_status = 'pending';

  IF p_keep THEN
    UPDATE public.reservations SET order_id = NULL, phase = 'checkout', expires_at = until
     WHERE order_id = p_order AND status = 'active';
    UPDATE public.products SET state_until = until
     WHERE id IN (SELECT product_id FROM public.sales WHERE order_id = p_order);
  ELSE
    UPDATE public.reservations SET status = 'released', ended_at = now()
     WHERE order_id = p_order AND status = 'active';
    FOR r IN SELECT product_id FROM public.sales WHERE order_id = p_order LOOP
      PERFORM public.release_product(r.product_id, 'cancelled_by_user');
    END LOOP;
  END IF;
END $$;

-- Solta UMA peça reservada para mim (oferta, checkout ou pedido inteiro).
CREATE OR REPLACE FUNCTION public.release_my_reservation(p_product uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE uid uuid := auth.uid(); res public.reservations%ROWTYPE;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Não autenticado' USING ERRCODE = '42501'; END IF;
  SELECT * INTO res FROM public.reservations
   WHERE product_id = p_product AND status = 'active' AND user_id = uid FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF res.phase = 'offer' THEN
    PERFORM public.decline_offer(p_product);
  ELSIF res.order_id IS NOT NULL THEN
    PERFORM public.cancel_my_order(res.order_id, false);
  ELSE
    UPDATE public.reservations SET status = 'released', ended_at = now() WHERE id = res.id;
    PERFORM public.log_event('user', uid, 'reservation', res.id, 'released', res.phase::text, 'released');
    PERFORM public.release_product(p_product, 'released_by_user');
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.mark_notifications_read(p_ids bigint[])
RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  UPDATE public.notifications SET read_at = now()
   WHERE user_id = auth.uid() AND read_at IS NULL AND (p_ids IS NULL OR id = ANY(p_ids));
$$;


-- ============================================================================
-- 5. checkout(): aceita também peças reservadas para a própria pessoa
-- ============================================================================
-- (oferta da fila aceita, ou peças mantidas ao trocar a forma de pagamento)
CREATE OR REPLACE FUNCTION public.checkout(product_ids uuid[], payment public.payment_method)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE
  uid    uuid := auth.uid();
  oid    uuid := gen_random_uuid();
  s      public.shop_settings := public.settings();
  ids    uuid[] := '{}';
  mine   uuid[] := '{}';
  total  numeric := 0;
  r      record;
  wanted int;
  e      timestamptz;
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

  PERFORM public.expire_due(50, product_ids);

  -- Peças já reservadas para mim, sem pedido (oferta aceita / troca de pagamento).
  SELECT coalesce(array_agg(product_id), '{}') INTO mine FROM public.reservations
   WHERE user_id = uid AND status = 'active' AND order_id IS NULL AND phase = 'checkout'
     AND product_id = ANY(product_ids);

  IF (SELECT count(*) FROM public.reservations
       WHERE user_id = uid AND status = 'expired' AND phase <> 'offer'
         AND ended_at > now() - s.cooldown_window) >= s.cooldown_expirations
     AND (SELECT max(ended_at) FROM public.reservations
           WHERE user_id = uid AND status = 'expired' AND phase <> 'offer') > now() - s.cooldown_for THEN
    RAISE EXCEPTION 'Muitas reservas expiraram sem pagamento. Tente de novo mais tarde.' USING ERRCODE = 'P0001';
  END IF;
  IF (SELECT count(*) FROM public.reservations
       WHERE user_id = uid AND status = 'active' AND NOT (product_id = ANY(mine)))
     + wanted - cardinality(mine) > s.max_active_reservations THEN
    RAISE EXCEPTION 'Você já tem muitas peças reservadas. Conclua ou cancele um pagamento antes.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM set_config('app.liberando_peca', 'on', true);
  FOR r IN SELECT id, price FROM public.products
            WHERE id = ANY(product_ids)
              AND (state = 'available' OR (state = 'held' AND id = ANY(mine)))
            FOR UPDATE SKIP LOCKED LOOP
    ids := ids || r.id;
    total := total + r.price;
  END LOOP;
  IF cardinality(ids) <> wanted THEN
    RAISE EXCEPTION 'Uma ou mais peças não estão mais disponíveis' USING ERRCODE = 'P0001';
  END IF;

  e := CASE WHEN payment = 'Pix' THEN NULL ELSE now() + s.ttl_card_review END;
  INSERT INTO public.orders (id, kind, user_id, status, payment_method, amount, provider, expires_at)
  VALUES (oid, 'sale', uid, 'awaiting_payment', payment, total, 'manual', e);

  UPDATE public.products SET state = 'held', state_until = e WHERE id = ANY(ids);
  INSERT INTO public.sales (order_id, product_id, buyer_id, amount, payment, payment_status)
  SELECT oid, p.id, uid, p.price, payment, 'pending' FROM public.products p WHERE p.id = ANY(ids);
  -- As minhas viram parte do pedido; as novas ganham reserva.
  UPDATE public.reservations SET order_id = oid, phase = 'awaiting_payment', expires_at = coalesce(e, 'infinity')
   WHERE user_id = uid AND status = 'active' AND order_id IS NULL AND product_id = ANY(mine);
  INSERT INTO public.reservations (product_id, user_id, order_id, status, phase, source, expires_at)
  SELECT x, uid, oid, 'active', 'awaiting_payment', 'checkout', coalesce(e, 'infinity')
    FROM unnest(ids) x WHERE NOT (x = ANY(mine));
  UPDATE public.waitlist SET status = 'cancelled', ended_at = now()
   WHERE user_id = uid AND product_id = ANY(ids) AND status = 'waiting';

  PERFORM public.log_event('user', uid, 'order', oid, 'created', NULL, 'awaiting_payment',
                           jsonb_build_object('products', to_jsonb(ids), 'payment', payment, 'amount', total));
  RETURN oid;
END $$;


-- ============================================================================
-- 6. Admin
-- ============================================================================
CREATE OR REPLACE FUNCTION public.require_admin()
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT public.is_admin() THEN RAISE EXCEPTION 'Apenas administradores' USING ERRCODE = '42501'; END IF;
  RETURN auth.uid();
END $$;

CREATE OR REPLACE FUNCTION public.admin_extend_reservation(p_reservation uuid, p_minutes int, p_reason text)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE adm uuid := public.require_admin(); res public.reservations%ROWTYPE; until timestamptz;
BEGIN
  IF p_minutes NOT BETWEEN 1 AND 7 * 24 * 60 THEN
    RAISE EXCEPTION 'Prazo inválido' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO res FROM public.reservations WHERE id = p_reservation AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Reserva não encontrada ou já encerrada' USING ERRCODE = 'P0001'; END IF;
  until := greatest(res.expires_at, now()) + make_interval(mins => p_minutes);
  IF until = 'infinity' THEN RETURN until; END IF;
  UPDATE public.reservations SET expires_at = until WHERE id = res.id;
  IF res.order_id IS NOT NULL THEN
    UPDATE public.orders SET expires_at = until, updated_at = now() WHERE id = res.order_id;
    UPDATE public.reservations SET expires_at = until WHERE order_id = res.order_id AND status = 'active';
  END IF;
  PERFORM set_config('app.liberando_peca', 'on', true);
  UPDATE public.products SET state_until = until
   WHERE id IN (SELECT product_id FROM public.reservations
                 WHERE status = 'active' AND (id = res.id OR (res.order_id IS NOT NULL AND order_id = res.order_id)));
  PERFORM public.log_event('admin', adm, 'reservation', res.id, 'extended', NULL, NULL,
                           jsonb_build_object('minutes', p_minutes, 'until', until, 'reason', p_reason));
  RETURN until;
END $$;

CREATE OR REPLACE FUNCTION public.admin_cancel_reservation(p_reservation uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE adm uuid := public.require_admin(); res public.reservations%ROWTYPE;
BEGIN
  IF coalesce(trim(p_reason), '') = '' THEN RAISE EXCEPTION 'Informe o motivo' USING ERRCODE = '22023'; END IF;
  SELECT * INTO res FROM public.reservations WHERE id = p_reservation AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Reserva não encontrada ou já encerrada' USING ERRCODE = 'P0001'; END IF;
  PERFORM public.log_event('admin', adm, 'reservation', res.id, 'admin_cancel', res.phase::text, 'cancelled',
                           jsonb_build_object('reason', p_reason));
  IF res.order_id IS NOT NULL THEN
    -- Mesmas regras do set_order_status (cartão em análise não se cancela na mão
    -- sem passar pelo Mercado Pago: o admin cancela lá e o webhook resolve).
    IF EXISTS (SELECT 1 FROM public.orders WHERE id = res.order_id AND status = 'in_review'
                 AND payment_method = 'Cartão de crédito' AND provider = 'mercadopago') THEN
      RAISE EXCEPTION 'Cartão em análise: cancele no Mercado Pago' USING ERRCODE = 'P0001';
    END IF;
    PERFORM public.settle_order(res.order_id, 'cancelled', adm);
  ELSE
    UPDATE public.reservations SET status = 'cancelled', ended_at = now() WHERE id = res.id;
    IF res.phase = 'offer' THEN
      UPDATE public.waitlist SET status = 'cancelled', ended_at = now()
       WHERE product_id = res.product_id AND user_id = res.user_id AND status = 'offered';
    END IF;
    PERFORM public.notify_user(res.user_id, 'reservation_cancelled', jsonb_build_object('product_id', res.product_id));
    PERFORM public.release_product(res.product_id, 'admin_cancel');
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.admin_remove_from_waitlist(p_waitlist uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE adm uuid := public.require_admin(); w public.waitlist%ROWTYPE;
BEGIN
  SELECT * INTO w FROM public.waitlist WHERE id = p_waitlist AND status = 'waiting' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pessoa não está mais na fila' USING ERRCODE = 'P0001'; END IF;
  UPDATE public.waitlist SET status = 'cancelled', ended_at = now() WHERE id = w.id;
  PERFORM public.refresh_waitlist_size(w.product_id);
  PERFORM public.log_event('admin', adm, 'waitlist', w.product_id, 'admin_removed', 'waiting', 'cancelled',
                           jsonb_build_object('user_id', w.user_id, 'reason', p_reason));
END $$;

-- Retira peça disponível da venda (doada para outro lugar, danificada — D8).
CREATE OR REPLACE FUNCTION public.admin_withdraw_product(p_product uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE adm uuid := public.require_admin(); st public.product_state;
BEGIN
  SELECT state INTO st FROM public.products WHERE id = p_product FOR UPDATE;
  IF st IS DISTINCT FROM 'available' THEN
    RAISE EXCEPTION 'Só peça disponível pode ser retirada' USING ERRCODE = 'P0001';
  END IF;
  PERFORM set_config('app.liberando_peca', 'on', true);
  UPDATE public.products SET state = 'withdrawn', state_until = NULL, waitlist_size = 0 WHERE id = p_product;
  DELETE FROM public.cart_items WHERE product_id = p_product;
  PERFORM public.log_event('admin', adm, 'product', p_product, 'withdrawn', 'available', 'withdrawn',
                           jsonb_build_object('reason', p_reason));
END $$;

CREATE OR REPLACE FUNCTION public.admin_retry_outbox(p_id bigint)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE adm uuid := public.require_admin();
BEGIN
  UPDATE public.outbox SET status = 'pending', next_attempt_at = now(), last_error = NULL
   WHERE id = p_id AND status = 'failed';
  IF NOT FOUND THEN RAISE EXCEPTION 'Tarefa não encontrada ou não falhou' USING ERRCODE = 'P0001'; END IF;
  PERFORM public.log_event('admin', adm, 'settings', '00000000-0000-0000-0000-000000000000', 'outbox_retry',
                           NULL, NULL, jsonb_build_object('outbox_id', p_id));
END $$;

-- Só os campos enviados mudam; os CHECKs da tabela barram valor absurdo.
CREATE OR REPLACE FUNCTION public.admin_update_settings(p jsonb)
RETURNS public.shop_settings LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE adm uuid := public.require_admin(); out public.shop_settings;
BEGIN
  UPDATE public.shop_settings SET
    ttl_offer               = coalesce((p->>'ttl_offer')::interval, ttl_offer),
    ttl_checkout            = coalesce((p->>'ttl_checkout')::interval, ttl_checkout),
    ttl_pix                 = coalesce((p->>'ttl_pix')::interval, ttl_pix),
    ttl_pro                 = coalesce((p->>'ttl_pro')::interval, ttl_pro),
    ttl_card_review         = coalesce((p->>'ttl_card_review')::interval, ttl_card_review),
    boleto_days             = coalesce((p->>'boleto_days')::int, boleto_days),
    boleto_grace            = coalesce((p->>'boleto_grace')::interval, boleto_grace),
    provider_margin         = coalesce((p->>'provider_margin')::interval, provider_margin),
    max_active_reservations = coalesce((p->>'max_active_reservations')::int, max_active_reservations),
    max_items_per_order     = coalesce((p->>'max_items_per_order')::int, max_items_per_order),
    max_cart_items          = coalesce((p->>'max_cart_items')::int, max_cart_items),
    max_waitlist            = coalesce((p->>'max_waitlist')::int, max_waitlist),
    cooldown_expirations    = coalesce((p->>'cooldown_expirations')::int, cooldown_expirations),
    cooldown_window         = coalesce((p->>'cooldown_window')::interval, cooldown_window),
    cooldown_for            = coalesce((p->>'cooldown_for')::interval, cooldown_for),
    updated_at = now(), updated_by = adm
  WHERE id
  RETURNING * INTO out;
  PERFORM public.log_event('admin', adm, 'settings', '00000000-0000-0000-0000-000000000000', 'updated',
                           NULL, NULL, p);
  RETURN out;
END $$;


-- ============================================================================
-- 7. Gateway e worker (só service_role)
-- ============================================================================
-- Guarda o necessário para RETOMAR o pagamento de qualquer aparelho.
CREATE OR REPLACE FUNCTION public.gateway_details(p_kind text, p_ref uuid, p_checkout_url text, p_pix_code text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
BEGIN
  PERFORM public.ensure_order(p_kind, p_ref);
  UPDATE public.orders
     SET checkout_url = coalesce(p_checkout_url, checkout_url),
         pix_code     = coalesce(p_pix_code, pix_code),
         updated_at   = now()
   WHERE id = p_ref;
END $$;

-- Prazos em segundos para as Edge Functions (o vencimento mandado ao Mercado
-- Pago sai daqui, já descontada a margem: o Mercado Pago vence ANTES de nós).
CREATE OR REPLACE FUNCTION public.gateway_ttls()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  SELECT jsonb_build_object(
    'pix',         extract(epoch FROM ttl_pix)::int,
    'pro',         extract(epoch FROM ttl_pro)::int,
    'card_review', extract(epoch FROM ttl_card_review)::int,
    'margin',      extract(epoch FROM provider_margin)::int,
    'boleto_days', boleto_days)
  FROM public.shop_settings WHERE id;
$$;

-- Pagamento transparente em análise (cartão in_process): segura até p_until.
CREATE OR REPLACE FUNCTION public.gateway_review(p_kind text, p_ref uuid, p_until timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE e timestamptz;
BEGIN
  PERFORM public.ensure_order(p_kind, p_ref);
  IF EXISTS (SELECT 1 FROM public.orders WHERE id = p_ref AND status = 'awaiting_payment') THEN
    PERFORM public.order_transition(p_ref, 'in_review', 'mercadopago', NULL, jsonb_build_object('until', p_until));
  END IF;
  UPDATE public.orders SET expires_at = greatest(coalesce(expires_at, p_until), p_until), updated_at = now()
   WHERE id = p_ref AND status = 'in_review'
  RETURNING expires_at INTO e;
  IF e IS NOT NULL AND p_kind = 'sale' THEN
    PERFORM set_config('app.liberando_peca', 'on', true);
    UPDATE public.reservations SET phase = 'in_review', expires_at = e WHERE order_id = p_ref AND status = 'active';
    UPDATE public.products SET state_until = e
     WHERE id IN (SELECT product_id FROM public.reservations WHERE order_id = p_ref AND status = 'active');
  END IF;
END $$;

-- Estorno / chargeback informado pelo Mercado Pago (corrige o problema 19).
-- A peça NÃO volta sozinha para a vitrine (D10): pode já ter sido entregue.
CREATE OR REPLACE FUNCTION public.gateway_refund(p_kind text, p_ref uuid, p_provider_ref text, p_status text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE o public.orders%ROWTYPE; target public.order_status;
BEGIN
  IF p_status NOT IN ('refunded', 'charged_back') THEN RAISE EXCEPTION 'Status inválido' USING ERRCODE = '22023'; END IF;
  PERFORM public.ensure_order(p_kind, p_ref);
  SELECT * INTO o FROM public.orders WHERE id = p_ref FOR UPDATE;
  IF NOT FOUND THEN RETURN 'unknown'; END IF;
  IF o.provider_payment_id IS DISTINCT FROM p_provider_ref THEN RETURN 'ref_mismatch'; END IF;
  target := p_status::public.order_status;
  IF o.status = target THEN RETURN 'already'; END IF;
  IF o.status NOT IN ('paid', 'refund_pending') THEN RETURN 'ignored'; END IF;
  IF o.status = 'refund_pending' AND target = 'charged_back' THEN target := 'refunded'; END IF;
  PERFORM public.order_transition(p_ref, target, 'mercadopago', NULL, jsonb_build_object('payment_id', p_provider_ref));
  PERFORM public.notify_user(o.user_id, target::text, jsonb_build_object('order_id', p_ref));
  RETURN 'ok';
END $$;

-- Worker: pega um lote de tarefas prontas (e as que ficaram presas em
-- "running" por mais de 10 min, se o worker caiu no meio).
CREATE OR REPLACE FUNCTION public.outbox_claim(p_max int DEFAULT 20)
RETURNS SETOF public.outbox LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
  UPDATE public.outbox o
     SET status = 'running', attempts = o.attempts + 1, next_attempt_at = now() + interval '10 minutes'
   WHERE o.id IN (SELECT id FROM public.outbox
                   WHERE (status = 'pending' AND next_attempt_at <= now())
                      OR (status = 'running' AND next_attempt_at <= now())
                   ORDER BY id LIMIT p_max FOR UPDATE SKIP LOCKED)
  RETURNING o.*;
$$;

-- Backoff: 30 s · 2 min · 10 min · 1 h · 6 h; depois da 6ª tentativa, falhou.
CREATE OR REPLACE FUNCTION public.outbox_done(p_id bigint, p_ok boolean, p_error text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp AS $$
DECLARE a int;
BEGIN
  IF p_ok THEN
    UPDATE public.outbox SET status = 'done', done_at = now(), last_error = NULL WHERE id = p_id;
    RETURN;
  END IF;
  SELECT attempts INTO a FROM public.outbox WHERE id = p_id;
  IF a >= 6 THEN
    UPDATE public.outbox SET status = 'failed', last_error = left(p_error, 2000) WHERE id = p_id;
  ELSE
    UPDATE public.outbox
       SET status = 'pending', last_error = left(p_error, 2000),
           next_attempt_at = now() + (ARRAY['30 seconds', '2 minutes', '10 minutes', '1 hour', '6 hours']::interval[])[greatest(a, 1)]
     WHERE id = p_id;
  END IF;
END $$;


-- ============================================================================
-- 8. Permissões
-- ============================================================================
-- Usuário logado.
REVOKE ALL ON FUNCTION public.cart_add(uuid), public.cart_remove(uuid), public.cart_merge(uuid[]),
                       public.waitlist_join(uuid), public.waitlist_leave(uuid), public.my_waitlist(),
                       public.accept_offer(uuid), public.decline_offer(uuid),
                       public.cancel_my_order(uuid, boolean), public.release_my_reservation(uuid),
                       public.mark_notifications_read(bigint[])
  FROM anon, public;
GRANT EXECUTE ON FUNCTION public.cart_add(uuid), public.cart_remove(uuid), public.cart_merge(uuid[]),
                          public.waitlist_join(uuid), public.waitlist_leave(uuid), public.my_waitlist(),
                          public.accept_offer(uuid), public.decline_offer(uuid),
                          public.cancel_my_order(uuid, boolean), public.release_my_reservation(uuid),
                          public.mark_notifications_read(bigint[])
  TO authenticated;

-- Admin (a função confere is_admin() por dentro).
REVOKE ALL ON FUNCTION public.admin_extend_reservation(uuid, int, text), public.admin_cancel_reservation(uuid, text),
                       public.admin_remove_from_waitlist(uuid, text), public.admin_withdraw_product(uuid, text),
                       public.admin_retry_outbox(bigint), public.admin_update_settings(jsonb)
  FROM anon, public;
GRANT EXECUTE ON FUNCTION public.admin_extend_reservation(uuid, int, text), public.admin_cancel_reservation(uuid, text),
                          public.admin_remove_from_waitlist(uuid, text), public.admin_withdraw_product(uuid, text),
                          public.admin_retry_outbox(bigint), public.admin_update_settings(jsonb)
  TO authenticated;

-- Internas.
REVOKE ALL ON FUNCTION public.waitlist_position(uuid, uuid), public.refresh_waitlist_size(uuid), public.require_admin()
  FROM anon, authenticated, public;

-- Só Edge Functions.
REVOKE ALL ON FUNCTION public.gateway_ttls(),
                       public.gateway_details(text, uuid, text, text), public.gateway_review(text, uuid, timestamptz),
                       public.gateway_refund(text, uuid, text, text), public.outbox_claim(int),
                       public.outbox_done(bigint, boolean, text)
  FROM anon, authenticated, public;
GRANT EXECUTE ON FUNCTION public.gateway_ttls(),
                          public.gateway_details(text, uuid, text, text), public.gateway_review(text, uuid, timestamptz),
                          public.gateway_refund(text, uuid, text, text), public.outbox_claim(int),
                          public.outbox_done(bigint, boolean, text)
  TO service_role;

-- checkout() recriado: reafirma o grant.
GRANT EXECUTE ON FUNCTION public.checkout(uuid[], public.payment_method) TO authenticated;

COMMIT;
