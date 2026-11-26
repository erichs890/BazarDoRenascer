# Prompt — Reestruturação do carrinho, reservas e filas do Bazar do Renascer

> Cole este arquivo inteiro como pedido para o agente que vai fazer o trabalho.
> Ele foi escrito para ser autossuficiente: descreve o sistema como está hoje,
> os problemas, o que se espera do novo desenho, as restrições que não podem
> ser quebradas e como o trabalho será aceito.

---

## 0. Seu papel e como trabalhar

Você é o engenheiro responsável por **redesenhar e reimplementar** todo o ciclo
de vida de uma peça desde o momento em que alguém se interessa por ela até a
venda confirmada (ou a desistência): **carrinho, reserva, fila de espera,
expiração, confirmação de pagamento e liberação**. O sistema já está em uso
com pagamento real pelo Mercado Pago; você vai mexer em dinheiro e em estoque
de peças **únicas**, então correção vale mais que velocidade.

Regras de trabalho:

1. **Leia antes de propor.** Antes de escrever qualquer código, leia os
   arquivos listados na seção 2 e confirme (ou corrija) a descrição que eu dou
   aqui. Se algo que eu digo não bater com o código, **o código vence** — me
   avise da divergência.
2. **Entregue primeiro um documento de desenho** (seção 9, fase 1) e **pare
   para aprovação** antes de implementar. Nesse documento, toda decisão que
   tiver alternativa real precisa vir com a alternativa descartada e o motivo.
3. **Pergunte o que for decisão de produto**, não invente. A seção 8 lista as
   perguntas que eu já sei que existem; se surgirem outras, pergunte.
4. **Migração em etapas, sem derrubar o que funciona.** O app continua
   vendendo durante a transição. Cada etapa precisa poder ir para produção
   sozinha e ter caminho de volta.
5. **Nada de regra de negócio só no front.** Toda regra que protege estoque ou
   dinheiro vive no Postgres (RPC, constraint, trigger, RLS) ou em Edge
   Function com `service_role`. O front só exibe e pede.
6. **Prove o que afirma.** "Funciona" só depois de teste automatizado ou
   verificação descrita passo a passo, com o resultado. Concorrência se prova
   com teste concorrente, não com raciocínio.

---

## 1. O produto em uma página

Bazar beneficente: vende **roupas doadas, cada peça é única** (não existe
quantidade em estoque) e recebe doações em dinheiro. App é um PWA em React
(Vite) com Supabase (Postgres + Auth + Storage + Edge Functions em Deno).
Pagamento pelo Mercado Pago em três modos, escolhidos por
`VITE_PAYMENT_GATEWAY`:

- `mercadopago-pro` — **Checkout Pro**: a pessoa vai para a página do Mercado
  Pago (Pix, cartão até 3x, boleto) e volta para `/pagamento/retorno`.
- `mercadopago` — **Transparente**: Pix (QR no app) e cartão (Card Payment
  Brick dentro do app).
- vazio — Pix estático com confirmação manual pelo admin; cartão e boleto
  simulados. Modo legado/demonstração.

Públicos:

- **Visitante** (sem login): vê a vitrine e monta carrinho.
- **Usuário**: compra, doa, cadastra endereço (ViaCEP), vê histórico.
- **Admin**: painel, cadastro de peças, histórico de vendas/doações,
  confirmação/cancelamento manual. Admin **não compra** pela conta admin.

---

## 2. Como funciona hoje (leia estes arquivos)

### Banco
- `database/schema.sql` — tabelas, RLS, RPCs `checkout()` e `donate()`,
  trigger `protect_sold_product`, views `sales_detail`/`donations_detail`.
