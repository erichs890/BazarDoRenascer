import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import {
  supabase, fromDbProduct, toDbProduct, fromDbSale, fromDbDonation, isSold, friendlyError,
} from '../lib/supabase';
import { toast } from '../components/ui';
import { prepararFoto } from '../lib/image';

const Ctx = createContext(null);
const CART_KEY = 'bazar:cart';
const SNAP_KEY = 'bazar:catalogo';

// Visitante: o carrinho vive no navegador. Logado: o carrinho é do servidor
// (cart_items) e o localStorage vira só um espelho para abrir offline.
const readLocal = (key, fallback) => {
  try {
    const raw = localStorage.getItem(key);
    return raw ? JSON.parse(raw) : fallback;
  } catch { return fallback; }
};
const writeLocal = (key, value) => {
  try { localStorage.setItem(key, JSON.stringify(value)); } catch { /* cota/aba privada */ }
};

/** Mensagem útil de erro HTTP de Edge Function (vem no corpo, não no error.message). */
async function functionError(error) {
  let message;
  try { message = (await error.context.json()).error; } catch { /* rede, CORS */ }
  return message ? { message } : error;
}

export function AppProvider({ children }) {
  const [session, setSession] = useState(null);
  const [profile, setProfile] = useState(null);
  const [address, setAddress] = useState(null);
  // Snapshot do catálogo: é o que faz a vitrine abrir offline.
  const [products, setProducts] = useState(() => readLocal(SNAP_KEY, []).map((p) => (p.state ? p : fromDbProduct(p))));
  const [sales, setSales] = useState([]);
  const [donations, setDonations] = useState([]);
  const [cart, setCart] = useState(() => readLocal(CART_KEY, []));
  // Modelo novo (etapa 4): reservas, pedidos em andamento, filas e avisos — só os MEUS.
  const [myReservations, setMyReservations] = useState([]);
  const [myOrders, setMyOrders] = useState([]);
  const [myWaitlist, setMyWaitlist] = useState([]);
  const [notifications, setNotifications] = useState([]);
  const [cartNotice, setCartNotice] = useState('');
  const [booting, setBooting] = useState(true);
  const [loadingProducts, setLoadingProducts] = useState(true);
  // true quando o banco tem o carrinho no servidor (030-rpcs.sql aplicada).
  const serverCart = useRef(false);

  useEffect(() => writeLocal(CART_KEY, cart), [cart]);

  /* ---------------------------------------------------------------- sessão */
  // `booting` espera SÓ a sessão (leitura local, rápida) — nunca a rede.
  // Amarrar o boot a uma requisição significa tela branca eterna quando o
  // servidor cai ou a rede pendura.
  useEffect(() => {
    let done = false;
    const finish = () => { if (!done) { done = true; setBooting(false); } };

    supabase.auth.getSession()
      .then(({ data }) => setSession(data.session))
      .catch(() => { /* sessão ilegível: segue como visitante */ })
      .finally(finish);

    // Rede pendurada (DNS lento, projeto pausado) não pode travar o app.
    const bail = setTimeout(finish, 5000);
    const { data: sub } = supabase.auth.onAuthStateChange((_e, s) => { setSession(s); finish(); });

    return () => { clearTimeout(bail); sub.subscription.unsubscribe(); };
  }, []);

  const userId = session?.user?.id ?? null;

  /* --------------------------------------------------------------- catálogo */
  const loadProducts = useCallback(async () => {
    setLoadingProducts(true);
    const { data, error } = await supabase
      .from('products').select('*').order('created_at', { ascending: false });
    setLoadingProducts(false);
    if (error) return; // offline/servidor fora: fica com o snapshot em memória
    const list = data.map(fromDbProduct);
    setProducts(list);
    writeLocal(SNAP_KEY, list);
  }, []);

  useEffect(() => { loadProducts(); }, [loadProducts]);

  // Visitante: peça vendida sai do carrinho local. (Logado, o próprio banco
  // tira a peça vendida de todos os carrinhos.)
  useEffect(() => {
    if (userId && serverCart.current) return;
    const sold = new Set(products.filter(isSold).map((p) => p.id));
    if (!sold.size) return;
    setCart((c) => (c.some((id) => sold.has(id)) ? c.filter((id) => !sold.has(id)) : c));
  }, [products, userId]);

  /* ------------------------------------------- dados que dependem de login */
  const loadPrivate = useCallback(async () => {
    if (!userId) { setProfile(null); setAddress(null); setSales([]); setDonations([]); return; }
    // As policies já filtram: usuário comum recebe só o próprio histórico,
    // admin recebe tudo. O front não precisa repetir o filtro.
    const [p, a, s, d] = await Promise.all([
      supabase.from('profiles').select('*').eq('id', userId).maybeSingle(),
      supabase.from('addresses').select('*').eq('user_id', userId).maybeSingle(),
      supabase.from('sales_detail').select('*').order('date', { ascending: false }),
      supabase.from('donations_detail').select('*').order('date', { ascending: false }),
    ]);
    setProfile(p.data ? { ...p.data, email: session.user.email } : null);
    setAddress(a.data || null);
    setSales((s.data || []).map(fromDbSale));
    setDonations((d.data || []).map(fromDbDonation));
  }, [userId, session]);

  useEffect(() => { loadPrivate(); }, [loadPrivate]);

  /**
   * Minhas reservas, pedidos em andamento, filas, avisos e carrinho do
   * servidor. Filtra por user_id explicitamente: para o admin, o RLS libera
   * tudo, mas aqui só interessa o que é dele.
   */
  const loadMine = useCallback(async () => {
    if (!userId) {
      setMyReservations([]); setMyOrders([]); setMyWaitlist([]); setNotifications([]);
      return;
    }
    const [r, o, w, n, c] = await Promise.all([
      supabase.from('reservations').select('id, product_id, order_id, phase, expires_at')
        .eq('user_id', userId).eq('status', 'active'),
      supabase.from('orders').select('id, kind, status, payment_method, amount, expires_at, pix_code, checkout_url, created_at')
        .eq('user_id', userId).in('status', ['awaiting_payment', 'in_review']).order('created_at', { ascending: false }),
      supabase.rpc('my_waitlist'),
      supabase.from('notifications').select('*').eq('user_id', userId).is('read_at', null)
        .order('created_at', { ascending: false }).limit(20),
      supabase.from('cart_items').select('product_id').eq('user_id', userId).order('added_at'),
    ]);
    // Tabela/função ausente (banco antes da 010/030): segue no modo antigo.
    if (!r.error) setMyReservations(r.data);
    if (!o.error) setMyOrders(o.data.map((x) => ({ ...x, amount: Number(x.amount) })));
    if (!w.error) setMyWaitlist(w.data);
    if (!n.error) setNotifications(n.data);
    // Só usa o carrinho do servidor se o banco tiver a 030 (cart_add); senão o
    // carrinho do navegador continua valendo, como antes da reestruturação.
    serverCart.current = !c.error && !w.error;
    if (serverCart.current) setCart(c.data.map((x) => x.product_id));
  }, [userId]);

  // Ao entrar: o carrinho do visitante é mesclado no do servidor (uma vez por login).
  const mergedFor = useRef(null);
  useEffect(() => {
    if (!userId || mergedFor.current === userId) { loadMine(); return; }
    mergedFor.current = userId;
    (async () => {
      const local = readLocal(CART_KEY, []);
      if (local.length) {
        const { data, error } = await supabase.rpc('cart_merge', { p_products: local });
        const gone = (data?.skipped || []).filter((x) => x.reason !== 'limit').length;
        if (!error && gone) {
          setCartNotice(gone === 1
            ? 'Uma peça do seu carrinho já foi vendida e saiu dele.'
            : `${gone} peças do seu carrinho já foram vendidas e saíram dele.`);
        }
      }
      await loadMine();
    })();
  }, [userId, loadMine]);

  /* --------------------------------------------------------------- Realtime */
  // Vitrine: qualquer mudança de peça chega na hora (reservada, vendida, fila).
  // Logado: minhas reservas, pedidos, filas, avisos e carrinho também.
  const mineTimer = useRef(null);
  useEffect(() => {
    const reloadMine = () => {
      clearTimeout(mineTimer.current);
      mineTimer.current = setTimeout(() => { loadMine(); loadPrivate(); }, 300);
    };
    const ch = supabase.channel(`bazar-${userId ?? 'anon'}`)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'products' }, ({ eventType, new: row, old }) => {
        setProducts((list) => {
          if (eventType === 'DELETE') return list.filter((p) => p.id !== old.id);
          const p = fromDbProduct(row);
          const i = list.findIndex((x) => x.id === p.id);
          if (i < 0) return [p, ...list];
          const copy = list.slice();
          copy[i] = p;
          return copy;
        });
      });
    if (userId) {
      for (const table of ['reservations', 'orders', 'waitlist', 'cart_items', 'notifications']) {
        ch.on('postgres_changes', { event: '*', schema: 'public', table, filter: `user_id=eq.${userId}` }, reloadMine);
      }
    }
    ch.subscribe();
    return () => { clearTimeout(mineTimer.current); supabase.removeChannel(ch); };
  }, [userId, loadMine, loadPrivate]);

  /* ------------------------------------------------------------------ auth */
  const signIn = async (email, password) => {
    const { error } = await supabase.auth.signInWithPassword({ email: email.trim(), password });
    return error;
  };

  const signUp = async (name, email, password) => {
    const { error } = await supabase.auth.signUp({
      email: email.trim(),
      password,
      options: { data: { name: name.trim() } },  // vira profiles.name no trigger
    });
    return error;
  };

  const signOut = async () => {
    await supabase.auth.signOut();
    mergedFor.current = null;
    setCart([]);
  };

  /* ------------------------------------------------------------- perfil */
  const updateUser = async (patch) => {
    const { error } = await supabase.from('profiles')
      .update({ name: patch.name, phone: patch.phone }).eq('id', userId);
    if (!error) setProfile((p) => ({ ...p, ...patch }));
    return error;
  };

  const saveAddress = async (a) => {
    const row = { ...a, user_id: userId, cep: a.cep.replace(/\D/g, ''), state: a.state.toUpperCase() };
    const { data, error } = await supabase.from('addresses').upsert(row).select().maybeSingle();
    if (!error) setAddress(data);
    return error;
  };

  /* ------------------------------------------------------------ produtos */
  /** Redimensiona, converte e sobe a foto; devolve a URL pública. */
  const uploadPhoto = async (file) => {
    let blob = file;
    let ext = (file.name.split('.').pop() || 'jpg').toLowerCase();
    try {
      ({ blob, ext } = await prepararFoto(file));
    } catch {
      // Se o canvas falhar, sobe o original — o bucket ainda valida tipo e tamanho.
    }
    const path = `${userId}/${crypto.randomUUID()}.${ext}`;
    const { error } = await supabase.storage.from('product-photos')
      .upload(path, blob, { cacheControl: '31536000', upsert: false, contentType: blob.type });
    if (error) return { error };
    const { data } = supabase.storage.from('product-photos').getPublicUrl(path);
    return { url: data.publicUrl };
  };

  const addProduct = async (p) => {
    const { error } = await supabase.from('products')
      .insert({ ...toDbProduct(p), created_by: userId });
    if (!error) await loadProducts();
    return error;
  };

  const updateProduct = async (id, p) => {
    const { error } = await supabase.from('products').update(toDbProduct(p)).eq('id', id);
    if (!error) await loadProducts();
    return error;
  };

  const removeProduct = async (id) => {
    const { error } = await supabase.from('products').delete().eq('id', id);
    if (!error) { setCart((c) => c.filter((x) => x !== id)); await loadProducts(); }
    return error;
  };

  /* ----------------------------------------------- reservas: visão por peça */
  const reservationByProduct = useMemo(
    () => Object.fromEntries(myReservations.map((r) => [r.product_id, r])),
    [myReservations],
  );
  const waitlistByProduct = useMemo(
    () => Object.fromEntries(myWaitlist.map((w) => [w.product_id, w])),
    [myWaitlist],
  );

  /**
   * Como ESTA pessoa vê a peça:
   *   available · mine (reservada para mim: pagando ou escolhendo a forma) ·
   *   offer (oferta da fila para mim) · held (reservada por outra pessoa) ·
   *   sold · withdrawn
   */
  const productView = useCallback((p) => {
    if (!p) return { kind: 'missing' };
    if (p.state === 'sold' || p.state === 'withdrawn') return { kind: p.state };
    if (p.state === 'available') return { kind: 'available' };
    const r = reservationByProduct[p.id];
    if (r?.phase === 'offer') return { kind: 'offer', reservation: r };
    if (r) {
      const order = r.order_id ? myOrders.find((o) => o.id === r.order_id) : null;
      return { kind: 'mine', reservation: r, order };
    }
    const w = waitlistByProduct[p.id];
    return { kind: 'held', position: w?.queue_position ?? null, inQueue: !!w };
  }, [reservationByProduct, waitlistByProduct, myOrders]);

  /** Pode entrar num pedido novo: disponível, ou já reservada para mim sem pedido. */
  const isBuyable = useCallback((p) => {
    if (!p) return false;
    if (p.state === 'available') return true;
    const r = reservationByProduct[p.id];
    return p.state === 'held' && r?.phase === 'checkout' && !r.order_id;
  }, [reservationByProduct]);

  const cartItems = useMemo(() => products.filter((p) => cart.includes(p.id)), [products, cart]);
  const buyableItems = useMemo(() => cartItems.filter(isBuyable), [cartItems, isBuyable]);

  /* -------------------------------------------------------------- carrinho */
  const toggleCart = async (id) => {
    const had = cart.includes(id);
    setCart((c) => (had ? c.filter((x) => x !== id) : [...c, id]));
    if (!userId || !serverCart.current) return null;
    const { error } = await supabase.rpc(had ? 'cart_remove' : 'cart_add', { p_product: id });
    if (!error) return null;
    // Banco sem a 030 (função não existe): segue com o carrinho no navegador.
    if (error.code === 'PGRST202') { serverCart.current = false; return null; }
    setCart((c) => (had ? [...c, id] : c.filter((x) => x !== id)));
    toast(friendlyError(error));
    return error;
  };

  /* ------------------------------------------------------- fila e reservas */
  const after = async (promise) => {
    const { data, error } = await promise;
    await Promise.all([loadMine(), loadProducts()]);
    return { data, error };
  };
  const joinWaitlist = (id) => after(supabase.rpc('waitlist_join', { p_product: id }));
  const leaveWaitlist = (id) => after(supabase.rpc('waitlist_leave', { p_product: id }));
  const acceptOffer = (id) => after(supabase.rpc('accept_offer', { p_product: id }));
  const declineOffer = (id) => after(supabase.rpc('decline_offer', { p_product: id }));
  const releaseReservation = (id) => after(supabase.rpc('release_my_reservation', { p_product: id }));
  /** keep = true: troca a forma de pagamento sem soltar as peças. */
  const cancelOrder = (orderId, keep = false) =>
    after(supabase.rpc('cancel_my_order', { p_order: orderId, p_keep: keep }));
  const markNotificationsRead = async (ids = null) => {
    await supabase.rpc('mark_notifications_read', { p_ids: ids });
    setNotifications((n) => (ids ? n.filter((x) => !ids.includes(x.id)) : []));
  };

  /* -------------------------------------------------------------- compra */
  /** Escrita em sales só acontece dentro da RPC — o cliente não insere venda. */
  const checkout = async (payment) => {
    const items = buyableItems;
    const { data: orderId, error } = await supabase.rpc('checkout', {
      product_ids: items.map((p) => p.id),
      payment,
    });
    if (error) return { error };
    if (!userId) setCart([]);
    await Promise.all([loadProducts(), loadPrivate(), loadMine()]);
    return {
      result: {
        id: orderId,
        orderId,
        items,
        total: items.reduce((a, p) => a + Number(p.price), 0),
        payment,
        date: new Date().toISOString(),
      },
    };
  };

  const donate = async (amount, payment, anonymous = false) => {
    const { data: id, error } = await supabase.rpc('donate', { amount, payment, anonymous });
    if (error) return { error };
    await loadPrivate();
    return { result: { id, amount, payment, date: new Date().toISOString() } };
  };

  /**
   * Cobrança pelo Mercado Pago (Pix ou cartão). A Edge Function cria o pedido
   * com as mesmas RPCs (usando o token de quem compra) e a cobrança; o valor
   * sai do banco. `card` = token e dados que o formulário do Mercado Pago
   * devolve — o número do cartão nunca chega aqui.
   */
  const gatewayCharge = async (kind, amount, card) => {
    const items = buyableItems;
    const body = kind === 'purchase'
      ? { kind, productIds: items.map((p) => p.id) }
      : { kind, amount };
    if (card) body.card = card;
    const payment = card ? 'Cartão de crédito' : 'Pix';
    const { data, error } = await supabase.functions.invoke(card ? 'mp-card' : 'mp-pix', { body });
    if (error) {
      // Cartão recusado devolve as peças: atualiza a vitrine, mantém o carrinho.
      await Promise.all([loadProducts(), loadMine()]);
      return { error: await functionError(error) };
    }
    // Sem esvaziar o carrinho: a peça agora está reservada e só sai dele
    // quando o pagamento confirmar (o banco tira a peça vendida dos carrinhos).
    await Promise.all([loadProducts(), loadPrivate(), loadMine()]);
    return {
      charge: data,
      result: {
        id: data.id,
        orderId: data.id,
        items,
        total: data.amount,
        amount: data.amount,
        payment,
        date: new Date().toISOString(),
      },
    };
  };
  const pixCharge = (kind, amount) => gatewayCharge(kind, amount);
  const cardCharge = (kind, amount, card) => gatewayCharge(kind, amount, card);

  /**
   * Checkout Pro: cria o pedido e a página de pagamento no Mercado Pago.
   * Devolve o link; quem chama redireciona. O link também fica salvo no banco
   * (orders.checkout_url) para "continuar pagamento" de qualquer aparelho.
   */
  const proCharge = async (kind, amount, payment) => {
    const items = buyableItems;
    const body = kind === 'purchase'
      ? { kind, productIds: items.map((p) => p.id) }
      : { kind, amount };
    Object.assign(body, { payment, returnUrl: window.location.origin });
    const { data, error } = await supabase.functions.invoke('mp-checkout', { body });
    if (error) return { error: await functionError(error) };
    try { sessionStorage.setItem(`mp-checkout:${data.id}`, data.init_point); } catch { /* aba privada */ }
    return { charge: data };
  };

  /**
   * Resumo de um pedido/doação do próprio usuário, lido do banco (o RLS já
   * filtra). Usado na volta do Checkout Pro, quando o estado da tela se perdeu.
   */
  const orderSummary = async (kind, id) => {
    const { data } = kind === 'purchase'
      ? await supabase.from('sales_detail').select('*').eq('order_id', id)
      : await supabase.from('donations_detail').select('*').eq('id', id);
    if (!data?.length) return null;
    const rows = kind === 'purchase' ? data.map(fromDbSale) : data.map(fromDbDonation);
    return {
      status: rows[0].status,
      payment: rows[0].payment,
      amount: rows.reduce((a, r) => a + r.amount, 0),
      items: kind === 'purchase' ? rows.map((r) => ({ id: r.product_id, name: r.productName, price: r.amount })) : [],
      date: rows[0].date ?? new Date().toISOString(),
    };
  };

  /** Status atual de um pedido/doação do próprio usuário (o RLS já filtra). */
  const paymentStatus = async (kind, id) => {
    const { data } = kind === 'purchase'
      ? await supabase.from('sales_detail').select('payment_status').eq('order_id', id).limit(1)
      : await supabase.from('donations_detail').select('payment_status').eq('id', id).limit(1);
    return data?.[0]?.payment_status ?? null;
  };

  /** Admin: confirma o Pix visto no extrato ('paid') ou desiste dele ('cancelled'). */
  const resolvePayment = async (kind, id, status) => {
    const { error } = kind === 'sale'
      ? await supabase.rpc('set_order_status', { p_order_id: id, p_status: status })
      : await supabase.rpc('set_donation_status', { p_donation_id: id, p_status: status });
    if (!error) await Promise.all([loadProducts(), loadPrivate()]);
    return error;
  };

  const value = useMemo(() => ({
    booting, loadingProducts,
    user: profile ? { ...profile, address } : null,
    products, sales, donations, cart, address,
    cartItems, buyableItems, cartNotice, clearCartNotice: () => setCartNotice(''),
    myReservations, myOrders, myWaitlist, notifications,
    productView, isBuyable,
    signIn, signUp, signOut, logout: signOut,
    updateUser, saveAddress,
    uploadPhoto, addProduct, updateProduct, removeProduct,
    toggleCart, checkout, donate, pixCharge, cardCharge, proCharge, orderSummary, paymentStatus, resolvePayment,
    joinWaitlist, leaveWaitlist, acceptOffer, declineOffer, releaseReservation, cancelOrder, markNotificationsRead,
    refresh: () => Promise.all([loadProducts(), loadPrivate(), loadMine()]),
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }), [booting, loadingProducts, profile, address, products, sales, donations, cart, userId,
    cartItems, buyableItems, cartNotice, myReservations, myOrders, myWaitlist, notifications, productView, isBuyable]);

  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}

export const useApp = () => useContext(Ctx);
