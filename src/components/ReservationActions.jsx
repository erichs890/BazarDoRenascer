import { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { Clock, Users, ArrowRight, X, Check } from 'lucide-react';
import { useApp } from '../store/AppContext';
import { friendlyError } from '../lib/supabase';
import { Button, Countdown, toast } from './ui';

/** Estado de navegação para retomar um pedido em andamento na tela de pagamento. */
export const resumeState = (order) => ({
  kind: order.kind === 'sale' ? 'purchase' : 'donation',
  amount: order.amount,
  payment: order.payment_method,
  resume: order,
});

/**
 * Ações de uma peça conforme como ESTA pessoa a vê (productView):
 * oferta da fila (aceitar/recusar), reservada para mim (continuar
 * pagamento/finalizar/soltar), reservada por outra pessoa (fila).
 * Para "disponível", "vendida" e "retirada" não renderiza nada: quem usa
 * decide (adicionar ao carrinho, etc.).
 *
 * `compact`: versão de uma linha para o carrinho.
 */
export default function ReservationActions({ product, compact = false }) {
  const navigate = useNavigate();
  const {
    user, productView, joinWaitlist, leaveWaitlist, acceptOffer, declineOffer, releaseReservation,
  } = useApp();
  const [busy, setBusy] = useState('');
  const view = productView(product);

  const run = async (name, fn, okMsg) => {
    setBusy(name);
    const { data, error } = await fn();
    setBusy('');
    if (error) toast(friendlyError(error));
    else if (okMsg) toast(typeof okMsg === 'function' ? okMsg(data) : okMsg);
    return !error;
  };
  const needLogin = () => navigate('/login', { state: { from: `/produto/${product.id}` } });

  if (view.kind === 'offer') {
    return (
      <div className={compact ? 'resv resv--compact' : 'resv'}>
        <p className="resv__msg">
          <Check size={18} aria-hidden="true" />
          <span>
            Chegou a sua vez! Esta peça é sua por{' '}
            <strong><Countdown until={view.reservation.expires_at} /></strong>.
          </span>
        </p>
        <div className="row-2">
          <Button
            loading={busy === 'accept'}
            onClick={async () => {
              if (await run('accept', () => acceptOffer(product.id), 'Peça garantida. Finalize a compra.')) navigate('/carrinho');
            }}
          >
            Quero
          </Button>
          <Button variant="outline" style={{ marginTop: 0 }} loading={busy === 'decline'}
            onClick={() => run('decline', () => declineOffer(product.id), 'Oferta recusada. A peça foi para o próximo.')}>
            Não quero
          </Button>
        </div>
      </div>
    );
  }

  if (view.kind === 'mine') {
    const { reservation: r, order } = view;
    return (
      <div className={compact ? 'resv resv--compact' : 'resv'}>
        <p className="resv__msg">
          <Clock size={18} aria-hidden="true" />
          <span>
            {order
              ? (order.status === 'in_review' ? 'Pagamento em análise' : 'Reservada para você — pagamento em andamento')
              : 'Reservada para você — escolha a forma de pagamento'}
            {r.expires_at && !String(r.expires_at).startsWith('infinity') && (
              <> · <strong><Countdown until={r.expires_at} /></strong></>
            )}
          </span>
        </p>
        {order ? (
          order.status === 'awaiting_payment' && (
            <Button onClick={() => navigate('/pagamento', { state: resumeState(order) })} icon={<ArrowRight size={20} aria-hidden="true" />}>
              Continuar pagamento
            </Button>
          )
        ) : (
          <Button onClick={() => navigate(user?.address ? '/checkout' : '/endereco', { state: { next: '/checkout' } })}
            icon={<ArrowRight size={20} aria-hidden="true" />}>
            Finalizar compra
          </Button>
        )}
        {(!order || order.status === 'awaiting_payment') && (
          <Button variant="ghost" loading={busy === 'release'} icon={<X size={18} aria-hidden="true" />}
            onClick={() => run('release', () => releaseReservation(product.id), 'Reserva desfeita.')}>
            Desistir desta peça
          </Button>
        )}
      </div>
    );
  }

  if (view.kind === 'held') {
    return (
      <div className={compact ? 'resv resv--compact' : 'resv'}>
        <p className="resv__msg">
          <Users size={18} aria-hidden="true" />
          <span>
            {view.inQueue
              ? `Você está na fila${view.position ? ` — é o ${view.position}º` : ''}. Avisamos quando chegar a sua vez.`
              : 'Alguém está pagando por esta peça. Entre na fila: se o pagamento não sair, ela é oferecida a você.'}
          </span>
        </p>
        {view.inQueue ? (
          <Button variant="outline" loading={busy === 'leave'}
            onClick={() => run('leave', () => leaveWaitlist(product.id), 'Você saiu da fila.')}>
            Sair da fila
          </Button>
        ) : (
          <Button variant={compact ? 'outline' : 'primary'} loading={busy === 'join'} icon={<Users size={20} aria-hidden="true" />}
            onClick={() => (user
              ? run('join', () => joinWaitlist(product.id), (pos) => `Você entrou na fila: ${pos}º lugar.`)
              : needLogin())}>
            Entrar na fila
          </Button>
        )}
      </div>
    );
  }

  return null;
}
