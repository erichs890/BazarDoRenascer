import { useNavigate, useParams } from 'react-router-dom';
import { ShoppingCart, CheckCircle2 } from 'lucide-react';
import { useApp } from '../../store/AppContext';
import { Screen } from '../../components/AppShell';
import { Button, Badge, KRow, Price, Rise, Empty, stateBadge } from '../../components/ui';
import ReservationActions from '../../components/ReservationActions';

export default function ProductDetail() {
  const { id } = useParams();
  const navigate = useNavigate();
  const { user, products, cart, toggleCart, productView } = useApp();
  const p = products.find((x) => x.id === id);

  if (!p) {
    return (
      <Screen title="Peça não encontrada" back noNav>
        <Empty>Essa peça saiu do bazar.</Empty>
        <Button variant="outline" onClick={() => navigate('/loja')}>Ver vitrine</Button>
      </Screen>
    );
  }

  const inCart = cart.includes(p.id);
  const view = productView(p);
  const reserved = p.state === 'held';
  const sold = p.state === 'sold' || p.state === 'withdrawn';
  // Conta admin não compra (checkout é só de usuário): só vê o estado.
  const admin = user?.role === 'admin';

  return (
    <Screen title={p.name} back noNav flush wide>
      <div className="pdp">
        <Rise i={0} className="pdp__media">
          <img src={p.image} alt={p.name} width="600" height="600" />
        </Rise>

        <Rise i={1} className="mt-4 pdp__info">
          <div className="cluster mb-4">
            <Badge>{p.category}</Badge>
            <Badge tone={p.condition === 'Novo' ? 'success' : 'primary'}>{p.condition}</Badge>
            {stateBadge(view, p)}
          </div>
          <h2 className="t-title">{p.name}</h2>
          <Price value={p.price} size="var(--step-3)" className="mb-4" />

          <div className="card card--flat">
            <KRow label="Tamanho" value={p.size} />
            <KRow label="Condição" value={p.condition} />
            <KRow label="Categoria" value={p.category} />
          </div>

          <div className="card card--flat">
            <p className="t-label">Descrição</p>
            <p className="t-body">{p.description || 'Sem descrição.'}</p>
          </div>

          {sold ? (
            <Button disabled>{p.state === 'withdrawn' ? 'Peça fora de venda' : 'Peça já vendida'}</Button>
          ) : admin ? (
            reserved && <p className="t-muted t-sm">Reservada — aguardando pagamento.</p>
          ) : reserved ? (
            <ReservationActions product={p} />
          ) : (
            <>
              <Button
                variant={inCart ? 'outline' : 'primary'}
                onClick={() => toggleCart(p.id)}
                icon={inCart
                  ? <CheckCircle2 size={20} aria-hidden="true" />
                  : <ShoppingCart size={20} aria-hidden="true" />}
              >
                {inCart ? 'Remover do carrinho' : 'Adicionar ao carrinho'}
              </Button>
              {inCart && (
                <Button variant="dark" onClick={() => navigate('/carrinho')}>
                  Ir para o carrinho
                </Button>
              )}
            </>
          )}
        </Rise>
      </div>
    </Screen>
  );
}
