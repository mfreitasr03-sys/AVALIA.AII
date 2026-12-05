import type { Metadata } from "next";
import { LoginForm } from "@/components/features/auth/login-form";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { safeNextPath } from "@/lib/routes";

export const metadata: Metadata = { title: "Entrar" };

const NOTICES: Record<string, string> = {
  link: "O link de confirmação expirou ou já foi usado. Entre com seu e-mail e senha.",
};

export default function LoginPage({ searchParams }: { searchParams: { next?: string; erro?: string } }) {
  const next = searchParams.next ? safeNextPath(searchParams.next) : undefined;
  const notice = searchParams.erro ? NOTICES[searchParams.erro] : undefined;

  return (
    <Card>
      <CardHeader>
        <CardTitle>Entrar</CardTitle>
        <CardDescription>Acesse o painel do seu negócio.</CardDescription>
      </CardHeader>
      <CardContent>
        <LoginForm next={next} notice={notice} />
      </CardContent>
    </Card>
  );
}
