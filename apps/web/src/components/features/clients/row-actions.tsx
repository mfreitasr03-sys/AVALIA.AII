"use client";

import { useState, useTransition } from "react";
import { cancelMessage, deleteCustomer, sendNow } from "@/app/(app)/clientes/actions";
import { Button } from "@/components/ui/button";

type Props = {
  messageId: string;
  customerId: string;
  customerName: string;
  canSend: boolean;
  canCancel: boolean;
  /** Envio incerto: reenvio só depois de confirmação explícita. */
  uncertain?: boolean;
};

export const UNCERTAIN_RESEND_WARNING =
  "Esta mensagem pode já ter sido entregue. Confira no WhatsApp do negócio antes; reenviar pode duplicar.";

export function RowActions({ messageId, customerId, customerName, canSend, canCancel, uncertain = false }: Props) {
  const [pending, startTransition] = useTransition();
  const [confirming, setConfirming] = useState(false);
  const [feedback, setFeedback] = useState<{ tone: "ok" | "error"; text: string } | null>(null);

  function run(fn: () => Promise<{ error?: string; success?: string }>) {
    setFeedback(null);
    startTransition(async () => {
      const result = await fn();
      if (result.error) setFeedback({ tone: "error", text: result.error });
      else if (result.success) setFeedback({ tone: "ok", text: result.success });
    });
  }

  return (
    <div className="space-y-1">
      {uncertain && confirming ? (
        <div role="alertdialog" aria-label="Confirmar reenvio" className="space-y-2 rounded-md border border-amber-300 bg-amber-50 p-2 text-xs text-amber-900">
          <p>{UNCERTAIN_RESEND_WARNING}</p>
          <div className="flex gap-2">
            <Button
              size="sm"
              variant="destructive"
              disabled={pending}
              onClick={() => {
                setConfirming(false);
                run(() => sendNow(messageId, true));
              }}
            >
              Confirmar reenvio
            </Button>
            <Button size="sm" variant="ghost" disabled={pending} onClick={() => setConfirming(false)}>
              Voltar
            </Button>
          </div>
        </div>
      ) : null}
      <div className="flex flex-wrap gap-2">
        {uncertain && !confirming ? (
          <Button size="sm" variant="outline" disabled={pending} onClick={() => setConfirming(true)}>
            Reenviar mesmo assim
          </Button>
        ) : null}
        {canSend ? (
          <Button size="sm" variant="outline" disabled={pending} onClick={() => run(() => sendNow(messageId))}>
            Disparar agora
          </Button>
        ) : null}
        {canCancel ? (
          <Button size="sm" variant="ghost" disabled={pending} onClick={() => run(() => cancelMessage(messageId))}>
            Cancelar envio
          </Button>
        ) : null}
        <Button
          size="sm"
          variant="ghost"
          className="text-destructive"
          disabled={pending}
          onClick={() => {
            if (window.confirm(`Excluir todos os dados de ${customerName}? Isso não pode ser desfeito.`)) {
              run(() => deleteCustomer(customerId));
            }
          }}
        >
          Excluir dados
        </Button>
      </div>
      {feedback ? (
        <p role="status" className={feedback.tone === "error" ? "text-xs text-destructive" : "text-xs text-primary"}>
          {feedback.text}
        </p>
      ) : null}
    </div>
  );
}
