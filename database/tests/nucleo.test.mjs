// Teste do banco num Postgres de verdade (PGlite, em WASM — sem instalar nada
// e sem tocar no Supabase). Cria stubs do que o Supabase fornece (auth.uid(),
// storage, papéis anon/authenticated/service_role, pg_cron), aplica
// schema.sql → migracao-mercadopago.sql → 010 → 020 (duas vezes) e exercita
// migração de dados, compra, fila, expiração, pagamento tardio, estorno, RLS
// e rollback.
//
//   npm run test:db
//
// Limite: é um processo só, então não prova concorrência real (duas pessoas
// no mesmo milissegundo). Isso fica para o teste contra o Supabase.
import { PGlite } from '@electric-sql/pglite';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const DIR = process.argv[2] || join(dirname(fileURLToPath(import.meta.url)), '..');
const db = new PGlite();
const sql = (f) => readFileSync(join(DIR, f), 'utf8');
let fails = 0;
const ok = (cond, msg) => { console.log(cond ? '  ✓' : '  ✗', msg); if (!cond) fails++; };
const q = async (s, p) => (await db.query(s, p)).rows;
const one = async (s, p) => (await q(s, p))[0];
const as = (uid) => db.query(`SELECT set_config('request.jwt.claim.sub', $1, false)`, [uid ?? '']);
async function fails_with(fn, re, msg) {
  try { await fn(); ok(false, `${msg} (não deu erro)`); }
  catch (e) { ok(re.test(e.message), `${msg} → "${e.message}"`); }
}

// --- stubs do Supabase -------------------------------------------------------
await db.exec(`
  CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role;
  CREATE SCHEMA auth;
  CREATE TABLE auth.users (id uuid PRIMARY KEY, email text, raw_user_meta_data jsonb DEFAULT '{}');
  CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
    $$ SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
  CREATE SCHEMA storage;
  CREATE TABLE storage.buckets (id text PRIMARY KEY, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
  CREATE TABLE storage.objects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id text, name text);
  ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
  CREATE PUBLICATION supabase_realtime;
  CREATE SCHEMA cron;
  CREATE TABLE cron.job (jobname text PRIMARY KEY, schedule text, command text);
  CREATE FUNCTION cron.schedule(n text, s text, c text) RETURNS bigint LANGUAGE sql AS
    $$ INSERT INTO cron.job VALUES (n, s, c) ON CONFLICT (jobname) DO UPDATE SET schedule = s, command = c RETURNING 1::bigint $$;
`);

console.log('\n== schema + migração antiga');
await db.exec(sql('schema.sql'));
await db.exec(sql('migracao-mercadopago.sql'));
ok(true, 'schema.sql + migracao-mercadopago.sql aplicados');

// --- dados no modelo ANTIGO (para testar a migração) -------------------------
const U1 = '11111111-1111-1111-1111-111111111111';
const U2 = '22222222-2222-2222-2222-222222222222';
const U3 = '33333333-3333-3333-3333-333333333333';
const ADM = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
for (const [id, n] of [[U1, 'Ana'], [U2, 'Bia'], [U3, 'Caio'], [ADM, 'Admin']]) {
  await db.query(`INSERT INTO auth.users (id, email, raw_user_meta_data) VALUES ($1, $2, jsonb_build_object('name', $3::text))`,
    [id, `${n.toLowerCase()}@t.dev`, n]);
  await db.query(`INSERT INTO public.addresses VALUES ($1,'01001000','Rua A','1',NULL,'Sé','São Paulo','SP',now())`, [id]);
}
await as(null);
await db.query(`UPDATE public.profiles SET role = 'admin' WHERE id = $1`, [ADM]);
const P = {};
for (const n of ['p1', 'p2', 'p3', 'p4', 'p5', 'p6', 'p7', 'p8']) {
  P[n] = (await one(`INSERT INTO public.products (name, category, size, condition, price) VALUES ($1,'Camisetas','M','Novo',10) RETURNING id`, [n])).id;
}
const svc = (fn, args) => db.query(`SELECT public.${fn}`, args);

