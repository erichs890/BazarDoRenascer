# Desenho — Carrinho, reservas, fila e pagamentos (Fase 1)

> Resposta à fase 1 de [`docs/prompts/reestruturacao-carrinho-reservas.md`](../prompts/reestruturacao-carrinho-reservas.md).
> Status: **aprovado** (todas as recomendações D1–D11). Ambiente: **produção
> direta** (sem projeto de teste). Escopo: **etapas 1 a 5**.
> Etapa 0 (hotfix do problema 17/18/20) **no ar**.
> As referências `arquivo:linha` são do commit `4c519cf`.

---

## Sumário

1. [Diagnóstico: o prompt confere com o código?](#1-diagnóstico-o-prompt-confere-com-o-código)
2. [Problemas novos encontrados](#2-problemas-novos-encontrados)
3. [Visão geral do novo desenho](#3-visão-geral-do-novo-desenho)
4. [Máquinas de estados](#4-máquinas-de-estados)
5. [Modelo de dados (DDL proposto)](#5-modelo-de-dados-ddl-proposto)
6. [Funções (RPCs) e quem pode chamar](#6-funções-rpcs-e-quem-pode-chamar)
7. [Fluxos ponta a ponta](#7-fluxos-ponta-a-ponta)
8. [Expiração](#8-expiração)
9. [Pagamento, reconciliação e outbox](#9-pagamento-reconciliação-e-outbox)
10. [Tempo real e front](#10-tempo-real-e-front)
11. [Admin](#11-admin)
12. [Plano de migração em etapas](#12-plano-de-migração-em-etapas)
13. [Riscos](#13-riscos)
14. [Alternativas descartadas](#14-alternativas-descartadas)
15. [Decisões abertas (preciso da sua resposta)](#15-decisões-abertas-preciso-da-sua-resposta)

---

## 1. Diagnóstico: o prompt confere com o código?

**Sim, com uma correção de detalhe.** A seção 2 do prompt descreve bem o
sistema. Confirmações, com a localização no código:

| Afirmação do prompt | Onde | Confere |
|---|---|---|
| Peça reservada = `status='sold'` + `reserved=true` | `database/migracao-mercadopago.sql:42`, `checkout()` `:310` | ✅ |
| Trigger bloqueia peça vendida, exceto com a flag `app.liberando_peca` | `migracao-mercadopago.sql:46-58` | ✅ |
| `settle_order` é o núcleo: pago → `reserved=false`; cancelado → `available` | `migracao-mercadopago.sql:62-85` | ✅ |
| `checkout()`: `FOR UPDATE SKIP LOCKED`, tudo-ou-nada, ≤ 50 peças, exige endereço, tudo pendente | `migracao-mercadopago.sql:287-322` | ✅ |
| `provider_ref` = id do pagamento ou `pref:<id>` | `:31`, `mp-checkout/index.ts:100-103` | ✅ |
| `gateway_settle` devolve `ok/already/unknown/ref_mismatch/amount_mismatch/paid_after_cancel/ignored` | `migracao-mercadopago.sql:175-234` | ✅ |
| `cancel_stale_pix()` a cada 15 min | `:245-281`, agendamento `:375` | ✅ |
| Pix vence em 30 min | `mp-pix/index.ts:18,45` | ✅ |
| Preferência do Checkout Pro vale 1 h; boleto 3 dias | `mp-checkout/index.ts:86,88` | ✅ |
| Carrinho = ids no `localStorage` | `src/store/AppContext.jsx:8,31,35` | ✅ |
| Carrinho limpa vendidas quando o catálogo recarrega | `AppContext.jsx:76` | ✅ |
| Link de retomada só no `sessionStorage` | `AppContext.jsx:265`, `PaymentReturn.jsx:28` | ✅ |
| Polling 4 s / 3 s até 60 s | `Payment.jsx:26,78`, `PaymentReturn.jsx:8-9,39-40` | ✅ |
| Sem Realtime | nenhum `channel(` no `src/`, nenhuma publication no `database/` | ✅ |

**Correção:** o prompt diz que o cron "cancela Pix só depois de 2 h". É pior: ele
só cancela Pix **com `provider_ref` preenchido** e **só Pix**
(`migracao-mercadopago.sql:251-253`). Cartão pendente e pedido sem
`provider_ref` nunca são cancelados por ele (ver problemas 17 e 18).

Os 16 problemas da seção 3 do prompt se confirmam todos. Os mais relevantes,
com a origem:

- **2 e 3** (peça some do carrinho só ao recarregar): `AppContext.jsx:76` depende de `products` mudar naquele aparelho.
- **5 e 24** (não dá para retomar o pagamento): o QR do Pix vive só no estado do componente (`Payment.jsx:55`); o link do Checkout Pro, só no `sessionStorage`.
- **6** (o próprio dono não consegue recomeçar): `checkout()` exige `status='available'` (`:307`), e a peça dele está `sold`.
- **8** (prazos espalhados): `mp-pix:18`, `mp-checkout:86,88`, `migracao-mercadopago.sql:253,268,274`, `holdUntil()` em `_shared/mercadopago.ts`.
- **11** (até 15 min de atraso): `:375`.

---

## 2. Problemas novos encontrados

Numerados a partir do 17 para continuar a lista do prompt.

| # | Problema | Onde | Gravidade |
|---|---|---|---|
| **17** | **Pedido órfão se o `gateway_attach` falhar.** `mp-pix` e `mp-card` só registram o erro e seguem. O pedido fica pendente **sem `provider_ref`**: o cron não o cancela (exige `provider_ref IS NOT NULL`) e o webhook devolve `ref_mismatch` (`NULL ≠ id`). **Resultado: Pix pago ou cartão aprovado que nunca é confirmado, e peça presa para sempre.** O `mp-checkout` já desfaz nesse caso; os outros dois não. | `mp-pix/index.ts:58-61`, `mp-card/index.ts:94-97`, `migracao-mercadopago.sql:220,251` | 🔴 Alta (raro, mas perde venda paga) |
| **18** | **Cartão pendente nunca expira.** O cron filtra `payment = 'Pix'`. Cartão "em análise" que o Mercado Pago nunca resolve, ou cartão órfão (17), segura a peça indefinidamente. | `migracao-mercadopago.sql:251` | 🟠 Média |
| **19** | **Estorno e chargeback não chegam ao banco.** `mapStatus` só conhece `approved/cancelled/rejected/expired`. `refunded`, `charged_back` e `in_mediation` caem em "em andamento", e o pedido continua **pago** no painel. | `_shared/mercadopago.ts:23-27`, `mp-webhook/index.ts:55-63` | 🟠 Média |
| **20** | **Rodar o `schema.sql` de novo reabre o furo do cartão.** Ele recria `checkout()`/`donate()` com "só Pix nasce pendente" (`schema.sql:230,254`), desfazendo a migração. Não há aviso de ordem de execução. | `database/schema.sql:202-260` | 🟠 Média (erro operacional) |
| **21** | **Doação anônima é invisível para o próprio doador.** `donor_id` vira `NULL` e a policy é `donor_id = auth.uid()`, então a volta do Checkout Pro diria "pedido não encontrado". Hoje não acontece porque a tela de doar não manda `anonymous`. | `schema.sql:376`, `migracao-mercadopago.sql:324+` | 🟡 Latente |
| **22** | **Admin consegue marcar como pago um cartão em análise pela API.** A tela esconde o botão, mas `set_order_status` aceita. | `migracao-mercadopago.sql:102-108`, `HistoryPage.jsx` | 🟡 Baixa |
| **23** | **Cache offline de 24 h da API** (`NetworkFirst`) pode mostrar estado de peça bem velho quando a rede falha. | `vite.config.js:80-84` | 🟡 Baixa (precisa só de aviso na UI) |
| **24** | **O QR do Pix se perde ao sair da tela** (complementa o 5): não há como reabrir o mesmo Pix, nem no mesmo aparelho. | `Payment.jsx:55,108,132` | 🟠 Média |

> **Recomendação:** o **17** não deve esperar a reestruturação. A correção é
> de ~10 linhas (fazer `mp-pix` e `mp-card` desfazerem ou retentarem o
> `gateway_attach`, como o `mp-checkout` já faz) e pode ir para produção hoje,
> independente deste desenho.

---

## 3. Visão geral do novo desenho

Cinco ideias centrais:

1. **Estado de primeira classe.** `products.state` (`available | held | sold |
   withdrawn`) substitui o par `status + reserved`. O pedido ganha tabela
   própria (`orders`) com status próprio, e as transições válidas ficam numa
   **tabela**, aplicadas por **uma** função.
2. **Reserva por peça, com dono e prazo único.** `reservations` liga peça,
   pessoa e pedido, com `expires_at` como única fonte da verdade. Todo prazo
   (Pix, Checkout Pro, boleto, análise do cartão, oferta da fila) sai de
   `shop_settings`.
3. **Fila como oferta.** Quando uma reserva cai e há fila, a peça **não volta
   para a vitrine**: vira uma reserva de oferta (curta) para o primeiro da fila,
   na **mesma transação**.
4. **Uma entrada para pagamento.** Resposta do cartão, webhook, volta do
   Checkout Pro e consulta ativa passam todos por `apply_payment_event()`,
   idempotente. Efeitos externos (estorno, cancelar cobrança, avisar) vão para
   uma **outbox** e são executados fora da transação, com retentativa.
5. **Tempo real.** Realtime nas tabelas certas (com RLS) substitui o polling. O
   front só **mostra** prazos; quem expira é o banco.

```
             ┌────────────┐   cart_add/merge    ┌─────────────┐
 visitante ─►│ carrinho   │ ─────────────────► │ cart_items  │ (só intenção)
             │ (local)    │   ao fazer login    └─────────────┘
             └────────────┘                            │ begin_checkout
                                                       ▼
 ┌──────────┐  join   ┌──────────┐   oferta    ┌──────────────┐  pagar   ┌────────┐
 │ waitlist │◄────────│ peça held│────────────►│ reservations │────────►│ orders │
 └──────────┘         └──────────┘             └──────────────┘          └────────┘
                             ▲  expire_due / cancelar      │   apply_payment_event
                             └─────────────────────────────┘   (webhook, cartão, retorno)
                                         │
                                  events (auditoria) · outbox (estorno, aviso)
```

---

## 4. Máquinas de estados

### 4.1 Peça (`products.state`)

```
            reserve (checkout ou oferta)
 available ───────────────────────────────► held
     ▲                                       │  │
     │ release (sem fila)                     │  │ pagamento confirmado
     └───────────────────────────────────────┘  ▼
                                               sold
 held ──release (com fila)──► held   (mesma peça, novo dono: oferta)
 available ──admin retira──► withdrawn         (só se nunca vendida)
 sold ──estorno──► sold                         (não volta à vitrine sozinha; ver decisão D10)
```

| De → Para | Quem |
|---|---|
| `available → held` | `begin_checkout`, `accept_offer`, `release` (oferta), admin |
| `held → held` | `release` com fila (troca o dono) |
| `held → available` | `release` sem fila |
| `held → sold` | `apply_payment_event` (pago) |
| `available → withdrawn` | admin |
| `sold → *` | nunca automaticamente |

### 4.2 Reserva (`reservations.status` + `phase`)

```
                    ┌──────── phase ────────┐
 active ── checkout → awaiting_payment → in_review ──► converted (venda paga)
   │         offer ─┘ (aceitou)
   ├──► expired     (prazo venceu)
   ├──► released    (dono desistiu / trocou forma de pagamento / recusou oferta)
   └──► cancelled   (admin, ou pedido recusado pelo Mercado Pago)
```

| Fase | Começa quando | Prazo (`shop_settings`) |
|---|---|---|
| `offer` | fila promoveu a pessoa | `ttl_offer` (sugestão: 15 min) |
| `checkout` | `begin_checkout` / aceitou a oferta | `ttl_checkout` (sugestão: 10 min) |
| `awaiting_payment` | cobrança criada | Pix: `ttl_pix` (30 min); Checkout Pro: `ttl_pro` (60 min) |
| `in_review` | boleto emitido / cartão em análise / Pix gerado no Checkout Pro | vencimento do Mercado Pago + folga (`boleto_grace` 4 dias; cartão `ttl_card_review` 3 dias) |

Invariante: **no máximo uma reserva `active` por peça**, garantida por índice
único parcial **e** por lock de linha.

### 4.3 Pedido (`orders.status`)

```
 awaiting_payment ──► in_review ──► paid ──► refunded
        │    │            │          │
        │    │            │          └──► charged_back
        │    │            └─► expired / rejected
        │    └─► cancelled (dono desistiu)
        └─► expired / rejected
 expired / cancelled ──pagamento chega──► paid_after_expiry ──► paid (honrado) | refund_pending ──► refunded
```

A tabela `order_transitions(from_status, to_status)` lista **todas** as
transições válidas. `order_transition()` recusa as outras com `P0001`.

### 4.4 Fila (`waitlist.status`)

```
 waiting ──► offered ──► accepted (virou reserva phase=checkout)
    │           ├──► declined   (recusou)
    │           └──► expired    (oferta venceu)
    ├──► left        (saiu)
    └──► cancelled   (peça vendida, retirada ou honrada para quem pagou depois)
```

---

## 5. Modelo de dados (DDL proposto)

Rascunho para revisão (nomes e tipos podem mudar na fase 2).

```sql
-- Estados
CREATE TYPE product_state      AS ENUM ('available','held','sold','withdrawn');
CREATE TYPE reservation_status AS ENUM ('active','converted','expired','released','cancelled');
CREATE TYPE reservation_phase  AS ENUM ('offer','checkout','awaiting_payment','in_review');
CREATE TYPE order_status       AS ENUM ('awaiting_payment','in_review','paid','expired','rejected',
                                        'cancelled','paid_after_expiry','refund_pending','refunded','charged_back');
CREATE TYPE waitlist_status    AS ENUM ('waiting','offered','accepted','declined','expired','left','cancelled');

-- Peça: estado público, sem dono
ALTER TABLE products
  ADD COLUMN state         product_state NOT NULL DEFAULT 'available',
  ADD COLUMN state_until   timestamptz,          -- fim da reserva atual (público: "reservada até 14:30")
  ADD COLUMN waitlist_size int NOT NULL DEFAULT 0;
-- status/reserved antigos ficam sincronizados por trigger até a etapa 5.

-- Configuração (uma linha só, com CHECKs)
CREATE TABLE shop_settings (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  ttl_offer interval NOT NULL DEFAULT '15 min',
  ttl_checkout interval NOT NULL DEFAULT '10 min',
  ttl_pix interval NOT NULL DEFAULT '30 min',
  ttl_pro interval NOT NULL DEFAULT '60 min',
  ttl_card_review interval NOT NULL DEFAULT '3 days',
  boleto_days int NOT NULL DEFAULT 3,
  boleto_grace interval NOT NULL DEFAULT '4 days',
  provider_margin interval NOT NULL DEFAULT '2 min',  -- MP vence antes de nós
  max_active_reservations int NOT NULL DEFAULT 10,
  max_items_per_order int NOT NULL DEFAULT 10,
  max_cart_items int NOT NULL DEFAULT 30,
  max_waitlist int NOT NULL DEFAULT 20,
  cooldown_expirations int NOT NULL DEFAULT 3,         -- N expirações...
  cooldown_window interval NOT NULL DEFAULT '24 hours',-- ...nesta janela...
  cooldown_for interval NOT NULL DEFAULT '2 hours'     -- ...bloqueiam reservas por este tempo
);

-- Pedido (vendas e doações)
CREATE TABLE orders (
  id uuid PRIMARY KEY,                       -- = sales.order_id / donations.id existentes
  kind text NOT NULL CHECK (kind IN ('sale','donation')),
  user_id uuid REFERENCES profiles(id),      -- NULL só em doação anônima antiga
  status order_status NOT NULL,
  payment_method payment_method NOT NULL,
  amount numeric(10,2) NOT NULL CHECK (amount > 0),
  provider text NOT NULL DEFAULT 'mercadopago' CHECK (provider IN ('mercadopago','manual')),
  provider_payment_id text,                  -- pagamento aprovado/em andamento
  provider_preference_id text,               -- Checkout Pro
  checkout_url text,                         -- retomar Checkout Pro de qualquer aparelho
  pix_code text,                             -- retomar Pix (o QR é gerado no cliente)
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX ON orders (provider_payment_id) WHERE provider_payment_id IS NOT NULL;
CREATE INDEX ON orders (expires_at) WHERE status IN ('awaiting_payment','in_review');
CREATE TABLE order_transitions (from_status order_status, to_status order_status, PRIMARY KEY (from_status, to_status));

-- sales/donations continuam como linhas do pedido (FK para orders)
ALTER TABLE sales     ADD CONSTRAINT sales_order_fk     FOREIGN KEY (order_id) REFERENCES orders(id);
ALTER TABLE donations ADD COLUMN order_id uuid REFERENCES orders(id);

-- Reserva
CREATE TABLE reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES products(id),
  user_id uuid NOT NULL REFERENCES profiles(id),
  order_id uuid REFERENCES orders(id),        -- NULL nas fases offer/checkout
  status reservation_status NOT NULL DEFAULT 'active',
  phase reservation_phase NOT NULL,
  source text NOT NULL CHECK (source IN ('checkout','waitlist','admin')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz
);
CREATE UNIQUE INDEX reservations_one_active ON reservations (product_id) WHERE status = 'active';
CREATE INDEX reservations_due ON reservations (expires_at) WHERE status = 'active';
CREATE INDEX ON reservations (user_id) WHERE status = 'active';

-- Carrinho
CREATE TABLE cart_items (
  user_id uuid REFERENCES profiles(id) ON DELETE CASCADE,
  product_id uuid REFERENCES products(id) ON DELETE CASCADE,
  added_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, product_id)
);

-- Fila
CREATE TABLE waitlist (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES products(id),
  user_id uuid NOT NULL REFERENCES profiles(id),
  status waitlist_status NOT NULL DEFAULT 'waiting',
  joined_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  offered_at timestamptz,
  ended_at timestamptz
);
CREATE UNIQUE INDEX waitlist_one_per_user ON waitlist (product_id, user_id) WHERE status IN ('waiting','offered');
CREATE INDEX waitlist_next ON waitlist (product_id, joined_at, id) WHERE status = 'waiting';

-- Auditoria (append-only)
CREATE TABLE events (
  id bigserial PRIMARY KEY,
  at timestamptz NOT NULL DEFAULT now(),
  actor text NOT NULL CHECK (actor IN ('user','admin','system','mercadopago')),
  actor_id uuid,
  entity text NOT NULL,       -- product | order | reservation | waitlist | cart
  entity_id uuid NOT NULL,
  type text NOT NULL,
  from_state text, to_state text,
  payload jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX ON events (entity, entity_id, at);

-- Efeitos externos
CREATE TABLE outbox (
  id bigserial PRIMARY KEY,
  kind text NOT NULL CHECK (kind IN ('mp_refund','mp_cancel_payment','mp_reconcile','notify')),
  dedupe_key text UNIQUE,                    -- ex.: 'refund:<payment_id>'
  payload jsonb NOT NULL,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','running','done','failed')),
  attempts int NOT NULL DEFAULT 0,
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Avisos dentro do app (Realtime)
CREATE TABLE notifications (
  id bigserial PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  type text NOT NULL,                        -- offer, reservation_expiring, sold, refund...
  payload jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at timestamptz
);
```

### RLS

| Tabela | anon | usuário | admin | escrita |
|---|---|---|---|---|
| `products` (inclui `state`, `state_until`, `waitlist_size`) | lê | lê | lê/escreve campos de catálogo | estado só por RPC (trigger impede UPDATE direto de `state`) |
| `orders` | — | os próprios | todos | só RPC |
| `reservations` | — | as próprias | todas | só RPC |
| `cart_items` | — | os próprios (SELECT) | — | só RPC (`cart_*`) |
| `waitlist` | — | as próprias | todas | só RPC |
| `events` | — | — | lê | só funções internas |
| `outbox` | — | — | lê | só funções internas / `service_role` |
| `notifications` | — | as próprias (lê, marca lida via RPC) | — | só funções internas |
| `shop_settings` | — | lê | lê/escreve via RPC | — |

Quem reservou e quem está na fila **não aparece** em nada que o visitante
lê. Na peça, só aparecem `state`, `state_until` e `waitlist_size`.

---

## 6. Funções (RPCs) e quem pode chamar

Todas são `SECURITY DEFINER`, com `SET search_path = public, pg_temp`. Erros
de regra usam `P0001`, com mensagem em português.

### Usuário (`authenticated`)

| Função | Faz |
|---|---|
| `cart_add(product_id)` / `cart_remove(product_id)` | Idempotentes; respeitam `max_cart_items`; recusam peça vendida/retirada. |
| `cart_merge(product_ids uuid[]) → jsonb` | Mescla o carrinho local ao fazer login; devolve o que entrou e o que ficou de fora (e por quê). Idempotente. |
| `begin_checkout(product_ids uuid[]) → jsonb` | Expira preguiçosamente o que estiver vencido nessas peças; reserva (`phase=checkout`) as disponíveis; **reaproveita** reservas ativas do próprio usuário; devolve por peça: `reserved / mine / taken / sold / limit`. Checa limites e cooldown. **Checkout parcial:** o front decide seguir com as reservadas. |
| `release_my_reservation(product_id)` | Dono desiste; a peça vai para a fila ou para a vitrine. Se havia cobrança emitida, enfileira `mp_cancel_payment`. |
| `cancel_my_order(order_id)` | Desiste do pedido inteiro (trocar a forma de pagamento = cancelar + `begin_checkout`, que reaproveita as reservas). |
| `waitlist_join(product_id)` / `waitlist_leave(product_id)` | Só com a peça `held` por outra pessoa; respeita `max_waitlist`. |
| `accept_offer(product_id)` / `decline_offer(product_id)` | Aceitar passa a reserva de `offer` para `checkout`; recusar chama `release`. |
| `donate_start(amount, anonymous)` | Cria o pedido de doação (substitui `donate()` no fluxo com gateway). |
| `mark_notifications_read(ids bigint[])` | — |

Leitura: views `my_reservations`, `my_waitlist`, `my_orders`, todas com
`security_invoker = true`.

### Sistema (`service_role` — Edge Functions e cron)

| Função | Faz |
|---|---|
| `order_create(user_id, product_ids, method) → (order_id, amount, expires_at)` | Converte as reservas `checkout` do usuário em pedido `awaiting_payment`; prazo vem de `shop_settings`; valor vem do banco. |
| `order_attach(order_id, payment_id?, preference_id?, checkout_url?, pix_code?)` | Guarda os dados de retomada. Se falhar, a Edge Function **desfaz** (corrige o problema 17). |
| `apply_payment_event(order_ref, payment_id, mp_status, mp_status_detail, amount, source) → text` | **Porta única**: idempotente por `(payment_id, status)`, confere valor e referência, aplica a transição, gera evento, enfileira efeitos. |
| `expire_due(max int) → int` | Varredura: expira reservas e pedidos vencidos em lotes (`FOR UPDATE SKIP LOCKED`), chamando `release()`. |
| `outbox_claim(max int) → setof outbox` / `outbox_done(id, ok, error)` | Worker pega lote com `SKIP LOCKED`, com backoff exponencial. |

### Interno (sem grant para ninguém da API)

`order_transition()`, `release(product_id, reason)` (decide fila × vitrine e
promove o próximo), `log_event()`, `enqueue()`, `notify_user()`,
`expire_for_products(ids)` (expiração preguiçosa).

### Admin (`authenticated` + `is_admin()`)

`admin_extend_reservation`, `admin_cancel_reservation(reason)`,
`admin_remove_from_waitlist`, `admin_set_order_status(order, status, reason)`
(recusa cartão em análise — corrige o 22), `admin_retry_outbox`,
`admin_update_settings`, `admin_withdraw_product`.

### Compatibilidade

`checkout()`, `donate()`, `set_order_status()`, `set_donation_status()` e
`gateway_*` viram **finas camadas** sobre as funções novas até a etapa 5, para
o front e as Edge Functions antigos continuarem funcionando durante a
migração.

---

## 7. Fluxos ponta a ponta

### 7.1 Compra com Pix (transparente)

1. Carrinho → **Finalizar** → `begin_checkout(ids)`. As peças viram `held`
   (fase `checkout`, 10 min). Peça tomada por outra pessoa aparece como
   "pegaram antes de você — entrar na fila?". O usuário segue com o resto.
2. Escolhe Pix → `mp-pix` → `order_create` (reservas → `awaiting_payment`,
   `expires_at = now + ttl_pix`) → Mercado Pago com
   `date_of_expiration = expires_at − provider_margin` → `order_attach(pix_code)`.
3. A tela mostra o QR e a contagem; Realtime em `orders` leva para "Pago!".
4. Fechou o app? O banner "Você tem um pagamento em andamento" (em qualquer
   aparelho) reabre o mesmo Pix pelo `pix_code`.
5. Pago → webhook → `apply_payment_event` → pedido `paid`, reservas
   `converted`, peças `sold`, filas `cancelled` com aviso, a peça sai de
   **todos** os `cart_items`.
6. Não pago → o Mercado Pago expira o Pix 2 min antes → webhook `expired` →
   pedido `expired` → `release()` de cada peça (fila ou vitrine). Se o webhook
   se perder, `expire_due` faz o mesmo no prazo.

### 7.2 Cartão (transparente)

Igual até o 2. `mp-card` cobra: aprovado → `apply_payment_event(source=sync)`
na hora; recusado → `rejected` e as reservas **voltam para `checkout`**,
para tentar outro cartão sem perder a peça (dentro do prazo restante);
`in_process` → `in_review` com `ttl_card_review`.

### 7.3 Checkout Pro

`mp-checkout` → `order_create` → preferência com
`expiration_date_to = expires_at − margin` → `order_attach(preference_id,
checkout_url)`. Recusa dentro da página do Mercado Pago **não cancela**
(eventos `rejected` de um `payment_id` qualquer viram só evento). Boleto ou Pix
gerado → `in_review` com prazo derivado do vencimento informado. "Continuar
pagamento" usa o `checkout_url` salvo no banco.

### 7.4 Fila

1. Peça `held` → "Entrar na fila" → `waitlist_join`. A peça mostra
   "Reservada · 3 na fila"; o usuário vê "você é o 2º".
2. A reserva atual expira ou é liberada → `release()` na mesma transação:
   pega o primeiro `waiting` (`ORDER BY joined_at, id FOR UPDATE SKIP
   LOCKED`), cria a reserva `phase=offer` para ele (15 min), muda a fila para
   `offered` e grava `notifications`.
3. O usuário recebe o banner "A peça X é sua por 15 min" → **Quero** →
   `accept_offer` → `phase=checkout` → segue o fluxo normal.
4. Recusou ou deixou vencer → `release()` de novo → próximo da fila. Fila
   vazia → `available`.

### 7.5 Visitante → login

O carrinho local continua igual. No login, `cart_merge(ids_locais)` → o
servidor vira a fonte da verdade e o `localStorage` passa a ser só cache. As
peças que saíram aparecem num aviso: "2 peças do seu carrinho já foram
vendidas".

---

## 8. Expiração

Três camadas, nenhuma suficiente sozinha:

1. **O Mercado Pago vence antes.** Todo vencimento enviado ao Mercado Pago é
   `expires_at − provider_margin` (2 min). Na maioria dos casos o webhook
   `expired` chega antes do nosso prazo, e o pagamento tardio fica
   praticamente impossível.
2. **Expiração preguiçosa nas ações.** `begin_checkout`, `waitlist_join`,
   `accept_offer`, `cart_add` e `order_create` chamam
   `expire_for_products(ids)` antes de decidir. Ninguém é barrado por uma
   reserva vencida.
3. **Varredura frequente.** `expire_due(200)` no `pg_cron` a cada **30 s**
   (o `pg_cron` do Supabase aceita intervalo em segundos), idempotente, por
   índice parcial em `expires_at`. Na **leitura** pura (vitrine), uma peça
   vencida pode aparecer como "Reservada" por até 30 s. Aceito, porque a
   próxima ação a libera na hora.

**Cartão em análise ou boleto no fim do prazo:** em vez de expirar às cegas,
enfileira `mp_reconcile`. O worker consulta o pagamento: se resolveu, aplica;
se segue pendente, pede `mp_cancel_payment` e só então expira. Assim não se
libera uma peça que o Mercado Pago está prestes a aprovar.

---

## 9. Pagamento, reconciliação e outbox

### `apply_payment_event`

```
entrada: order_ref (sale:<id> | donation:<id>), payment_id, mp_status, detail, amount, source
1. trava o pedido (FOR UPDATE)
2. já aplicado (payment_id + status)?            → 'already'
3. valor ≠ orders.amount                         → evento amount_mismatch, sem transição
4. pedido em awaiting_payment/in_review:
     approved           → paid (reservas converted, peças sold, filas cancelled, sai dos carrinhos)
     in_process/pending → in_review (+ prazo)
     rejected           → transparente: reservas voltam a checkout; Pro: só evento
     cancelled/expired  → expired + release()
5. pedido expired/cancelled e approved           → paid_after_expiry → política (D4)
6. pedido paid e refunded/charged_back           → refunded/charged_back (corrige o 19)
7. grava evento sempre; devolve o resultado
```

**Pagou depois de expirar (D4).** Proposta padrão:

- todas as peças ainda `available` ou só em `offer`/fila → **honra**: pedido
  `paid`, peças `sold`, oferta e fila canceladas com aviso;
- qualquer peça já `held` em `awaiting_payment`/`in_review` por outra pessoa,
  ou `sold` → `refund_pending` + `outbox mp_refund` (automático ou um clique
  do admin, conforme D4) + aviso ao comprador. **Pedido de várias peças é
  tudo-ou-nada** (ver D11).

### Outbox

- Gravada na **mesma transação** da mudança de estado; `dedupe_key` evita
  efeito duplicado.
- **Worker:** nova Edge Function `mp-outbox`, chamada pelo `pg_cron` a cada
  30 s via `pg_net` (com segredo no Supabase Vault), que faz `outbox_claim` →
  executa → `outbox_done`. Backoff 30 s · 2 min · 10 min · 1 h · 6 h; depois de
  6 tentativas vira `failed` e aparece no painel.
- Chamadas: estorno `POST /v1/payments/{id}/refunds` (com
  `X-Idempotency-Key = dedupe_key`), cancelamento de cobrança pendente
  `PUT /v1/payments/{id} {status:'cancelled'}`, consulta
  `GET /v1/payments/{id}`. **A validar na fase 3**, com o MCP do Mercado Pago,
  quais desses a conta permite.

---

## 10. Tempo real e front

**Realtime (`postgres_changes`, respeitando o RLS):** `products` (público),
`orders`, `reservations`, `waitlist`, `cart_items`, `notifications` (cada um só
vê os seus). O polling de `Payment.jsx` e `PaymentReturn.jsx` vira fallback
(a cada 15 s, só se o canal cair).

**Estado no front:** o `AppContext` ganha `myReservations`, `myWaitlist`,
`myOrders`, `notifications` e um `cart` vindo do servidor (logado) ou do
`localStorage` (visitante). Sem biblioteca nova.

**Telas:**

| Onde | Muda |
|---|---|
| Vitrine/peça | Selos: Disponível · Reservada (N na fila) · **Reservada por você** (mm:ss) · **Oferta para você** · Vendida. Botões: Comprar / Entrar na fila / Sair da fila / Continuar pagamento / Aceitar oferta. |
| Carrinho | Grupos: Disponíveis (somam no total) · Reservadas por você (continuar pagamento) · Reservadas por outra pessoa (entrar na fila) · aviso "mudou desde sua última visita". |
| Checkout | Resultado do `begin_checkout` por peça; segue com as que deu. |
| Pagamento | Contagem do `expires_at`; "trocar forma de pagamento"; Realtime. |
| Banner global | Reserva ativa ou oferta da fila, com o tempo restante. |
| Perfil | Minhas reservas · Minhas filas · pedidos com status novo (em análise, estornado). |
| Offline | Aviso "pode estar desatualizado" sobre o estado das peças (corrige o 23); nada de reserva/fila offline. |

Contagem regressiva: `aria-live="polite"` anunciando só em marcos
(5 min, 1 min, expirou), e não a cada segundo.

---

## 11. Admin

- **Painel:** cards de Reservas ativas, Filas, Em análise, **Precisa de atenção**
  (pagou depois de expirar, valor divergente, outbox com falha). "Pendentes"
  deixa de falar só de Pix.
- **Nova tela "Reservas e filas":** lista com peça, pessoa, forma de
  pagamento, expira em, tamanho da fila; ações de estender, cancelar e remover
  da fila (todas pedem motivo e geram evento).
- **Linha do tempo** de peça e de pedido (lê `events`).
- **Configurações:** edita `shop_settings` com os limites (os CHECKs barram
  valor absurdo).
- Cartão em análise continua só leitura (agora também no banco, corrigindo o 22).

---

## 12. Plano de migração em etapas

Cada etapa vai para produção sozinha, mantém os 3 modos de pagamento
funcionando e tem volta.

| Etapa | O que entra | Comportamento visível | Volta |
|---|---|---|---|
| **0 — Hotfix** (já) | Problema 17: `mp-pix`/`mp-card` desfazem o pedido se `gateway_attach` falhar. `cancel_stale_pix` passa a cancelar também cartão pendente sem `provider_ref`. Aviso no topo do `schema.sql` (problema 20). | nenhum | redeploy anterior |
| **1 — Base aditiva** (`database/010-estados-base.sql`) | Enums, `shop_settings`, `orders`, `order_transitions`, `reservations`, `products.state/state_until/waitlist_size`, `events`, `outbox`, `notifications`, `cart_items`, `waitlist`, RLS, grants, publication do Realtime. **Sem trigger e sem backfill** (ajuste por ser produção direta: nada em uso muda). | nenhum (nada novo é usado ainda) | `010-estados-base-rollback.sql`; colunas antigas intocadas |
| **2 — Núcleo no banco** (`020-nucleo.sql`) | Backfill de `orders`/`reservations`/`products.state` **na mesma transação** da troca; funções novas; `checkout()`, `donate()`, `settle_*`, `gateway_*` e `cancel_stale_pix` viram camadas sobre elas; sincronia de compatibilidade `state → status/reserved`; `expire_due` a cada 30 s. | prazos ficam consistentes; problemas 18 e 19 resolvidos; reserva ganha dono | rodar de novo `migracao-mercadopago.sql` (restaura as funções antigas; as tabelas novas ficam ociosas) |
| **3 — Edge Functions** | `begin_checkout`/`order_create`/`order_attach` nas 3 funções; webhook e cartão → `apply_payment_event`; `mp-outbox` + agendamento. | retomar Pix/Checkout Pro; pagou depois de expirar tratado; estornos | redeploy da versão anterior (as camadas da etapa 2 continuam aceitando) |
| **4 — Front** | Carrinho no servidor + mescla, Realtime, novos selos e botões, banner, fila, perfil, telas do admin. | tudo da seção 10 e 11 | revert do front (o banco segue compatível) |
| **5 — Limpeza** (`050-limpeza.sql`, só depois de 1 semana estável) | Remove `products.reserved`, a sincronia, as camadas `gateway_*`, as colunas de pagamento duplicadas em `sales`/`donations` e o polling. | nenhum | backup antes; esta é a única etapa sem volta trivial |

**Decisões tomadas na implementação da etapa 2:**
- Cancelamento do sistema distingue **prazo vencido** (`expired`, conta para o
  anti-abuso) de **cobrança recusada/não gerada** (`rejected`, não conta). A
  varredura `expire_due` marca o motivo com a flag de transação `app.motivo`.
- Doação não ganhou coluna `order_id`: `orders.id` é o próprio `donations.id`
  (como em vendas, onde `orders.id = sales.order_id`).
- Pedido criado por `checkout()` nasce `provider='manual'` sem prazo (Pix) e
  vira `mercadopago` com prazo no `gateway_attach` — é assim que o modo sem
  gateway (Pix estático) continua sem expirar sozinho.
- Teste do banco em `database/tests/nucleo.test.mjs` (`npm run test:db`):
  Postgres real em WASM (PGlite) com stubs do Supabase.

**Sem projeto de teste (decisão do dono):** cada migração é idempotente, roda
em transação, traz bloco de verificação e arquivo de rollback; testes de
concorrência rodam em produção com usuários `@bazarteste.dev` e peças de teste
criadas e apagadas pelo próprio script.

Testes da seção 7 do prompt: concorrência, RLS e máquina de estados entram na
etapa 2; webhook fora de ordem, corrida e pagou depois de expirar na etapa 3;
mescla e Realtime na etapa 4. Para a concorrência: script Node que abre N
clientes Supabase com tokens de usuários de teste e dispara `begin_checkout`
em paralelo; roda contra uma **branch** do Supabase ou um projeto de teste,
nunca contra produção.

---

## 13. Riscos

| Risco | Mitigação |
|---|---|
| Sincronia `state ↔ status/reserved` divergir durante a transição | Trigger único e teste que compara as duas visões; a etapa 5 remove a duplicidade |
| `pg_cron` em segundos ou `pg_net` indisponível no plano | Verificar na etapa 1; plano B: cron de 1 min + expiração preguiçosa (já cobre ações) |
| API de estorno/cancelamento sem permissão na conta | Verificar na fase 3; plano B: estorno vira "um clique" do admin no painel do Mercado Pago, com o link |
| Cota do Realtime | O projeto é pequeno; canais só em telas abertas; fallback com polling lento |
| Complexidade (5 tabelas novas) para um projeto acadêmico/beneficente | Etapas independentes; se preciso, dá para parar na etapa 3 (sem fila e sem carrinho no servidor) e ainda resolver os problemas graves |
| Backfill de pedidos antigos com dados incoerentes | Etapa 1 roda o backfill numa transação, com relatório de linhas ignoradas antes de commitar |
| Dados de teste misturados | `zerar-testes.sql` reescrito para o modelo novo |

---

## 14. Alternativas descartadas

| Alternativa | Por que não |
|---|---|
| **Carrinho segura a peça** (estilo ingresso) | Quem só "guarda para depois" travaria peça única; a reserva no checkout com prazo curto resolve o problema real (4). Fica como decisão D1, caso você prefira. |
| **Manter `status + reserved`** e só remendar | O par já gerou um hack na trigger e no front (`isReserved/isSold/onShelf`); com fila e oferta viraria uma terceira flag. |
| **Expiração só por cron** | Até 15 min (ou 30 s) de peça presa; a preguiçosa custa pouco e resolve as ações. |
| **Advisory locks** em vez de lock de linha | Lock de linha + índice único parcial são mais simples e à prova de esquecimento; advisory exige disciplina em todo caminho. |
| **Fila "primeiro que clicar"** (só avisar todos quando volta) | Injusta e gera corrida; a oferta exclusiva com prazo é o padrão justo. |
| **Fila de mensagens externa** (Redis, SQS) | Infra nova para manter; a outbox no Postgres é transacional com a mudança de estado. |
| **Chamar a API do Mercado Pago dentro de trigger** (`pg_net` direto) | Efeito externo dentro de transação que pode dar rollback; a outbox separa as duas coisas. |
| **Realtime por `broadcast`** | `postgres_changes` já respeita o RLS sem código extra; `broadcast` só se a escala pedir. |
| **Um pedido por peça** | Simplificaria a fila, mas mudaria o pagamento (várias cobranças por compra); mantido um pedido com várias peças. |
| **Remover o modo sem gateway agora** | Decisão sua (D9); o desenho o suporta como `provider='manual'`. |

---

## 15. Decisões abertas (preciso da sua resposta)

As perguntas da seção 8 do prompt, agora com a minha recomendação, e mais
duas que o desenho levantou (D10, D11).

| # | Pergunta | Recomendação |
|---|---|---|
| D1 | O carrinho segura a peça ou é só intenção? | Só intenção; reserva no checkout (10 min) |
| D2 | Prazos | oferta 15 min · checkout 10 min · Pix 30 min · Checkout Pro 60 min · boleto 3 dias + 4 de compensação · cartão em análise 3 dias |
| D3 | Limites | 10 reservas ativas · 10 peças por pedido · 30 no carrinho · fila de 20 · cooldown de 2 h após 3 expirações em 24 h |
| D4 | Pagou depois de expirar e a peça já é de outra pessoa | Estorno **automático** pela API (com o clique do admin como plano B) |
| D5 | Aviso de fila | Só no app agora; e-mail depois, pela mesma `notify()` |
| D6 | Quem está na fila pode ter outra reserva ativa? | Sim, contando no limite de D3 |
| D7 | Admin reserva para alguém / venda no balcão? | Sim, como `source='admin'`, mas o fluxo de balcão fica para depois |
| D8 | Estado `withdrawn` para peça retirada? | Sim |
| D9 | Manter o modo sem gateway? | Manter só o Pix estático como `provider='manual'`; remover cartão e boleto simulados |
| D10 | Peça estornada depois de vendida volta para a vitrine? | Não automaticamente: o admin decide (a roupa pode ter sido entregue) |
| D11 | Pedido de várias peças, pagou depois de expirar, só algumas ainda livres | Tudo-ou-nada: estorna tudo (estorno parcial complica o comprador e o painel) |

Também preciso saber:

- **Etapa 0** (hotfix do problema 17): posso fazer já, separado deste desenho?
- **Ambiente de teste:** existe ou posso pedir uma **branch** do Supabase / um
  projeto de teste para rodar as migrações e os testes de concorrência?
  Produção não serve para isso.
- **Escopo:** seguir até a etapa 5 ou parar na 3 (resolve os problemas graves,
  sem fila nem carrinho no servidor)?
