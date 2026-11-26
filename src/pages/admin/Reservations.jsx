import { useCallback, useEffect, useState } from 'react';
import { Link } from 'react-router-dom';
import { Clock, Users, AlertTriangle, Settings, Plus, X, RotateCcw } from 'lucide-react';
import { Screen } from '../../components/AppShell';
import { Button, Field, Rise, Sheet, Empty, Countdown, toast } from '../../components/ui';
import { supabase, friendlyError, ORDER_STATUS_LABEL } from '../../lib/supabase';
import { money, dateBR } from '../../lib/format';

const PHASE = { offer: 'Oferta da fila', checkout: 'Escolhendo pagamento', awaiting_payment: 'Aguardando pagamento', in_review: 'Em análise' };

/** Intervalo do Postgres ("00:30:00", "3 days", "1 day 02:00:00") → minutos. */
export function intervalToMinutes(v) {
  if (v == null) return '';
  const s = String(v);
  const days = Number(/(\d+)\s+days?/.exec(s)?.[1] ?? 0);
  const hms = /(\d+):(\d+):(\d+)/.exec(s);
  const [h, m] = hms ? [Number(hms[1]), Number(hms[2])] : [0, 0];
  return days * 1440 + h * 60 + m;
}

const SETTINGS = [
  ['ttl_offer', 'Oferta da fila (min)', 'interval'],
  ['ttl_checkout', 'Escolher pagamento após aceitar (min)', 'interval'],
  ['ttl_pix', 'Prazo do Pix (min)', 'interval'],
  ['ttl_pro', 'Prazo do Checkout Pro (min)', 'interval'],
  ['ttl_card_review', 'Cartão em análise (min)', 'interval'],
  ['boleto_days', 'Vencimento do boleto (dias)', 'int'],
  ['max_active_reservations', 'Reservas ativas por pessoa', 'int'],
  ['max_items_per_order', 'Peças por pedido', 'int'],
  ['max_cart_items', 'Peças no carrinho', 'int'],
  ['max_waitlist', 'Tamanho máximo da fila', 'int'],
  ['cooldown_expirations', 'Expirações até bloquear (em 24 h)', 'int'],
];

/**
 * Painel de reservas: quem está segurando o quê, filas, o que precisa de
 * gente olhando (estornos, pagamento depois de expirar, tarefas com falha) e
 * os prazos/limites. Toda ação passa por RPC de admin, com motivo e evento.
 */