await as(U1);
const oPixPend = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p1])).o;
const oProPend = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Cartão de crédito') o`, [P.p2])).o;
const oPaid = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p3])).o;
const oCanc = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p4])).o;
const dPend = (await one(`SELECT public.donate(25, 'Pix', false) d`)).d;
await as(null);
await svc(`gateway_attach('sale', $1, 'PAY-PIX-1')`, [oPixPend]);
await svc(`gateway_attach('sale', $1, 'pref:PREF-1')`, [oProPend]);
await svc(`gateway_attach('sale', $1, 'PAY-PAID-1')`, [oPaid]);
await svc(`gateway_settle('sale', $1, 'PAY-PAID-1', 'paid', 10)`, [oPaid]);
await svc(`gateway_attach('sale', $1, 'PAY-CANC-1')`, [oCanc]);
await svc(`gateway_settle('sale', $1, 'PAY-CANC-1', 'cancelled', 10)`, [oCanc]);
await svc(`gateway_attach('donation', $1, 'PAY-DON-1')`, [dPend]);
ok(true, 'pedidos antigos criados (Pix pendente, Pro pendente, pago, cancelado, doação pendente)');

console.log('\n== 010 + 020 (duas vezes, para provar idempotência)');
for (let i = 1; i <= 2; i++) {
  await db.exec(sql('010-estados-base.sql'));
  await db.exec(sql('020-nucleo.sql'));
  ok(true, `rodada ${i} aplicada sem erro`);
}

const cnt = await one(`SELECT (SELECT count(DISTINCT order_id) FROM sales) v, (SELECT count(*) FROM orders WHERE kind='sale') ov,
                              (SELECT count(*) FROM donations) d, (SELECT count(*) FROM orders WHERE kind='donation') od`);
ok(cnt.v === cnt.ov && cnt.d === cnt.od, `todo pedido antigo virou order (${cnt.ov}/${cnt.v} vendas, ${cnt.od}/${cnt.d} doações)`);
const st = Object.fromEntries((await q(`SELECT name, state FROM products`)).map((r) => [r.name, r.state]));
ok(st.p1 === 'held' && st.p2 === 'held' && st.p3 === 'sold' && st.p4 === 'available' && st.p5 === 'available',
  `estados migrados: p1=${st.p1} p2=${st.p2} p3=${st.p3} p4=${st.p4} p5=${st.p5}`);
ok((await q(`SELECT 1 FROM products WHERE status <> CASE WHEN state='available' THEN 'available' ELSE 'sold' END::product_status OR reserved <> (state='held')`)).length === 0,
  'status/reserved coerentes com state');
const o1 = await one(`SELECT status, provider, provider_payment_id, expires_at IS NOT NULL e FROM orders WHERE id=$1`, [oPixPend]);
ok(o1.status === 'awaiting_payment' && o1.provider === 'mercadopago' && o1.provider_payment_id === 'PAY-PIX-1' && o1.e, 'Pix pendente: order awaiting_payment, mercadopago, com prazo');
const o2 = await one(`SELECT provider_preference_id FROM orders WHERE id=$1`, [oProPend]);
ok(o2.provider_preference_id === 'PREF-1', 'Checkout Pro: preference id migrado');

console.log('\n== travas');
await fails_with(() => db.query(`UPDATE products SET state='available' WHERE id=$1`, [P.p1]), /só muda pelo sistema/, 'ninguém muda state na mão (reservada → disponível)');
await fails_with(() => db.query(`UPDATE products SET waitlist_size=5 WHERE id=$1`, [P.p5]), /só muda pelo sistema/, 'nem waitlist_size');
await db.query(`UPDATE products SET name='p5 editada' WHERE id=$1`, [P.p5]);
ok(true, 'admin edita nome de peça disponível normalmente');
const ins = await one(`INSERT INTO products (name, category, size, condition, price, state) VALUES ('nova','Camisetas','M','Novo',5,'sold') RETURNING state, status`);
ok(ins.state === 'available' && ins.status === 'available', 'peça nova nasce available mesmo pedindo outro state');

