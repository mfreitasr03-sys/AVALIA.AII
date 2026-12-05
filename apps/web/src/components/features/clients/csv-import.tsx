"use client";

import { useState, useTransition } from "react";
import { useFormState } from "react-dom";
import { importCsv, previewCsv, type CsvPreviewResult } from "@/app/(app)/clientes/actions";
import { SubmitButton } from "@/components/forms/submit-button";
import { Alert } from "@/components/ui/alert";
import { CSV_MAX_BYTES, CSV_TEMPLATE } from "@/lib/csv-constants";
import type { FormState } from "@/lib/validation";

export function CsvImport() {
  const [text, setText] = useState("");
  const [filename, setFilename] = useState("");
  const [preview, setPreview] = useState<CsvPreviewResult | null>(null);
  const [localError, setLocalError] = useState<string | null>(null);
  const [pending, startTransition] = useTransition();
  const [state, action] = useFormState<FormState, FormData>(importCsv, {});

  async function onFile(file: File | undefined) {
    setPreview(null);
    setLocalError(null);
    if (!file) return;
    if (file.size > CSV_MAX_BYTES) {
      setLocalError("Arquivo maior que 1 MB.");
      return;
    }
    const content = await file.text();
    setText(content);
    setFilename(file.name);
    startTransition(async () => setPreview(await previewCsv(content)));
  }

  const templateHref = `data:text/csv;charset=utf-8,${encodeURIComponent(CSV_TEMPLATE)}`;

  if (state.success) {
    return <Alert variant="success">{state.success}</Alert>;
  }

  return (
    <div className="space-y-4">
      <p className="text-sm text-muted-foreground">
        Colunas: <code>nome,whatsapp,data_atendimento,hora_atendimento</code>. Até 500 linhas.{" "}
        <a href={templateHref} download="modelo-atendimentos.csv" className="font-medium text-primary underline-offset-4 hover:underline">
          Baixar modelo
        </a>
      </p>
      <input
        type="file"
        accept=".csv,text/csv"
        onChange={(e) => void onFile(e.target.files?.[0])}
        className="block w-full text-sm file:mr-3 file:rounded-md file:border file:border-input file:bg-background file:px-3 file:py-2"
      />
      {localError ? <Alert variant="destructive">{localError}</Alert> : null}
      {pending ? <p className="text-sm text-muted-foreground">Lendo o arquivo...</p> : null}

      {preview?.fatal ? <Alert variant="destructive">{preview.fatal}</Alert> : null}
      {preview && !preview.fatal ? (
        <div className="space-y-3">
          <ul className="space-y-1 text-sm">
            <li>
              <strong>{preview.rows.length}</strong> linhas válidas
              {preview.stale > 0 ? ` (${preview.stale} com mais de 72h não receberão o pedido)` : ""}
            </li>
            {preview.duplicates > 0 ? <li>{preview.duplicates} telefones repetidos ignorados</li> : null}
            {preview.errors.length > 0 ? <li>{preview.errors.length} linhas com erro</li> : null}
          </ul>
          {preview.errors.length > 0 ? (
            <details className="rounded-md border p-3 text-sm">
              <summary className="cursor-pointer">Ver erros</summary>
              <ul className="mt-2 space-y-1">
                {preview.errors.slice(0, 50).map((e) => (
                  <li key={e.line}>
                    Linha {e.line}: {e.reason}
                  </li>
                ))}
              </ul>
            </details>
          ) : null}

          {preview.rows.length > 0 ? (
            <form action={action} className="space-y-3">
              {state.error ? <Alert variant="destructive">{state.error}</Alert> : null}
              <input type="hidden" name="csv" value={text} />
              <input type="hidden" name="filename" value={filename} />
              <label className="flex items-start gap-3 text-sm">
                <input type="checkbox" name="declaration" className="mt-0.5 h-4 w-4 accent-primary" />
                <span>
                  Declaro que todos os clientes desta lista autorizaram receber mensagens deste estabelecimento pelo
                  WhatsApp.
                </span>
              </label>
              {state.fieldErrors?.declaration ? <p className="text-sm text-destructive">{state.fieldErrors.declaration}</p> : null}
              <SubmitButton pendingText="Importando...">Importar {preview.rows.length} atendimentos</SubmitButton>
            </form>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}