- `database/migracao-pix.sql` — status de pagamento (`pending`/`paid`/`cancelled`).
- `database/migracao-mercadopago.sql` — **a versão vigente** de quase tudo que
  importa aqui. Contém:
  - `products.reserved boolean` — peça com `status = 'sold'` e `reserved = true`
    é uma **reserva** (pedido pendente); `sold` + `reserved = false` é **venda
    confirmada**. `available` é disponível.
  - `protect_sold_product()` — bloqueia UPDATE/DELETE de peça `sold`, exceto
    dentro de transação com `set_config('app.liberando_peca','on',true)`.
  - `settle_order(order_id, status, by)` / `settle_donation(...)` — núcleo
    único de confirmação/cancelamento. Pago → `reserved = false`. Cancelado →
    `status = 'available', reserved = false`.
  - `checkout()` recriada: trava com `FOR UPDATE SKIP LOCKED`, marca
    `status='sold', reserved=true`, grava `sales` com `payment_status='pending'`
    (todas as formas). Tudo-ou-nada; máximo 50 peças; exige endereço.
  - `sales.provider_ref` — id do pagamento no Mercado Pago, ou `pref:<id>` no
    Checkout Pro enquanto nenhum pagamento foi aprovado.
  - `sales.provider_hold_until` — Checkout Pro: pagamento em andamento
    (boleto/Pix gerado/cartão em análise) estende o prazo.
  - `gateway_amount`, `gateway_attach`, `gateway_hold`, `gateway_settle`
    (devolve `ok | already | unknown | ref_mismatch | amount_mismatch |
    paid_after_cancel | ignored`) — só `service_role`.
  - `cancel_stale_pix()` agendada no `pg_cron` a cada 15 min: cancela Pix do
    gateway pendente há mais de 2 h e pedidos `pref:` sem pagamento em
    andamento há mais de 2 h (ou com o `provider_hold_until` vencido).
- `database/zerar-testes.sql` — script manual que apaga vendas de teste.

### Edge Functions (`supabase/functions/`)
- `_shared/pedido.ts` — `criaPedido()`: autentica, chama `checkout()`/`donate()`
  **com o token do usuário**, lê o valor com `gateway_amount`, devolve `desfaz()`.
- `mp-pix` — cria pedido + Pix com vencimento de **30 min**.
- `mp-card` — cria pedido + cobra token do Brick. Aprovado → `gateway_settle`
  na hora. Recusado → `desfaz()` (peça volta). Em análise → pendente.
- `mp-checkout` — cria pedido + preferência do Checkout Pro (expira em 1 h;
  boleto vence em 3 dias), `provider_ref = 'pref:<id>'`.
- `mp-webhook` — reconsulta o pagamento na API, mapeia status, chama
  `gateway_settle`; em andamento chama `gateway_hold`.
- `_shared/mercadopago.ts` — lógica pura + testes (`npm test`).

### Front
- `src/store/AppContext.jsx`:
  - carrinho = **array de ids no `localStorage`** (`bazar:cart`), por navegador,
    sem dono, sem validade;
  - catálogo = `select * from products` + snapshot em `localStorage` para abrir
    offline;
  - efeito que **remove do carrinho** peças vendidas (`isSold`) quando o
    catálogo recarrega;
  - `pixCharge`, `cardCharge`, `proCharge` chamam as Edge Functions e **não**
    esvaziam o carrinho.
- `src/lib/supabase.js` — `isReserved`, `isSold`, `onShelf`.
- `src/pages/user/Cart.jsx` — mostra disponíveis (somam no total) e reservadas
  (fora do total, com aviso). "Finalizar" só com disponíveis.
- `src/pages/user/Shop.jsx`, `ProductDetail.jsx`, `components/ui.jsx`
  (`ProductCard`) — selo "Reservada"; botão de compra desabilitado.
- `src/pages/user/Payment.jsx` — polling de status a cada 4 s (transparente).
- `src/pages/user/PaymentReturn.jsx` — volta do Checkout Pro; polling 3 s até
  60 s; guarda o link do Mercado Pago em `sessionStorage` para "tentar de novo".
