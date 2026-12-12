import type { Metadata } from "next";
import { AddAppointmentForm } from "@/components/features/clients/add-appointment-form";
import { CsvImport } from "@/components/features/clients/csv-import";
import { RowActions } from "@/components/features/clients/row-actions";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { requireReadyBusiness } from "@/lib/business";
import {
  CANCELABLE_STATUSES,
  MANUAL_SEND_STATUSES,
  UNCERTAIN_STATUSES,
  messageStatusLabel,
  type StatusTone,
} from "@/lib/message-status";
import { createClient } from "@/lib/supabase/server";
import { cn } from "@/lib/utils";

export const metadata: Metadata = { title: "Clientes" };

const TONE: Record<StatusTone, string> = {
  neutral: "bg-muted text-muted-foreground",
  success: "bg-primary/10 text-primary",
  warning: "bg-amber-100 text-amber-900",
  danger: "bg-destructive/10 text-destructive",
  info: "bg-sky-100 text-sky-900",
};

function maskPhone(e164: string): string {
  const digits = e164.replace(/\D/g, "").slice(2);
  return digits.length >= 10 ? `(${digits.slice(0, 2)}) ${digits.slice(2, 3)}••••-${digits.slice(-4)}` : e164;
}

export default async function ClientsPage() {
  const { business } = await requireReadyBusiness();
  const supabase = createClient();
  const { data: rows, error } = await supabase
    .from("messages")
    .select(
      "id, status, scheduled_for, sent_at, delivered_at, read_at, first_clicked_at, failed_reason, customer_id, customers(name, phone_e164), appointments(served_at)",
    )
    .eq("is_test", false)
    .order("created_at", { ascending: false })
    .limit(100);
  if (error) throw new Error(`Falha ao listar atendimentos: ${error.message}`);

  const fmt = new Intl.DateTimeFormat("pt-BR", { timeZone: business.timezone, dateStyle: "short", timeStyle: "short" });
  const nowLocal = new Intl.DateTimeFormat("sv-SE", {
    timeZone: business.timezone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
  })
    .format(new Date())
    .replace(" ", "T");

  return (
    <div className="space-y-6">
      <h1 className="text-2xl font-semibold">Clientes</h1>

      <div className="grid gap-6 lg:grid-cols-2">
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Registrar atendimento</CardTitle>
            <CardDescription>O pedido de avaliação sai sozinho depois do tempo configurado.</CardDescription>
          </CardHeader>
          <CardContent>
            <AddAppointmentForm nowLocal={nowLocal} />
          </CardContent>
        </Card>
        <Card>
          <CardHeader>
            <CardTitle className="text-lg">Importar planilha (CSV)</CardTitle>
            <CardDescription>Vários atendimentos de uma vez.</CardDescription>
          </CardHeader>
          <CardContent>
            <CsvImport />
          </CardContent>
        </Card>
      </div>

      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Últimos atendimentos</CardTitle>
        </CardHeader>
        <CardContent>
          {!rows?.length ? (
            <p className="py-6 text-center text-sm text-muted-foreground">Nenhum atendimento registrado ainda.</p>
          ) : (
            <ul className="divide-y">
              {rows.map((row) => {
                const customer = row.customers;
                const status = messageStatusLabel(row);
                const when = row.sent_at
                  ? `Enviado em ${fmt.format(new Date(row.sent_at))}`
                  : row.status === "scheduled"
                    ? `Previsto para ${fmt.format(new Date(row.scheduled_for))}`
                    : null;
                return (
                  <li key={row.id} className="flex flex-col gap-3 py-4 sm:flex-row sm:items-start sm:justify-between">
                    <div className="space-y-1">
                      <p className="font-medium">{customer?.name ?? "Cliente excluído"}</p>
                      <p className="text-sm text-muted-foreground">
                        {customer ? maskPhone(customer.phone_e164) : ""}
                        {row.appointments ? ` · atendido em ${fmt.format(new Date(row.appointments.served_at))}` : ""}
                      </p>
                      <div className="flex flex-wrap items-center gap-2">
                        <span className={cn("rounded-full px-2.5 py-0.5 text-xs font-medium", TONE[status.tone])}>{status.label}</span>
                        {when ? <span className="text-xs text-muted-foreground">{when}</span> : null}
                      </div>
                      {row.failed_reason && row.status !== "sent" ? (
                        <p className="text-xs text-muted-foreground">{row.failed_reason}</p>
                      ) : null}
                    </div>
                    <RowActions
                      messageId={row.id}
                      customerId={row.customer_id ?? ""}
                      customerName={customer?.name ?? "este cliente"}
                      canSend={MANUAL_SEND_STATUSES.includes(row.status)}
                      canCancel={CANCELABLE_STATUSES.includes(row.status)}
                      uncertain={UNCERTAIN_STATUSES.includes(row.status)}
                    />
                  </li>
                );
              })}
            </ul>
          )}
        </CardContent>
      </Card>
    </div>
  );
}