export default function Reservations() {
  const [data, setData] = useState(null);
  const [toCancel, setToCancel] = useState(null);
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState('');
  const [settings, setSettings] = useState({});

  const load = useCallback(async () => {
    const [r, w, o, ob, st] = await Promise.all([
      supabase.from('reservations')
        .select('id, product_id, order_id, phase, expires_at, products(name), profiles(name)')
        .eq('status', 'active').order('expires_at'),
      supabase.from('waitlist')
        .select('id, product_id, joined_at, products(name), profiles(name)')
        .eq('status', 'waiting').order('joined_at'),
      supabase.from('orders')
        .select('id, kind, status, amount, payment_method, provider_payment_id, updated_at')
        .in('status', ['refund_pending', 'paid_after_expiry']).order('updated_at', { ascending: false }),
      supabase.from('outbox').select('id, kind, payload, attempts, last_error, created_at')
        .eq('status', 'failed').order('id', { ascending: false }),
      supabase.from('shop_settings').select('*').maybeSingle(),
    ]);
    const err = [r, w, o, ob, st].find((x) => x.error)?.error;
    if (err) { toast(friendlyError(err)); return; }
    setData({ reservations: r.data, waitlist: w.data, attention: o.data, failed: ob.data });
    setSettings(Object.fromEntries(SETTINGS.map(([k, , t]) => [k, t === 'interval' ? intervalToMinutes(st.data?.[k]) : st.data?.[k]])));
  }, []);

  useEffect(() => { load(); }, [load]);

  const act = async (key, fn, ok) => {
    setBusy(key);
    const { error } = await fn();
    setBusy('');
    if (error) { toast(friendlyError(error)); return false; }
    toast(ok);
    await load();
    return true;
  };

  const saveSettings = (e) => {
    e.preventDefault();
    const p = Object.fromEntries(SETTINGS.map(([k, , t]) => [k, t === 'interval' ? `${Number(settings[k])} minutes` : Number(settings[k])]));
    act('settings', () => supabase.rpc('admin_update_settings', { p }), 'Configurações salvas.');
  };

  if (!data) return <Screen title="Reservas e filas" back wide><Empty>Carregando…</Empty></Screen>;

  // Fila agrupada por peça, na ordem de chegada.
  const queues = Object.values(data.waitlist.reduce((acc, w) => {
    (acc[w.product_id] ??= { product: w.products?.name, rows: [] }).rows.push(w);
    return acc;
  }, {}));

  return (
    <Screen title="Reservas e filas" back wide>
      {(data.attention.length > 0 || data.failed.length > 0) && (
        <Rise i={0}>
          <div className="card">
            <h2 className="t-subtitle cluster"><AlertTriangle size={20} aria-hidden="true" /> Precisa de atenção</h2>
            {data.attention.map((o) => (
              <div key={o.id} className="item hist">
                <span className="item__body">
                  <strong>{ORDER_STATUS_LABEL[o.status]} · {money(Number(o.amount))}</strong>
                  <span className="t-muted t-sm">
                    {o.status === 'refund_pending'
                      ? 'Pagou depois de expirar e a peça já era de outra pessoa: o estorno está na fila de tarefas.'
                      : 'Pagamento chegou depois do prazo.'}
                    {o.provider_payment_id && ` Pagamento ${o.provider_payment_id}.`} {dateBR(o.updated_at)}
                  </span>
                </span>
              </div>
            ))}
            {data.failed.map((t) => (
              <div key={t.id} className="item hist">
                <span className="item__body">
                  <strong>Tarefa com falha: {t.kind === 'mp_refund' ? 'estorno' : t.kind === 'mp_cancel_payment' ? 'cancelar cobrança' : t.kind}</strong>
                  <span className="t-muted t-sm">
                    {t.payload?.payment_id && `Pagamento ${t.payload.payment_id} · `}{t.attempts} tentativas · {t.last_error}
                  </span>
                </span>
                <Button className="btn--auto" variant="outline" loading={busy === `retry${t.id}`}
                  icon={<RotateCcw size={16} aria-hidden="true" />}
                  onClick={() => act(`retry${t.id}`, () => supabase.rpc('admin_retry_outbox', { p_id: t.id }), 'Vai tentar de novo em até 1 minuto.')}>
                  Tentar de novo
                </Button>
              </div>
            ))}
          </div>
        </Rise>
      )}

      <Rise i={1}>
        <div className="card">
          <h2 className="t-subtitle cluster"><Clock size={20} aria-hidden="true" /> Reservas ativas ({data.reservations.length})</h2>
          {data.reservations.length ? data.reservations.map((r) => (
            <div key={r.id} className="item hist">
              <span className="item__body">
                <Link to={`/produto/${r.product_id}`}><strong>{r.products?.name ?? 'Peça'}</strong></Link>
                <span className="t-muted t-sm">
                  {r.profiles?.name ?? '—'} · {PHASE[r.phase]}
                  {r.expires_at && !String(r.expires_at).startsWith('infinity')
                    ? <> · expira em <Countdown until={r.expires_at} /></>
                    : ' · sem prazo (Pix manual)'}
                </span>
              </span>
              <span className="cluster">
                <Button className="btn--auto" variant="outline" loading={busy === `ext${r.id}`} icon={<Plus size={16} aria-hidden="true" />}
                  onClick={() => act(`ext${r.id}`, () => supabase.rpc('admin_extend_reservation', {
                    p_reservation: r.id, p_minutes: 30, p_reason: 'estendida pelo painel',
                  }), 'Reserva estendida em 30 min.')}>
                  30 min
                </Button>
                <Button className="btn--auto" variant="ghost" icon={<X size={16} aria-hidden="true" />}
                  onClick={() => { setReason(''); setToCancel(r); }}>
                  Cancelar
                </Button>
              </span>
            </div>
          )) : <p className="t-muted">Nenhuma peça reservada agora.</p>}
        </div>
      </Rise>

      <Rise i={2}>
        <div className="card">
          <h2 className="t-subtitle cluster"><Users size={20} aria-hidden="true" /> Filas ({queues.length})</h2>
          {queues.length ? queues.map((q) => (
            <div key={q.rows[0].product_id} className="hist">
              <p><strong>{q.product}</strong> · {q.rows.length} na fila</p>
              {q.rows.map((w, i) => (
                <div key={w.id} className="item">
                  <span className="item__body t-sm">{i + 1}º · {w.profiles?.name ?? '—'} · desde {dateBR(w.joined_at)}</span>
                  <Button className="btn--auto" variant="ghost" loading={busy === `wl${w.id}`}
                    onClick={() => act(`wl${w.id}`, () => supabase.rpc('admin_remove_from_waitlist', {
                      p_waitlist: w.id, p_reason: 'removido pelo painel',
                    }), 'Removido da fila.')}>
                    Remover
                  </Button>
                </div>
              ))}
            </div>
          )) : <p className="t-muted">Ninguém esperando peça agora.</p>}
        </div>
      </Rise>

      <Rise i={3}>
        <form className="card" onSubmit={saveSettings}>
          <h2 className="t-subtitle cluster"><Settings size={20} aria-hidden="true" /> Prazos e limites</h2>
          <div className="row-2">
            {SETTINGS.map(([k, label]) => (
              <Field key={k} label={label} type="number" inputMode="numeric" min="1" value={settings[k] ?? ''}
                onChange={(e) => setSettings((s) => ({ ...s, [k]: e.target.value }))} />
            ))}
          </div>
          <Button type="submit" loading={busy === 'settings'}>Salvar configurações</Button>
        </form>
      </Rise>

      <Sheet open={!!toCancel} onClose={() => setToCancel(null)} title="Cancelar esta reserva?">
        <p className="t-muted mb-4">
          {toCancel?.order_id
            ? 'O pedido é cancelado e a peça vai para o próximo da fila (ou volta à vitrine).'
            : 'A peça vai para o próximo da fila (ou volta à vitrine).'}
          {' '}A pessoa é avisada.
        </p>
        <Field label="Motivo *" value={reason} onChange={(e) => setReason(e.target.value)} placeholder="Ex.: pediu para cancelar" />
        <Button variant="danger" disabled={!reason.trim()} loading={busy === 'cancel'}
          onClick={async () => {
            if (await act('cancel', () => supabase.rpc('admin_cancel_reservation', { p_reservation: toCancel.id, p_reason: reason }), 'Reserva cancelada.')) setToCancel(null);
          }}>
          Cancelar reserva
        </Button>
        <Button variant="ghost" onClick={() => setToCancel(null)}>Voltar</Button>
      </Sheet>
    </Screen>
  );
}