- `src/pages/admin/*` — painel e históricos; `HistoryPage` confirma/cancela.
- **Não há Realtime**: tudo se atualiza por recarga ou polling.

---

## 3. Problemas conhecidos (o que motiva a reestruturação)

Confirme cada um no código; acrescente os que encontrar.

**Carrinho**
1. Carrinho vive no navegador: não acompanha a pessoa entre aparelhos, some ao
   limpar dados e não existe para o servidor (não dá para saber demanda, nem
   avisar ninguém).
2. Carrinho não segura nada: a peça pode ser reservada/vendida por outra pessoa
   enquanto está no carrinho, e quem tem a peça no carrinho só descobre ao
   recarregar ou ao tentar pagar ("Alguém comprou uma das peças antes de você").
3. A limpeza do carrinho depende de o catálogo ser recarregado naquele
   aparelho; em outro aparelho a peça vendida continua lá até a próxima carga.

**Reserva**
4. A reserva só nasce quando a cobrança é criada. Não existe "estou finalizando"
   — o intervalo entre abrir o checkout e gerar a cobrança é desprotegido.
5. A reserva não tem dono visível para o próprio comprador: ele vê "Reservada"
   na própria peça, sem saber se é dele, e **não consegue retomar** o pagamento
   de outro aparelho (o link de retomada está só no `sessionStorage`).
6. Enquanto a reserva do próprio usuário não expira, ele não consegue
   recomeçar o checkout da mesma peça (ex.: escolheu Pix, desistiu e quer
   cartão) — precisa esperar até 30 min / 2 h.
7. Um usuário pode acumular vários pedidos pendentes e segurar muitas peças
   sem pagar. Não há limite.
8. Prazos são inconsistentes e espalhados: Pix 30 min (função), cron cancela
   Pix só depois de 2 h, Checkout Pro 1 h de preferência + 2 h de cron, boleto
   3 dias + folga, cartão em análise sem prazo explícito. Não existe uma
   coluna "expira em" única; cada caminho calcula o seu.
9. A peça é única, mas a reserva é por **pedido**: um pedido de 3 peças trava as
   3 até o fim, mesmo que a pessoa só queira trocar uma.

**Fila**
10. Não existe fila de espera. Quem chega numa peça reservada só vê "Reservada"
    e vai embora; se a reserva cair, a peça volta em silêncio e quem queria não
    fica sabendo.

**Expiração e confirmação**
11. A expiração depende de `pg_cron` a cada 15 min: a peça pode ficar travada
    até 15 min além do prazo. Não há liberação "preguiçosa" (na leitura).
12. `paid_after_cancel` (pagou depois de expirar) só gera log; o estorno é
    manual e ninguém é avisado. A peça pode já ter sido vendida a outra pessoa.
13. Webhook e Edge Functions podem correr ao mesmo tempo sobre o mesmo pedido
    (ex.: `mp-card` aprovando enquanto o webhook chega). Há proteções pontuais
    (`gateway_settle` só mexe em pendente), mas não um modelo de estados
    explícito com transições válidas.
14. Não há registro de eventos: não dá para reconstruir o que aconteceu com uma
    peça ou um pedido (quem reservou, quando expirou, por quê).

**Admin e UX**
15. O admin não vê reservas ativas, prazos, nem fila. "Pendentes" no painel
    fala só de Pix.
16. Sem Realtime, a vitrine mostra estado velho; polling custa requisições e
    bateria no celular.

---

## 4. Objetivo

Um modelo **explícito, auditável e à prova de concorrência** para o ciclo de
vida de cada peça e de cada pedido, com:

- carrinho **no servidor** para usuários logados (com caminho para o visitante);
- **reserva com dono, prazo único e retomável**;
- **fila de espera** por peça reservada, com promoção automática e justa;
- **expiração confiável** (sem depender só de cron) e liberação imediata;
- **reconciliação** de pagamento fora de hora (`paid_after_cancel`) com
  tratamento definido;
