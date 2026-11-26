/**
 * mp-pix — cria o pedido (ou a doação) e a cobrança Pix no Mercado Pago.
 *
 * Chamada pelo app com o token de quem está logado:
 *   { kind: 'purchase', productIds: string[] }
 *   { kind: 'donation', amount: number, anonymous?: boolean }
 *
 * O pedido é criado pelas MESMAS RPCs de sempre (checkout/donate), com o token
 * do usuário — então reserva atômica, endereço obrigatório e auth.uid() valem
 * igualzinho. O valor cobrado é lido do banco, nunca do corpo da requisição.
 *
 * Secrets: MP_ACCESS_TOKEN (obrigatório).
 * SUPABASE_URL, SUPABASE_ANON_KEY e SUPABASE_SERVICE_ROLE_KEY o Supabase injeta.
 */
import { MP_API, expirationDate, providerTtlSeconds, toReference } from '../_shared/mercadopago.ts';
import { cors, criaPedido, json } from '../_shared/pedido.ts';

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return json({ error: 'Método não permitido' }, 405);

  const token = Deno.env.get('MP_ACCESS_TOKEN');
  if (!token) return json({ error: 'Pagamento por Pix ainda não configurado.' }, 503);

  const pedido = await criaPedido(req, 'Pix');
  if (pedido instanceof Response) return pedido;
  const { kind, ref, amount, email, url, desfaz, vincula, detalhes, ttls } = pedido;

  const reference = toReference(kind, ref);
  const res = await fetch(`${MP_API}/v1/payments`, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
      'X-Idempotency-Key': reference, // repetir a chamada não cobra duas vezes
    },
    body: JSON.stringify({
      transaction_amount: Number(amount.toFixed(2)),
      payment_method_id: 'pix',
      description: kind === 'sale' ? 'Bazar do Renascer — compra' : 'Bazar do Renascer — doação',
      external_reference: reference,
      notification_url: `${url}/functions/v1/mp-webhook`,
      // Prazo da configuração menos a margem: o Pix vence antes do pedido.
      date_of_expiration: expirationDate(providerTtlSeconds(ttls.pix, ttls.margin) / 60),
      payer: { email },
    }),
  });
  const payment = await res.json().catch(() => null);
  const pix = payment?.point_of_interaction?.transaction_data;

  if (!res.ok || !pix?.qr_code) {
    console.error('Mercado Pago recusou a cobrança', res.status, JSON.stringify(payment));
    await desfaz();
    return json({ error: 'Não foi possível gerar o Pix agora. Tente de novo em instantes.' }, 502);
  }

  // Sem o vínculo, o pedido não teria como expirar sozinho. Como o QR ainda
  // não foi mostrado, ninguém consegue pagar este Pix: é seguro desfazer.
  if (!(await vincula(String(payment.id)))) {
    await desfaz();
    return json({ error: 'Não foi possível gerar o Pix agora. Tente de novo em instantes.' }, 500);
  }
  await detalhes({ pixCode: pix.qr_code }); // para reabrir o mesmo Pix de qualquer aparelho

  return json({
    id: ref,
    amount,
    code: pix.qr_code,
    qrBase64: pix.qr_code_base64,
    ticketUrl: pix.ticket_url ?? null,
    expiresAt: payment.date_of_expiration ?? null,
  });
});
