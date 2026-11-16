# Bazar do Renascer

App do bazar beneficente: **venda de roupas doadas** e **doações em dinheiro**,
com pagamento real pelo Mercado Pago (Pix, cartão e boleto).

É um **PWA** (instala no celular como app, abre offline) feito em React, com
**Supabase** no backend (Postgres + Auth + Storage + Edge Functions). Não há
servidor próprio para manter: o navegador fala direto com o banco, e quem
decide o que cada pessoa pode ver ou fazer são as regras de segurança do
próprio Postgres (RLS), não o código do front.

---

## Sumário

- [O que o app faz](#o-que-o-app-faz)
- [Rodando localmente](#rodando-localmente)
- [Configuração](#configuração)
- [Pagamentos](#pagamentos)
- [Como uma compra acontece](#como-uma-compra-acontece)
- [Segurança](#segurança)
- [Estrutura do projeto](#estrutura-do-projeto)
- [Scripts SQL](#scripts-sql)
- [PWA e offline](#pwa-e-offline)
- [Design](#design)
- [Testes e verificações](#testes-e-verificações)
- [Pendências](#pendências)

---

## O que o app faz

**Para quem compra ou doa**
- Vitrine **pública** com busca e filtros (categoria, tamanho, preço). Dá para
  mandar o link de uma peça no WhatsApp sem a pessoa ter conta.
- Carrinho que fica salvo no navegador, mesmo offline.
- Endereço de entrega com **preenchimento pelo CEP** (ViaCEP).
- Pagamento por **Pix, cartão de crédito (até 3x) ou boleto**, pelo Mercado
  Pago, com confirmação automática.
- Doação avulsa, sem precisar comprar nada.
- Perfil com histórico de compras e doações e o status de cada pagamento.

**Para a administração do bazar**
- **Painel** com arrecadação do mês, vendas × doações e pagamentos pendentes.
- Cadastro de peças com foto (convertida para WebP no próprio navegador).
- Histórico de vendas e doações, com confirmação/cancelamento manual quando
  necessário.
- Endereço de entrega liberado **um pedido por vez**: nem o admin consegue
  listar a base de endereços.

**Detalhes que fazem diferença**
- Peça é única. Enquanto alguém está pagando, ela aparece na loja como
  **Reservada** e ninguém mais compra. Confirmado o pagamento, vira vendida;
  se não for pago, volta sozinha a ficar disponível.
- O carrinho só esvazia quando o pagamento **confirma**.
- Modo claro e escuro, tab bar no celular e menu lateral no desktop.

---

## Rodando localmente

Pré-requisito: Node 20+.

```bash
npm install
cp .env.example .env     # preencha (ver Configuração)
npm run dev              # http://localhost:5173
```

| Comando | O que faz |
|---|---|
| `npm run dev` | Servidor de desenvolvimento |
| `npm run dev -- --host` | Idem, acessível pelo celular na mesma rede Wi-Fi |
| `npm run build` | Gera `dist/` com manifest e service worker |
| `npm run preview` | Serve o `dist/` — é aqui que o PWA/offline funciona de verdade |
| `npm test` | Testes de formatação, Pix, CEP e da integração com o Mercado Pago |
| `npm run deploy:pagamentos` | Publica as Edge Functions de pagamento no Supabase |

**Primeira vez?** O [tutorial](database/tutorial.md) leva do projeto vazio ao
app rodando: criar o banco, pegar as chaves, desligar a confirmação de e-mail,
criar o primeiro admin e ligar o Mercado Pago.

### Contas

Não existe conta pronta: crie a sua em `/cadastro`. Todo cadastro nasce como
usuário comum. Virar **admin** é manual, por SQL (passo 6 do tutorial) — de
propósito: ninguém se promove a administrador pelo app.

---

## Configuração

### `.env` do front

O `.env` não vai para o git. Tudo aqui é **público por natureza** (acaba no
navegador de quem usa o app); segredos ficam no Supabase.

| Variável | Para quê |
|---|---|
| `VITE_SUPABASE_URL` | Endereço do projeto Supabase (`https://xxxx.supabase.co`) |
| `VITE_SUPABASE_ANON_KEY` | Chave pública do Supabase — a **Publishable key** (`sb_publishable_...`) ou a **anon** das Legacy API Keys. Nunca a secret/service_role. |
| `VITE_PAYMENT_GATEWAY` | Modo de pagamento: `mercadopago-pro`, `mercadopago` ou vazio (ver [Pagamentos](#pagamentos)) |
| `VITE_MP_PUBLIC_KEY` | Public Key do Mercado Pago — só no modo `mercadopago` (formulário de cartão dentro do app) |
| `VITE_PIX_KEY` / `VITE_PIX_NAME` / `VITE_PIX_CITY` | Só sem gateway: chave Pix para o Pix estático |

Depois de mudar o `.env`, reinicie o `npm run dev`.

### Secrets das Edge Functions (Supabase)

Ficam só no Supabase, nunca no repositório nem no front:

```bash
npx supabase secrets set MP_ACCESS_TOKEN=...       # obrigatório
npx supabase secrets set MP_WEBHOOK_SECRET=...     # recomendado: assinatura do webhook
npx supabase secrets set SITE_URL=https://...      # recomendado em produção (Checkout Pro)
```

O dinheiro cai na conta Mercado Pago **dona do `MP_ACCESS_TOKEN`**. Para
receber na conta do bazar, use o token de uma aplicação criada na conta do
bazar (de preferência no CNPJ).

---

## Pagamentos

Toda cobrança é criada por uma **Edge Function** com o token de quem está
logado: o pedido sai pelas mesmas regras do banco (reserva atômica, endereço
obrigatório) e o **valor cobrado é lido do banco**, nunca do navegador. Quem
marca um pedido como pago é sempre o Mercado Pago, pelo webhook.

### Três modos (`VITE_PAYMENT_GATEWAY`)

| | `mercadopago-pro` — Checkout Pro | `mercadopago` — Transparente | vazio — sem gateway |
|---|---|---|---|
| Onde paga | Página do Mercado Pago, depois volta ao app | Dentro do app | Dentro do app |
| Formas | Pix, cartão (até 3x), boleto | Pix e cartão (até 3x) | Pix estático; cartão/boleto simulados |
| Confirmação | Automática (webhook) | Automática (webhook / na hora no cartão) | Manual, pelo admin conferindo o extrato |
| Precisa de | Access Token | Access Token + Public Key | Chave Pix |

**Transparente** é o mais discreto: a pessoa não sai do site e não precisa de
conta Mercado Pago. O formulário de cartão é do Mercado Pago (Card Payment
Brick), com as cores do app; o número do cartão vai do navegador direto para
eles e vira um token — nunca passa pelo app nem pelo Supabase.

**Checkout Pro** é o mais simples de manter e o único com boleto real.
Em `http://localhost` o Mercado Pago não volta sozinho para o app depois de
aprovar (só faz isso para `https`): clique em "Voltar ao site".

### Edge Functions

| Função | Faz |
|---|---|
| [`mp-checkout`](supabase/functions/mp-checkout/index.ts) | Checkout Pro: cria o pedido e a preferência (só a forma escolhida liberada) e devolve o `init_point`. |
| [`mp-pix`](supabase/functions/mp-pix/index.ts) | Cria o pedido e a cobrança Pix (vence em 30 min); devolve QR Code e copia-e-cola. |
| [`mp-card`](supabase/functions/mp-card/index.ts) | Cria o pedido e cobra o token do cartão. Aprovado confirma na hora; recusado desfaz o pedido e devolve a peça, com o motivo em português. |
| [`mp-webhook`](supabase/functions/mp-webhook/index.ts) | Recebe o aviso, valida a assinatura (se configurada), **reconsulta o pagamento na API** e confirma o pedido conferindo referência e valor. |

A parte pura (referência do pedido, mapeamento de status, assinatura HMAC,
mensagens de recusa, prazos) fica em
[`_shared/mercadopago.ts`](supabase/functions/_shared/mercadopago.ts) e é coberta
pelo `npm test`.

### Testar sem dinheiro de verdade

- **Transparente:** use as **Credenciais de teste** da aplicação (`TEST-`),
  Access Token e Public Key do mesmo par.
- **Checkout Pro:** o token `TEST-` é recusado (403). Use o Access Token de
  produção de um **vendedor de teste** e pague logado como **comprador de
  teste** (usuários de teste no painel do Mercado Pago).
- Cartões (validade `11/30`, CVV `123`, CPF `12345678909`): Mastercard
  `5031 4332 1540 6351`, Visa `4235 6477 2802 5682`. O **nome impresso** decide
  o resultado: `APRO` aprova, `OTHE` recusa, `FUND` sem saldo, `CONT` pendente.
- Pix de teste gera o QR, mas não dá para pagar com banco real.

Passo a passo completo: seção 6c do [tutorial](database/tutorial.md).

---

## Como uma compra acontece

```
carrinho ──► /checkout ──► /pagamento
                              │  Edge Function: checkout() cria o pedido PENDENTE
                              │  e a peça fica RESERVADA (visível, sem compra)
                              ▼
                     pagamento no Mercado Pago
                              │
            ┌─────────────────┼──────────────────┐
         aprovado        em andamento         não pago / recusado
            │          (boleto, Pix, análise)       │
     webhook confirma   segura até o prazo    pedido cancelado
     peça → VENDIDA      e decide depois      peça → DISPONÍVEL
     sai do carrinho                          continua no carrinho
```

- A tela de pagamento consulta o status a cada poucos segundos e vai sozinha
  para "Compra confirmada!".
- Pedido abandonado é cancelado pelo aviso do próprio Mercado Pago ou, como
  garantia, pelo `cancel_stale_pix()`, que roda a cada 15 min no `pg_cron`.
  Prazos: Pix no app 30 min; Checkout Pro 2 h sem pagamento em andamento;
  boleto até o vencimento + compensação.
- Casos que pedem gente olhando (pagou um pedido já cancelado, valor
  divergente) aparecem como `ATENÇÃO` em **Edge Functions → mp-webhook → Logs**.
- O admin ainda pode confirmar ou cancelar qualquer pedido pendente na mão —
  exceto cartão em análise, que é decisão do Mercado Pago.

### Onde achar cada ID

| ID | Onde |
|---|---|
| Pedido do bazar | `sales.order_id` (doações: `donations.id`); no app, a "Referência" é esse ID resumido |
| Pagamento no Mercado Pago | `sales.provider_ref` depois de confirmado; no Mercado Pago, em Atividade/Vendas |
| Ligação entre os dois | `external_reference` do pagamento = `sale:<order_id>` ou `donation:<id>` |

---

## Segurança

O navegador fala direto com o Postgres usando a chave pública. Por isso **toda
regra importante vive no banco**: um `curl` com a mesma chave esbarra
exatamente nas mesmas barreiras que o app.

### Quem pode o quê

| | Visitante | Usuário logado | Admin |
|---|---|---|---|
| Catálogo (`products`) | lê | lê | lê e escreve |
| `profiles` | — | o próprio | todos |
| `addresses` | — | o próprio | **nenhum** (só o de um pedido, pela RPC `order_shipping`) |
| `sales` / `donations` | — | o próprio histórico | todos |
| Fotos do bucket | lê | lê | lê e escreve |

### O que o servidor garante

| Regra | Onde vive |
|---|---|
| Peça não vende duas vezes | índice único + `FOR UPDATE SKIP LOCKED` no `checkout()` |
| Venda/doação só pelas RPCs | sem policy de INSERT em `sales`/`donations` |
| Só o Mercado Pago marca como pago | pedido nasce pendente; `gateway_*` só executa com a `service_role` |
| Valor cobrado = valor do pedido | lido do banco pela Edge Function e reconferido no webhook |
| Peça vendida/reservada não é editada nem apagada | trigger `protect_sold_product` |
| Ninguém se promove a admin | grant de coluna (`role` fora) **e** trigger `protect_role` |
| Compra sem endereço não passa | `checkout()` recusa |
| Dados inválidos | `CHECK` nas colunas e tipos `ENUM` |

### Chaves

| Chave | Onde fica |
|---|---|
| Supabase publishable/anon | `.env` do front — pública por design, limitada pelo RLS |
| Supabase service_role/secret | **nunca** no repositório nem no front (só o Supabase a injeta nas funções) |
| Mercado Pago Public Key | `.env` do front — pública por design |
| Mercado Pago Access Token | **só** nos secrets das Edge Functions |

**Armadilha registrada:** numa RPC, nunca use `ERRCODE 40001`/`40P01` para erro
de regra de negócio. O PostgREST trata esses códigos como falha transitória e
retenta para sempre — a conexão pendura. Erros de negócio usam `P0001`.

`FORCE ROW LEVEL SECURITY` fica desligado de propósito: ele submeteria às
policies também o dono das funções `SECURITY DEFINER`, e `checkout()`,
`donate()` e o trigger de cadastro deixariam de funcionar. A API pública
(`anon`/`authenticated`) segue 100% sujeita ao RLS.

---

## Estrutura do projeto

```
index.html                    meta tags de PWA, theme-color por tema
vite.config.js                manifest + estratégias de cache do Workbox
.env.example                  modelo do .env
scripts/gen-icons.py          gera os ícones do PWA a partir do logo
public/icons/                 ícones 192, 512, maskable, apple-touch, favicon

database/                     SQL (ver "Scripts SQL") + tutorial.md
supabase/
  config.toml                 mp-webhook sem verificação de JWT
  functions/
    _shared/                  mercadopago.ts (lógica pura + testes), pedido.ts
    mp-checkout/ mp-pix/ mp-card/ mp-webhook/

src/
  main.jsx                    monta o app (mostra o erro na tela se faltar configuração)
  App.jsx                     rotas, guardas de papel, tab bars de usuário e admin
  store/AppContext.jsx        sessão, catálogo, carrinho, chamadas ao Supabase e às funções
  data/enums.js               categorias, tamanhos, condições, formas de pagamento
  lib/
    supabase.js               cliente, mensagens de erro em português, adaptadores
    gateway.js                modo de pagamento e formas oferecidas
    cep.js                    ViaCEP + máscara de CEP
    pix.js                    BR Code do Pix estático
    format.js  image.js  theme.js
    *.test.js                 npm test
  components/
    AppShell.jsx              Screen, TabBar, aviso de offline, convite de instalação
    ui.jsx                    Button, Field, Badge, ProductCard, Sheet, Toaster...
    PaymentPicker.jsx         escolha da forma de pagamento
    CardBrick.jsx             formulário de cartão do Mercado Pago (carregado sob demanda)
  pages/
    Login.jsx  Signup.jsx
    user/                     Shop, ProductDetail, Cart, Address, Checkout, Payment,
                              PaymentReturn, Success, Donate, Profile
    admin/                    Dashboard, Products, ProductForm, Sales, Donations, HistoryPage
  styles/
    tokens.css                cores, tipografia, espaço, raios, sombras, movimento
    base.css  components.css

legacy-rn/                    app React Native original, só como referência (não é buildado)
```

### Rotas

| Rota | Quem | Tela |
|---|---|---|
| `/loja`, `/produto/:id`, `/carrinho` | todos | vitrine, peça, carrinho |
| `/login`, `/cadastro` | todos | entrar, criar conta |
| `/endereco`, `/checkout`, `/pagamento`, `/pagamento/retorno`, `/sucesso`, `/doar` | usuário | fluxo de compra e doação |
| `/perfil` | usuário e admin | dados da conta (admin vê só dados e sair) |
| `/admin`, `/admin/produtos`, `/admin/vendas`, `/admin/doacoes` | admin | painel e gestão |

---

## Scripts SQL

Todos rodam no **SQL Editor** do Supabase. Os de schema e migração podem ser
rodados mais de uma vez.

| Arquivo | Quando usar |
|---|---|
| [`schema.sql`](database/schema.sql) | Projeto novo: tabelas, RPCs, views, RLS, grants, bucket |
| [`seed.sql`](database/seed.sql) | Opcional: peças de exemplo |
| [`migracao-pix.sql`](database/migracao-pix.sql) | Banco antigo: status de pagamento (pendente/pago/cancelado) |
| [`migracao-mercadopago.sql`](database/migracao-mercadopago.sql) | Ligar o gateway: funções do Mercado Pago, reserva de peça, expiração via `pg_cron` |
| [`fix-checkout-retry.sql`](database/fix-checkout-retry.sql) / [`fix-admin-e-seed.sql`](database/fix-admin-e-seed.sql) | Correções para bancos criados com versões antigas do schema |
| [`promover-admin-teste.sql`](database/promover-admin-teste.sql) | Exemplo de promoção de uma conta a admin |
| [`zerar-testes.sql`](database/zerar-testes.sql) | **Apaga** compras (e opcionalmente doações) de teste e devolve as peças — confira antes, não tem lixeira |
| [`limpar-dados-de-teste.sql`](database/limpar-dados-de-teste.sql) | Remove as contas `@bazarteste.dev` usadas na verificação do backend |

---

## PWA e offline

- Instalável no Android (convite do navegador) e no iOS (instrução manual);
  atalhos para Vitrine e Doar.
- O "esqueleto" do app (HTML, JS, CSS, fontes, ícones) fica em cache e abre
  sem internet. Se o Supabase não responder, a vitrine abre com o último
  catálogo salvo e o carrinho intacto.
- O service worker só existe no build: para testar instalação e offline, use
  `npm run build && npm run preview`.

| Recurso | Estratégia | Porquê |
|---|---|---|
| HTML, JS, CSS, fontes, ícones | Precache versionado | tem que abrir sem rede |
| Fotos do bucket | CacheFirst, 200 itens / 30 dias | o nome é um uuid, o conteúdo nunca muda |
| API do Supabase (`/rest/v1/`) | NetworkFirst, timeout 5 s | preço e disponibilidade precisam ser frescos |
| Login (`/auth/v1/`) | NetworkOnly | token vindo de cache seria falha de segurança |

---

## Design

- **Paleta do logo** do bazar (navy, azul, amarelo, laranja), organizada em
  tokens em [`tokens.css`](src/styles/tokens.css). Cada cor tem versões para
  fundo e para texto, calibradas para contraste de 4,5:1 nos dois temas;
  nenhum componente usa cor solta.
- **Modo escuro** com tons próprios (não é a inversão do claro).
- Tipografia **Fraunces + Manrope**, com escala fluida de 375 px a 1440 px.
- Alvos de toque de no mínimo 44 px; campos com 16 px de fonte (evita o zoom
  automático do iOS).
- Animações só de entrada, em `transform`/`opacity`, desligadas com
  `prefers-reduced-motion`.
- Status nunca depende só de cor: badges sempre com texto.
- Tab bar embaixo no celular; a partir de 1024 px vira menu lateral.

---

## Testes e verificações

`npm test` roda 22 testes: formatação de moeda e data, BR Code do Pix, CEP,
e a lógica da integração com o Mercado Pago (referência de pedido, status,
assinatura HMAC com vetor da RFC 4231, mensagens de recusa, prazos).

Já verificados contra o banco real:

- **Tentativas de ataque** com o token de um usuário comum: promover-se a
  admin, cadastrar peça, ler endereços ou histórico de outros, gravar venda
  direto na tabela — todas bloqueadas. Visitante lê a vitrine e nada mais.
- **Venda dupla:** dois checkouts simultâneos da mesma peça — um passou, o
  outro recebeu "peça não está mais disponível", e exatamente uma venda foi
  gravada.
- **Pagamento** pelo Checkout Pro com usuários de teste do Mercado Pago:
  aprovado e confirmado pelo webhook.
- **Lighthouse** (mobile, 4G lento): Acessibilidade, Boas práticas e SEO 100;
  Performance 93 no login e 73 na vitrine — a diferença vem das fotos de
  exemplo do `seed.sql` (picsum.photos), não do app.

---

## Pendências

| Item | Situação |
|---|---|
| Teste do modo transparente ponta a ponta | Código pronto; falta rodar com as credenciais `TEST-` |
| Ir para produção no Mercado Pago | Trocar para as credenciais de produção da conta do bazar, configurar o webhook e o `SITE_URL`, rodar a revisão de qualidade do Mercado Pago |
| Mostrar o ID do pagamento no app | Hoje só no Supabase e no Mercado Pago |
| Boleto no modo transparente | Hoje só no Checkout Pro (daria com o Payment Brick) |
| Recuperar senha | `resetPasswordForEmail` + rota nova; exige SMTP no Supabase |
| Carrinho entre aparelhos | Hoje vive no navegador |
| Revalidar offline e Lighthouse | Medidos antes das fotos virem do Storage |
| `screenshots` no manifest | Precisa de capturas do app publicado |