- **eventos** registrados para auditoria e para alimentar a UI;
- **UI em tempo real** (Supabase Realtime) onde fizer diferença;
- tudo isso **sem regressão** nos três modos de pagamento.

---

## 5. Requisitos do novo desenho

### 5.1 Máquina de estados (obrigatório, documentada e aplicada no banco)

Defina e implemente máquinas de estados para **peça**, **item de carrinho**,
**reserva/pedido** e **entrada de fila**. Sugestão de ponto de partida — ajuste
com justificativa:

**Peça**
```
available ──(reserva criada)──► held ──(pagamento confirmado)──► sold
    ▲                            │
    └────(reserva expira/cancelada/recusada, fila vazia)────┘
held ──(reserva expira e há fila)──► held (para o próximo da fila)
available/held/sold ──(admin retira)──► withdrawn   (só se nunca vendida)
```

**Pedido (order)**
```
draft ─► awaiting_payment ─► paid
              │    │
              │    └─► payment_in_review (cartão em análise / boleto emitido) ─► paid | expired
              └─► expired | cancelled_by_user | rejected
paid ─► refunded (estorno)            expired ─► paid_after_expiry (reconciliação)
```

Requisitos da máquina:
- Transições válidas numa **tabela ou função única**; transição inválida
  **falha** com erro `P0001` e mensagem clara (nunca `40001`/`40P01` — o
  PostgREST retenta esses códigos para sempre; ver `fix-checkout-retry.sql`).
- Status atual numa coluna; histórico na tabela de eventos (5.7).
- `products.status` + `products.reserved` (o hack atual) devem ser
  substituídos por um estado de primeira classe. Planeje a migração dos dados
  existentes e a compatibilidade das views usadas pelo front durante a transição.

### 5.2 Carrinho no servidor

- Tabela `cart_items (user_id, product_id, added_at)` com RLS por dono;
  unicidade `(user_id, product_id)`.
- Carrinho **não reserva** a peça (decisão padrão — confirme na seção 8). Ele
  é uma lista de intenção; a reserva nasce no checkout (5.3).
- Visitante continua com carrinho local; ao fazer login, **mesclar** o local no
  servidor (idempotente, sem duplicar, descartando peças vendidas/retiradas com
  aviso).
- O carrinho reflete o estado de cada peça em tempo real: disponível, reservada
  por mim, reservada por outra pessoa (com opção de entrar na fila), vendida
  (sai sozinha, com aviso de "esta peça foi vendida").
- Limite de itens por carrinho (configurável).
- Peça vendida ou retirada sai de **todos** os carrinhos no servidor, no mesmo
  momento da venda — não depende de recarga no aparelho.

### 5.3 Reserva

- Uma reserva é **por peça** (`reservations`), com `user_id`, `order_id`,
  `expires_at`, `reason/source` e status. Um pedido agrupa reservas.
- **Prazo único**: `expires_at` é a fonte da verdade para TODOS os caminhos
  (Pix, cartão, Checkout Pro, boleto). Centralize os prazos numa tabela de
  configuração ou numa função `reservation_ttl(payment_method, phase)`, não em
  constantes espalhadas pelas Edge Functions e pelo SQL.
- **Fases** do prazo (sugestão; confirme na seção 8):
  - `checkout` (abriu o checkout, ainda não gerou cobrança): curto, ex. 10 min;
  - `awaiting_payment` Pix: igual ao vencimento do Pix;
  - `awaiting_payment` Checkout Pro: igual à validade da preferência;
  - `payment_in_review` (boleto emitido, cartão em análise): até o vencimento
    informado pelo Mercado Pago + folga de compensação.
  O vencimento enviado ao Mercado Pago **deriva** do `expires_at`, nunca o
  contrário.
