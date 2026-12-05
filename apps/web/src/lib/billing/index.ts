import "server-only";
import { getBillingConfig, MissingConfigError } from "@/lib/env";
import { createAsaasProvider } from "./asaas";
import type { BillingProvider } from "./types";

export * from "./types";

/**
 * Provedor de pagamento configurado no ambiente. Sem ASAAS_API_KEY, lança MissingConfigError
 * antes de qualquer requisição. A chave nunca é registrada em log nem incluída em erros.
 */
export function getBillingProvider(options: { fetch?: typeof fetch } = {}): BillingProvider {
  const config = getBillingConfig();
  if (!config.asaasApiKey) throw new MissingConfigError("ASAAS_API_KEY");
  return createAsaasProvider({
    apiKey: config.asaasApiKey,
    baseUrl: config.asaasBaseUrl,
    userAgent: config.asaasUserAgent,
    fetch: options.fetch,
  });
}
