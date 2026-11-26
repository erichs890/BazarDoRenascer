import { useEffect, useRef, useState, useId } from 'react';
import { Link } from 'react-router-dom';
import { Check } from 'lucide-react';
import { money } from '../lib/format';

/* --- entrada escalonada: um page-load orquestrado, via animation-delay ----- */
export const Rise = ({ i = 0, as: As = 'div', className = '', style, ...p }) => (
  <As className={`rise ${className}`} style={{ '--i': Math.min(i, 10), ...style }} {...p} />
);

/* --- botão ---------------------------------------------------------------- */
export function Button({ variant = 'primary', loading, disabled, icon, children, className = '', ...p }) {
  return (
    <button
      type="button"
      className={`btn btn--${variant} ${className}`}
      disabled={disabled || loading}
      aria-busy={loading || undefined}
      {...p}
    >
      {loading ? <span className="spinner" aria-hidden="true" /> : icon}
      {children}
    </button>
  );
}

export const IconButton = ({ label, danger, className = '', children, ...p }) => (
  <button
    type="button"
    aria-label={label}
    title={label}
    className={`icon-btn ${danger ? 'icon-btn--danger' : ''} ${className}`}
    {...p}
  >
    {children}
  </button>
);

/* --- campo de formulário --------------------------------------------------- */
/* Erro sempre abaixo do campo, com role="alert" para leitor de tela. */
export function Field({ label, error, hint, textarea, trailing, className = '', ...p }) {
  const id = useId();
  const Tag = textarea ? 'textarea' : 'input';
  return (
    <div className={`field ${className}`} data-invalid={!!error}>
      {label && <label htmlFor={id}>{label}</label>}
      <Tag
        id={id}
        aria-invalid={!!error || undefined}
        aria-describedby={error || hint ? `${id}-msg` : undefined}
        {...p}
      />
      {trailing}
      {error ? (
        <span className="error" id={`${id}-msg`} role="alert">{error}</span>
      ) : hint ? (
        <span className="hint" id={`${id}-msg`}>{hint}</span>
      ) : null}
    </div>
  );
}

/* --- chips de filtro ------------------------------------------------------- */
export function Chips({ options, value, onChange, allLabel, label }) {
  const opts = allLabel ? [null, ...options] : options;
  return (
    <div className="chips" role="group" aria-label={label}>
      {opts.map((o) => (
        <button
          key={String(o)}
          type="button"
          className="chip"
          aria-pressed={o === value}
          onClick={() => onChange(o)}
        >
          {o ?? allLabel}
        </button>
      ))}
    </div>
  );
}

/* --- átomos ---------------------------------------------------------------- */
export const Badge = ({ tone = 'primary', children }) => (
  <span className={`badge badge--${tone}`}>{children}</span>
);

export const Price = ({ value, size, className = '' }) => (
  <span className={`t-price ${className}`} style={size ? { fontSize: size } : undefined}>{money(value)}</span>
);

export const KRow = ({ label, value, total }) => (
  <div className={`krow ${total ? 'krow--total' : ''}`}>
    <span>{label}</span>
    <span>{value}</span>
  </div>
);

export const Empty = ({ children }) => <p className="empty">{children}</p>;

/* --- contagem regressiva --------------------------------------------------- */
const pad = (n) => String(n).padStart(2, '0');
/** "mm:ss" (ou "h:mm:ss" / "N dias") até `until`. */
export function formatLeft(ms) {
  if (ms <= 0) return '0:00';
  const s = Math.floor(ms / 1000);
  if (s >= 86400 * 2) return `${Math.floor(s / 86400)} dias`;
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  return h ? `${h}:${pad(m)}:${pad(s % 60)}` : `${m}:${pad(s % 60)}`;
}

/**
 * Tempo restante até `until`. O texto visível muda a cada segundo, mas o
 * leitor de tela só ouve os marcos (5 min, 1 min, acabou) — anunciar todo
 * segundo tornaria a página inutilizável. Quem expira é o banco: isto só mostra.
 */
