import { useNavigate, useLocation } from 'react-router-dom';
import { Clock, Gift, ArrowRight } from 'lucide-react';
import { useApp } from '../store/AppContext';
import { Countdown } from './ui';
import { resumeState } from './ReservationActions';

/**
 * Aviso no topo de qualquer tela do comprador quando há algo com prazo:
 * oferta da fila (prioridade) ou pagamento em andamento. Vale em qualquer
 * aparelho: os dados vêm do banco, não da aba.
 */
export default function ReservationBanner() {
  const navigate = useNavigate();
  const { pathname } = useLocation();
  const { user, myReservations, myOrders, products } = useApp();

  // Não repete o que a própria tela já mostra, nem aparece para o admin.
  if (!user || user.role === 'admin' || ['/pagamento', '/pagamento/retorno', '/sucesso'].includes(pathname)) return null;

  const offer = myReservations.find((r) => r.phase === 'offer');
  if (offer) {
    const p = products.find((x) => x.id === offer.product_id);
    return (
      <div className="notice notice--accent resv-banner" role="status">
        <Gift size={18} aria-hidden="true" />
        <span>
          <strong>Chegou a sua vez!</strong> {p ? `"${p.name}" é sua` : 'Uma peça da fila é sua'} por{' '}
          <strong><Countdown until={offer.expires_at} /></strong>.
        </span>
        <button type="button" className="link-btn" onClick={() => navigate(`/produto/${offer.product_id}`)}>
          Ver <ArrowRight size={14} aria-hidden="true" />
        </button>
      </div>
    );
  }

  const order = myOrders.find((o) => o.status === 'awaiting_payment' && (o.pix_code || o.checkout_url));
  if (order) {
    return (
      <div className="notice resv-banner" role="status">
        <Clock size={18} aria-hidden="true" />
        <span>
          Você tem um pagamento em andamento
          {order.expires_at && <> · <strong><Countdown until={order.expires_at} /></strong></>}
        </span>
        <button type="button" className="link-btn" onClick={() => navigate('/pagamento', { state: resumeState(order) })}>
          Continuar <ArrowRight size={14} aria-hidden="true" />
        </button>
      </div>
    );
  }
  return null;
}
