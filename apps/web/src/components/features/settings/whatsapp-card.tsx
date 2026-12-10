"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useFormState } from "react-dom";
import type { WhatsappStatus } from "@avalia/shared";
import { saveWhatsappCredentials } from "@/app/(app)/configuracoes/actions";
import { Field } from "@/components/forms/field";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { CONNECTION_LABELS } from "@/lib/whatsapp/connection-state";
import { cn } from "@/lib/utils";
import type { FormState } from "@/lib/validation";

type View = { status: WhatsappStatus | null; lastError: string | null; phone: string | null; qr?: string | null };

const POLL_MS = 3_000;
const QR_REFRESH_MS = 25_000;
const GIVE_UP_MS = 3 * 60_000;

const STATUS_STYLES: Record<WhatsappStatus, string> = {
  connected: "bg-primary/10 text-primary",
  pending_qr: "bg-amber-100 text-amber-900",
  disconnected: "bg-muted text-foreground",
  error: "bg-destructive/10 text-destructive",
  banned: "bg-destructive/10 text-destructive",
};

export function WhatsappCard({ initial, instanceId }: { initial: View; instanceId: string }) {
  const [view, setView] = useState<View>(initial);
  const [busy, setBusy] = useState(false);
  const [requestError, setRequestError] = useState<string | null>(null);
  const [formState, formAction] = useFormState<FormState, FormData>(saveWhatsappCredentials, {});
  const startedAt = useRef<number>(0);
  const fe = formState.fieldErrors ?? {};

  const connect = useCallback(async () => {
    setBusy(true);
    setRequestError(null);
    try {
      const res = await fetch("/api/whatsapp/connect", { method: "POST" });
      const data = (await res.json()) as View & { error?: { message: string } };
      if (!res.ok) {
        setRequestError(data.error?.message ?? "Não foi possível conectar.");
        return;
      }
      setView(data);
      if (data.status === "pending_qr") startedAt.current = Date.now();
    } catch {
      setRequestError("Sem conexão com o servidor. Tente de novo.");
    } finally {
      setBusy(false);
    }
  }, []);

  // Enquanto o QR está na tela: consulta o status e renova o QR antes de expirar.
  useEffect(() => {
    if (view.status !== "pending_qr" || !view.qr) return;
    const poll = setInterval(async () => {
      if (Date.now() - startedAt.current > GIVE_UP_MS) {
        setView((v) => ({ ...v, qr: null }));
        return;
      }
      try {
        const res = await fetch("/api/whatsapp/status", { cache: "no-store" });
        if (res.ok) {
          const data = (await res.json()) as View;
          setView((v) => ({ ...data, qr: data.status === "pending_qr" ? v.qr : null }));
        }
      } catch {
        // tenta de novo no próximo ciclo
      }
    }, POLL_MS);
    const refresh = setInterval(() => void connect(), QR_REFRESH_MS);
    return () => {
      clearInterval(poll);
      clearInterval(refresh);
    };
  }, [view.status, view.qr, connect]);

  const hasCredentials = view.status !== null || formState.success !== undefined;
  const connectLabel = view.status === "connected" ? "Verificar conexão" : view.status === "pending_qr" ? "Gerar QR code" : "Reconectar";

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center gap-3">
        <span className={cn("rounded-full px-3 py-1 text-sm font-medium", view.status ? STATUS_STYLES[view.status] : "bg-muted")}>
          {view.status ? CONNECTION_LABELS[view.status] : "Não configurado"}
        </span>
        {view.status === "connected" && view.phone ? <span className="text-sm text-muted-foreground">{view.phone}</span> : null}
      </div>

      {view.lastError && view.status !== "connected" ? <Alert variant="destructive">{view.lastError}</Alert> : null}
      {requestError ? <Alert variant="destructive">{requestError}</Alert> : null}

      {view.qr && view.status === "pending_qr" ? (
        <div className="space-y-3 rounded-md border p-4 text-center">
          {/* eslint-disable-next-line @next/next/no-img-element -- data URI gerado pela Z-API */}
          <img src={view.qr} alt="QR code para conectar o WhatsApp" className="mx-auto h-64 w-64" />
          <ol className="space-y-1 text-left text-sm text-muted-foreground">
            <li>1. Abra o WhatsApp do negócio no celular.</li>
            <li>2. Toque em Aparelhos conectados → Conectar aparelho.</li>
            <li>3. Aponte a câmera para este QR code.</li>
          </ol>
        </div>
      ) : null}

      {hasCredentials ? (
        <Button type="button" onClick={() => void connect()} disabled={busy} className="w-full sm:w-auto">
          {busy ? "Consultando a Z-API..." : connectLabel}
        </Button>
      ) : null}

      <details className="rounded-md border p-4" open={!hasCredentials || view.status === "error"}>
        <summary className="cursor-pointer text-sm font-medium">Credenciais da Z-API</summary>
        <form action={formAction} className="mt-4 space-y-4" noValidate>
          {formState.error ? <Alert variant="destructive">{formState.error}</Alert> : null}
          {formState.success ? <Alert variant="success">{formState.success}</Alert> : null}
          <Field id="instanceId" label="ID da instância" error={fe.instanceId}>
            <Input id="instanceId" name="instanceId" defaultValue={instanceId} autoComplete="off" spellCheck={false} />
          </Field>
          <Field id="token" label="Token da instância" error={fe.token} hint="Fica guardado de forma criptografada.">
            <Input id="token" name="token" type="password" autoComplete="off" spellCheck={false} />
          </Field>
          <SubmitButton variant="outline">Salvar credenciais</SubmitButton>
        </form>
      </details>
    </div>
  );
}