console.log('\n== compra nova ponta a ponta');
await as(U2);
const oNew = (await one(`SELECT public.checkout(ARRAY[$1,$2]::uuid[], 'Cartão de crédito') o`, [P.p5, P.p6])).o;
await as(null);
let r = await q(`SELECT state FROM products WHERE id IN ($1,$2)`, [P.p5, P.p6]);
ok(r.every((x) => x.state === 'held'), 'checkout reserva as 2 peças');
ok((await one(`SELECT count(*)::int c FROM reservations WHERE order_id=$1 AND status='active'`, [oNew])).c === 2, '2 reservas ativas com dono');
await db.query(`INSERT INTO cart_items VALUES ($1,$2,now()), ($3,$2,now())`, [U2, P.p5, U3]);
await svc(`gateway_attach('sale', $1, 'PAY-NEW')`, [oNew]);
r = await one(`SELECT status, expires_at > now() + interval '2 days' e FROM orders WHERE id=$1`, [oNew]);
ok(r.status === 'awaiting_payment' && r.e, 'attach de cartão: prazo de análise (3 dias)');
r = await one(`SELECT public.gateway_settle('sale', $1, 'PAY-NEW', 'paid', 20) x`, [oNew]);
ok(r.x === 'ok', 'cartão aprovado → ok');
r = await q(`SELECT state, status, reserved FROM products WHERE id IN ($1,$2)`, [P.p5, P.p6]);
ok(r.every((x) => x.state === 'sold' && x.status === 'sold' && !x.reserved), 'peças vendidas (state e legado)');
ok((await one(`SELECT count(*)::int c FROM cart_items WHERE product_id=$1`, [P.p5])).c === 0, 'peça vendida saiu de TODOS os carrinhos');
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oNew])).status === 'paid', 'order paid');
r = await one(`SELECT public.gateway_settle('sale', $1, 'PAY-NEW', 'paid', 20) x`, [oNew]);
ok(r.x === 'already', 'webhook repetido → already');

console.log('\n== disputa e fila');
await as(U3);
await fails_with(() => db.query(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix')`, [P.p1]), /não estão mais disponíveis/, 'peça reservada por outra pessoa não é comprável');
await as(null);
await db.query(`INSERT INTO waitlist (product_id, user_id) VALUES ($1,$2)`, [P.p1, U3]);
await db.query(`INSERT INTO waitlist (product_id, user_id) VALUES ($1,$2)`, [P.p1, U2]);
await db.query(`UPDATE orders SET expires_at = now() - interval '1 minute' WHERE id=$1`, [oPixPend]);
const n = (await one(`SELECT public.expire_due() n`)).n;
ok(n >= 1, `expire_due expirou ${n} item(ns)`);
r = await one(`SELECT state, state_until IS NOT NULL u FROM products WHERE id=$1`, [P.p1]);
ok(r.state === 'held' && r.u, 'reserva caiu e a peça foi para a fila (continua held, com prazo da oferta)');
r = await one(`SELECT user_id, phase, source FROM reservations WHERE product_id=$1 AND status='active'`, [P.p1]);
ok(r.user_id === U3 && r.phase === 'offer' && r.source === 'waitlist', 'oferta para o PRIMEIRO da fila');
ok((await one(`SELECT count(*)::int c FROM notifications WHERE user_id=$1 AND type='waitlist_offer'`, [U3])).c === 1, 'aviso de oferta gravado');
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oPixPend])).status === 'expired', 'pedido antigo expired');
// Oferta vence → próximo da fila.
await db.query(`UPDATE reservations SET expires_at = now() - interval '1 s' WHERE product_id=$1 AND status='active'`, [P.p1]);
await db.query(`SELECT public.expire_due()`);
r = await one(`SELECT user_id, phase FROM reservations WHERE product_id=$1 AND status='active'`, [P.p1]);
ok(r?.user_id === U2 && r?.phase === 'offer', 'oferta venceu → passou para o 2º da fila');
await db.query(`UPDATE reservations SET expires_at = now() - interval '1 s' WHERE product_id=$1 AND status='active'`, [P.p1]);
await db.query(`SELECT public.expire_due()`);
ok((await one(`SELECT state FROM products WHERE id=$1`, [P.p1])).state === 'available', 'fila acabou → peça volta para a vitrine');

