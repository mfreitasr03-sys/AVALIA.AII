import Link from "next/link";
import { ONBOARDING_STEPS, type OnboardingStep } from "@/lib/onboarding";
import { cn } from "@/lib/utils";

/** Barra de passos. Só os passos já liberados viram link (não dá para pular os obrigatórios). */
export function StepProgress({ current, maxReachable }: { current: OnboardingStep; maxReachable: OnboardingStep }) {
  return (
    <nav aria-label="Passos do onboarding">
      <p className="mb-3 text-sm text-muted-foreground">
        Passo {current} de {ONBOARDING_STEPS.length}
      </p>
      <ol className="grid grid-cols-4 gap-2">
        {ONBOARDING_STEPS.map(({ step, title }) => {
          const reachable = step <= maxReachable;
          const isCurrent = step === current;
          const bar = (
            <span
              className={cn(
                "block h-1.5 rounded-full",
                step <= current ? "bg-primary" : reachable ? "bg-primary/40" : "bg-border",
              )}
            />
          );
          const label = (
            <span className={cn("mt-2 block text-xs", isCurrent ? "font-semibold text-foreground" : "text-muted-foreground")}>
              {title}
            </span>
          );
          return (
            <li key={step} aria-current={isCurrent ? "step" : undefined}>
              {reachable && !isCurrent ? (
                <Link href={`/onboarding?passo=${step}`} className="block">
                  {bar}
                  {label}
                </Link>
              ) : (
                <div>
                  {bar}
                  {label}
                </div>
              )}
            </li>
          );
        })}
      </ol>
    </nav>
  );
}