- **Retomar**: o dono vê a reserva ativa em qualquer aparelho (perfil,
  carrinho, banner) com contagem regressiva e botão "continuar pagamento"
  (QR do Pix, link do Checkout Pro guardado **no banco**, não em
  `sessionStorage`).
- **Trocar forma de pagamento / desistir**: o dono pode cancelar a própria
  reserva (devolve a peça ou passa para a fila) e recomeçar. Defina o que
  acontece com uma cobrança já emitida (cancelar no Mercado Pago quando a API
  permitir; caso contrário, marcar para reconciliação).
- **Limites anti-abuso**: máximo de reservas ativas por usuário, máximo de
  peças por pedido, e cooldown para quem deixa reservas expirarem repetidamente
  (valores configuráveis; confirme na seção 8).
- **Parcial**: se uma peça do carrinho foi pega por outra pessoa, o checkout
  oferece seguir com as demais (hoje é tudo-ou-nada com erro).
- Concorrência: duas pessoas tentando reservar a mesma peça no mesmo instante
  → exatamente uma ganha; a outra recebe o estado atualizado e a opção de fila.
  Use locks de linha (`FOR UPDATE`/`SKIP LOCKED`) e constraints únicas
  (`UNIQUE (product_id) WHERE status IN (ativos)`) — as duas coisas, não uma.

### 5.4 Fila de espera

- Tabela `waitlist (product_id, user_id, position/joined_at, status, notified_at,
  offer_expires_at)`, RLS: cada um vê a própria posição; admin vê tudo.
- Entrar na fila só quando a peça está `held`. Não pode entrar na fila da
  própria reserva. Unicidade `(product_id, user_id)` entre entradas ativas.
- Quando a reserva **expira ou é cancelada** e há fila:
  - a peça **não volta para a vitrine**; vira uma **oferta** para o primeiro da
    fila, com prazo curto para aceitar (ex. 15 min — confirme);
  - aceitar = cria a reserva dele (fase `checkout`); recusar ou deixar a oferta
    vencer = passa para o próximo;
  - fila esgotada = peça volta a `available`.
- Ordem: FIFO por `joined_at` (desempate determinístico). Defina se quem tem
  reserva ativa de outra peça pode receber oferta.
- Aviso ao usuário: no app (Realtime/banner) obrigatório; e-mail ou push são
  opcionais e devem ficar atrás de uma interface (`notify()`), para plugar
  depois sem mexer na lógica.
- Mostrar na peça: "Reservada · N pessoas na fila · entrar na fila / você é o
  2º".
- Sair da fila a qualquer momento.
- Fila nunca vende a peça para duas pessoas: a promoção precisa ser atômica
  com a expiração da reserva anterior (mesma transação).

### 5.5 Expiração confiável

- Mantenha o `pg_cron` como **varredura de segurança**, mas a correção não
  pode depender dele:
  - **expiração preguiçosa**: toda leitura/ação que encontra uma reserva com
    `expires_at < now()` a trata como expirada (e a função de reserva expira
    antes de tentar reservar);
  - **varredura frequente**: ajuste a frequência (o `pg_cron` permite segundos
    em versões recentes; se não, use 1 min) e torne a função idempotente e
    barata (índice parcial em `expires_at` das reservas ativas).
- A expiração é **uma transação** por peça: expira a reserva, decide o destino
  (fila ou vitrine), registra evento, remove/atualiza itens de carrinho e
  notifica.
- Antes de expirar uma reserva com cobrança emitida, **consulte o Mercado
  Pago** quando o custo for aceitável (ou garanta que o webhook tardio seja
  tratado em 5.6). Documente a escolha.

### 5.6 Pagamento e reconciliação

- Toda chegada de informação de pagamento (resposta síncrona do cartão,
  webhook, retorno do Checkout Pro, consulta ativa) passa por **uma única
  função** de transição (`apply_payment_event(...)`), idempotente por
  `payment_id + status`, que:
  - confere referência (`external_reference`) e valor (valor do banco, nunca do
    navegador);
  - aplica a transição válida da máquina de estados ou registra por que não
    aplicou;
  - nunca quebra o webhook por caso esperado (retorna 200 para repetido/
    já resolvido; 5xx só para falha que vale retentativa).
