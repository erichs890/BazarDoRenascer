-- ============================================================================
-- Zerar compras (e, opcionalmente, doações) de TESTE.
-- ============================================================================
-- Modelo novo (depois da 020-nucleo.sql): apaga pedidos, reservas, filas e
-- carrinhos, e devolve as peças à vitrine.
--
-- APAGA DE VEZ — não tem lixeira. Use só antes de abrir o bazar de verdade.
-- Rode no SQL Editor do Supabase, UM bloco de cada vez.
-- ============================================================================

-- 1. CONFERIR antes: o que vai ser apagado ---------------------------------
SELECT o.id, o.kind, o.status, o.payment_method, o.amount, o.created_at, u.email
  FROM public.orders o LEFT JOIN auth.users u ON u.id = o.user_id
 ORDER BY o.created_at;


-- 2. ZERAR TODAS as vendas -------------------------------------------------
BEGIN;
SELECT set_config('app.liberando_peca', 'on', true);  -- libera as travas de peça só nesta transação

DELETE FROM public.reservations;
DELETE FROM public.waitlist;
DELETE FROM public.cart_items;
DELETE FROM public.sales;
DELETE FROM public.outbox WHERE payload ? 'order_id'
   AND (payload->>'order_id')::uuid IN (SELECT id FROM public.orders WHERE kind = 'sale');
DELETE FROM public.orders WHERE kind = 'sale';
UPDATE public.products SET state = 'available', state_until = NULL, waitlist_size = 0
 WHERE state <> 'available';
COMMIT;


-- 3. (OPCIONAL) Zerar as doações de teste ----------------------------------
-- BEGIN;
-- DELETE FROM public.donations;
-- DELETE FROM public.orders WHERE kind = 'donation';
-- COMMIT;


-- 4. (OPCIONAL) Limpar avisos e eventos de teste ----------------------------
-- DELETE FROM public.notifications;
-- DELETE FROM public.events;
