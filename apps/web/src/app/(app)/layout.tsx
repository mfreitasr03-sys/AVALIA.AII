import { redirect } from "next/navigation";
import { PRODUCT_NAME } from "@anota/shared";
import { signOut } from "@/app/(auth)/actions";
import { Button } from "@/components/ui/button";
import { createClient } from "@/lib/supabase/server";

// Depende sempre da sessão do usuário: nunca pré-renderizar no build.
export const dynamic = "force-dynamic";

// Área logada. O middleware já bloqueia sem sessão; esta checagem é a segunda camada.
export default async function AppLayout({ children }: { children: React.ReactNode }) {
  const supabase = createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/login");

  return (
    <div className="min-h-dvh bg-muted/40">
      <header className="border-b bg-background">
        <div className="container flex h-14 items-center justify-between">
          <span className="text-lg font-bold tracking-tight text-primary">{PRODUCT_NAME}</span>
          <form action={signOut}>
            <Button type="submit" variant="ghost" size="sm">
              Sair
            </Button>
          </form>
        </div>
      </header>
      <main className="container py-6">{children}</main>
    </div>
  );
}