- **Pagou depois de expirar** (`paid_after_expiry`):
  - se a peça ainda está livre ou só em fila: **honra a venda** (a peça é dele),
    remove a fila com aviso;
  - se a peça já foi reservada/vendida para outra pessoa: marca para
    **estorno**, chama a API de estorno do Mercado Pago (ou deixa a ação de um
    clique para o admin, conforme decisão da seção 8), e avisa o comprador.
  - Tudo registrado em evento e visível no painel.
- **Outbox**: efeitos externos (estorno, cancelamento de cobrança, notificação)
  são gravados numa tabela `outbox` na mesma transação da mudança de estado e
  processados por uma Edge Function/worker com retentativa e backoff. Nada de
  chamar API externa de dentro de trigger.
- Mantenha: Access Token só em secrets; `service_role` só nas Edge Functions;
  valor cobrado lido do banco; validação de assinatura do webhook quando
  `MP_WEBHOOK_SECRET` existir; `X-Idempotency-Key` em toda criação de cobrança.

### 5.7 Eventos e auditoria

- Tabela `events (id, at, actor (user/admin/system/mercadopago), entity
  (product/order/reservation/waitlist/cart), entity_id, type, from_state,
  to_state, payload jsonb)`. Append-only (sem UPDATE/DELETE pela API).
- Toda transição gera evento. O painel do admin mostra a linha do tempo de uma
  peça e de um pedido.

### 5.8 Tempo real e front

- Supabase Realtime em: estado das peças (vitrine, página da peça, carrinho),
  reservas e fila do próprio usuário, pedidos do próprio usuário (substitui o
  polling de `Payment.jsx` e `PaymentReturn.jsx`, com polling só como
  fallback). Respeite o RLS nos canais.
- Estados visíveis e textos (pt-BR), sem depender só de cor:
  - Vitrine/peça: Disponível · Reservada (N na fila) · Reservada por você
    (expira em mm:ss) · Oferta para você (aceite em mm:ss) · Vendida.
  - Carrinho: itens agrupados por estado; total só do que pode ser comprado;
    aviso quando algo mudou desde a última visita.
  - Banner global quando o usuário tem reserva ativa ou oferta de fila.
  - Perfil: "Minhas reservas" e "Minhas filas".
- Offline: o carrinho local continua funcionando para visitante; logado
  offline mostra o último estado conhecido e deixa claro que pode estar velho.
  Nenhuma ação de reserva/fila é enfileirada offline.
- Acessibilidade mantida: contagens regressivas com `aria-live` educado (sem
  anunciar a cada segundo), foco gerenciado em mudanças de estado, alvos de
  toque ≥ 44 px, contraste dos tokens existentes.

### 5.9 Admin

- Painel com: reservas ativas (peça, quem, forma de pagamento, expira em),
  filas (tamanho por peça), pedidos em análise, reconciliações pendentes
  (`paid_after_expiry`, estornos na outbox com falha).
- Ações: estender reserva, cancelar reserva (com motivo), remover alguém da
  fila, reprocessar item da outbox, confirmar/cancelar pedido manualmente
  (com motivo, gera evento). Cartão em análise continua só leitura.
- Configurações (tabela `settings`, editável pelo admin): prazos, limites,
  tamanho máximo de fila, prazo de oferta.
- Admin continua sem ler a base de endereços (só o do pedido, via
  `order_shipping`).

---

## 6. Restrições que não podem ser quebradas

- Stack: Vite + React 19, react-router v7, Supabase (Postgres + RLS, Auth,
  Storage, Realtime, Edge Functions em Deno), Mercado Pago. Sem servidor
  próprio novo, sem lib de estado nova sem justificativa forte.
