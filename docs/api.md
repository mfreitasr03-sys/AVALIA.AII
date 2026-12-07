# Anota.Ai — API, webhooks e jobs

> Route handlers em `apps/web/src/app/api`. Toda entrada é validada com Zod.
> Ao criar um endpoint novo, atualize este arquivo.

## Convenções

- Autenticação por sessão do Supabase (cookie). Rotas da área logada respondem `401` sem sessão.
- O `business_id` vem sempre da sessão (`my_business_id()`), nunca do corpo da requisição.
- Erros: `{ "error": { "code": "invalid_phone", "message": "Telefone inválido" } }` com status 400, 401, 403, 404, 409 ou 422.
- Rotas que mudam `messages` usam o client admin (service role) depois de validar a sessão.
- Datas em ISO 8601 com fuso (`2026-12-05T14:30:00-03:00`).

## Autenticação (implementado)

| Método | Rota | O que faz |
| --- | --- | --- |
| GET | `/api/auth/callback?code=&next=` | Troca o código do link de confirmação por sessão e redireciona para `next` (só caminhos internos; padrão `/onboarding`). Falha → `/login?erro=link` |

Cadastro, login e saída são Server Actions em `src/app/(auth)/actions.ts` (`signUp`, `signIn`, `signOut`).

## Onboarding (implementado como Server Actions)

Em `src/app/(app)/onboarding/actions.ts`. Todas validam com Zod, checam a ordem dos passos e fazem UPDATE em `businesses`.

| Action | Passo | Grava |
| --- | --- | --- |
| `saveBusinessStep` | 1 | `name`, `segment`, `phone_e164` |
| `saveGoogleStep` | 2 | `review_url`, `google_place_id` |
| `saveTemplateStep` | 3 | template ativo do negócio em `templates` |
| `connectWhatsappStep` | 4 | RPC `connect_whatsapp` + conclui o onboarding |
| `skipWhatsappStep` | 4 | conclui o onboarding |

## Negócio e onboarding (planejado)

| Método | Rota | O que faz | Regras |
| --- | --- | --- | --- |
| POST | `/api/business` | Cria o negócio após o cadastro | RN-01 |
| PATCH | `/api/business` | Atualiza nome, segmento, cidade, tempo de espera, janela | RN-08 |
| GET | `/api/google/search?q=&city=` | Busca o perfil na Places API (Text Search) | |
| POST | `/api/google/link` | Vincula `place_id` ou link colado; grava `review_url` e o 1º snapshot | RN-02 |
| POST | `/api/whatsapp/connect` | Cria a instância Z-API (se não existir) e devolve o QR code | RN-03 |
| GET | `/api/whatsapp/status` | Status atual da conexão (polling a cada 3 s no passo 3) | |
| POST | `/api/whatsapp/disconnect` | Desconecta a instância | |
| POST | `/api/messages/test` | Envia o teste agora para o dono | RN-04 |

## Templates

| Método | Rota | O que faz |
| --- | --- | --- |
| GET | `/api/templates` | Presets globais + template ativo do negócio |
| PUT | `/api/templates/active` | Salva o template ativo (`body` com `{link_avaliacao}`, ≤ 600 caracteres) |
| POST | `/api/templates/preview` | Devolve o texto montado com dados fictícios |

## WhatsApp (implementado)

| Método | Rota | O que faz |
| --- | --- | --- |
| POST | `/api/whatsapp/connect` | "Conectar"/"Reconectar": consulta a Z-API, avança o estado (`error` se o token for recusado) e devolve `{ status, lastError, phone, qr }` com o QR em data URI quando não conectado. Registra os webhooks na primeira vez |
| GET | `/api/whatsapp/status` | Consulta o status na Z-API (polling de 3 s com o QR na tela) |

Credenciais: Server Action `saveWhatsappCredentials` em `src/app/(app)/configuracoes/actions.ts` (RPC `connect_whatsapp`).