export function Countdown({ until, onEnd, prefix = '' }) {
  const end = until ? new Date(until).getTime() : NaN;
  const [now, setNow] = useState(() => Date.now());
  const [said, setSaid] = useState('');
  const ended = useRef(false);

  useEffect(() => {
    if (!Number.isFinite(end)) return undefined;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [end]);

  const left = end - now;
  useEffect(() => {
    if (!Number.isFinite(end)) return;
    if (left <= 0) {
      setSaid('O prazo acabou.');
      if (!ended.current) { ended.current = true; onEnd?.(); }
    } else if (left <= 60_000) setSaid('Falta menos de 1 minuto.');
    else if (left <= 300_000) setSaid('Faltam menos de 5 minutos.');
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [left <= 0, left <= 60_000, left <= 300_000]);

  if (!Number.isFinite(end)) return null;
  return (
    <>
      <span className="countdown" aria-hidden="true">{prefix}{formatLeft(left)}</span>
      <span className="sr-only" aria-live="polite">{said}</span>
    </>
  );
}

/* --- cartão de produto ----------------------------------------------------- */
/** Selo da peça conforme como ESTA pessoa a vê (AppContext.productView). */
export function stateBadge(view, p) {
  switch (view?.kind) {
    case 'mine': return <Badge tone="accent">Reservada para você</Badge>;
    case 'offer': return <Badge tone="success">Oferta para você</Badge>;
    case 'held': return <Badge tone="accent">{p?.waitlistSize ? `Reservada · ${p.waitlistSize} na fila` : 'Reservada'}</Badge>;
    case 'sold': return <Badge tone="danger">Vendida</Badge>;
    default: return null;
  }
}

export function ProductCard({ product: p, to, priority = false, first = false, view }) {
  const badge = stateBadge(view ?? (p.reserved ? { kind: 'held' } : null), p);
  return (
    <Link
      className="pcard"
      to={to}
      viewTransition
      aria-label={`${p.name}, tamanho ${p.size}, ${money(p.price)}${badge ? `, ${badge.props.children}` : ''}`}
    >
      {/* A primeira dobra carrega adiantada; o resto é preguiçoso.
          `fetchPriority="high"` vai só na PRIMEIRA imagem: marcar várias como
          alta prioridade faz elas competirem entre si e atrasa justamente o
          elemento que define o LCP. */}
      <img
        src={p.image}
        alt=""
        width="400"
        height="400"
        loading={priority ? 'eager' : 'lazy'}
        fetchPriority={first ? 'high' : 'auto'}
        decoding="async"
      />
      <span className="pcard__badge">
        {badge || <Badge tone={p.condition === 'Novo' ? 'success' : 'primary'}>{p.condition}</Badge>}
      </span>
      <div className="pcard__body">
        <span className="item__title">{p.name}</span>
        <span className="t-muted t-sm">Tam. {p.size}</span>
        <div><Price value={p.price} /></div>
      </div>
    </Link>
  );
}

/* --- bottom sheet: <dialog> nativo dá backdrop, ESC e foco preso ---------- */
export function Sheet({ open, onClose, title, children }) {
  const ref = useRef(null);
  useEffect(() => {
    const d = ref.current;
    if (!d) return;
    if (open && !d.open) d.showModal();
    if (!open && d.open) d.close();
  }, [open]);

  return (
    <dialog className="sheet" ref={ref} onClose={onClose} onCancel={onClose} aria-label={title}>
      <div className="sheet__grip" aria-hidden="true" />
      {title && <h2 className="t-subtitle">{title}</h2>}
      {children}
    </dialog>
  );
}

/* --- toast ---------------------------------------------------------------- */
/* Evento no window em vez de mais um provider: o app só precisa avisar "pronto". */
export const toast = (message) =>
  window.dispatchEvent(new CustomEvent('app:toast', { detail: message }));

export function Toaster() {
  const [msg, setMsg] = useState(null);
  useEffect(() => {
    let timer;
    const on = (e) => {
      setMsg(e.detail);
      clearTimeout(timer);
      timer = setTimeout(() => setMsg(null), 3500);
    };
    window.addEventListener('app:toast', on);
    return () => { window.removeEventListener('app:toast', on); clearTimeout(timer); };
  }, []);
  return (
    // aria-live: anuncia sem roubar o foco
    <div aria-live="polite" aria-atomic="true">
      {msg && <div className="toast"><Check size={18} aria-hidden="true" />{msg}</div>}
    </div>
  );
}
