// Tipos do banco usados pelo app web.
//
// Escrito à mão a partir de supabase/migrations, cobrindo só as tabelas que o app já usa.
// Quando o projeto Supabase existir, substitua por tipos gerados:
//   pnpm exec supabase gen types typescript --project-id <id> --schema public > apps/web/src/types/database.ts

import type { ConsentSource, MessageStatus, Segment, SubscriptionStatus, WhatsappStatus } from "@anota/shared";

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
          plan: "monthly" | "annual" | null;
          trial_ends_at: Timestamp;
          current_period_end: Timestamp | null;
          billing_provider: string;
          provider_customer_id: string | null;
          provider_subscription_id: string | null;
          canceled_at: Timestamp | null;
          updated_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
      whatsapp_connections: {
        Row: {
          id: string;
          business_id: string;
          provider: "zapi" | "meta_cloud";
          instance_id: string;
          instance_token_secret_id: string | null;
          phone_e164: string | null;
          status: WhatsappStatus;
          status_changed_at: Timestamp;
          last_alert_at: Timestamp | null;
          created_at: Timestamp;
        };
        Insert: never;
        Update: never;
        Relationships: [];
      };
    };
    Views: Record<string, never>;
    Functions: {
      my_business_id: { Args: Record<string, never>; Returns: string };
      connect_whatsapp: { Args: { p_instance_id: string; p_token: string }; Returns: undefined };
    };
    Enums: {
      segment_t: Segment;
      msg_status_t: MessageStatus;
      sub_status_t: SubscriptionStatus;
      wa_status_t: WhatsappStatus;
      consent_source_t: ConsentSource;
    };
    CompositeTypes: Record<string, never>;
  };
};

export type BusinessRow = Database["public"]["Tables"]["businesses"]["Row"];
export type TemplateRow = Database["public"]["Tables"]["templates"]["Row"];
export type SubscriptionRow = Database["public"]["Tables"]["subscriptions"]["Row"];
