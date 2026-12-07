"use client";

import { useState, useTransition } from "react";
import { deleteAccount } from "@/app/(app)/configuracoes/actions";
import { Button } from "@/components/ui/button";

export const DELETE_ACCOUNT_WARNING =
  "Excluir a conta encerra o acesso aos dados agora. Em até 30 dias, os dados pessoais (clientes, atendimentos, mensagens e cliques) são apagados de forma definitiva. Registros financeiros são mantidos pelo prazo exigido por lei, e telefones que pediram descadastro continuam bloqueados. Isso não pode ser desfeito.";

/** Exclusão de conta em dois passos (mesmo padrão de confirmação de RowActions). */
export function DeleteAccountCard() {
  const [pending, startTransition] = useTransition();
  const [confirming, setConfirming] = useState(false);
  const [feedback, setFeedback] = useState<{ tone: "ok" | "error"; text: string } | null>(null);
  const [done, setDone] = useState(false);

  function confirm() {
    setConfirming(false);
    setFeedback(null);
    startTransition(async () => {
      const result = await deleteAccount();
      if (result.error) setFeedback({ tone: "error", text: result.error });
      else if (result.success) {
        setDone(true);
        setFeedback({ tone: "ok", text: result.success });
      }
    });
  }

  return (
    <div className="space-y-3">
      <p className="text-sm text-muted-foreground">
        Encerrar a conta e agendar a exclusão definitiva dos dados (em até 30 dias).
      </p>
      {confirming ? (
        <div
          role="alertdialog"
          aria-label="Confirmar exclusão da conta"
          className="space-y-2 rounded-md border border-red-300 bg-red-50 p-3 text-sm text-red-900"
        >
          <p>{DELETE_ACCOUNT_WARNING}</p>
          <div className="flex gap-2">
            <Button size="sm" variant="destructive" disabled={pending} onClick={confirm}>
              Confirmar exclusão
            </Button>
            <Button size="sm" variant="ghost" disabled={pending} onClick={() => setConfirming(false)}>
              Voltar
            </Button>
          </div>
        </div>
      ) : (
        <Button variant="destructive" disabled={pending || done} onClick={() => setConfirming(true)}>
          Excluir conta
        </Button>
      )}
      {feedback ? (
        <p role="status" className={feedback.tone === "error" ? "text-sm text-destructive" : "text-sm text-primary"}>
          {feedback.text}
        </p>
      ) : null}
    </div>
  );
}