console.log('\n== pagou depois de expirar');
r = await one(`SELECT public.gateway_settle('sale', $1, 'PAY-PIX-1', 'paid', 10) x`, [oPixPend]);
ok(r.x === 'ok', 'Pix pago depois de expirar, peça livre → honrado');
ok((await one(`SELECT state FROM products WHERE id=$1`, [P.p1])).state === 'sold', 'peça vendida para quem pagou');
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oPixPend])).status === 'paid', 'order paid');
// Caso estorno: expira o Pro (p2), outra pessoa reserva p2, aí o pagamento chega.
await db.query(`UPDATE orders SET expires_at = now() - interval '1 minute' WHERE id=$1`, [oProPend]);
await db.query(`SELECT public.expire_due()`);
await as(U3);
const oOther = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p2])).o;
await as(null);
r = await one(`SELECT public.gateway_settle('sale', $1, 'PAY-LATE', 'paid', 10) x`, [oProPend]);
ok(r.x === 'paid_after_cancel', 'Pro pago depois de expirar, peça já de outra pessoa → paid_after_cancel');
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oProPend])).status === 'refund_pending', 'order refund_pending');
ok((await one(`SELECT count(*)::int c FROM outbox WHERE kind='mp_refund' AND dedupe_key='refund:PAY-LATE'`)).c === 1, 'estorno na outbox');
r = await one(`SELECT public.gateway_settle('sale', $1, 'PAY-LATE', 'paid', 10) x`, [oProPend]);
ok((await one(`SELECT count(*)::int c FROM outbox WHERE kind='mp_refund'`)).c === 1, `webhook repetido não duplica estorno (${r.x})`);
ok((await one(`SELECT state FROM products WHERE id=$1`, [P.p2])).state === 'held', 'peça continua com quem reservou depois');

console.log('\n== órfão, desfazer, doação, admin');
await as(U1);
const oOrf = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Cartão de crédito') o`, [P.p7])).o;
await as(null);
r = await one(`SELECT public.gateway_settle('sale', $1, 'PAY-ORF', 'paid', 10) x`, [oOrf]);
ok(r.x === 'ok', 'pedido sem vínculo adota o pagamento aprovado (hotfix 17)');
await as(U1);
const oUndo = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p8])).o;
await as(null);
r = await one(`SELECT public.gateway_settle('sale', $1, NULL, 'cancelled', NULL) x`, [oUndo]);
ok(r.x === 'ok' && (await one(`SELECT state FROM products WHERE id=$1`, [P.p8])).state === 'available', 'desfaz (Edge Function) devolve a peça');
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oUndo])).status === 'rejected', 'cobrança que não saiu = rejected (não conta como abandono)');
r = await one(`SELECT public.gateway_settle('donation', $1, 'PAY-DON-1', 'paid', 25) x`, [dPend]);
ok(r.x === 'ok' && (await one(`SELECT status FROM orders WHERE id=$1`, [dPend])).status === 'paid', 'doação paga');
await as(U2);
const dAnon = (await one(`SELECT public.donate(5, 'Pix', true) d`)).d;
await as(null);
r = await one(`SELECT user_id, anonymous FROM orders WHERE id=$1`, [dAnon]);
ok(r.user_id === U2 && r.anonymous, 'doação anônima guarda o dono no pedido (problema 21)');
await as(U1);
const oCard = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Cartão de crédito') o`, [P.p8])).o;
await as(null);
await svc(`gateway_attach('sale', $1, 'PAY-CARD-R')`, [oCard]);
await as(ADM);
await fails_with(() => db.query(`SELECT public.set_order_status($1, 'paid')`, [oCard]), /confirmado pelo Mercado Pago/, 'admin não confirma cartão na mão (problema 22)');
await db.query(`SELECT public.set_order_status($1, 'cancelled')`, [oCard]);
await as(null);
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oCard])).status === 'cancelled', 'admin cancela → order cancelled');
ok((await one(`SELECT state FROM products WHERE id=$1`, [P.p8])).state === 'available', '... e a peça volta');

console.log('\n== limites');
await db.query(`UPDATE shop_settings SET max_items_per_order = 1`);
await as(U1);
await fails_with(() => db.query(`SELECT public.checkout(ARRAY[$1,$2]::uuid[], 'Pix')`, [P.p8, P.p4]), /Máximo de 1 peças/, 'limite de peças por pedido');
await as(null);
await db.query(`UPDATE shop_settings SET max_items_per_order = 10`);

console.log('\n== anti-abuso');
await db.query(`UPDATE shop_settings SET cooldown_expirations = 2`);
await as(U1);
await fails_with(() => db.query(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix')`, [P.p4]), /Muitas reservas expiraram/, '2 prazos vencidos em 24 h bloqueiam (com limite 2)');
await as(null);
await db.query(`UPDATE shop_settings SET cooldown_expirations = 3`);
await as(U1);
const oOkCd = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p4])).o;
ok(!!oOkCd, 'com o limite padrão (3) compra normalmente — recusas não contaram');
await as(null);
await db.query(`SELECT public.gateway_settle('sale', $1, NULL, 'cancelled', NULL)`, [oOkCd]);

