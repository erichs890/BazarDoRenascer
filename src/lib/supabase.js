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
    'Uma ou mais peças não estão mais disponíveis': 'Alguém comprou uma das peças antes de você. Revise o carrinho.',
    'Pedido não encontrado ou já resolvido': 'Esse pedido já foi confirmado ou cancelado.',
    'Apenas administradores': 'Só a administração pode fazer isso.',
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
export const fromDbProduct = (p) => ({
  ...p, image: p.image_url, createdAt: p.created_at, price: Number(p.price),
  reserved: p.status === 'sold' && !!p.reserved,
});

/**
 * Peça reservada = pedido criado, pagamento ainda não confirmado. Continua na
 * loja, mas ninguém compra; vira vendida quando o pagamento confirma ou volta
 * a ficar disponível se não sair. Vendida = venda confirmada.
 */
export const isReserved = (p) => p.status === 'sold' && !!p.reserved;
export const isSold = (p) => p.status === 'sold' && !p.reserved;
export const onShelf = (p) => p.status === 'available' || isReserved(p);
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
export const toDbProduct = ({ image, createdAt, id, created_at, image_url, reserved, ...rest }) => ({
  ...rest,
  image_url: image || image_url || null,
});
