import { Link } from 'react-router-dom';
import { CheckCheck, Shirt, Receipt, Heart, LogOut, Clock, Users } from 'lucide-react';
import { useApp } from '../../store/AppContext';
import { Screen, OfflineBar, InstallPrompt } from '../../components/AppShell';
import { KRow, Rise, IconButton } from '../../components/ui';
import { money, monthBR } from '../../lib/format';
import { isPaid, isSold } from '../../lib/supabase';
import { GATEWAY } from '../../lib/gateway';

const thisMonth = (iso) => {
  const d = new Date(iso);
  const n = new Date();
  return d.getMonth() === n.getMonth() && d.getFullYear() === n.getFullYear();
};

function Stat({ icon: Icon, label, value, success }) {
  return (
    <div className="card stat">
      <span
        className="item__icon"
        style={success ? { background: 'var(--success-soft)', color: 'var(--success)' } : undefined}
      >
        <Icon size={20} aria-hidden="true" />
      </span>
      <p className="stat__value mt-2">{value}</p>
      <p className="t-label" style={{ marginBottom: 0 }}>{label}</p>
    </div>
  );
}

function Bar({ icon: Icon, label, value, total, color }) {
  const pct = total ? Math.round((value / total) * 100) : 0;
  return (
    <div className="bar">
      <div className="bar__head">
        <span className="cluster" style={{ gap: 6 }}>
          <Icon size={14} aria-hidden="true" style={{ color }} />
          {label}
        </span>
        <span style={{ fontVariantNumeric: 'tabular-nums' }}>
          {money(value)} <span className="t-muted t-sm">· {pct}%</span>
        </span>
      </div>
      <div
        className="bar__track"
        role="progressbar"
        aria-label={`${label}: ${pct}% do arrecadado`}
        aria-valuenow={pct} aria-valuemin={0} aria-valuemax={100}
      >
        <div className="bar__fill" style={{ width: `${pct}%`, background: color }} />
      </div>
    </div>
  );
}

export default function Dashboard() {
  const { user, products, sales: allSales, donations: allDonations, logout } = useApp();
  // Arrecadação = dinheiro que chegou. Pix pendente aparece à parte.
  const sales = allSales.filter(isPaid);
  const donations = allDonations.filter(isPaid);
  // Conta Pix, não linhas: um pedido de 3 peças é UM Pix.
  const pending = (r) => r.status === 'pending';
  const pendentes = new Set(allSales.filter(pending).map((s) => s.orderId)).size
    + allDonations.filter(pending).length;

  const mSales = sales.filter((s) => thisMonth(s.date));
  const mDon = donations.filter((d) => thisMonth(d.date));
  const salesTotal = mSales.reduce((a, s) => a + s.amount, 0);
  const donTotal = mDon.reduce((a, d) => a + d.amount, 0);
  const total = salesTotal + donTotal;

  return (
    <Screen
      title="Painel do bazar"
      wide
      atmosphere="primary"
      action={
        <IconButton label="Sair da conta" onClick={logout}>
          <LogOut size={22} aria-hidden="true" />
        </IconButton>
      }
    >
      <OfflineBar />
      <InstallPrompt />

      <Rise i={0}><p className="t-label">Olá, {user.name}</p></Rise>

      {/* Reservas, filas e o que precisa de atenção (estornos, tarefas com falha). */}
      <Rise i={0}>
        <Link className="notice" style={{ textDecoration: 'none' }} to="/admin/reservas">
          <Users size={18} aria-hidden="true" />
          <span>
            <strong>
              {products.filter((p) => p.state === 'held').length} peça(s) reservada(s)
              {' · '}{products.reduce((a, p) => a + (p.waitlistSize || 0), 0)} pessoa(s) na fila
            </strong>
            {' '}— ver reservas, filas e prazos
          </span>
        </Link>
      </Rise>

      {pendentes > 0 && (
        <Rise i={0}>
          <Link
            className="notice notice--offline"
            style={{ textDecoration: 'none' }}
            to={allSales.some(pending) ? '/admin/vendas' : '/admin/doacoes'}
          >
            <Clock size={18} aria-hidden="true" />
            <span>
              <strong>{pendentes} pedido(s) aguardando pagamento</strong>
              {GATEWAY ? ' — a confirmação é automática pelo Mercado Pago.' : ' — confira o Pix no extrato e confirme.'}
            </span>
          </Link>
        </Rise>
      )}

      <div className="cols cols--stretch">
        <Rise i={1}>
          <div className="hero-card">
            <p className="t-label">Arrecadado em {monthBR()}</p>
            <p className="hero-card__value">{money(total)}</p>
            <p style={{ opacity: .85, fontWeight: 500 }}>
              {mSales.length} vendas · {mDon.length} doações
            </p>
          </div>
        </Rise>

        <Rise i={2}>
          <div className="card">
            <h2 className="t-subtitle">Vendas × Doações no mês</h2>
            <Bar icon={Receipt} label="Vendas" value={salesTotal} total={total} color="var(--primary-ink)" />
            <Bar icon={Heart} label="Doações" value={donTotal} total={total} color="var(--accent)" />
          </div>
        </Rise>

        <Rise i={3}>
          <div className="stats">
            <Stat icon={CheckCheck} label="Vendidos" success value={products.filter(isSold).length} />
            <Stat icon={Shirt} label="Disponíveis" value={products.filter((p) => p.status === 'available').length} />
          </div>
        </Rise>

        <Rise i={4}>
          <div className="card">
            <h2 className="t-subtitle">Histórico geral</h2>
            <KRow label="Total em vendas" value={money(sales.reduce((a, s) => a + s.amount, 0))} />
            <KRow label="Total em doações" value={money(donations.reduce((a, d) => a + d.amount, 0))} />
            <KRow label="Peças cadastradas" value={products.length} />
          </div>
        </Rise>
      </div>
    </Screen>
  );
}