- **Segurança**:
  - RLS em toda tabela nova; nada de policy de INSERT/UPDATE que permita ao
    cliente mudar estado de peça, reserva, pedido ou fila diretamente — só RPCs
    `SECURITY DEFINER` com `SET search_path = public, pg_temp`, que validam
    `auth.uid()`.
  - Funções de gateway/outbox só para `service_role` (`REVOKE` de `anon`,
    `authenticated`, `public`).
  - Erros de regra de negócio: `P0001`. Nunca `40001`/`40P01`.
  - Visitante só lê o catálogo (e o estado público das peças). Quem reservou e
    quem está na fila **não** é público.
  - `FORCE ROW LEVEL SECURITY` continua desligado (as funções `SECURITY
    DEFINER` dependem disso) — não "conserte" isso.
- **Compatibilidade**: os três modos de pagamento continuam funcionando ao fim
  de cada etapa. Pedidos já existentes (pendentes e pagos) migram sem perda.
- **Migrações SQL** idempotentes ("seguro rodar mais de uma vez"), em arquivos
  novos numerados em `database/`, com bloco de verificação no fim e instrução
  de rollback.
- Doações não entram na fila nem em reserva, mas continuam passando pela
  função única de pagamento (5.6).
- Português do Brasil em textos de UI e comentários, no tom do código atual.

---

## 7. Testes e critérios de aceite

Automatizados (rodam com `npm test` ou script documentado contra um banco
local/branch do Supabase):

1. **Unicidade sob concorrência**: 20 clientes tentando reservar a mesma peça
   ao mesmo tempo → exatamente 1 reserva ativa; 19 recebem estado coerente.
2. **Fila justa**: 3 pessoas na fila; reserva expira → oferta para a 1ª; ela
   deixa vencer → 2ª; 2ª aceita → reserva dela; ninguém mais recebe oferta.
3. **Expiração sem cron**: com o cron desligado, uma leitura/tentativa de
   reserva após `expires_at` libera a peça corretamente.
4. **Pagou depois de expirar**, nos dois casos (peça livre → venda honrada;
   peça de outra pessoa → estorno na outbox + evento + aviso).
5. **Webhook repetido e fora de ordem** (approved antes de in_process; mesma
   notificação 5×) → estado final correto, um evento por transição real.
6. **Corrida cartão × webhook**: `mp-card` e webhook aplicando o mesmo
   pagamento ao mesmo tempo → uma transição, sem erro.
7. **Valor divergente** → não confirma, evento `amount_mismatch`, visível ao admin.
8. **Limites**: usuário no limite de reservas não cria outra; mensagem clara.
9. **Mescla de carrinho** local→servidor idempotente (rodar 2× não duplica).
10. **RLS**: com token de usuário comum, tentar ler reservas/fila de outro,
    mudar estado de peça direto, inserir evento, inserir na outbox → tudo
    bloqueado. Visitante não vê dono de reserva nem fila.
11. **Testes puros** do que for lógica sem rede (prazos, máquina de estados no
    TS se houver espelho no front, mapeamento de status do Mercado Pago),
    seguindo o padrão de `supabase/functions/_shared/mercadopago.test.ts`.

Manuais (roteiro escrito, com usuários de teste do Mercado Pago):

- Checkout Pro, Pix transparente e cartão transparente: aprovado, recusado,
  abandonado, pago depois de expirar.
- Dois aparelhos com a mesma conta: reserva criada num aparece no outro em
  tempo real com "continuar pagamento".
- Visitante → login com carrinho local → mescla.
- Celular (PWA instalado) e desktop; modo claro e escuro.

Aceite:
- Todos os testes acima passam; `npm run build` e `npm test` verdes.
- Nenhum dos problemas da seção 3 continua reproduzível (para cada um, diga
  como verificou).
