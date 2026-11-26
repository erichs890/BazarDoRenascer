import { createClient } from '@supabase/supabase-js';

const url = import.meta.env.VITE_SUPABASE_URL;
const key = import.meta.env.VITE_SUPABASE_ANON_KEY;

// Falhar aqui, alto e claro, é melhor que um "Failed to fetch" opaco em cada tela.
if (!url || !key) {
  throw new Error(
    'Supabase não configurado. Copie .env.example para .env e preencha '
    + 'VITE_SUPABASE_URL e VITE_SUPABASE_ANON_KEY (Dashboard → Project Settings → API).',
  );
}

export const supabase = createClient(url, key, {
  auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true },
});

/** Mensagens do Supabase são em inglês e técnicas. Traduz o que o usuário pode causar. */
export function friendlyError(error) {
  if (!error) return '';
  const m = error.message || String(error);
  const map = {
    'Invalid login credentials': 'E-mail ou senha inválidos.',
    'User already registered': 'Já existe uma conta com esse e-mail.',
    'Email not confirmed': 'Confirme seu e-mail antes de entrar.',
    'Password should be at least 6 characters': 'A senha precisa de pelo menos 6 caracteres.',
    'Endereço de entrega obrigatório': 'Cadastre um endereço de entrega antes de finalizar.',
    'Uma ou mais peças não estão mais disponíveis': 'Alguém pegou uma das peças antes de você. Revise o carrinho.',
    'Pedido não encontrado ou já resolvido': 'Esse pedido já foi confirmado ou cancelado.',
    'Apenas administradores': 'Só a administração pode fazer isso.',
    'Esta oferta não está mais disponível': 'O prazo desta oferta acabou.',
    'Failed to fetch': 'Sem conexão com o servidor. Verifique sua internet.',
    'Failed to send a request to the Edge Function': 'Não foi possível falar com o servidor de pagamento. Tente de novo.',
  };
  for (const [k, v] of Object.entries(map)) if (m.includes(k)) return v;
  return m;
}

/**
 * O banco fala snake_case e devolve numeric como texto; o app fala camelCase e
 * faz conta com número. A tradução acontece só aqui, na borda.
 */
export const fromDbProduct = (p) => {
  // `state` vem da 020-nucleo.sql; banco antigo só tem status/reserved.
  const state = p.state ?? (p.status === 'available' ? 'available' : p.reserved ? 'held' : 'sold');
  return {
    ...p, image: p.image_url, createdAt: p.created_at, price: Number(p.price),
    state,
    stateUntil: p.state_until ?? null,
    waitlistSize: p.waitlist_size ?? 0,
    reserved: state === 'held',
  };
};

/**
 * Estados da peça (banco: products.state):
 *   available  à venda
 *   held       reservada — alguém está pagando ou tem a oferta da fila
 *   sold       venda confirmada
 *   withdrawn  retirada da venda pelo admin
 */
export const isReserved = (p) => p.state === 'held';
export const isSold = (p) => p.state === 'sold' || p.state === 'withdrawn';
export const onShelf = (p) => p.state === 'available' || p.state === 'held';

// `?? 'paid'`: banco ainda sem a migração do Pix trata tudo como concluído.
export const fromDbSale = (s) => ({
  ...s, productName: s.product_name, buyerName: s.buyer_name, buyerId: s.buyer_id,
  orderId: s.order_id, amount: Number(s.amount), status: s.payment_status ?? 'paid',
});
export const fromDbDonation = (d) => ({
  ...d, donorName: d.donor_name, donorId: d.donor_id,
  amount: Number(d.amount), status: d.payment_status ?? 'paid',
});

/** Só entra em total o que foi pago — Pix pendente ainda não é dinheiro. */
export const isPaid = (r) => r.status === 'paid';
export const STATUS_LABEL = { pending: 'Aguardando pagamento', paid: 'Pago', cancelled: 'Cancelado' };
export const ORDER_STATUS_LABEL = {
  awaiting_payment: 'Aguardando pagamento',
  in_review: 'Em análise',
  paid: 'Pago',
  expired: 'Expirado',
  rejected: 'Recusado',
  cancelled: 'Cancelado',
  paid_after_expiry: 'Pago após expirar',
  refund_pending: 'Estorno em andamento',
  refunded: 'Estornado',
  charged_back: 'Contestado',
};

// Estado da peça (reserva, fila) só muda pelo banco: nunca vai num save do admin.
export const toDbProduct = ({
  image, createdAt, id, created_at, image_url, reserved,
  state, state_until, waitlist_size, stateUntil, waitlistSize, ...rest
}) => ({
  ...rest,
  image_url: image || image_url || null,
});
