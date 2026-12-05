import { redirect } from "next/navigation";

// A raiz leva para o painel; o middleware manda para /login quem não tem sessão.
export default function Home() {
  redirect("/dashboard");
}
