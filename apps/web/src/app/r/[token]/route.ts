import { NextResponse, type NextRequest } from "next/server";
import { clientIpFrom, hashIp, isBotUserAgent, withUtm } from "@/lib/clicks";
import { getServerConfig } from "@/lib/env";
import { createAdminClient } from "@/lib/supabase/admin";

export const dynamic = "force-dynamic";

const EXPIRED_HTML = `<!doctype html><html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Link expirado</title></head><body style="font-family:system-ui;padding:2rem;text-align:center"><h1>Link expirado</h1><p>Este link de avaliação não está mais disponível.</p></body></html>`;

// RN-10: registra o clique e redireciona (302) para o link de avaliação do Google.
export async function GET(request: NextRequest, { params }: { params: { token: string } }) {
  const token = params.token;
  if (!/^[A-Za-z0-9]{8}$/.test(token)) return expired();

  const userAgent = request.headers.get("user-agent");
  const { data: reviewUrl, error } = await createAdminClient().rpc("register_click", {
    p_token: token,
    p_user_agent: userAgent ?? "",
    p_ip_hash: hashIp(clientIpFrom(request.headers), getServerConfig().clickIpHashSalt),
    p_is_bot: isBotUserAgent(userAgent),
  });
  if (error) {
    console.error("[r.click]", error.message);
    return expired(500);
  }
  if (!reviewUrl) return expired();

  let target: string;
  try {
    target = withUtm(reviewUrl);
  } catch {
    target = reviewUrl;
  }
  return NextResponse.redirect(target, { status: 302, headers: { "Cache-Control": "no-store" } });
}

function expired(status = 404) {
  return new NextResponse(EXPIRED_HTML, { status, headers: { "Content-Type": "text/html; charset=utf-8" } });
}
