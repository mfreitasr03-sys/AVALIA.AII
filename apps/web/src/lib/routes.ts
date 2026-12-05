export const PROTECTED_PREFIXES = ["/dashboard", "/onboarding", "/clientes", "/configuracoes"] as const;
export const AUTH_PAGES = ["/login", "/cadastro"] as const;

function matches(pathname: string, prefix: string): boolean {
  return pathname === prefix || pathname.startsWith(`${prefix}/`);
}

export function isProtectedPath(pathname: string): boolean {
  return PROTECTED_PREFIXES.some((prefix) => matches(pathname, prefix));
}

export function isAuthPage(pathname: string): boolean {
  return AUTH_PAGES.some((prefix) => matches(pathname, prefix));
}

/** Aceita só caminhos internos, para impedir redirecionamento aberto (?next=https://site-malicioso). */
export function safeNextPath(next: string | null | undefined, fallback = "/dashboard"): string {
  if (!next || !next.startsWith("/") || next.startsWith("//") || next.startsWith("/\\")) {
    return fallback;
  }
  return next;
}