Excluir conta: Server Action `deleteAccount` em `src/app/(app)/configuracoes/actions.ts` (E2) — só marca `businesses.deleted_at` (nada é apagado na hora); a purga definitiva é da função `purge_deleted_accounts()` 30 dias depois (ver a tabela de jobs e `docs/data-model.md`).

## Clientes e atendimentos (implementado como Server Actions)

Em `src/app/(app)/clientes/actions.ts`:

| Action | O que faz | Regras |
| --- | --- | --- |
| `addAppointment` | Cliente (reaproveita pelo telefone) + atendimento + mensagem agendada | RN-08, RN-17 |
| `previewCsv` | Lê o CSV e devolve válidas, erros por linha, duplicadas e atrasadas | RN-06, RN-07 |
| `importCsv` | Importa com a declaração única de consentimento | RN-17 |
| `sendNow` | "Disparar agora" | spec §5 |
| `cancelMessage` | Cancela envio pendente | |
| `deleteCustomer` | Exclui os dados do titular (cliente, atendimentos, mensagens, cliques) | LGPD |

## Painel

| Método | Rota | O que faz |
| --- | --- | --- |
| GET | `/api/dashboard?periodo=7d\|30d\|mes` | Enviadas, uso do limite, cliques, avaliações novas, nota, alertas |

## Assinatura (planejado, não implementado)

> **Nenhuma rota `/api/billing/*` existe hoje** em `apps/web/src/app/api` e não há
> checkout nem portal do Stripe: o provedor de cobrança vigente é o **Asaas**
> (ver `docs/billing.md`). Hoje a assinatura é operada só pela biblioteca
> `lib/billing` (início de assinatura C4a e troca de plano C4b-1, sem rota HTTP
> nem tela). As rotas abaixo são especificação futura, a implementar sobre o Asaas:

| Método | Rota | O que faz (planejado) |
| --- | --- | --- |
| POST | `/api/billing/checkout` | (planejado, não implementado) Criaria o checkout de assinatura no Asaas, com os planos vigentes do catálogo (`@anota/shared`): Essencial R$ 29,90/mês e Profissional R$ 59,90/mês |
| POST | `/api/billing/portal` | (planejado, não implementado) Área/link de gestão da assinatura pelo cliente — formato a definir sobre o Asaas (não existe portal do Stripe) |

## Rotas públicas

`/r/[token]` está implementada (route handler). `/sair/[token]` ainda não: o descadastro hoje é pela resposta SAIR.

| Método | Rota | O que faz | Regras |
| --- | --- | --- | --- |
| GET | `/r/[token]` | Registra clique e redireciona (302) para o `review_url` | RN-10 |
| GET | `/sair/[token]` | Página de descadastro | |
| POST | `/sair/[token]` | Confirma o descadastro | RN-12 |

## Webhooks

Todo webhook: valida a assinatura/segredo, grava em `webhook_events` (`provider` + `external_id` únicos) e só então processa. Evento repetido **já processado** responde `200` sem reprocessar; evento repetido cuja tentativa anterior falhou (`processed_at` nulo) é reprocessado, para que a reentrega do provedor não perca o efeito (ex.: um opt-out).

