// Tipos do banco usados pelo app web.
//
// Escrito à mão a partir de supabase/migrations, cobrindo só as tabelas que o app já usa.
// Quando o projeto Supabase existir, substitua por tipos gerados:
//   pnpm exec supabase gen types typescript --project-id <id> --schema public > apps/web/src/types/database.ts

import type {
  ConsentSource,
  CreditSource,
  LedgerEntryType,
  MessageStatus,
  PaymentKind,
  PaymentStatus,
  Plan,
  Segment,
  SubscriptionPlan,
  SubscriptionStatus,
  WhatsappStatus,
} from "@avalia/shared";

type Timestamp = string;

export type Database = {
  public: {
    Tables: {
      businesses: {
        Row: {
          id: string;
          owner_id: string;
          name: string;
          segment: Segment;
          city: string | null;
          state: string | null;
          phone_e164: string | null;
          owner_whatsapp_e164: string | null;
          google_place_id: string | null;
          google_place_name: string | null;
          google_address: string | null;
          review_url: string | null;
          delay_minutes: number;
          send_window_start: string;
          send_window_end: string;
          send_weekdays: number[];
          default_service_time: string;
          timezone: string;
          monthly_send_limit: number;
          onboarding_step: number;
          onboarding_completed_at: Timestamp | null;
          activated_at: Timestamp | null;
          terms_version: string | null;
          terms_accepted_at: Timestamp | null;
          created_at: Timestamp;
          deleted_at: Timestamp | null;
          /** E2/LGPD: purga da conta excluída concluída (linha anonimizada). */
          purged_at: Timestamp | null;
        };
        // Insert só pelo trigger de signup (handle_new_user); o app não insere negócios.
        Insert: never;
        Update: Partial<
          Pick<
            Database["public"]["Tables"]["businesses"]["Row"],
            | "name"
            | "segment"
            | "city"
            | "state"
            | "phone_e164"
            | "owner_whatsapp_e164"
            | "google_place_id"
            | "google_place_name"
            | "google_address"
            | "review_url"
            | "delay_minutes"
            | "send_window_start"
            | "send_window_end"
            | "send_weekdays"
            | "default_service_time"
            | "onboarding_step"
            | "onboarding_completed_at"
            | "terms_version"
            | "terms_accepted_at"
            // E2: `deleted_at` entra no tipo porque o servidor (service_role, action
            // `deleteAccount`) marca a exclusão por este client tipado. O GRANT de UPDATE do
            // papel `authenticated` NÃO inclui a coluna — a garantia é o GRANT no banco.
            | "deleted_at"
          >
        >;
        Relationships: [];
      };
      templates: {
        Row: {
          id: string;
          business_id: string | null;
          segment: Segment | null;
          name: string;
          body: string;
          is_active: boolean;
          updated_at: Timestamp;
        };
        Insert: {
          id?: string;
          business_id: string;
          segment?: Segment | null;
          name: string;
          body: string;
          is_active?: boolean;
          updated_at?: Timestamp;
        };
        Update: {
          segment?: Segment | null;
          name?: string;
          body?: string;
          is_active?: boolean;
          updated_at?: Timestamp;
        };
        Relationships: [];
      };
      subscriptions: {
        Row: {
          id: string;
          business_id: string;
          status: SubscriptionStatus;
          plan: SubscriptionPlan | null;
          trial_ends_at: Timestamp;
          current_period_start: Timestamp | null;
          current_period_end: Timestamp | null;
          /** past_due: reserva de crédito permitida até aqui (tolerância de 7 dias). */
          grace_until: Timestamp | null;
          /** Plano agendado para a próxima cobrança (checkout da C4a ou troca de plano da C4b). */
          pending_plan: Plan | null;
          billing_provider: string;
          provider_customer_id: string | null;
          provider_subscription_id: string | null;
          canceled_at: Timestamp | null;
          /** Pedido de cancelamento (gravado pela C4b-2); bloqueia a troca de plano. */
          cancel_requested_at: Timestamp | null;
          /** Primeiro dia não coberto pelo ciclo pago (data civil YYYY-MM-DD, C4b-2). */
          cancel_at: string | null;
          /** Quando a C4b-3 confirmou a efetivação no provedor (PUT de endDate lido de volta). */
          cancel_provider_confirmed_at: Timestamp | null;
          /** Reserva da efetivação (C4b-3): até quando a trava vale e o token do dono. */
          cancel_effectuate_locked_until: Timestamp | null;
          cancel_effectuate_token: string | null;
          updated_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      subscription_plan_changes: {
        Row: {
          id: string;
          business_id: string;
          billing_subscription_id: string;
          provider: string;
          provider_subscription_id: string;
          from_plan: Plan;
          to_plan: Plan;
          direction: "upgrade" | "downgrade";
          from_price_cents: number;
          to_price_cents: number;
          requested_by: string | null;
          confirmed_at: Timestamp | null;
          status: "requested" | "synced" | "applied" | "reverting" | "reverted" | "abandoned";
          sync_state: "pending" | "done" | "failed";
          sync_token: string | null;
          sync_locked_until: Timestamp | null;
          sync_attempts: number;
          last_sync_error: string | null;
          created_at: Timestamp;
          synced_at: Timestamp | null;
          applied_at: Timestamp | null;
          revert_requested_at: Timestamp | null;
          reverted_at: Timestamp | null;
          sync_reopened_at: Timestamp | null;
          updated_at: Timestamp;
        };
        Insert: never; // só por request_plan_change
        Update: never;
        Relationships: [];
      };
      subscription_plan_change_ops: {
        Row: {
          id: number;
          change_id: string;
          kind: "apply" | "revert" | "reopen";
          target_cents: number;
          outcome: "done" | "uncertain" | "unavailable" | "refused" | "mismatch" | "reopened";
          error: string | null;
          created_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      subscription_cancellation_ops: {
        Row: {
          id: number;
          business_id: string;
          provider_subscription_id: string | null;
          kind: "request" | "revert" | "effectuate" | "finalize";
          cancel_at: string | null;
          outcome: "ok" | "refused" | "done" | "uncertain" | "unavailable" | "mismatch";
          error: string | null;
          /** Detalhe da efetivação (C4b-3): endDate aplicado, cobranças removidas/restauradas. */
          detail: Record<string, unknown> | null;
          created_at: Timestamp;
        };
        Insert: never; // só pelas funções de cancelamento (C4b-2/C4b-3) e pelo lifecycle
        Update: never;
        Relationships: [];
      };
      whatsapp_connections: {
        Row: {
          id: string;
          business_id: string;
          provider: "zapi" | "meta_cloud" | "evolution";
          instance_id: string;
          instance_token_secret_id: string | null;
          phone_e164: string | null;
          status: WhatsappStatus;
          status_changed_at: Timestamp;
          last_alert_at: Timestamp | null;
          last_error: string | null;
          webhooks_registered_at: Timestamp | null;
          created_at: Timestamp;
          connected_at: Timestamp | null;
          first_connected_at: Timestamp | null;
          last_synced_at: Timestamp | null;
          last_dispatch_at: Timestamp | null;
          next_allowed_send_at: Timestamp | null;
          generation: number;
          dispatch_day: string | null;
          dispatch_count: number;
          test_dispatch_day: string | null;
          test_dispatch_count: number;
          webhook_key_version: number;
          risk_accepted_at: Timestamp | null;
          risk_terms_version: string | null;
        };
        Insert: never; // só por connect_whatsapp / begin_whatsapp_connect
        // Escrita só pelo servidor (service role).
        Update: Partial<
          Pick<
            Database["public"]["Tables"]["whatsapp_connections"]["Row"],
            "status" | "status_changed_at" | "last_error" | "phone_e164" | "webhooks_registered_at" | "last_alert_at"
          >
        >;
        Relationships: [];
      };
      customers: {
        Row: {
          id: string;
          business_id: string;
          name: string;
          phone_e164: string;
          consent_at: Timestamp | null;
          consent_source: ConsentSource | null;
          created_at: Timestamp;
          whatsapp_jid: string | null;
        };
        Insert: {
          id?: string;
          business_id: string;
          name: string;
          phone_e164: string;
          consent_at?: Timestamp | null;
          consent_source?: ConsentSource | null;
          whatsapp_jid?: string | null;
        };
        Update: { name?: string; consent_at?: Timestamp | null; consent_source?: ConsentSource | null };
        Relationships: [];
      };
      appointments: {
        Row: {
          id: string;
          business_id: string;
          customer_id: string;
          served_at: Timestamp;
          source: "manual" | "csv" | "test";
          csv_import_id: string | null;
          created_at: Timestamp;
        };
        Insert: {
          id?: string;
          business_id: string;
          customer_id: string;
          served_at: Timestamp;
          source?: "manual" | "csv" | "test";
          csv_import_id?: string | null;
        };
        Update: never;
        Relationships: [
          { foreignKeyName: "appointments_customer_id_fkey"; columns: ["customer_id"]; isOneToOne: false; referencedRelation: "customers"; referencedColumns: ["id"] },
        ];
      };
      messages: {
        Row: {
          id: string;
          business_id: string;
          appointment_id: string | null; // nulo só em mensagem de teste (RN-04)
          customer_id: string | null; // nulo só em mensagem de teste (RN-04)
          template_id: string | null;
          status: MessageStatus;
          scheduled_for: Timestamp;
          token: string;
          attempts: number;
          next_attempt_at: Timestamp | null;
          failed_reason: string | null;
          provider_message_id: string | null;
          sent_at: Timestamp | null;
          delivered_at: Timestamp | null;
          read_at: Timestamp | null;
          first_clicked_at: Timestamp | null;
          click_count: number;
          reviewed_marked_at: Timestamp | null;
          is_test: boolean;
          claimed_at: Timestamp | null;
          created_at: Timestamp;
          dispatch_attempt: number;
          send_dispatched_at: Timestamp | null;
          dispatched_attempt: number | null;
          provider_error_code: string | null;
        };
        // Escrita só pelo servidor (service role); o navegador só lê.
        Insert: {
          id?: string;
          business_id: string;
          appointment_id?: string | null;
          customer_id?: string | null;
          template_id?: string | null;
          status?: MessageStatus;
          scheduled_for: Timestamp;
          token: string;
          failed_reason?: string | null;
          is_test?: boolean;
        };
        Update: Partial<
          Pick<
            Database["public"]["Tables"]["messages"]["Row"],
            | "template_id"
            | "status"
            | "scheduled_for"
            | "attempts"
            | "next_attempt_at"
            | "failed_reason"
            | "provider_message_id"
            | "sent_at"
            | "delivered_at"
            | "read_at"
            | "reviewed_marked_at"
            | "claimed_at"
            | "provider_error_code"
          >
        >;
        Relationships: [
          { foreignKeyName: "messages_appointment_id_fkey"; columns: ["appointment_id"]; isOneToOne: true; referencedRelation: "appointments"; referencedColumns: ["id"] },
          { foreignKeyName: "messages_customer_id_fkey"; columns: ["customer_id"]; isOneToOne: false; referencedRelation: "customers"; referencedColumns: ["id"] },
        ];
      };
      opt_outs: {
        Row: { id: string; business_id: string; phone_e164: string; source: "whatsapp_reply" | "link" | "owner"; created_at: Timestamp };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      click_events: {
        Row: {
          id: number;
          message_id: string;
          business_id: string;
          clicked_at: Timestamp;
          user_agent: string | null;
          ip_hash: string | null;
          is_bot: boolean;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      csv_imports: {
        Row: {
          id: string;
          business_id: string;
          filename: string;
          total_rows: number;
          valid_rows: number;
          error_rows: number;
          duplicate_rows: number;
          errors: { line: number; reason: string }[];
          consent_declared_at: Timestamp | null;
          confirmed_at: Timestamp | null;
          created_at: Timestamp;
        };
        Insert: {
          business_id: string;
          filename: string;
          total_rows: number;
          valid_rows: number;
          error_rows: number;
          duplicate_rows: number;
          errors: { line: number; reason: string }[];
          consent_declared_at: Timestamp | null;
          confirmed_at: Timestamp | null;
        };
        Update: never;
        Relationships: [];
      };
      payments: {
        Row: {
          id: string;
          business_id: string;
          provider: string;
          provider_payment_id: string;
          kind: PaymentKind;
          plan: SubscriptionPlan;
          credits: number | null;
          amount_cents: number;
          currency: string;
          status: PaymentStatus;
          period_start: Timestamp | null;
          period_end: Timestamp | null;
          paid_at: Timestamp | null;
          created_at: Timestamp;
          updated_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      credit_grants: {
        Row: {
          id: string;
          business_id: string;
          source: CreditSource;
          plan: SubscriptionPlan | null;
          payment_id: string | null;
          quantity: number;
          remaining: number;
          period_start: Timestamp | null;
          valid_from: Timestamp;
          expires_at: Timestamp;
          created_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      credit_ledger: {
        Row: {
          id: number;
          business_id: string;
          grant_id: string;
          entry_type: LedgerEntryType;
          amount: number;
          message_id: string | null;
          created_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      billing_subscriptions: {
        Row: {
          id: string;
          business_id: string;
          provider: string;
          plan: "essencial" | "profissional";
          status: "pending" | "active" | "ended";
          provider_customer_id: string | null;
          provider_subscription_id: string | null;
          created_at: Timestamp;
          linked_at: Timestamp | null;
          ended_at: Timestamp | null;
          updated_at: Timestamp;
          checkout_token: string | null;
          checkout_locked_until: Timestamp | null;
          customer_create_started_at: Timestamp | null;
          subscription_create_started_at: Timestamp | null;
        };
        Insert: never; // só pelas funções begin_subscription_checkout / link_billing_subscription
        Update: never;
        Relationships: [];
      };
      pack_purchases: {
        Row: {
          id: string;
          business_id: string;
          provider: string;
          plan: "essencial" | "profissional";
          credits: number;
          amount_cents: number;
          method: "pix" | "card" | "boleto" | "any";
          status: "pending" | "charged" | "failed";
          provider_customer_id: string;
          provider_charge_id: string | null;
          /** Criação da cobrança iniciada e ainda não confirmada: bloqueia nova criação. */
          charge_create_started_at: Timestamp | null;
          purchase_token: string | null;
          purchase_locked_until: Timestamp | null;
          last_error: string | null;
          created_at: Timestamp;
          linked_at: Timestamp | null;
          failed_at: Timestamp | null;
          updated_at: Timestamp;
        };
        Insert: never; // só pelas funções begin_pack_purchase / link_pack_charge / fail_pack_purchase
        Update: never;
        Relationships: [];
      };
      webhook_events: {
        Row: {
          id: number;
          provider: string;
          external_id: string;
          event_type: string;
          payload: unknown;
          processed_at: Timestamp | null;
          error: string | null;
          created_at: Timestamp;
          /** Eventos financeiros: applied | duplicate | ignored_stale | reconcile_* | rejected_* */
          result: string | null;
          attempts: number;
          reconcile_reason: string | null;
          /** Conciliação concluída por ação humana (só para reconcile_* / rejected_*). */
          resolved_at: Timestamp | null;
          /** Prazo da reserva feita por claim_billing_events. */
          locked_until: Timestamp | null;
          /** Token da reserva vigente (fencing): exigido para concluir ou registrar falha. */
          lock_token: string | null;
          /** Falha pós-aceite aguardando corroboração até este instante (E12v §4.6). */
          corroborate_after: Timestamp | null;
        };
        Insert: { provider: string; external_id: string; event_type: string; payload: unknown };
        Update: { processed_at?: Timestamp | null; error?: string | null };
        Relationships: [];
      };
      whatsapp_instance_revocations: {
        Row: {
          id: string;
          instance_name: string;
          business_id: string | null;
          token_secret_id: string | null;
          reason: "owner_disconnect" | "account_deleted" | "cohort_removed" | "replaced" | "orphan";
          status: "pending" | "confirmed";
          attempts: number;
          next_attempt_at: Timestamp;
          locked_until: Timestamp | null;
          lock_token: string | null;
          last_error: string | null;
          created_at: Timestamp;
          confirmed_at: Timestamp | null;
        };
        Insert: never; // só pelas RPCs de desconexão/purga
        Update: never;
        Relationships: [];
      };
      whatsapp_cohort: {
        Row: { business_id: string; enabled_at: Timestamp; enabled_by: string | null; note: string | null };
        Insert: never; // só por enable_whatsapp_cohort (service_role)
        Update: never;
        Relationships: [];
      };
      whatsapp_cohort_config: {
        Row: { id: boolean; max_cohort: number; updated_at: Timestamp; updated_by: string | null };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      whatsapp_lid_map: {
        Row: {
          business_id: string;
          lid: string;
          phone_e164: string;
          source: string;
          last_seen_at: Timestamp;
          conflict_phone_e164: string | null;
          conflict_at: Timestamp | null;
        };
        Insert: never; // só por learn_whatsapp_lid
        Update: never;
        Relationships: [];
      };
      whatsapp_unresolved_opt_outs: {
        Row: {
          id: number;
          business_id: string;
          lid: string;
          instance_name: string | null;
          occurrences: number;
          first_seen_at: Timestamp;
          last_seen_at: Timestamp;
          resolved_at: Timestamp | null;
          resolved_phone_e164: string | null;
        };
        Insert: never; // só por record_unresolved_opt_out
        Update: never;
        Relationships: [];
      };
      whatsapp_operational_counters: {
        Row: { id: boolean; unresolved_opt_out_total: number; updated_at: Timestamp };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      credit_compensations: {
        Row: {
          id: string;
          business_id: string;
          message_id: string | null;
          origin_grant_id: string;
          compensation_grant_id: string;
          reason: string | null;
          created_at: Timestamp;
        };
        Insert: never; // só por release_or_compensate
        Update: never;
        Relationships: [];
      };
    };
    Views: {
      billing_events_attention: {
        Row: {
          id: number;
          provider: string;
          external_id: string;
          event_type: string;
          payment_id: string | null;
          attention: "reconciliation" | "exhausted" | "retrying";
          result: string | null;
          reconcile_reason: string | null;
          error: string | null;
          attempts: number;
          created_at: string;
          processed_at: string | null;
        };
        Relationships: [];
      };
      whatsapp_operational_metrics: {
        Row: {
          cohort_enabled: number;
          cohort_cap: number;
          revocations_pending: number;
          revocations_pending_over_24h: number;
          unresolved_opt_outs_open: number;
          unresolved_opt_outs_total: number;
          pending_corroboration: number;
          lid_map_conflicts: number;
        };
        Relationships: [];
      };
    };
    Functions: {
      my_business_id: { Args: Record<string, never>; Returns: string };
      connect_whatsapp: { Args: { p_instance_id: string; p_token: string }; Returns: undefined };
      sent_this_month: { Args: { p_business_id: string }; Returns: number };
      available_credits: { Args: { p_business_id: string }; Returns: number };
      available_pack_credits: { Args: { p_business_id: string }; Returns: number };
      run_subscription_lifecycle: {
        Args: Record<string, never>;
        Returns: {
          trial_expired: number;
          grace_canceled: number;
          billing_rows_ended: number;
          stale_paused: number;
          cancel_finalized: number;
        }[];
      };
      reserve_credit: {
        Args: { p_message_id: string };
        Returns: "reserved" | "already_reserved" | "test" | "ineligible" | "no_credit";
      };
      release_credit: {
        Args: { p_message_id: string };
        Returns: "released" | "compensated" | "released_and_compensated" | "lost" | "none" | "refused_sent";
      };
      claim_billing_events: {
        Args: { p_limit?: number; p_provider?: string; p_lease_seconds?: number };
        Returns: Database["public"]["Tables"]["webhook_events"]["Row"][];
      };
      finish_billing_event: {
        Args: { p_id: number; p_lock_token: string; p_result: string; p_reconcile_reason?: string | null };
        Returns: boolean;
      };
      fail_billing_event: { Args: { p_id: number; p_lock_token: string; p_error: string }; Returns: boolean };
      claim_billing_event: {
        Args: { p_provider: string; p_external_id: string; p_lease_seconds?: number };
        Returns: Database["public"]["Tables"]["webhook_events"]["Row"][];
      };
      requeue_billing_event: { Args: { p_id: number }; Returns: boolean };
      begin_subscription_checkout: {
        Args: { p_business_id: string; p_plan: "essencial" | "profissional"; p_provider?: string; p_lease_seconds?: number };
        Returns: {
          status: "ok" | "in_progress" | "already_subscribed" | "plan_mismatch" | "previous_open" | "provider_conflict" | "unknown_business";
          row_id: string | null;
          provider_customer_id: string | null;
          provider_subscription_id: string | null;
          first_due_date: string | null;
          checkout_token: string | null;
        }[];
      };
      link_billing_subscription: {
        Args: { p_row_id: string; p_token: string; p_customer_id: string; p_subscription_id?: string | null };
        Returns: "linked" | "conflict" | "not_open" | "lost";
      };
      release_subscription_checkout: { Args: { p_row_id: string; p_token: string }; Returns: boolean };
      mark_checkout_creation: {
        Args: { p_row_id: string; p_token: string; p_step: "customer" | "subscription" };
        Returns: "marked" | "already_marked" | "already_linked" | "lost" | "not_open";
      };
      request_subscription_cancellation: {
        Args: { p_business_id: string };
        Returns: {
          status: "ok" | "duplicate" | "not_active" | "cancel_requested" | "not_linked" | "unknown_business";
          cancel_at: string | null;
        }[];
      };
      revert_subscription_cancellation: {
        Args: { p_business_id: string };
        Returns: "ok" | "not_requested" | "already_canceled" | "unknown_business" | "effectuation_in_progress";
      };
      abandon_pending_checkout: {
        Args: { p_business_id: string };
        Returns: "ok" | "not_open" | "in_progress" | "too_recent" | "unknown_business";
      };
      request_plan_change: {
        Args: { p_business_id: string; p_plan: Plan; p_confirm_upgrade?: boolean; p_requested_by?: string | null };
        Returns: {
          status:
            | "ok"
            | "duplicate"
            | "change_pending"
            | "confirmation_required"
            | "same_plan"
            | "not_active"
            | "cancel_requested"
            | "not_linked"
            | "unsupported_plan"
            | "pending_plan_conflict"
            | "unknown_business";
          change_id: string | null;
        }[];
      };
      revert_plan_change: {
        Args: { p_business_id: string; p_change_id: string };
        Returns: "ok" | "not_open" | "in_progress" | "new_value_paid" | "already_applied";
      };
      claim_plan_change_sync: {
        Args: { p_change_id: string; p_lease_seconds?: number };
        Returns: {
          status: "claimed" | "in_progress" | "quarantine" | "nothing";
          sync_token: string | null;
          provider_subscription_id: string | null;
          target_cents: number | null;
          kind: "apply" | "revert" | null;
        }[];
      };
      finish_plan_change_sync: {
        Args: { p_change_id: string; p_token: string; p_target_cents: number; p_outcome: "done" | "uncertain" | "unavailable" | "refused" | "mismatch"; p_error?: string | null };
        Returns: "recorded" | "lost" | "stale";
      };
      retry_plan_change_sync: { Args: { p_change_id: string }; Returns: boolean };
      reopen_plan_change_sync: { Args: { p_change_id: string }; Returns: "reopened" | "locked" | "not_applicable" | "not_found" };
      plan_change_quarantine_until: { Args: { p_change_id: string }; Returns: string | null };
      clear_checkout_creation: {
        Args: { p_row_id: string; p_step: "customer" | "subscription"; p_token?: string | null; p_confirm_absent?: boolean };
        Returns: "cleared" | "not_marked" | "lost" | "locked" | "too_recent" | "not_confirmed" | "not_open";
      };
      begin_pack_purchase: {
        Args: { p_business_id: string; p_plan: "essencial" | "profissional"; p_method: "pix" | "card" | "boleto" | "any"; p_provider?: string; p_lease_seconds?: number };
        Returns: {
          status: "ok" | "in_progress" | "plan_mismatch" | "no_customer" | "provider_conflict" | "unknown_business";
          purchase_id: string | null;
          provider_customer_id: string | null;
          provider_charge_id: string | null;
          amount_cents: number | null;
          credits: number | null;
          due_date: string | null;
          purchase_token: string | null;
        }[];
      };
      claim_pack_purchase: {
        Args: { p_purchase_id: string; p_lease_seconds?: number };
        Returns: {
          status: "ok" | "in_progress" | "nothing";
          purchase_token: string | null;
          business_id: string | null;
          plan: "essencial" | "profissional" | null;
          amount_cents: number | null;
          credits: number | null;
          provider_customer_id: string | null;
          provider_charge_id: string | null;
          charge_create_started_at: string | null;
        }[];
      };
      mark_pack_charge_creation: {
        Args: { p_purchase_id: string; p_token: string };
        Returns: "marked" | "already_marked" | "already_linked" | "lost" | "not_open";
      };
      link_pack_charge: {
        Args: { p_purchase_id: string; p_token: string; p_charge_id: string; p_customer_id: string };
        Returns: "linked" | "conflict" | "not_open" | "lost";
      };
      fail_pack_purchase: {
        Args: { p_purchase_id: string; p_token: string; p_error?: string | null };
        Returns: "failed" | "lost" | "not_open";
      };
      clear_pack_charge_creation: {
        Args: { p_purchase_id: string; p_confirm_absent?: boolean };
        Returns: "cleared" | "not_marked" | "locked" | "too_recent" | "not_confirmed" | "not_open";
      };
      release_pack_purchase: { Args: { p_purchase_id: string; p_token: string }; Returns: boolean };
      plan_credits: { Args: { p_plan: string }; Returns: number | null };
      apply_payment_event: {
        Args: {
          p_provider: string;
          p_event: "confirmed" | "overdue" | "refunded" | "canceled" | "restored";
          p_provider_payment_id: string;
          p_business_id: string;
          p_kind: PaymentKind;
          p_plan: Plan;
          p_amount_cents: number;
          p_credits?: number | null;
          /** Vencimento desta cobrança (data civil YYYY-MM-DD) = início do ciclo, incluído. */
          p_due_date?: string | null;
          /** Vencimento da próxima cobrança da recorrência (data civil) = fim do ciclo, excluído. */
          p_next_due_date?: string | null;
          p_provider_subscription_id?: string | null;
          p_occurred_at?: Timestamp | null;
        };
        /** applied | duplicate | ignored_stale | rejected_<motivo> | reconcile_<motivo> (ver docs/data-model.md) */
        Returns: string;
      };
      claim_cancel_effectuation: {
        Args: { p_business_id: string; p_lease_seconds?: number };
        Returns: {
          status: "ok" | "nothing" | "in_progress";
          direction: "effectuate" | "cleanup" | null;
          provider_subscription_id: string | null;
          cancel_at: string | null;
          subscription_status: string | null;
          token: string | null;
          detail: Record<string, unknown> | null;
        }[];
      };
      finish_cancel_effectuation: {
        Args: {
          p_business_id: string;
          p_token: string;
          p_direction: "effectuate" | "cleanup";
          p_outcome: "done" | "uncertain" | "unavailable" | "mismatch";
          p_error?: string | null;
          p_detail?: Record<string, unknown> | null;
        };
        Returns: "recorded" | "lost";
      };
      apply_subscription_event: {
        Args: {
          p_provider: string;
          p_event: "created" | "updated" | "inactivated" | "deleted";
          p_provider_subscription_id: string;
          p_business_id: string;
          p_provider_status?: "active" | "inactive" | "expired" | "deleted" | null;
          p_provider_end_date?: string | null;
          p_occurred_at?: Timestamp | null;
        };
        /** applied | ignored_stale | rejected_<motivo> | reconcile_<motivo> (ver docs/data-model.md) */
        Returns: string;
      };
      get_whatsapp_credentials: { Args: { p_business_id: string }; Returns: { instance_id: string; token: string }[] };
      claim_due_messages: {
        Args: { p_limit?: number };
        Returns: Database["public"]["Tables"]["messages"]["Row"][];
      };
      claim_message: {
        Args: { p_message_id: string; p_business_id: string; p_confirm_uncertain?: boolean };
        Returns: Database["public"]["Tables"]["messages"]["Row"][];
      };
      register_click: {
        Args: { p_token: string; p_user_agent: string; p_ip_hash: string | null; p_is_bot: boolean };
        Returns: string | null;
      };
      register_opt_out: {
        Args: { p_business_id: string; p_phone_e164: string; p_source: "whatsapp_reply" | "link" | "owner" };
        Returns: number;
      };
      canonical_phone_br: { Args: { p_phone: string }; Returns: string | null };
      release_or_compensate: {
        Args: { p_message_id: string; p_reason?: string | null; p_compensation_days?: number; p_compensate?: boolean };
        Returns: "released" | "compensated" | "released_and_compensated" | "lost" | "none" | "refused_sent";
      };
      fail_sent_message_and_release: {
        Args: {
          p_business_id: string;
          p_provider_message_id: string;
          p_reason_code: string;
          p_compensation_days?: number;
          p_compensate?: boolean;
        };
        Returns: "released" | "compensated" | "lost" | "none" | "already_failed" | "not_found";
      };
      available_pack_and_compensation_credits: { Args: { p_business_id: string }; Returns: number };
      try_begin_send: {
        Args: {
          p_message_id: string;
          p_dispatch_attempt: number;
          p_expected_instance_id: string;
          p_expected_generation: number;
          p_daily_cap?: number;
          p_test_daily_cap?: number;
          p_pacing_seconds?: number;
          p_pacing_jitter_max_seconds?: number;
        };
        Returns: {
          result:
            | "ok" | "pacing" | "daily_cap" | "test_daily_cap" | "opted_out"
            | "not_connected" | "stale_connection" | "cohort_blocked"
            | "account_deleted" | "stale_attempt" | "not_found";
          retry_at: Timestamp | null;
        }[];
      };
      begin_whatsapp_connect: {
        Args: {
          p_business_id: string;
          p_candidate_instance: string;
          p_candidate_secret_id: string;
          p_risk_terms_version?: string | null;
        };
        Returns: {
          result:
            | "ok_created" | "ok_existing" | "existing_other_provider" | "cohort_blocked"
            | "account_deleted" | "unknown_business" | "candidate_revoked"
            | "candidate_taken" | "risk_acceptance_required";
          instance_id: string | null;
          generation: number | null;
          connection_status: WhatsappStatus | null;
        }[];
      };
      disconnect_whatsapp: {
        Args: { p_business_id: string; p_reason?: string };
        Returns: "disconnected" | "already_disconnected" | "not_found";
      };
      apply_whatsapp_connection_event: {
        Args: {
          p_instance_name: string;
          p_generation: number;
          p_status: WhatsappStatus;
          p_phone_e164?: string | null;
          p_error?: string | null;
          p_event_at?: Timestamp | null;
        };
        Returns: "applied" | "revoked_instance" | "unknown_instance" | "stale_generation" | "stale_event" | "invalid_phone";
      };
      enable_whatsapp_cohort: {
        Args: { p_business_id: string; p_max_cohort?: number | null; p_enabled_by?: string | null; p_note?: string | null };
        Returns: "enabled" | "already_enabled" | "cohort_full" | "unknown_business" | "account_deleted";
      };
      set_whatsapp_cohort_cap: { Args: { p_max_cohort: number; p_updated_by?: string | null }; Returns: number };
      disable_whatsapp_cohort: {
        Args: { p_business_id: string };
        Returns: "disabled" | "not_in_cohort" | "unknown_business";
      };
      claim_whatsapp_revocations: {
        Args: { p_limit?: number; p_lease_seconds?: number };
        Returns: Database["public"]["Tables"]["whatsapp_instance_revocations"]["Row"][];
      };
      confirm_whatsapp_revocation: { Args: { p_id: string; p_lock_token: string }; Returns: boolean };
      fail_whatsapp_revocation: {
        Args: { p_id: string; p_lock_token: string; p_error: string; p_retry_seconds?: number | null };
        Returns: boolean;
      };
      learn_whatsapp_lid: {
        Args: { p_business_id: string; p_lid: string; p_phone_e164: string; p_source?: string };
        Returns: "learned" | "learned_opt_out_applied" | "conflict" | "invalid_phone" | "unknown_business";
      };
      record_unresolved_opt_out: {
        Args: { p_business_id: string; p_lid: string; p_instance_name?: string | null };
        Returns: "recorded" | "resolved_via_map" | "invalid_lid" | "unknown_business";
      };
      claim_webhook_event: {
        Args: { p_external_id: string; p_lease_seconds?: number };
        Returns: Database["public"]["Tables"]["webhook_events"]["Row"][];
      };
      finish_webhook_event: {
        Args: {
          p_id: number;
          p_lock_token: string;
          p_result?: string;
          p_corroboration_minutes?: number;
          p_payload_scrubbed?: unknown;
        };
        Returns: boolean;
      };
      fail_webhook_event: { Args: { p_id: number; p_lock_token: string; p_error: string }; Returns: boolean };
      purge_whatsapp_operational_data: {
        Args: { p_tombstone_days?: number; p_unresolved_days?: number; p_webhook_pending_days?: number };
        Returns: { revocations_deleted: number; unresolved_deleted: number; webhook_events_deleted: number }[];
      };
    };
    Enums: {
      segment_t: Segment;
      msg_status_t: MessageStatus;
      sub_status_t: SubscriptionStatus;
      plan_t: SubscriptionPlan;
      credit_source_t: CreditSource;
      ledger_entry_t: LedgerEntryType;
      payment_kind_t: PaymentKind;
      payment_status_t: PaymentStatus;
      wa_status_t: WhatsappStatus;
      consent_source_t: ConsentSource;
    };
    CompositeTypes: Record<string, never>;
  };
};

export type BusinessRow = Database["public"]["Tables"]["businesses"]["Row"];
export type TemplateRow = Database["public"]["Tables"]["templates"]["Row"];
export type SubscriptionRow = Database["public"]["Tables"]["subscriptions"]["Row"];
export type MessageRow = Database["public"]["Tables"]["messages"]["Row"];
export type CustomerRow = Database["public"]["Tables"]["customers"]["Row"];
export type WhatsappConnectionRow = Database["public"]["Tables"]["whatsapp_connections"]["Row"];
