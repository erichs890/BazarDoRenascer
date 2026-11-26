/**
 * mp-outbox — executa os efeitos externos que o banco enfileirou na outbox.
 *
 * O banco nunca chama o Mercado Pago de dentro de uma transação (se ela
 * desfizer, a chamada já foi). Ele grava a tarefa na tabela outbox, na mesma
 * transação da mudança de estado, e este worker executa depois, com
 * retentativa e backoff (30 s · 2 min · 10 min · 1 h · 6 h; depois falha e
 * aparece para o admin).
 *
 * Tarefas:
 *   mp_refund          estorno total   POST /v1/payments/{id}/refunds
 *   mp_cancel_payment  cancela cobrança pendente (Pix/boleto) PUT /v1/payments/{id}
 *   mp_reconcile       relê o pagamento e aplica no banco (como o webhook)
 *   notify             aviso já está em notifications; nada a fazer por fora
 *
 * Chamado pelo pg_cron a cada minuto (database/040-outbox-cron.sql), SEM JWT:
 * a autenticação é o header x-outbox-secret, igual ao secret OUTBOX_SECRET.
 *
 * Secrets: MP_ACCESS_TOKEN, OUTBOX_SECRET.
 */
import { createClient } from 'jsr:@supabase/supabase-js@2';
import { MP_API, safeEqual } from '../_shared/mercadopago.ts';
import { aplicaPagamento } from '../_shared/processa.ts';

const LOTE = 20;
const text = (body: string, status = 200) => new Response(body, { status });

type Tarefa = { id: number; kind: string; dedupe_key: string | null; payload: Record<string, unknown>; attempts: number };

Deno.serve(async (req) => {
  if (req.method !== 'POST') return text('Método não permitido', 405);

  const secret = Deno.env.get('OUTBOX_SECRET');
  const token = Deno.env.get('MP_ACCESS_TOKEN');
  if (!secret || !token) return text('não configurado', 503);
  if (!safeEqual(req.headers.get('x-outbox-secret') ?? '', secret)) return text('não autorizado', 401);

  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);
  const { data: tarefas, error } = await admin.rpc('outbox_claim', { p_max: LOTE });
  if (error) return text(`outbox_claim: ${error.message}`, 500);

  const mp = (path: string, init: RequestInit = {}) => fetch(`${MP_API}${path}`, {
    ...init,
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json', ...(init.headers ?? {}) },
  });

  let feitas = 0;
  for (const t of (tarefas ?? []) as Tarefa[]) {
    let erro: string | null = null;
    try {
      const paymentId = encodeURIComponent(String(t.payload.payment_id ?? ''));
      if (t.kind === 'mp_refund') {
        const res = await mp(`/v1/payments/${paymentId}/refunds`, {
          method: 'POST',
          headers: { 'X-Idempotency-Key': t.dedupe_key ?? `outbox:${t.id}` }, // nunca estorna duas vezes
          body: '{}',                                                       // corpo vazio = estorno total
        });
        // "Já estornado" conta como feito (o webhook refunded atualiza o pedido).
        // Qualquer outro erro volta para a fila e, no fim, aparece para o admin.
        const body = await res.json().catch(() => ({}));
        if (!res.ok && !/already/i.test(JSON.stringify(body))) erro = `HTTP ${res.status} ${JSON.stringify(body)}`;
      } else if (t.kind === 'mp_cancel_payment') {
        const res = await mp(`/v1/payments/${paymentId}`, { method: 'PUT', body: JSON.stringify({ status: 'cancelled' }) });
        // Já pago/cancelado/expirado não pode ser cancelado: nada a fazer, o webhook resolve.
        if (!res.ok && ![400, 404].includes(res.status)) erro = `HTTP ${res.status} ${await res.text()}`;
      } else if (t.kind === 'mp_reconcile') {
        const res = await mp(`/v1/payments/${paymentId}`);
        if (res.ok) await aplicaPagamento(admin, await res.json());
        else if (res.status !== 404) erro = `HTTP ${res.status}`;
      }
      // notify: só no app por enquanto (D5) — já foi gravado em notifications.
    } catch (e) {
      erro = (e as Error).message;
    }

    if (erro) console.error(`outbox ${t.id} (${t.kind}) tentativa ${t.attempts}:`, erro);
    const { error: doneError } = await admin.rpc('outbox_done', { p_id: t.id, p_ok: !erro, p_error: erro });
    if (doneError) console.error('outbox_done falhou', t.id, doneError.message);
    if (!erro) feitas++;
  }

  return text(`${feitas}/${(tarefas ?? []).length} tarefas`);
});
