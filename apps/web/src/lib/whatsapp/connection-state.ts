// Máquina de estados da conexão com a Z-API.
//
//   pending_qr ──connected──▶ connected ──disconnected──▶ disconnected
//       ▲                        │                              │
//       │                    auth_failed                        │
//       │                        ▼                              │
//       └──────reconnect────── error ◀────────auth_failed───────┘
//
// "reconnect" (salvar credenciais ou pedir novo QR) leva qualquer estado de volta a pending_qr.

import type { WhatsappStatus } from "@avalia/shared";

export type ConnectionEvent =
  | { type: "reconnect" }
  | { type: "connected"; phone?: string | null }
  | { type: "disconnected"; error?: string | null }
  | { type: "auth_failed"; error: string }
  | { type: "check_failed"; error: string };

export type ConnectionState = { status: WhatsappStatus; lastError: string | null };

export function nextConnectionState(current: ConnectionState, event: ConnectionEvent): ConnectionState {
  switch (event.type) {
    case "reconnect":
      return { status: "pending_qr", lastError: null };
    case "connected":
      return { status: "connected", lastError: null };
    case "disconnected":
      // Desconexão antes de ler o QR não é erro: continua aguardando a leitura.
      if (current.status === "pending_qr") return current;
      return { status: "disconnected", lastError: event.error ?? "WhatsApp desconectado." };
    case "auth_failed":
      return { status: "error", lastError: event.error };
    case "check_failed":
      // Falha de rede ao consultar a Z-API não muda o estado; só registra o motivo.
      return { status: current.status, lastError: event.error };
  }
}

export const CONNECTION_LABELS: Record<WhatsappStatus, string> = {
  pending_qr: "Aguardando leitura do QR code",
  connected: "Conectado",
  disconnected: "Desconectado",
  error: "Erro na conexão",
  banned: "Número bloqueado pelo WhatsApp",
};
