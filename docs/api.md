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

## Clientes e atendimentos

| Método | Rota | O que faz | Regras |
| --- | --- | --- | --- |
| GET | `/api/clientes?busca=&status=&pagina=` | Lista atendimentos com status do envio | |
| POST | `/api/atendimentos` | Cria cliente (ou reaproveita) + atendimento + mensagem agendada | RN-08, RN-09, RN-17 |
| POST | `/api/atendimentos/import/preview` | Recebe o CSV e devolve linhas válidas, erros e duplicadas | RN-06, RN-07 |
| POST | `/api/atendimentos/import/:id/confirm` | Confirma a importação com a declaração de consentimento | RN-17 |
| POST | `/api/messages/:id/cancel` | Cancela envio `scheduled` | |
| POST | `/api/messages/:id/retry` | Reagenda envio `failed` | RN-13 |
| POST | `/api/messages/:id/reviewed` | Marca ou desmarca "avaliou" | RN-15 |
| DELETE | `/api/clientes/:id` | Exclui os dados do titular (cliente, atendimentos, mensagens) | RN-12 |

Exemplo — `POST /api/atendimentos`:

```json
{
  "name": "Ana Souza",
  "phone": "(21) 99999-1234",
  "servedAt": "2026-12-05T14:30:00-03:00",
  "consent": true
}
```

Resposta `201`:

```json
{
  "appointmentId": "6f1c…",
  "messageId": "9a2e…",
  "status": "scheduled",
  "scheduledFor": "2026-12-05T16:30:00-03:00"
}
```

## Painel

| Método | Rota | O que faz |
| --- | --- | --- |
| GET | `/api/dashboard?periodo=7d\|30d\|mes` | Enviadas, uso do limite, cliques, avaliações novas, nota, alertas |

## Assinatura

| Método | Rota | O que faz |
| --- | --- | --- |
| POST | `/api/billing/checkout` | Cria sessão do Stripe Checkout (`plan`: `monthly` R$ 29,90 ou `annual` R$ 250,00) |
| POST | `/api/billing/portal` | Abre o portal do cliente Stripe |

## Rotas públicas

| Método | Rota | O que faz | Regras |
| --- | --- | --- | --- |
| GET | `/r/[token]` | Registra clique e redireciona (302) para o `review_url` | RN-10 |
| GET | `/sair/[token]` | Página de descadastro | |
| POST | `/sair/[token]` | Confirma o descadastro | RN-12 |

## Webhooks

Todo webhook: valida a assinatura/segredo, grava em `webhook_events` (`provider` + `external_id` únicos) e só então processa. Evento repetido responde `200` sem reprocessar.

| Rota | Origem | Eventos | Efeito |
| --- | --- | --- | --- |
| `/api/webhooks/zapi` | Z-API | conexão / desconexão | Atualiza `whatsapp_connections.status`; alerta (RN-14) |
| | | status da mensagem | Preenche `delivered_at`, `read_at` |
| | | mensagem recebida | Detecta SAIR / PARAR / STOP e cria `opt_outs` (RN-12) |
| `/api/webhooks/stripe` | Stripe | `checkout.session.completed`, `invoice.paid`, `invoice.payment_failed`, `customer.subscription.updated`, `customer.subscription.deleted` | Atualiza `subscriptions` (RN-16) |

## Jobs (pg_cron → route handler protegido por `CRON_SECRET`)

| Job | Frequência | Rota | O que faz |
| --- | --- | --- | --- |
| Worker de envio | a cada 1 min | `/api/jobs/send` | Processa a fila na ordem de checagem da `spec.md` §5 |
| Avaliações | diário, 6h | `/api/jobs/reviews` | Grava `review_snapshots` (RN-15) |
| Trial | diário, 9h | `/api/jobs/trial` | Avisos dos dias 5 e 7; marca `expired` (RN-16) |
| Limpeza | diário, 3h | `/api/jobs/cleanup` | `skipped_stale` (> 72h), apaga `click_events` > 90 dias, contas excluídas há 30 dias |

O worker de envio deve pegar mensagens com `select … for update skip locked` para não enviar a mesma mensagem duas vezes se duas execuções se sobrepuserem.