Asaas (`POST /api/webhooks/asaas`):
- Autenticação: cabeçalho `asaas-access-token` comparado em tempo constante com `ASAAS_WEBHOOK_TOKEN` (sem ele configurado: `503`; token errado: `401`). O Asaas não assina o corpo: use HTTPS e, se possível, allowlist de IP na borda.
- Corpo validado com Zod e normalizado por `normalizeAsaasEvent`: inválido → `400`; irrelevante/desconhecido e `PAYMENT_CONFIRMED` de Pix/boleto → `200 {ignored:true}` sem gravar.
- Eventos financeiros, de conciliação e de disputa: gravados em `webhook_events` (id do evento do Asaas = `external_id`; só metadados: ids, valor em centavos, vencimentos, forma de pagamento, motivo, `dateCreated` e `externalReference` só nos formatos do produto) **antes** da resposta. Falha ao gravar → `500` (o Asaas reenvia). Mesmo id de evento → `duplicate: true`.
- Depois de gravar, processa só esse evento (`claim_billing_event` → `apply_payment_event` → `finish/fail_billing_event` com o `lock_token`) e responde `200 {received, duplicate, processed, result, queue}`. Se houver evento anterior pendente do mesmo pagamento, não processa (o job aplica na ordem). Falha de processamento não vira erro HTTP: o evento fica pendente para a reentrega ou o job `/api/jobs/billing-events`.
- Vínculo: assinatura por `subscriptions.provider_subscription_id`; pacote por `externalReference` `pack:<business_id>:<purchase_id>` (dois uuids gerados pelo servidor); plano e pacote identificados pelo valor (o banco revalida). Sem vínculo ou sem a próxima cobrança gerada no Asaas: pendente (nova tentativa). Pagamento já registrado usa o ciclo gravado em `payments`, sem consultar o Asaas. Conciliação (reembolso parcial, estorno em andamento, restauração, recebimento em dinheiro desfeito, forma de pagamento não vendida) e disputa: `reconcile_*`, sem alterar créditos.

Z-API (LGPD): o `payload` gravado é só um registro mínimo de metadados, nunca o corpo recebido. Mensagens recebidas que não são pedido de descadastro (conversas comuns, mensagens do próprio negócio, grupos) respondem `200 {ignored:true}` e não são gravadas nem processadas. Para o SAIR grava-se `{instanceId, messageId, command: "opt_out", momment}`, sem texto nem telefone; para status, `{instanceId, status, ids, momment}`; para conexão/desconexão, `{instanceId, connected | error, momment}`. Erros registrados em `webhook_events.error` e nos logs não contêm telefone nem texto.

| Rota | Origem | Eventos | Efeito |
| --- | --- | --- | --- |
| `/api/webhooks/zapi?secret=` | Z-API (implementado) | conexão / desconexão | Atualiza `whatsapp_connections.status`; alerta (RN-14) |
| | | status da mensagem | Preenche `delivered_at`, `read_at` |
| | | mensagem recebida | Detecta SAIR / PARAR / STOP e cria `opt_outs` (RN-12) |
| `/api/webhooks/asaas` | Asaas (implementado) | `PAYMENT_*` (cobranças) | Normaliza (`asaas-events`), grava metadados em `webhook_events` e processa a fila via `apply_payment_event` (ver abaixo) |

## Jobs (pg_cron → route handler protegido por `CRON_SECRET`)

Implementado: `GET|POST /api/jobs/send` com `Authorization: Bearer <CRON_SECRET>`, a cada 1 minuto. Resposta: `{ ok, claimed, sent, skipped, held, rescheduled, retry, failed, ms }`. Agendamento: `supabase/cron/schedule-send.sql` (pg_cron + pg_net). Na Vercel, o Cron por minuto exige plano Pro.

Implementado: `GET|POST /api/jobs/billing-events` com `Authorization: Bearer <CRON_SECRET>`, a cada 5 minutos (`supabase/cron/schedule-billing-events.sql`). Resposta só com contagens: `{ ok, claimed, finished, failed, lost, batches, attention: { retrying, exhausted, reconciliation }, ms }`; `401` sem o segredo; `500` se a fila ou a view falharem.

Implementado: `GET|POST /api/jobs/subscription-lifecycle` com `Authorization: Bearer <CRON_SECRET>`, a cada hora (`supabase/cron/schedule-subscription-lifecycle.sql`). Chama `run_subscription_lifecycle()` (C4d): transições vencidas da RN-16 (`trialing` → `expired`; `past_due` além da tolerância → `canceled`, encerrando a linha ativa do histórico) e `paused_billing` com mais de 72h → `skipped_stale`. Resposta só com contagens: `{ ok, trialExpired, graceCanceled, billingRowsEnded, stalePaused, ms }`; `401` sem o segredo; `500` se a função falhar.