console.log('\n== segurança (como a API pública enxerga)');
await db.exec(`GRANT USAGE ON SCHEMA auth TO anon, authenticated; GRANT EXECUTE ON FUNCTION auth.uid() TO anon, authenticated;`);
await as(U2);
await db.exec(`SET ROLE authenticated`);
const mine = await q(`SELECT DISTINCT user_id FROM orders`);
ok(mine.length > 0 && mine.every((x) => x.user_id === U2), `usuário só vê os próprios pedidos (${mine.length} dono)`);
ok((await q(`SELECT 1 FROM reservations WHERE user_id <> $1`, [U2])).length === 0, 'só vê as próprias reservas');
ok((await q(`SELECT 1 FROM events`)).length === 0 && (await q(`SELECT 1 FROM outbox`)).length === 0, 'não vê eventos nem outbox');
await fails_with(() => db.query(`INSERT INTO orders (id, kind, status, payment_method, amount) VALUES (gen_random_uuid(),'sale','paid','Pix',1)`), /permission denied/, 'não insere pedido');
await fails_with(() => db.query(`UPDATE reservations SET expires_at = now() + interval '1 year'`), /permission denied/, 'não estica reserva');
await fails_with(() => db.query(`INSERT INTO waitlist (product_id, user_id) VALUES ($1,$2)`, [P.p2, U2]), /permission denied/, 'não entra na fila direto (só por RPC)');
await fails_with(() => db.query(`SELECT public.expire_due()`), /permission denied/, 'não executa expire_due');
await fails_with(() => db.query(`SELECT public.gateway_settle('sale', $1, 'X', 'paid', 10)`, [P.p2]), /permission denied/, 'não executa gateway_settle');
await fails_with(() => db.query(`SELECT public.handle_late_payment('sale', $1, 'X', 10)`, [P.p2]), /permission denied/, 'não executa handle_late_payment');
await fails_with(() => db.query(`UPDATE shop_settings SET max_cart_items = 100`), /permission denied/, 'não muda configuração');
await db.exec(`RESET ROLE`);
await as(null);
await db.exec(`SET ROLE anon`);
await fails_with(() => db.query(`SELECT * FROM orders`), /permission denied/, 'visitante não lê pedidos');
await fails_with(() => db.query(`SELECT * FROM waitlist`), /permission denied/, 'visitante não lê a fila');
ok((await q(`SELECT state, state_until, waitlist_size FROM products LIMIT 1`)).length === 1, 'visitante lê o estado público das peças');
await db.exec(`RESET ROLE`);

console.log('\n== eventos');
ok((await one(`SELECT count(*)::int c FROM events`)).c > 10, `${(await one(`SELECT count(*)::int c FROM events`)).c} eventos registrados`);

// ============================================================================
console.log('\n== 030: aplicada duas vezes');
for (let i = 1; i <= 2; i++) { await db.exec(sql('030-rpcs.sql')); }
ok(true, '030 aplicada 2× sem erro');
const Q = {};
for (const n of ['q1', 'q2', 'q3', 'q4', 'q5', 'q6']) {
  Q[n] = (await one(`INSERT INTO public.products (name, category, size, condition, price) VALUES ($1,'Camisetas','M','Novo',10) RETURNING id`, [n])).id;
}
const call = async (uid, s, p) => { await as(uid); try { return await one(s, p); } finally { await as(null); } };
const callFails = async (uid, s, p, re, msg) => { await as(uid); try { await fails_with(() => db.query(s, p), re, msg); } finally { await as(null); } };

const ttl = (await one(`SELECT public.gateway_ttls() t`)).t;
ok(ttl.pix === 1800 && ttl.pro === 3600 && ttl.margin === 120 && ttl.boleto_days === 3, `prazos em segundos para as Edge Functions (${JSON.stringify(ttl)})`);

