/**
 * Aplica no banco o estado de um pagamento LIDO DA API do Mercado Pago.
 * Usado pelo webhook e pelo worker (mp-outbox, tarefa mp_reconcile): a regra
 * de "o que fazer com cada status" mora só aqui.
 *
 * Devolve o resultado do banco (ok, already, paid_after_cancel...). Lança erro
 * só quando vale a pena tentar de novo (falha ao gravar).
 */
import type { SupabaseClient } from 'jsr:@supabase/supabase-js@2';
import { cardInReview, holdUntil, mapStatus, parseReference, refundStatus } from './mercadopago.ts';

// deno-lint-ignore no-explicit-any
export type MpPayment = any;

/** Resultados que pedem gente olhando — aparecem como ATENÇÃO nos logs. */
export const ATENCAO = ['paid_after_cancel', 'amount_mismatch', 'ref_mismatch'];

export async function aplicaPagamento(admin: SupabaseClient, payment: MpPayment): Promise<string> {
  const target = parseReference(payment.external_reference);
  if (!target) return 'não é do bazar';
  const base = { p_kind: target.kind, p_ref: target.id };

  // Estorno / chargeback de pagamento já aprovado.
  const refund = refundStatus(payment.status);
  if (refund) {
    const { data, error } = await admin.rpc('gateway_refund', {
      ...base, p_provider_ref: String(payment.id), p_status: refund,
    });
    if (error) throw new Error(`gateway_refund: ${error.message}`);
    return data;
  }

  const status = mapStatus(payment.status);
  if (!status) {
    // Em andamento. Cartão em análise (transparente ou Checkout Pro) vira
    // "em análise" com prazo; boleto/Pix gerado no Checkout Pro estende o
    // prazo do pedido. Pix transparente aguardando não muda nada.
    const until = holdUntil(payment);
    const rpc = cardInReview(payment) ? 'gateway_review' : 'gateway_hold';
    const { error } = await admin.rpc(rpc, { ...base, p_until: until });
    if (error) throw new Error(`${rpc}: ${error.message}`);
    return `em andamento: ${payment.status}`;
  }

  const { data, error } = await admin.rpc('gateway_settle', {
    ...base,
    p_provider_ref: String(payment.id),
    p_status: status,
    p_amount: payment.transaction_amount,
  });
  if (error) throw new Error(`gateway_settle: ${error.message}`);
  if (ATENCAO.includes(data)) {
    console.error(`ATENÇÃO ${data}: pagamento ${payment.id} (${payment.status}, R$ ${payment.transaction_amount}) → ${target.kind} ${target.id}`);
  }
  return data;
}