Implementado: `GET|POST /api/jobs/plan-change-sync` com `Authorization: Bearer <CRON_SECRET>`, a cada 5 minutos (`supabase/cron/schedule-plan-change-sync.sql`). Retoma sincronizações de troca de plano pendentes (C4b-1, E3): seleciona pedidos de `subscription_plan_changes` com `sync_state = 'pending'`, sem reserva vigente e sem atividade há pelo menos 5 minutos, e chama `syncPlanChange` para cada um (até 10 por execução; a reserva com token do claim garante uma sincronização por vez). Resposta só com contagens: `{ ok, selected, done, pending, failed, inProgress, quarantine, nothing, errors, ms }`; `401` sem o segredo; `500` se a seleção falhar.

Implementado: `GET|POST /api/jobs/pack-purchases` com `Authorization: Bearer <CRON_SECRET>`, a cada 5 minutos (`supabase/cron/schedule-pack-purchases.sql`). Retoma compras de pacote com criação incerta (C4e): seleciona compras de `pack_purchases` pendentes, sem cobrança vinculada, com o marcador de criação há pelo menos 5 minutos e sem reserva vigente, e reconcilia cada uma pela busca no provedor (até 10 por execução; nunca cria cobrança — a reserva com token do claim garante uma reconciliação por vez). Resposta só com contagens: `{ ok, selected, linked, alreadyCharged, unconfirmed, inProgress, nothing, conflicts, errors, ms }`; `401` sem o segredo; `500` se a seleção falhar.

| Job | Frequência | Rota | O que faz |
| --- | --- | --- | --- |
| Worker de envio | a cada 1 min | `/api/jobs/send` | Processa a fila na ordem de checagem da `spec.md` §5 |
| Eventos financeiros | a cada 5 min | `/api/jobs/billing-events` | Retoma pendentes de `webhook_events` (C3d, `docs/billing.md`) |
| Ciclo de vida da assinatura | a cada 1 h | `/api/jobs/subscription-lifecycle` | Transições vencidas da RN-16 e `paused_billing` > 72h → `skipped_stale` (C4d, `docs/billing.md`) |
| Retomada de troca de plano | a cada 5 min | `/api/jobs/plan-change-sync` | Retoma sincronizações pendentes de `subscription_plan_changes` (C4b-1, `docs/billing.md`) |
| Retomada de compras de pacote | a cada 5 min | `/api/jobs/pack-purchases` | Reconcilia compras de `pack_purchases` com criação incerta, pela busca no provedor (C4e, `docs/billing.md`) |
| Avaliações | diário, 6h | `/api/jobs/reviews` (planejado, não implementado) | Grava `review_snapshots` (RN-15) |
| Trial | diário, 9h | `/api/jobs/trial` (planejado, não implementado) | Só os avisos dos dias 5 e 7 — marcar `expired` (RN-16) é do job de ciclo de vida (C4d, implementado) |
| Retenção de cliques | diário, 3h17 (Brasília) | pg_cron → `purge_click_events()` (implementado; `supabase/cron/schedule-cleanup.sql`) | Apaga `click_events` com mais de 90 dias (LGPD) |
| Limpeza de descartadas | diário, 3h27 (Brasília) | pg_cron → `purge_stale_messages()` (implementado, E2; `supabase/cron/schedule-cleanup.sql`) | Apaga mensagens em `skipped_stale` com mais de 90 dias (LGPD) — sem rota HTTP: é função pura de banco, como a retenção de cliques |
| Purga de contas | diário, 3h37 (Brasília) | pg_cron → `purge_deleted_accounts()` (implementado, E2; `supabase/cron/schedule-cleanup.sql`) | Contas excluídas há mais de 30 dias: apaga os dados pessoais, anonimiza a linha do negócio e preserva opt-outs e o histórico financeiro (LGPD) |

O worker de envio deve pegar mensagens com `select … for update skip locked` para não enviar a mesma mensagem duas vezes se duas execuções se sobrepuserem.
