"use client";

import { useState, useTransition } from "react";
import { cancelMessage, deleteCustomer, sendNow } from "@/app/(app)/clientes/actions";
import { Button } from "@/components/ui/button";

type Props = { messageId: string; customerId: string; customerName: string; canSend: boolean; canCancel: boolean };

export function RowActions({ messageId, customerId, customerName, canSend, canCancel }: Props) {
  const [pending, startTransition] = useTransition();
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
      <div className="flex flex-wrap gap-2">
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
