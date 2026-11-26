/**
 * Parte comum de mp-pix e mp-card: autentica, cria o pedido pendente pelas
 * RPCs de sempre (com o token do usuário) e lê do banco o valor a cobrar.
 *
 * Devolve uma Response pronta quando algo dá errado, para a função só repassar.
 */
import { createClient, type SupabaseClient } from 'jsr:@supabase/supabase-js@2';
import type { Kind } from './mercadopago.ts';

export const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
export const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

export type Pedido = {
  kind: Kind;
  ref: string;
  amount: number;
  email: string;
  body: Record<string, unknown>;
  admin: SupabaseClient;
  url: string;
  /** Cancela o pedido e devolve as peças — para quando a cobrança não sai. */
  desfaz: () => Promise<boolean>;
  /** Grava o id do pagamento/preferência no pedido. false = não conseguiu. */
  vincula: (providerRef: string) => Promise<boolean>;
  /** Guarda link do Checkout Pro / código do Pix para retomar de qualquer aparelho. */
  detalhes: (d: { checkoutUrl?: string | null; pixCode?: string | null }) => Promise<boolean>;
  /** Cartão em análise antifraude: o pedido vira "em análise" até `until`. */
  emAnalise: (until: string) => Promise<boolean>;
  /** Prazos da configuração do bazar, em segundos (shop_settings). */
  ttls: Ttls;
};

export type Ttls = { pix: number; pro: number; card_review: number; margin: number; boleto_days: number };
// Se a configuração não puder ser lida, os mesmos padrões aprovados (D2).
const TTLS_PADRAO: Ttls = { pix: 1800, pro: 3600, card_review: 259200, margin: 120, boleto_days: 3 };

/**
 * Chamada ao banco com uma segunda tentativa. As duas operações que usam isto
 * (vincular o pagamento e desfazer o pedido) são idempotentes, então repetir é
 * seguro — e deixar de gravar qualquer uma delas prende a peça.
 */
async function tenta(nome: string, ref: string, fn: () => PromiseLike<{ error: { message: string } | null }>) {
  for (let i = 1; i <= 2; i++) {
    const { error } = await fn();
    if (!error) return true;
    console.error(`${nome} falhou (tentativa ${i})`, ref, error.message);
    if (i === 1) await new Promise((r) => setTimeout(r, 400));
  }
  console.error(`ATENÇÃO ${nome} não gravou: pedido ${ref} precisa de conferência no painel`);
  return false;
}

export async function criaPedido(req: Request, payment: 'Pix' | 'Cartão de crédito' | 'Boleto'): Promise<Pedido | Response> {
  const url = Deno.env.get('SUPABASE_URL')!;
  const user = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
    global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
  });
  const admin = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);

  const { data: auth } = await user.auth.getUser();
  if (!auth?.user?.email) return json({ error: 'Não autenticado' }, 401);

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return json({ error: 'Requisição inválida' }, 400); }

  let kind: Kind;
  let ref: string;
  if (body.kind === 'purchase') {
    const { data, error } = await user.rpc('checkout', { product_ids: body.productIds, payment });
    if (error) return json({ error: error.message }, 400);
    kind = 'sale';
    ref = data;
  } else if (body.kind === 'donation') {
    const { data, error } = await user.rpc('donate', {
      amount: body.amount, payment, anonymous: !!body.anonymous,
    });
    if (error) return json({ error: error.message }, 400);
    kind = 'donation';
    ref = data;
  } else {
    return json({ error: 'Requisição inválida' }, 400);
  }

  const desfaz = () => tenta('desfazer pedido', ref, () => admin.rpc('gateway_settle', {
    p_kind: kind, p_ref: ref, p_provider_ref: null, p_status: 'cancelled', p_amount: null,
  }));
  const vincula = (providerRef: string) => tenta('gateway_attach', ref, () => admin.rpc('gateway_attach', {
    p_kind: kind, p_ref: ref, p_provider_ref: providerRef,
  }));
  // Os dois abaixo não prendem peça se falharem (só perdem a retomada / o
  // prazo maior), então não desfazem nada: só tentam duas vezes e registram.
  const detalhes = (d: { checkoutUrl?: string | null; pixCode?: string | null }) =>
    tenta('gateway_details', ref, () => admin.rpc('gateway_details', {
      p_kind: kind, p_ref: ref, p_checkout_url: d.checkoutUrl ?? null, p_pix_code: d.pixCode ?? null,
    }));
  const emAnalise = (until: string) => tenta('gateway_review', ref, () => admin.rpc('gateway_review', {
    p_kind: kind, p_ref: ref, p_until: until,
  }));

  const { data: amount } = await admin.rpc('gateway_amount', { p_kind: kind, p_ref: ref });
  if (!(Number(amount) > 0)) {
    await desfaz();
    return json({ error: 'Não foi possível calcular o valor do pedido.' }, 500);
  }

  const { data: ttlData, error: ttlError } = await admin.rpc('gateway_ttls');
  if (ttlError) console.error('gateway_ttls falhou — usando prazos padrão', ttlError.message);
  const ttls: Ttls = { ...TTLS_PADRAO, ...(ttlData ?? {}) };

  return {
    kind, ref, amount: Number(amount), email: auth.user.email, body, admin, url,
    desfaz, vincula, detalhes, emAnalise, ttls,
  };
}