console.log('\n== 030: carrinho');
const FAKE = '99999999-9999-9999-9999-999999999999';
let m = (await call(U1, `SELECT public.cart_merge(ARRAY[$1,$2,$3]::uuid[]) m`, [Q.q1, P.p3, FAKE])).m;
ok(m.added.length === 1 && m.skipped.length === 2, `mescla: 1 entrou, 2 de fora (${m.skipped.map((x) => x.reason).join(', ')})`);
m = (await call(U1, `SELECT public.cart_merge(ARRAY[$1]::uuid[]) m`, [Q.q1])).m;
ok((await one(`SELECT count(*)::int c FROM cart_items WHERE user_id=$1 AND product_id=$2`, [U1, Q.q1])).c === 1, 'mesclar de novo não duplica');
await callFails(U1, `SELECT public.cart_add($1)`, [P.p3], /não está mais à venda/, 'não adiciona peça vendida');

console.log('\n== 030: fila');
const oQ2 = (await call(U2, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [Q.q2])).o;
ok((await call(U3, `SELECT public.waitlist_join($1) p`, [Q.q2])).p === 1, 'Caio entra na fila: 1º');
ok((await call(U1, `SELECT public.waitlist_join($1) p`, [Q.q2])).p === 2, 'Ana entra na fila: 2ª');
ok((await call(U3, `SELECT public.waitlist_join($1) p`, [Q.q2])).p === 1, 'entrar de novo devolve a mesma posição');
ok((await one(`SELECT waitlist_size FROM products WHERE id=$1`, [Q.q2])).waitlist_size === 2, 'peça mostra 2 na fila');
await callFails(U2, `SELECT public.waitlist_join($1)`, [Q.q2], /reservada para você/, 'dono da reserva não entra na própria fila');
await callFails(U1, `SELECT public.waitlist_join($1)`, [Q.q3], /disponível/, 'não entra na fila de peça disponível');