- README e `database/tutorial.md` atualizados: modelo de estados com diagrama,
  prazos, como operar filas e reconciliações, ordem de execução das migrações.
- `database/zerar-testes.sql` atualizado para o novo modelo.

---

## 8. Decisões de produto para perguntar antes (não invente)

1. O carrinho deve **segurar** a peça por um tempo curto (estilo ingresso) ou
   continuar só como intenção, com reserva só no checkout? (Padrão proposto:
   só intenção.)
2. Prazos: fase `checkout`, Pix, Checkout Pro, boleto (incluindo compensação),
   cartão em análise, prazo da oferta da fila.
3. Limites: reservas ativas por usuário, peças por pedido, tamanho máximo da
   fila, cooldown para quem deixa expirar repetidamente.
4. Pagou depois de expirar e a peça já é de outra pessoa: **estorno automático**
   pela API do Mercado Pago ou **um clique do admin**?
5. Fila: só no app, ou também e-mail/push agora?
6. Quem está na fila pode estar com outra reserva ativa ao mesmo tempo?
7. Admin pode furar a fila / reservar manualmente para alguém (venda presencial
   no bazar físico)? Se sim, isso vira um fluxo "venda balcão".
8. Peça "retirada" pelo admin (doada para outro lugar, danificada): estado novo
   `withdrawn`?
9. O modo sem gateway (Pix estático/simulado) continua sendo mantido ou pode
   ser removido?

---

## 9. Fases e entregáveis

**Fase 1 — Diagnóstico e desenho (pare aqui para aprovação)**
- Confirmação/correção da seção 2 e 3 com referências `arquivo:linha`.
- Documento de desenho: diagramas das máquinas de estados, modelo de dados
  (DDL proposto), RPCs com assinatura e quem pode chamar, eventos, canais de
  Realtime, prazos/config, plano de migração em etapas com rollback, riscos,
  alternativas descartadas.
- Lista das perguntas da seção 8 que ainda estão abertas.

**Fase 2 — Banco**
- Migrações numeradas: estados, reservas, carrinho, fila, eventos, outbox,
  settings, funções de transição, expiração, RLS, grants, índices, cron.
- Migração dos dados existentes + verificação.
- Testes de concorrência e RLS.

**Fase 3 — Edge Functions**
- `criaPedido`/`mp-*` passam a usar reservas e prazos centralizados.
- `mp-webhook` e respostas síncronas passam por `apply_payment_event`.
- Worker da outbox (estorno, cancelamento de cobrança, notificação).
- Testes puros + roteiro com usuários de teste do Mercado Pago.

**Fase 4 — Front**
- Carrinho no servidor + mescla; Realtime; estados novos na vitrine, peça,
  carrinho, perfil, banner; retomar pagamento; fila.
- Admin: reservas, filas, reconciliações, linha do tempo, configurações.
- Remoção do polling como caminho principal; remoção do hack
  `status='sold' + reserved`.

**Fase 5 — Limpeza e documentação**
- Remover código morto e colunas antigas (em migração separada, depois de a
  nova versão estar no ar).
- README, tutorial, scripts de teste atualizados.

Em cada fase: lista de arquivos alterados, como testar, o que **não** foi
verificado.

---

## 10. O que NÃO fazer

- Não implementar antes da aprovação da fase 1.
- Não mover regra de estoque/dinheiro para o front "porque é mais simples".
- Não usar `setTimeout`/`setInterval` no front como mecanismo de expiração —
  o front só **mostra** o prazo; quem expira é o banco.
- Não chamar API externa de dentro de trigger ou de transação aberta.
- Não reescrever a integração do Mercado Pago do zero: ela funciona; adapte-a
  ao novo modelo.
- Não usar `sandbox_init_point` (o Mercado Pago não tem mais sandbox).
- Não apagar dados de produção em migração; arquive ou converta.
- Não commitar segredos nem `.env`.
- Não declarar pronto o que não foi testado.
