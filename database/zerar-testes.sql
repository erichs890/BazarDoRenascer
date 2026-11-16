-- ============================================================================
-- Zerar compras (e, opcionalmente, doações) de TESTE.
-- ============================================================================
-- APAGA DE VEZ — não tem lixeira. Use só antes de abrir o bazar de verdade,
-- ou filtre (passo 2b) para não levar vendas reais junto.
--
-- Rode no SQL Editor do Supabase, um passo de cada vez.
-- ============================================================================

-- 1. CONFERIR antes: o que vai ser apagado ---------------------------------
SELECT order_id, product_name, buyer_name, amount, payment, payment_status, date
  FROM public.sales_detail
 ORDER BY date;

SELECT id, donor_name, amount, payment, payment_status, date
  FROM public.donations_detail
 ORDER BY date;


-- 2a. ZERAR TODAS as vendas -------------------------------------------------
-- As peças vendidas voltam para a vitrine. A peça vendida é protegida por
-- trigger; a flag abaixo é a mesma que o cancelamento de pedido usa para
-- liberá-la, e só vale dentro desta transação.
BEGIN;
SELECT set_config('app.liberando_peca', 'on', true);

UPDATE public.products SET status = 'available', reserved = false
 WHERE status = 'sold'
   AND id IN (SELECT product_id FROM public.sales);

DELETE FROM public.sales;
COMMIT;


-- 2b. (ALTERNATIVA) Zerar só as vendas de UMA conta de teste --------------
-- Troque o e-mail e rode este bloco no lugar do 2a.
-- BEGIN;
-- SELECT set_config('app.liberando_peca', 'on', true);
-- UPDATE public.products SET status = 'available', reserved = false
--  WHERE status = 'sold'
--    AND id IN (SELECT s.product_id FROM public.sales s
--                 JOIN auth.users u ON u.id = s.buyer_id
--                WHERE u.email = 'conta-de-teste@exemplo.com');
-- DELETE FROM public.sales s USING auth.users u
--  WHERE u.id = s.buyer_id AND u.email = 'conta-de-teste@exemplo.com';
-- COMMIT;


-- 3. (OPCIONAL) Zerar as doações de teste ----------------------------------
-- DELETE FROM public.donations;