console.log('\n== 030: trocar forma de pagamento');
await call(U2, `SELECT public.cancel_my_order($1, true)`, [oQ2]);
r = await one(`SELECT phase, order_id, user_id FROM reservations WHERE product_id=$1 AND status='active'`, [Q.q2]);
ok(r.user_id === U2 && r.phase === 'checkout' && r.order_id === null, 'cancelou mantendo: peça continua reservada para Bia (fase checkout)');
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oQ2])).status === 'cancelled', 'pedido antigo cancelled');
const oQ2b = (await call(U2, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Cartão de crédito') o`, [Q.q2])).o;
r = await one(`SELECT order_id, phase FROM reservations WHERE product_id=$1 AND status='active'`, [Q.q2]);
ok(r.order_id === oQ2b && r.phase === 'awaiting_payment', 'novo checkout (cartão) reaproveitou a reserva — fila não passou na frente');

console.log('\n== 030: desistir → oferta → aceitar');
await call(U2, `SELECT public.cancel_my_order($1, false)`, [oQ2b]);
r = await one(`SELECT user_id, phase FROM reservations WHERE product_id=$1 AND status='active'`, [Q.q2]);
ok(r.user_id === U3 && r.phase === 'offer', 'desistiu de vez → oferta para Caio (1º da fila)');
const mw = (await call(U3, `SELECT * FROM public.my_waitlist()`)) ;
ok(mw.status === 'offered' && mw.offer_expires_at, 'Caio vê "oferta" em Minhas filas, com prazo');
ok((await call(U1, `SELECT queue_position FROM public.my_waitlist()`)).queue_position === 1, 'Ana sobe para 1ª');
await callFails(U1, `SELECT public.accept_offer($1)`, [Q.q2], /não está mais disponível/, 'Ana não aceita oferta que é do Caio');
await call(U3, `SELECT public.accept_offer($1)`, [Q.q2]);
ok((await one(`SELECT phase FROM reservations WHERE product_id=$1 AND status='active'`, [Q.q2])).phase === 'checkout', 'aceitou: fase checkout');
ok((await one(`SELECT count(*)::int c FROM cart_items WHERE user_id=$1 AND product_id=$2`, [U3, Q.q2])).c === 1, 'peça foi para o carrinho do Caio');
const oQ2c = (await call(U3, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [Q.q2])).o;
ok(!!oQ2c, 'Caio fecha o pedido com a peça da oferta');
await svc(`gateway_attach('sale', $1, 'PAY-Q2C')`, [oQ2c]);
await svc(`gateway_details('sale', $1, NULL, '00020126PIXCODE')`, [oQ2c]);
ok((await one(`SELECT pix_code FROM orders WHERE id=$1`, [oQ2c])).pix_code === '00020126PIXCODE', 'código do Pix salvo para retomar');
await db.query(`SELECT public.gateway_settle('sale', $1, 'PAY-Q2C', 'paid', 10)`, [oQ2c]);
ok((await one(`SELECT status FROM waitlist WHERE product_id=$1 AND user_id=$2`, [Q.q2, U1])).status === 'cancelled', 'vendida: Ana sai da fila');
ok((await one(`SELECT count(*)::int c FROM notifications WHERE user_id=$1 AND type='waitlist_sold'`, [U1])).c >= 1, '... com aviso');

console.log('\n== 030: estorno informado pelo Mercado Pago');
r = await one(`SELECT public.gateway_refund('sale', $1, 'PAY-Q2C', 'refunded') x`, [oQ2c]);
ok(r.x === 'ok' && (await one(`SELECT status FROM orders WHERE id=$1`, [oQ2c])).status === 'refunded', 'pedido refunded (problema 19)');
ok((await one(`SELECT state FROM products WHERE id=$1`, [Q.q2])).state === 'sold', 'peça continua vendida (D10)');
ok((await one(`SELECT public.gateway_refund('sale', $1, 'PAY-Q2C', 'refunded') x`, [oQ2c])).x === 'already', 'estorno repetido → already');

console.log('\n== 030: cartão em análise');
const oQ3 = (await call(U1, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Cartão de crédito') o`, [Q.q3])).o;
await svc(`gateway_attach('sale', $1, 'PAY-Q3')`, [oQ3]);
await svc(`gateway_review('sale', $1, now() + interval '1 day')`, [oQ3]);
ok((await one(`SELECT status FROM orders WHERE id=$1`, [oQ3])).status === 'in_review', 'cartão em análise → in_review');
ok((await one(`SELECT phase FROM reservations WHERE order_id=$1`, [oQ3])).phase === 'in_review', 'reserva em in_review');
await callFails(U1, `SELECT public.cancel_my_order($1)`, [oQ3], /em andamento/, 'dono não cancela pagamento em análise');
const resQ3 = (await one(`SELECT id FROM reservations WHERE order_id=$1`, [oQ3])).id;
await callFails(ADM, `SELECT public.admin_cancel_reservation($1, 'teste')`, [resQ3], /cancele no Mercado Pago/, 'admin também não (cartão)');
const ext = (await call(ADM, `SELECT public.admin_extend_reservation($1, 60, 'cliente pediu') u`, [resQ3])).u;
ok(!!ext, 'admin estende a reserva');

console.log('\n== 030: admin');
await callFails(U1, `SELECT public.admin_update_settings('{"max_waitlist": 5}')`, [], /Apenas administradores/, 'usuário não muda configuração');
r = await call(ADM, `SELECT (public.admin_update_settings('{"max_waitlist": 5}')).max_waitlist w`);
ok(r.w === 5, 'admin muda configuração');
await callFails(ADM, `SELECT public.admin_update_settings('{"ttl_offer": "1 year"}')`, [], /violates check constraint/, 'valor absurdo barrado pelo CHECK');
await call(ADM, `SELECT public.admin_withdraw_product($1, 'rasgada')`, [Q.q4]);
ok((await one(`SELECT state FROM products WHERE id=$1`, [Q.q4])).state === 'withdrawn', 'peça retirada (withdrawn)');
await callFails(U1, `SELECT public.cart_add($1)`, [Q.q4], /não está mais à venda/, 'retirada não entra no carrinho');

console.log('\n== 030: sair da fila com oferta = recusar');
const oQ5 = (await call(U2, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [Q.q5])).o;
await call(U1, `SELECT public.waitlist_join($1)`, [Q.q5]);
await call(U2, `SELECT public.release_my_reservation($1)`, [Q.q5]);
ok((await one(`SELECT user_id FROM reservations WHERE product_id=$1 AND status='active'`, [Q.q5])).user_id === U1, 'Bia soltou → oferta para Ana');
await call(U1, `SELECT public.waitlist_leave($1)`, [Q.q5]);
ok((await one(`SELECT state FROM products WHERE id=$1`, [Q.q5])).state === 'available', 'Ana saiu da fila (recusou) → peça disponível');

console.log('\n== 030: outbox');
const oQ6 = (await call(U1, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [Q.q6])).o;
await svc(`gateway_attach('sale', $1, 'PAY-Q6')`, [oQ6]);
await call(U1, `SELECT public.cancel_my_order($1)`, [oQ6]);
ok((await one(`SELECT count(*)::int c FROM outbox WHERE kind='mp_cancel_payment' AND dedupe_key='cancel:PAY-Q6'`)).c === 1, 'desistir de Pix emitido → cancelamento na outbox');
await db.query(`UPDATE outbox SET status='done' WHERE kind='mp_refund'`);
let claimed = await q(`SELECT * FROM public.outbox_claim(10)`);
ok(claimed.length === 1 && claimed[0].status === 'running' && claimed[0].attempts === 1, 'worker pega a tarefa (running, 1ª tentativa)');
ok((await q(`SELECT * FROM public.outbox_claim(10)`)).length === 0, 'outro worker não pega a mesma tarefa');
const ob = claimed[0].id;
for (let i = 1; i <= 6; i++) {
  await db.query(`SELECT public.outbox_done($1, false, 'HTTP 500')`, [ob]);
  if (i < 6) {
    await db.query(`UPDATE outbox SET next_attempt_at = now() - interval '1 s' WHERE id=$1`, [ob]);
    await q(`SELECT * FROM public.outbox_claim(10)`);
  }
}
ok((await one(`SELECT status FROM outbox WHERE id=$1`, [ob])).status === 'failed', 'depois de 6 tentativas: failed');
await call(ADM, `SELECT public.admin_retry_outbox($1)`, [ob]);
ok((await one(`SELECT status FROM outbox WHERE id=$1`, [ob])).status === 'pending', 'admin manda tentar de novo');
claimed = await q(`SELECT * FROM public.outbox_claim(10)`);
await db.query(`SELECT public.outbox_done($1, true)`, [ob]);
ok((await one(`SELECT status FROM outbox WHERE id=$1`, [ob])).status === 'done', 'sucesso → done');

console.log('\n== 030: segurança');
await as(U2);
await db.exec(`SET ROLE authenticated`);
await fails_with(() => db.query(`SELECT public.gateway_refund('sale', $1, 'X', 'refunded')`, [oQ3]), /permission denied/, 'usuário não chama gateway_refund');
await fails_with(() => db.query(`SELECT * FROM public.outbox_claim(1)`), /permission denied/, 'usuário não chama outbox_claim');
await fails_with(() => db.query(`SELECT public.cancel_my_order($1)`, [oQ3]), /Pedido não encontrado/, 'usuário não cancela pedido de outra pessoa');
await db.exec(`RESET ROLE`);
await as(null);
await db.exec(`SET ROLE anon`);
await fails_with(() => db.query(`SELECT public.waitlist_join($1)`, [Q.q3]), /permission denied/, 'visitante não entra na fila');
await db.exec(`RESET ROLE`);

console.log('\n== zerar-testes.sql (bloco 2)');
const zerar = sql('zerar-testes.sql');
await db.exec(zerar.slice(zerar.indexOf('BEGIN;'), zerar.indexOf('COMMIT;') + 'COMMIT;'.length));
ok((await one(`SELECT count(*)::int c FROM orders WHERE kind='sale'`)).c === 0, 'vendas apagadas');
ok((await one(`SELECT count(*)::int c FROM products WHERE state <> 'available' OR status <> 'available' OR reserved`)).c === 0,
  'todas as peças voltaram (state e legado)');

console.log('\n== rollback da 030 + 020 de novo');
await db.exec(sql('030-rpcs-rollback.sql'));
await db.exec(sql('020-nucleo.sql'));
const oAfter030 = (await call(U1, `SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [Q.q3 === undefined ? P.p8 : Q.q5])).o;
ok(!!oAfter030 && (await one(`SELECT count(*)::int c FROM pg_proc WHERE proname = 'cart_merge'`)).c === 0,
  'funções da 030 removidas e o checkout da etapa 2 funciona');

console.log('\n== rollback da etapa 2 + migração antiga');
await db.exec(sql('020-nucleo-rollback.sql'));
await db.exec(sql('migracao-mercadopago.sql'));
await as(U1);
const oBack = (await one(`SELECT public.checkout(ARRAY[$1]::uuid[], 'Pix') o`, [P.p8])).o;
await as(null);
ok((await one(`SELECT status, reserved FROM products WHERE id=$1`, [P.p8])).status === 'sold', 'depois do rollback, o checkout antigo volta a funcionar');

console.log(fails ? `\n${fails} FALHA(S)` : '\nTUDO OK');
process.exit(fails ? 1 : 0);
