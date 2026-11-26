import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { ShoppingCart, Trash2, ArrowRight, MapPin, Info, X } from 'lucide-react';
import { useApp } from '../../store/AppContext';
import { Screen } from '../../components/AppShell';
import { Button, KRow, Price, Rise, Sheet, IconButton, stateBadge } from '../../components/ui';
import ReservationActions from '../../components/ReservationActions';

function Item({ p, view, onRemove, children }) {
  return (
    <div className="card">
      <div className="item">
        <img className="item__thumb" src={p.image} alt="" loading="lazy" width="64" height="64" />
        <div className="item__body">
          <strong>{p.name}</strong>
          <span className="t-muted t-sm">Tam. {p.size} · {p.condition}</span>
          <span className="cluster"><Price value={p.price} />{stateBadge(view, p)}</span>
        </div>
        {onRemove && (
          <button
            type="button"
            className="icon-btn icon-btn--danger"
            onClick={onRemove}
            aria-label={`Remover ${p.name} do carrinho`}
          >
            <Trash2 size={22} aria-hidden="true" />
          </button>
        )}
      </div>
      {children}
    </div>
  );
}

export default function Cart() {
  const navigate = useNavigate();
  const { user, cartItems, buyableItems, toggleCart, productView, cartNotice, clearCartNotice } = useApp();
  const [askAddress, setAskAddress] = useState(false);

  // Grupos: o que dá para comprar agora soma no total; o resto aparece com a
  // ação certa (continuar pagamento, aceitar oferta, entrar na fila).
  const groups = { buy: [], mine: [], offer: [], held: [] };
  for (const p of cartItems) {
    const view = productView(p);
    if (buyableItems.includes(p)) groups.buy.push([p, view]);
    else if (view.kind === 'mine') groups.mine.push([p, view]);
    else if (view.kind === 'offer') groups.offer.push([p, view]);
    else if (view.kind === 'held') groups.held.push([p, view]);
  }
  const total = groups.buy.reduce((a, [p]) => a + p.price, 0);
  const count = groups.buy.length + groups.mine.length + groups.offer.length + groups.held.length;

  // Carrinho é público (vive no navegador); comprar não é.
  const proceed = () => {
    if (!user) return navigate('/login', { state: { from: '/carrinho' } });
    return user.address ? navigate('/checkout') : setAskAddress(true);
  };

  const notice = cartNotice && (
    <div className="notice mb-4" role="status">
      <Info size={18} aria-hidden="true" />
      <span>{cartNotice}</span>
      <IconButton label="Fechar aviso" onClick={clearCartNotice}><X size={18} aria-hidden="true" /></IconButton>
    </div>
  );

  if (!count) {
    return (
      // `wide` mantém o título no mesmo lugar da Loja; o aviso fica estreito.
      <Screen title="Carrinho" atmosphere="primary" center wide divider>
        <div className="t-center" style={{ maxWidth: 420, marginInline: 'auto', width: '100%' }}>
          {notice}
          <div className="orb"><ShoppingCart size={44} aria-hidden="true" /></div>
          <p className="t-muted mb-4">
            Seu carrinho está vazio.<br />Cada peça comprada vira ajuda para alguém.
          </p>
          <Button variant="outline" onClick={() => navigate('/loja')}>Ver vitrine</Button>
        </div>
      </Screen>
    );
  }

  let i = 0;
  return (
    <Screen title="Carrinho" wide divider>
      {notice}
      <p className="t-label">{count} item(ns)</p>

      <div className="split">
        <div>
          {groups.offer.map(([p, view]) => (
            <Rise key={p.id} i={i++}>
              <Item p={p} view={view}><ReservationActions product={p} compact /></Item>
            </Rise>
          ))}
          {groups.mine.map(([p, view]) => (
            <Rise key={p.id} i={i++}>
              <Item p={p} view={view}><ReservationActions product={p} compact /></Item>
            </Rise>
          ))}
          {groups.buy.map(([p, view]) => (
            <Rise key={p.id} i={i++}>
              <Item p={p} view={view} onRemove={() => toggleCart(p.id)} />
            </Rise>
          ))}
          {groups.held.length > 0 && (
            <Rise i={i++}>
              <p className="t-label mt-4">Reservadas por outra pessoa</p>
            </Rise>
          )}
          {groups.held.map(([p, view]) => (
            <Rise key={p.id} i={i++}>
              <Item p={p} view={view} onRemove={() => toggleCart(p.id)}>
                <ReservationActions product={p} compact />
              </Item>
            </Rise>
          ))}
        </div>

        <Rise i={i} className="split__aside">
          <div className="card">
            <KRow label="Subtotal" value={<Price value={total} />} />
            <KRow label="Entrega" value="Grátis" />
            <hr className="divider" />
            <KRow label="Total" value={<Price value={total} />} total />
            <Button onClick={proceed} disabled={!groups.buy.length} icon={<ArrowRight size={20} aria-hidden="true" />}>
              Finalizar compra
            </Button>
            {!groups.buy.length && (
              <p className="t-muted t-sm t-center mt-2">Nenhuma peça disponível para um pedido novo.</p>
            )}
          </div>
        </Rise>
      </div>

      <Sheet open={askAddress} onClose={() => setAskAddress(false)} title="Endereço necessário">
        <div className="orb orb--sm"><MapPin size={26} aria-hidden="true" /></div>
        <p className="t-muted mb-4">
          Para entregarmos suas peças, precisamos de um endereço de entrega.
        </p>
        <Button onClick={() => navigate('/endereco', { state: { next: '/checkout' } })}>
          Cadastrar endereço
        </Button>
        <Button variant="ghost" onClick={() => setAskAddress(false)}>Agora não</Button>
      </Sheet>
    </Screen>
  );
}
