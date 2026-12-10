# Avalia.AI — Modelo de dados

> Schema: `supabase/migrations/` (`20261205000000_initial_schema` → `20261205030100_explicit_grants`).
> Ao alterar o banco, crie uma nova migração e atualize este arquivo.

São 12 tabelas no Postgres do Supabase, todas ligadas a `businesses` por `business_id`, o que isola cada cliente com Row Level Security (RLS). No MVP, 1 usuário = 1 negócio (`businesses.owner_id` único); multiusuário fica para a v2.

## Visão geral

| Tabela | Para que serve | Relações |
| --- | --- | --- |
| `businesses` | Estabelecimento, Google, preferências de envio, limite mensal | 1:1 com `auth.users` |
| `whatsapp_connections` | Instância Z-API conectada | 1:1 com `businesses` |
| `templates` | Texto da mensagem; presets globais com `business_id` nulo | N:1 com `businesses` |
| `customers` | Cliente final: nome, telefone, consentimento | N:1 com `businesses`; único por telefone no negócio |
| `appointments` | Cada atendimento registrado | N:1 com `customers` e `csv_imports` |
| `messages` | O pedido de avaliação e seu ciclo (sem o texto) | 1:1 com `appointments` |
| `click_events` | Cada clique no link curto | N:1 com `messages` |
| `review_snapshots` | Foto diária do total de avaliações e da nota | N:1 com `businesses`; 1 por dia |
| `opt_outs` | Telefones que pediram para sair | N:1 com `businesses` |
| `subscriptions` | Trial e assinatura | 1:1 com `businesses` |
| `billing_subscriptions` | Histórico de assinaturas no provedor (C4a) | N:1 com `businesses` |
| `pack_purchases` | Intenções de compra de pacote adicional (C4e) | N:1 com `businesses` |
| `subscription_plan_changes` | Pedidos de troca de plano (C4b-1) | N:1 com `businesses` |
| `subscription_plan_change_ops` | Tentativas de sincronização de cada pedido com o provedor (C4b-1) | N:1 com `subscription_plan_changes` |
| `csv_imports` | Histórico e erros de cada importação | N:1 com `businesses` |
| `payments` | Cobranças do provedor (assinatura ou pacote) | N:1 com `businesses`; único por `provider` + `provider_payment_id` |
| `credit_grants` | Concessões de créditos (trial, ciclo, pacote, ajuste) com validade | N:1 com `businesses`; 0..1 por `payments` |
| `credit_ledger` | Livro só de inclusão: concessão, consumo, estorno, expiração, revogação | N:1 com `credit_grants`; N:1 com `messages` |
| `webhook_events` | Log idempotente de webhooks (provedor de pagamento, Z-API) | sem FK |

```
auth.users 1─1 businesses 1─1 subscriptions
                   │      1─1 whatsapp_connections
                   ├─N templates
                   ├─N review_snapshots
                   ├─N opt_outs
                   ├─N csv_imports 1─N appointments
                   └─N customers 1─N appointments 1─1 messages 1─N click_events
```

## Tabelas

### `businesses`

| Coluna | Tipo | Regra |
| --- | --- | --- |
| `id` | uuid PK | |
| `owner_id` | uuid FK `auth.users`, único | dono da conta |
| `name` | text | 2–60 caracteres; `{nome_negocio}` |
| `segment` | `segment_t` | salao, barbearia, estetica, odontologia, outro |
| `city`, `state` | text, char(2) | busca no Google |
| `phone_e164` | text | telefone do negócio (opcional) |
| `owner_whatsapp_e164` | text | recebe alertas |
| `google_place_id`, `google_place_name`, `google_address` | text | Places API |
| `review_url` | text | link de destino do `/r/[token]` |
| `delay_minutes` | int | 60–2880, padrão 120 (RN-08) |
| `send_window_start`, `send_window_end` | time | padrão 09:00–20:00 |
| `send_weekdays` | smallint[] | padrão seg–sáb (`{1..6}`, 0 = domingo) |
| `default_service_time` | time | hora usada no CSV sem hora (RN-06) |
| `timezone` | text | `America/Sao_Paulo` |
| `monthly_send_limit` | int | padrão 500 (RN-18) |
| `onboarding_step` | smallint | último passo do onboarding concluído (0–4) |
| `onboarding_completed_at`, `activated_at` | timestamptz | fim do onboarding; ativação (RN-04) |
| `terms_version`, `terms_accepted_at` | text, timestamptz | aceite dos termos (nulos até o aceite, no caso de login Google) |
| `deleted_at` | timestamptz | exclusão de conta (apagar em 30 dias) |
| `purged_at` | timestamptz | purga da conta excluída concluída (E2): dados pessoais apagados e linha anonimizada (ver "Retenção e purga" em `click_events`) |

Trigger `on_auth_user_created` (em `auth.users`) cria o negócio a partir do `raw_user_meta_data` do cadastro (`business_name`, `owner_whatsapp`, `terms_version`, `terms_accepted_at`; nome padrão "Meu negócio"). Em seguida, o trigger `businesses_create_trial` cria a linha em `subscriptions` com status `trialing` e 7 dias de trial (RN-01).

### `whatsapp_connections`

`provider` (`zapi` | `meta_cloud`), `instance_id` (único), `instance_token_secret_id` (referência ao Supabase Vault — nunca o token em texto puro), `phone_e164`, `status` (`pending_qr`, `connected`, `disconnected`, `error`, `banned` — ver `spec.md` §5.1), `last_error` (motivo mostrado ao dono), `status_changed_at`, `webhooks_registered_at` (webhooks da Z-API apontados para o app), `last_alert_at`.

### `templates`

`business_id` nulo = preset global (3 linhas inseridas pela migração). `body` com no máximo 600 caracteres e obrigatoriamente com `{link_avaliacao}`. Apenas 1 template `is_active` por negócio (índice único parcial). No onboarding, o preset escolhido é **copiado** para o negócio com `is_active = true`.

### `customers`

| Coluna | Tipo | Regra |
| --- | --- | --- |
| `name` | text | 2–60 caracteres |
| `phone_e164` | text | E.164 validado por regex; único por negócio |
| `consent_at` | timestamptz | obrigatório para disparar (RN-17) |
| `consent_source` | `consent_source_t` | manual, csv_declaration, test |

`consent_at` e `consent_source` são preenchidos juntos ou ficam ambos nulos.

### `appointments`

`customer_id`, `served_at` (data/hora do atendimento, UTC), `source` (`manual`, `csv`, `test`), `csv_import_id` opcional.

### `messages`

| Coluna | Tipo | Regra |
| --- | --- | --- |
| `appointment_id` | uuid FK, único | 1 mensagem por atendimento |
| `customer_id`, `template_id` | uuid FK | template usado (o texto não é salvo) |
| `status` | `msg_status_t` | ver `spec.md` §5 |
| `scheduled_for` | timestamptz | RN-08 |
| `token` | text único | 8 caracteres alfanuméricos, link `/r/{token}` |
| `attempts`, `next_attempt_at`, `failed_reason` | | RN-13 |
| `provider_message_id` | text | id da Z-API, liga os webhooks de status |
| `sent_at`, `delivered_at`, `read_at` | timestamptz | enviado / entregue / lido |
| `first_clicked_at`, `click_count` | | RN-10 |
| `reviewed_marked_at` | timestamptz | "avaliou" marcado pelo dono |
| `is_test` | boolean | envio de teste, fora das métricas e do limite |
| `claimed_at` | timestamptz | quando o worker reservou a mensagem (`sending`) |

Escrita apenas pelo servidor (service role): o navegador só lê.

### `click_events`

`message_id`, `business_id`, `clicked_at`, `user_agent`, `ip_hash` (SHA-256 com `CLICK_IP_HASH_SALT`), `is_bot`. Linhas com mais de 90 dias são apagadas pelo job de limpeza.

Retenção (LGPD): `purge_click_events()` apaga, em lotes, os cliques com mais de 90 dias (prazo fixo); `messages.first_clicked_at` é preservado. Agendado diariamente por pg_cron (`supabase/cron/schedule-cleanup.sql`).

Retenção e purga (LGPD, E2) — mesmo agendamento diário (`supabase/cron/schedule-cleanup.sql`):
- `purge_stale_messages()`: apaga, em lotes com teto por execução, as mensagens em `skipped_stale` (status final) com `created_at` há mais de 90 dias. A spec não define prazo de retenção para a mensagem descartada (o "> 72h" é quando ela vira `skipped_stale`); os 90 dias seguem a retenção dos cliques — decisão técnica registrada no relatório da E2. Lançamentos do `credit_ledger` ligados perdem o `message_id` (FK `set null`) e permanecem.
- `purge_deleted_accounts(max_accounts = 100)`: contas com `deleted_at` há mais de 30 dias, até o teto por execução (as mais antigas primeiro). **Apaga:** `click_events`, `messages`, `appointments`, `customers`, `csv_imports`, `review_snapshots`, `templates` do negócio e `whatsapp_connections`. **Preserva:** `opt_outs` (o descadastro continua valendo) e o histórico financeiro/legal (`payments`, `credit_grants`, `credit_ledger` — com `message_id` anulado pela FK —, `subscriptions`, `billing_subscriptions`, `subscription_plan_changes` e ops). A linha de `businesses` **não é apagada**: todas essas tabelas a referenciam com `on delete cascade`, então apagar a linha destruiria o que deve ser preservado; em vez disso ela é **anonimizada** (`name = 'Conta excluída'`, contatos e dados do Google nulos) e marcada com `purged_at`. `owner_id` fica: é **identificador direto** da pessoa enquanto o usuário existir em `auth.users` — retido porque é a âncora dos registros financeiros preservados (apagar o usuário em `auth.users` cascatearia para `businesses` e destruiria esse histórico); a eliminação da identidade em `auth.users`, depois do prazo de retenção do histórico financeiro, é passo operacional da E11, fora da função.

### `review_snapshots`

1 linha por negócio por dia: `total_reviews`, `rating`. Base do indicador "Avaliações novas" (RN-15).

### `opt_outs`

`phone_e164` + `source` (`whatsapp_reply`, `link`, `owner`). Único por negócio. Sobrevive à exclusão do cliente, para o descadastro continuar valendo. Hoje só `whatsapp_reply` é gravado pelo código (webhook Z-API, RN-12); `link` refere-se à página `/sair/[token]`, que não será construída (decisão E10), e `owner` não tem produtor atual — os dois valores existem no enum histórico (`20261205000000_initial_schema.sql`) e seguem sem uso.

### `subscriptions`

`status` (`trialing`, `active`, `past_due`, `expired`, `canceled`), `plan` (`essencial`, `profissional`; `monthly` e `annual` são planos antigos, fora de venda, mantidos no histórico), `current_period_start`, `trial_ends_at`, `current_period_end`, `billing_provider` (padrão `asaas` para novas linhas; linhas existentes mantêm o provedor gravado), `provider_customer_id`, `provider_subscription_id`, `grace_until` (fim da tolerância de `past_due`), `pending_plan` (plano agendado para a próxima cobrança: checkout da C4a ou troca de plano da C4b; só plano vendável), `cancel_requested_at` (pedido de cancelamento, gravado pela C4b-2; bloqueia a troca de plano), `cancel_at` (date, C4b-2/E7: primeiro dia não coberto pelo ciclo pago = `current_period_end` na data do pedido; o `endDate` do provedor é `cancel_at` − 1 dia), `cancel_provider_confirmed_at` (C4b-2/E7, gravado pela C4b-3/E8: quando a efetivação confirmar o `endDate` no provedor por leitura; o lifecycle só finaliza com ele preenchido), `cancel_effectuate_locked_until`/`cancel_effectuate_token` (C4b-3/E8: reserva da efetivação). Escrita só pelo servidor, via `apply_payment_event`, `begin_subscription_checkout` e `link_billing_subscription` (e, nas próximas etapas, troca de plano e cancelamento). As transições por prazo da RN-16 (`trialing` vencido → `expired`; `past_due` além da tolerância → `canceled`) são do job da C4d, `run_subscription_lifecycle`. `provider_subscription_id` aponta só para a assinatura **vigente**; as anteriores ficam em `billing_subscriptions`.

### `subscription_plan_changes`

Pedidos de troca de plano (C4b-1), nunca apagados: `from_plan`, `to_plan`, `direction` (`upgrade`/`downgrade`), `from_price_cents`, `to_price_cents` (catálogo `plan_offer`), `requested_by`, `confirmed_at` (obrigatório no upgrade), `status`, `sync_state` (`pending`/`done`/`failed`), reserva de sincronização (`sync_token`, `sync_locked_until`), `sync_attempts`, `last_sync_error` e datas.

- `status`: `requested` (pending_plan gravado) → `synced` (novo valor confirmado no provedor) → `applied` (pagamento do novo plano aplicado; marcado por trigger quando `subscriptions.plan` passa a `to_plan`, inclusive durante `reverting`, caso em que o token da reversão é invalidado e uma nova sincronização com o valor aplicado fica pendente); ou `reverting` → `reverted` (pending_plan limpo só na confirmação); ou `abandoned` (terminal, C4b-2/E7: a finalização do cancelamento — a pedido ou por tolerância vencida — abandona os pedidos abertos, para não deixar órfão M-2 bloqueando a reassinatura).
- `applied` com `sync_state` pendente ainda é sincronizado (após a quarentena, se houver reversão incerta) e conta como pedido em aberto para `request_plan_change`. `sync_reopened_at`: última reabertura manual.
- No máximo um pedido em aberto (`requested`/`synced`/`reverting`) por negócio; dados do pedido imutáveis (trigger).
- `subscription_plan_change_ops`: uma linha por tentativa de sincronização (`apply`/`revert`, valor-alvo, resultado `done`/`uncertain`/`unavailable`/`refused`/`mismatch`, erro técnico) e por reabertura manual (`reopen`/`reopened`). Só inclusão.
- RLS ativa sem policies; escrita só pelas funções abaixo.

### `subscription_cancellation_ops`

Operações de cancelamento local (C4b-2, etapa E7) e efetivação no provedor (C4b-3, etapa E8), nunca apagadas. Uma linha por operação: `business_id`, `kind` (`request`/`revert`/`effectuate`/`finalize`), `outcome` (`ok`/`refused`/`done`/`uncertain`/`unavailable`/`mismatch`), `error` (motivo técnico, quando houver), `detail` (jsonb, C4b-3: o que a efetivação fez — `endDate` aplicado, cobranças removidas/restauradas), `created_at`. `request`/`revert` são gravadas por `request_subscription_cancellation`/`revert_subscription_cancellation` (só `ok`/`refused` — `duplicate`/`not_requested`/`already_canceled` não gravam linha, como o `duplicate` da troca de plano); `finalize` é gravada por `run_subscription_lifecycle` quando finaliza o pedido. `effectuate` é gravada por `finish_cancel_effectuation` (uma linha por tentativa; `done` move o flag, os demais outcomes só registram). Só inclusão; RLS ativa sem policies; escrita só pelas funções abaixo.

### `billing_subscriptions`

Histórico de assinaturas no provedor (C4a). Uma linha por tentativa de assinar: `provider`, `plan` (vendável), `status` (`pending` = checkout aberto sem assinatura no provedor; `active` = assinatura vinculada; `ended` = encerrada, C4d), `provider_customer_id`, `provider_subscription_id`, `created_at`, `linked_at`, `ended_at`, `checkout_token` e `checkout_locked_until` (reserva de execução do checkout: um executor por vez), `customer_create_started_at` e `subscription_create_started_at` (criação iniciada no provedor e ainda não confirmada: bloqueia nova criação).

- Invariante de vínculo por status (`billing_subscriptions_status_link_check`, emendada na C4d/E1 sobre a constraint original da C4a): `pending` → `provider_subscription_id` nulo; `active` → id presente; `ended` → qualquer um dos dois (`active` encerrada tem id; `pending` encerrada não tem — tentativa encerrada sem assinatura no provedor).
- Reativação do vínculo (E5.1, A-1 do scan 2026-12-08): quando um pagamento confirmado reativa a assinatura (`expired` → `active`), o `apply_payment_event` reativa também a linha `ended` da própria assinatura vigente (volta a `active`, `ended_at` limpo) — **só se não houver outra linha aberta do negócio** (guarda contra a corrida com um novo checkout iniciado enquanto `expired`). O ramo histórico (C4f) nunca reativa vínculo, e assinatura `canceled` não reativa por pagamento (vai para conciliação; a reassinatura por `begin` é o caminho).
- O `id` da linha é o `externalReference` da assinatura no Asaas, constante durante todo o checkout (reconciliação de criação incerta).
- No máximo uma linha em aberto (`pending`/`active`) por negócio; `provider_subscription_id` único por provedor.
- Ids do provedor, plano, provedor e negócio nunca são trocados depois de gravados (trigger); a linha nunca é apagada.
- Escrita só pelas funções abaixo (service role); RLS ativa sem policies.

### `pack_purchases`

Intenções de compra de pacote adicional (C4e), nunca apagadas. Uma linha por compra: `provider`, `plan` (vendável — o pacote é o adicional desse plano), `credits` e `amount_cents` (do catálogo `plan_offer` no momento da compra), `method` (forma de pagamento informada por quem chama), `status` (`pending` = cobrança ainda não vinculada; `charged` = cobrança criada e vinculada, aguardando o pagamento na C3; `failed` = criação comprovadamente recusada pelo provedor, com `failed_at` e o motivo técnico em `last_error`), `provider_customer_id` (o cliente vinculado pelo checkout da C4a, copiado no `begin`), `provider_charge_id`, `charge_create_started_at` (criação da cobrança iniciada e ainda não confirmada: bloqueia nova criação), `purchase_token` e `purchase_locked_until` (reserva de execução: um executor por vez), `linked_at`.

- O `id` da linha é o `purchase_id` do `externalReference` da cobrança avulsa: `"pack:<business_id>:<purchase_id>"` (formato que o webhook da C3 reconhece).
- Invariantes: `(status = 'charged') = (provider_charge_id is not null)`; `(status = 'failed') = (failed_at is not null)`; `provider_charge_id` único por provedor.
- No máximo **uma compra `pending` por negócio** (índice único parcial): tentativas repetidas reaproveitam a mesma linha e a mesma referência — é a base da anti-duplicidade da criação incerta (ver `docs/billing.md` §C4e).
- Ids do provedor e os dados da compra (negócio, provedor, plano, créditos, valor, forma de pagamento) nunca são trocados depois de gravados (trigger).
- O resultado financeiro **não** fica aqui: pagamento e concessão `pack` são de `payments`/`credit_grants`, via `apply_payment_event`.
- Escrita só pelas funções abaixo (service role); RLS ativa sem policies.

### `csv_imports`

Contadores (`total_rows`, `valid_rows`, `error_rows`, `duplicate_rows`), `errors` em jsonb (`[{linha, motivo}]`), `consent_declared_at` (declaração de consentimento da RN-17) e `confirmed_at`.

### `payments`

Uma linha por cobrança do provedor, independente de qual seja (`provider` + `provider_payment_id` únicos). `kind` = `subscription` (exige `period_start`/`period_end` do ciclo pago) ou `pack` (exige `credits`). `status`: `pending`, `overdue`, `paid` (exige `paid_at`), `failed`, `refunded`, `canceled`. Escrita só pelo servidor, via `apply_payment_event`; o dono lê o próprio histórico. Pagamentos nunca são apagados.

#### `apply_payment_event` — transições aceitas

Evento normalizado (`confirmed`, `overdue`, `refunded`, `canceled`, `restored` — E7), processado numa transação com trava na assinatura do negócio (a mesma de `reserve_credit`) e na linha do pagamento.

**Ciclo da assinatura** — recebido como datas civis de vencimento (`YYYY-MM-DD`) da recorrência no provedor: `p_due_date` (vencimento desta cobrança = início, incluído) e `p_next_due_date` (vencimento da próxima = fim, excluído). As datas viram meia-noite de `America/Sao_Paulo` com `timestamp AT TIME ZONE` (`sp_midnight`), sem depender do TimeZone da sessão; não há soma presumida de "1 mês". Coerência exigida:
- `p_next_due_date` no mês civil seguinte ao de `p_due_date` (`rejected_period`);
- sem sobreposição com ciclos já registrados do negócio, inclusive mesmo início com outro fim (`rejected_cycle_overlap`);
- sem lacuna menor que um passo mensal entre ciclos vizinhos (`rejected_cycle_gap`); lacuna de um mês ou mais é aceita (cobrança cujo evento ainda não chegou ou não foi paga), e o ciclo que faltava precisa encaixar exatamente.
- **Limitação:** o dia exato do próximo vencimento em meses curtos (vencimentos nos dias 29–31) segue a regra do Asaas, que a documentação não descreve. O banco não inventa essa regra; usa as datas informadas pelo provedor. Validar no sandbox antes da produção.

**Plano esperado** — assinatura só aplica o plano igual ao atual ou ao `pending_plan` registrado antes (pela ação de assinar/trocar de plano, C4). Qualquer outro plano vendável com valor correto: `reconcile_unexpected_plan`.

| Status atual → evento | `confirmed` | `overdue` | `refunded` | `canceled` | `restored` (E7) |
| --- | --- | --- | --- | --- | --- |
| (novo) / `pending` | `paid` + concessão | `overdue` | `refunded` (reconcile: sem confirmação) | `canceled` | duplicate (já pendente) / `applied` (criado agora como `pending`) |
| `overdue` | `paid` + concessão | duplicate | `refunded` (reconcile) | `canceled` | duplicate |
| `paid` | duplicate | ignored_stale | `refunded` + revoga o saldo restante | reconcile (continua `paid`) | ignored_stale |
| `refunded` | ignored_stale | ignored_stale | duplicate | ignored_stale | ignored_stale |
| `canceled` | ignored_stale | ignored_stale | `refunded` (reconcile) | duplicate | `pending` (ou `overdue`, se o vencimento já passou) |

- Validação antes de gravar (senão `rejected_<motivo>`, nada é gravado): negócio existe; provedor igual ao vinculado à assinatura; plano vendável; valor = catálogo (`plan_offer`); assinatura com ciclo de exatamente 1 mês e o mesmo `provider_subscription_id`; pacote com a quantidade do catálogo e sem ciclo; o mesmo pagamento nunca muda de negócio, tipo, plano, valor ou ciclo.
- **Evento tardio de assinatura anterior (C4f, etapa E5):** se o `provider_subscription_id` do evento difere do vigente mas consta de `billing_subscriptions` **deste** negócio (único por provedor + id), o evento cai no ramo histórico, que dispensa a validação de ciclo/continuidade e nunca escreve em `subscriptions`: `refunded`/`overdue`/`canceled` atuam só sobre o pagamento já registrado (o estorno revoga o saldo restante da concessão daquele pagamento, como no caminho vigente); `confirmed` de pagamento existente registra o fato (`paid` + `paid_at`) sem concessão, com resultado `reconcile_historical_payment`; qualquer evento de pagamento **desconhecido** da assinatura anterior não é registrado em `payments` e conclui `reconcile_historical_payment`. Assinatura diferente da vigente e fora do histórico do negócio continua `rejected_subscription`.
- Assinatura confirmada: cota `plan_cycle` de `plan_credits(plan)` válida de `period_start` a `period_end` (não acumula; pagamento antecipado não libera crédito antes do ciclo). `pending_plan` é limpo quando o plano pago é ele. Segundo pagamento do mesmo ciclo: registrado como pago, sem segunda cota (`reconcile_duplicate_cycle`). A assinatura só avança: vira `active` no ciclo pago se ele for igual ou posterior ao vigente; pagamento de ciclo anterior não regride. Assinatura `canceled` não é reativada (`reconcile_canceled_subscription`) — a guarda fica **antes** da concessão (correção M-1, E7).
- **Cancelamento a pedido (C4b-2, E7):** pagamento de assinatura (`confirmed`/`overdue`) de ciclo iniciado em `cancel_at` ou depois não concede nem avança o período — registrado como `paid`/`overdue`, retorno `reconcile_payment_after_cancel`. O ciclo vigente (iniciado antes de `cancel_at`) ainda concede.
- **Restauração (E7):** `restored` (`PAYMENT_RESTORED`) devolve `canceled` → `pending` (ou `overdue`, com a mesma transição de `past_due` do ramo `overdue` e a mesma guarda `cancel_at`); pagamento desconhecido da vigente é registrado como `pending` (o `PAYMENT_DELETED` pode ter se perdido — D12); desconhecido da histórica vai para conciliação. Não verifica `expected_plan` nem a guarda de conta excluída (não concede nem reativa).
- Pacote confirmado: concessão `pack` válida por 30 dias a partir do pagamento.
- Vencido (assinatura `active`/`past_due`, plano esperado, ciclo igual ou posterior ao vigente): `past_due` com `grace_until` = vencimento + 7 dias, meia-noite de São Paulo (mantém a menor). Não concede cota.

**Resultados que exigem tratamento operacional** (o resultado não é gravado no banco nesta etapa; o webhook da C3 vai registrá-lo em `webhook_events` e alertar):

| Resultado | O que foi gravado | Créditos | Ação esperada |
| --- | --- | --- | --- |
| `reconcile_duplicate_cycle` | pagamento `paid` de um ciclo que já tinha cota | nenhum adicional | estornar a cobrança duplicada no provedor |
| `reconcile_unexpected_plan` | pagamento `paid`/`overdue` com plano diferente do atual e do `pending_plan`; assinatura intacta | nenhum | conferir a assinatura no provedor; estornar ou registrar a troca e conceder ajuste manual |
| `reconcile_refund_without_confirmation` | pagamento `refunded` sem confirmação anterior | nenhum | conferir no provedor |
| `reconcile_paid_payment_canceled` | pagamento continua `paid` | mantidos | conferir no provedor |
| `reconcile_canceled_subscription` | pagamento `paid` e cota do ciclo; assinatura continua `canceled` | cota do ciclo | decidir reativação ou estorno |
| `reconcile_historical_payment` | evento de assinatura anterior (C4f): pagamento existente confirmado é marcado `paid` sem concessão; pagamento desconhecido não é registrado | nenhum | conferir a assinatura anterior no provedor; estornar a cobrança ou conceder ajuste manual |

Até a C3, esses casos podem ser encontrados por consulta: pagamento de assinatura `paid` sem concessão ligada (`credit_grants.payment_id`) = ciclo duplicado ou plano inesperado.
- Estorno de pagamento pago: revoga o saldo restante da concessão (0 se tudo foi consumido, o que encerra a concessão); o consumido não volta. Estorno parcial e chargeback: tratamento definido no webhook (C3).

### `credit_grants`

Cada concessão: `source` (`trial`, `plan_cycle`, `pack`, `adjustment`), `plan`, `payment_id`, `quantity`, `remaining`, `period_start` (trial e ciclo), `valid_from`, `expires_at`.

- Unicidade: uma concessão por pagamento; uma `plan_cycle` por negócio e `period_start`; um `trial` por negócio. Pacote exige pagamento do mesmo negócio (FK composta).
- `remaining` nasce igual a `quantity` e só muda por lançamento no ledger (trigger); `check (remaining between 0 and quantity)` impede saldo negativo.
- Só inclusão para o servidor (sem UPDATE/DELETE); o dono só lê.
- Elegibilidade por tipo (`credit_grant_eligible`, C4a), usada por `reserve_credit` e `available_credits`:
  - `trial`: enquanto `trial_ends_at` não passou **e** nenhuma `plan_cycle` começou (não acumula com a franquia paga);
  - `plan_cycle`: assinatura `active`, ou `past_due` dentro de `grace_until`;
  - `pack`: só a própria validade (30 dias), em qualquer status da assinatura;
  - `adjustment`: regra anterior (trial vigente, `active` ou `past_due` na tolerância).

### `credit_ledger`

Livro só de inclusão (sem UPDATE/DELETE para nenhum papel da API). `entry_type` e sinal de `amount`: `grant` (+, gerado automaticamente ao criar a concessão), `consume` (−), `refund` (+), `expire` (−), `revoke` (−).

- Uma mensagem consome cada concessão no máximo uma vez, mas pode consumir de várias; o par `grant_id` + `message_id` rastreia exatamente o que foi usado.
- Consumo só dentro da validade (`valid_from` ≤ agora < `expires_at`). Estorno: um por par concessão/mensagem e nunca maior que o consumido.
- Expiração e revogação: uma por concessão e sempre do saldo restante inteiro (zeram a concessão); depois disso a concessão fica encerrada, sem consumo nem estorno.
- Consumo e estorno exigem `message_id` do mesmo negócio. Se o titular for excluído (LGPD), `message_id` vira nulo e o lançamento financeiro permanece.
- Saldo do negócio = soma de `remaining` das concessões válidas (`now()` entre `valid_from` e `expires_at`). Concessão utilizável = aberta (sem `expire`/`revoke`), vigente e com saldo.
- No máximo **um consumo em aberto por mensagem** (consumo − estornos): regra do trigger, com trava na mensagem. Depois de estornada, a mensagem pode consumir de novo; o histórico fica no ledger.
- Revogação/expiração aceitam valor 0 quando o saldo já é 0, para encerrar uma concessão toda consumida. Estorno é recusado em concessão encerrada ou vencida por data.
- O signup cria a concessão `trial` (10 créditos até `trial_ends_at`).

### `webhook_events`

`provider` + `external_id` únicos garantem idempotência: o handler grava o evento primeiro e ignora repetições já processadas (`processed_at` preenchido); se a tentativa anterior falhou, a reentrega reprocessa. `payload` guarda só metadados mínimos (ids, tipo, status, comando), nunca o texto ou o telefone de mensagens recebidas — conversas comuns não geram linha. `error` guarda só o motivo técnico, sem dado pessoal.

**Eventos financeiros (provedor de pagamento)** — fila de processamento recuperável (C3a). O webhook (C3c) grava só metadados permitidos em `payload` (o id do pagamento no provedor em `payload->>'payment_id'`), nunca o corpo bruto nem dados pessoais.

| Coluna | Uso |
| --- | --- |
| `result` | resultado do processamento: `applied`, `duplicate`, `ignored_stale`, `reconcile_*`, `rejected_*` (formato validado); existe sse `processed_at` |
| `attempts` | tentativas de processamento (incrementado na reserva); limite em `billing_event_max_attempts()` = 5 |
| `reconcile_reason` | obrigatório para `reconcile_*` / `rejected_*` (padrão: o próprio resultado); sem dado pessoal |
| `resolved_at` | conciliação concluída por ação humana; só permitido em `reconcile_*` / `rejected_*` já processados (tentar nunca resolve) |
| `locked_until` | prazo da reserva: depois dele, outro processador pode retomar o evento |
| `lock_token` | token da reserva vigente (fencing), gerado a cada reserva; só quem o tem conclui ou registra falha |

Estados (derivados): **concluído** (`processed_at` + `applied`/`duplicate`/`ignored_stale`); **pendente de conciliação** (`processed_at` + `reconcile_*`/`rejected_*`, sem `resolved_at`); **falha recuperável** (sem `processed_at`, `attempts` abaixo do limite, `error` com o último motivo); **esgotado** (sem `processed_at`, `attempts` no limite: não é mais reservado).

Índices parciais: pendentes por provedor e ordem de chegada (`processed_at is null`); conciliações em aberto.

**Fencing:** se a reserva de A expira e B reserva o mesmo evento, o token de A deixa de valer: A não conclui, não registra falha e não libera a reserva de B. Reserva expirada e ainda não retomada continua podendo ser concluída pelo próprio dono.

View **`billing_events_attention`** (só service role; `security_invoker`): eventos financeiros que exigem atenção — `attention` = `reconciliation`, `retrying` ou `exhausted` — com `payment_id`, resultado, motivo, erro técnico e tentativas. Sem `payload` e sem dados pessoais. Eventos da Z-API ficam fora.

## Funções

| Função | Uso |
| --- | --- |
| `my_business_id()` | negócio do usuário logado; base das policies de RLS |
| `handle_new_user()` | trigger de signup em `auth.users`: cria o negócio (RN-01) |
| `create_trial_subscription()` | trigger da RN-01: cria o trial de 7 dias |
| `sent_this_month(business_id)` | contagem para o limite mensal (RN-18), no fuso do negócio |
| `connect_whatsapp(instance_id, token)` | onboarding e configurações: guarda o token no Vault e grava `whatsapp_connections` do negócio logado (volta para `pending_qr`) |
| `get_whatsapp_credentials(business_id)` | só service role: ID e token da Z-API (lidos do Vault) |
| `claim_due_messages(limit)` | só service role: reserva mensagens vencidas, 1 por negócio, `SKIP LOCKED`, revalidando o status na linha travada (sem reserva dupla em execuções simultâneas); marca como `send_uncertain` as presas em `sending` há > 10 min (podem ter sido entregues); nunca reserva `send_uncertain`; nunca reserva mensagem de negócio com `deleted_at` (conta excluída não envia — E2.1) |
| `claim_message(message_id, business_id, confirm_uncertain = false)` | só service role: reserva uma mensagem para "Disparar agora"; `send_uncertain` só com `confirm_uncertain = true`; negócio com `deleted_at` nunca é reservado (E2.1) |
| `available_credits(business_id)` | só service role: saldo utilizável agora (mesma elegibilidade por tipo de `reserve_credit`) |
| `reserve_credit(message_id)` | só service role: reserva 1 crédito elegível (`credit_grant_eligible`) antes do envio, com trava na assinatura; idempotente; trial/franquia antes de pacote. Devolve `reserved`, `already_reserved`, `test`, `ineligible` (nenhum crédito elegível e assinatura fora de dia) ou `no_credit` |
| `credit_grant_eligible(grant, subscription)`, `subscription_plan_eligible(subscription)`, `subscription_send_eligible(subscription)` | só service role: regras de elegibilidade por tipo de crédito (ver `credit_grants`) |
| `begin_subscription_checkout(business_id, plan, provider = 'asaas', lease_seconds = 120)` | só service role (C4a): trava a assinatura; com reserva de execução vigente devolve `in_progress`; recusa `already_subscribed` (active/past_due), `plan_mismatch` (checkout aberto com outro plano), `previous_open`, `provider_conflict` (vínculo com outro provedor), `unknown_business`; grava `pending_plan` e o provedor (trial antigo `stripe` sem vínculo passa a `asaas`); cria ou reaproveita a linha `pending`; toma a reserva (token novo); devolve linha, ids já gravados, `first_due_date` (data SP do fim do trial, ou hoje) e `checkout_token` |
| `link_billing_subscription(row_id, token, customer_id, subscription_id = null)` | só service role (C4a): exige o token da reserva vigente (senão `lost`); grava cliente e assinatura na linha e em `subscriptions` (antes de qualquer evento ser processado); idempotente; valor diferente do gravado ou cliente de outro negócio → `conflict`; limpa o marcador de criação confirmado; não muda status nem plano |
| `request_plan_change(business_id, plan, confirm_upgrade = false, requested_by = null)` | só service role (C4b-1): trava a assinatura; só `active`, sem `cancel_requested_at`, com assinatura vinculada e plano atual vendável; upgrade exige `confirm_upgrade`; mesmo plano em aberto → `duplicate`; outro pedido em aberto → `change_pending`; grava o pedido e `pending_plan` |
| `revert_plan_change(business_id, change_id)` | só service role (C4b-1): só `requested`/`synced`, sem sincronização em curso e sem pagamento `paid` do novo plano desde o pedido (`new_value_paid`); marca `reverting` **sem** limpar `pending_plan` (limpo por `finish_plan_change_sync` quando a reversão é confirmada) |
| `claim_plan_change_sync(change_id, lease_seconds = 120)` / `finish_plan_change_sync(change_id, token, target_cents, outcome, error)` | só service role (C4b-1): reserva com token e registro de cada tentativa; só `done` (confirmado por leitura) avança o estado; `refused` → `failed`; resultado de alvo antigo → `stale`; token não vigente → `lost`; recusa com `cancel_requested_at` preenchido ou status `canceled` (M-2, E7): `nothing`, sem reservar e sem chamar o provedor |
| `retry_plan_change_sync(change_id)` | só service role (C4b-1): nova tentativa manual depois de recusa definitiva |
| `reopen_plan_change_sync(change_id)` | só service role (C4b-1, manual): reabre a sincronização de pedido `applied/done` após divergência de valor confirmada; recusa com reserva vigente (`locked`); invalida o token anterior; registra a reabertura em `subscription_plan_change_ops` (`kind = 'reopen'`, `outcome = 'reopened'`, alvo e momento; sem identidade de operador) na mesma transação; não altera plano, pagamentos, franquias nem os registros anteriores |
| `plan_change_quarantine_until(change_id)` | só service role (C4b-1): fim da quarentena (1 hora após a última reversão `uncertain`/`unavailable`); `claim_plan_change_sync` devolve `quarantine` antes disso para pedidos `applied` |
| `purge_click_events(batch = 10000)` | só service role (LGPD): apaga em lotes os `click_events` com mais de 90 dias; devolve a quantidade apagada |
| `purge_stale_messages(batch = 10000)` | só service role (LGPD, E2): apaga em lotes, com teto por execução, as mensagens `skipped_stale` com mais de 90 dias; devolve a quantidade apagada |
| `purge_deleted_accounts(max_accounts = 100)` | só service role (LGPD, E2): purga contas com `deleted_at` há mais de 30 dias (teto de contas por execução): apaga os dados pessoais, anonimiza `businesses` (`purged_at`) e preserva `opt_outs` e o histórico financeiro; devolve as contagens por tabela |
| `available_pack_credits(business_id)` | só service role (C4d): saldo utilizável só de concessões `pack` (mesma `credit_grant_eligible`: validade própria de 30 dias, qualquer status da assinatura). É o sinal por origem usado pelo `decide` para liberar o envio em `expired`/`canceled` com pacote |
| `run_subscription_lifecycle()` | só service role (C4d + C4b-2/E7): varredura idempotente da RN-16 — `trialing` com trial vencido → `expired`; `past_due` com `grace_until` vencido/nulo → `canceled` (+ `canceled_at`); nas transições para status terminal e em saneamento de negócios já `expired`/`canceled`, encerra as linhas `active`/`pending` de `billing_subscriptions` sem reserva vigente (`ended`; `pending` com marcador de criação só com marcador > 1h), o que destrava a reassinatura; `paused_billing` com atendimento + espera > 72h → `skipped_stale`. **C4b-2:** pedido de cancelamento com `cancel_at` atingido **e** `cancel_provider_confirmed_at` preenchido → `canceled` (+ `canceled_at`, op `finalize`); em ambas as finalizações, os pedidos de troca de plano abertos são abandonados (`abandoned`). Devolve as contagens (`trial_expired`, `grace_canceled`, `billing_rows_ended`, `stale_paused`, `cancel_finalized`) |
| `release_subscription_checkout(row_id, token)` | só service role (C4a): libera a reserva de execução (só com o token vigente) |
| `begin_pack_purchase(business_id, plan, method, provider = 'asaas', lease_seconds = 120)` | só service role (C4e): trava a assinatura; exige o cliente do provedor vinculado pela C4a (`no_customer` sem ele; `provider_conflict` se for de outro provedor); negócio inexistente/excluído → `unknown_business`; cria ou reaproveita a compra `pending` do negócio (outro plano/forma → `plan_mismatch`); com reserva vigente devolve `in_progress`; toma a reserva (token novo) e devolve compra, cliente, valor/créditos do catálogo (`plan_offer`), vencimento de hoje (SP) e `purchase_token` |
| `claim_pack_purchase(purchase_id, lease_seconds = 120)` | só service role (C4e): reserva uma compra pendente conhecida para reconciliação (busca/vínculo, nunca criação); `in_progress` com reserva vigente; `nothing` para inexistente, `failed` ou já `charged` (neste caso devolve o `provider_charge_id`) |
| `mark_pack_charge_creation(purchase_id, token)` | só service role (C4e): grava o marcador antes de criar a cobrança no provedor; `already_marked` = criação anterior sem confirmação (não criar); `already_linked` se a cobrança já está vinculada; `lost` sem o token vigente |
| `link_pack_charge(purchase_id, token, charge_id, customer_id)` | só service role (C4e): exige o token da reserva vigente (senão `lost`); grava a cobrança e marca `charged`, limpando o marcador; idempotente; cliente diferente do da compra, cobrança diferente da gravada ou cobrança de outra compra → `conflict` |
| `fail_pack_purchase(purchase_id, token, error = null)` | só service role (C4e): encerra a compra como `failed` quando a criação comprovadamente não ocorreu (recusa definitiva na própria execução); limpa o marcador e grava o motivo técnico; `lost` sem o token vigente |
| `clear_pack_charge_creation(purchase_id, confirm_absent = false)` | só service role (C4e, conciliação manual): limpa o marcador quando a criação comprovadamente não ocorreu — exige `confirm_absent`, marcador com 1 hora ou mais e nenhuma reserva vigente; invalida o token da última reserva; a compra continua `pending` e pode criar com a mesma referência |
| `release_pack_purchase(purchase_id, token)` | só service role (C4e): libera a reserva de execução (só com o token vigente) |
| `mark_checkout_creation(row_id, token, step)` | só service role (C4a): grava o marcador antes de criar cliente/assinatura no provedor; `already_marked` = criação anterior sem confirmação (não criar); `lost` sem o token vigente |
| `clear_checkout_creation(row_id, step, token = null, confirm_absent = false)` | só service role (C4a): limpa o marcador quando a criação comprovadamente não ocorreu — com token (recusa comprovada na própria execução: HTTP 400 com erros do Asaas, 401/403) ou sem token (conciliação manual: exige `confirm_absent`, marcador com 1 hora ou mais e nenhuma reserva vigente; invalida o token da última reserva) |
| `release_credit(message_id)` | só service role: devolve o consumo em aberto após recusa confirmada; `lost` se a concessão estiver encerrada ou vencida |
| `plan_credits(plan)` | só service role: créditos por ciclo (`essencial` 20, `profissional` 50, `trial` 10; planos antigos: nulo). Fonte única no banco; teste de integração compara com `@avalia/shared` |
| `plan_offer(plan)` | só service role: créditos, preço e pacote dos planos vendáveis (planos antigos não retornam linha) |
| `claim_billing_events(limit, provider = 'asaas', lease_seconds = 120)` | só service role: reserva atômica de eventos pendentes (`FOR UPDATE SKIP LOCKED`, condições revalidadas na linha travada), incrementa `attempts` e define `locked_until`; ignora esgotados e reservas vigentes |
| `finish_billing_event(id, lock_token, result, reconcile_reason)` | só service role: conclui com o resultado, só com o token da reserva vigente; false se já concluído ou se a reserva passou a outro processador; nunca marca como resolvido |
| `claim_billing_event(provider, external_id, lease_seconds = 120)` | só service role (C3d): reserva só o evento indicado (usado pelo webhook), com as mesmas regras de `claim_billing_events`; não reserva se houver evento anterior pendente do mesmo `payment_id` |
| `requeue_billing_event(id)` | só service role, operação manual (C3d): devolve à fila um evento esgotado e não reservado (zera `attempts` e `error`); não conclui nem altera resultado; false para concluído, não esgotado ou reservado |
| `fail_billing_event(id, lock_token, error)` | só service role: falha recuperável, só com o token da reserva vigente — mantém pendente, libera a reserva, guarda o motivo técnico (até 500 caracteres) |
| `apply_payment_event(...)` | só service role: aplica evento de pagamento normalizado (`confirmed`/`overdue`/`refunded`/`canceled`/`restored`), com ciclo por datas civis de vencimento (ver `payments`); guarda de `canceled` antes da concessão (M-1, E7); regra `cancel_at` (C4b-2, E7); guarda de conta excluída no ramo `restored` (B-2, E8) |
| `request_subscription_cancellation(business_id)` | só service role (C4b-2, E7): só `active`/`past_due` com assinatura vinculada; grava `cancel_requested_at` + `cancel_at` (= `current_period_end`) e limpa `cancel_provider_confirmed_at`; op `request`; `duplicate` ao repetir; `not_active`/`not_linked`/`unknown_business` |
| `revert_subscription_cancellation(business_id)` | só service role (C4b-2, E7): limpa o pedido + `cancel_at` e mantém `cancel_provider_confirmed_at` (a E8 limpa o `endDate`); op `revert`; `not_requested` sem pedido; `already_canceled` após a finalização; **E9:** `effectuation_in_progress` com a trava de efetivação vigente |
| `claim_cancel_effectuation(business_id, lease_seconds = 120)` / `finish_cancel_effectuation(business_id, token, direction, outcome, error, detail)` | só service role (C4b-3, E8): reserva com token e registro de cada tentativa; direções `effectuate` (pedido pendente sem confirmação) e `cleanup` (pedido revertido com o flag — recebe o `detail` da última op `done`); `nothing` quando não há nada a efetivar (inclui pedido + flag); só `done` move o flag; token não vigente ou estado de direção mudado → `lost`; sem outcome `refused` (a repetição converge pela leitura); **E9:** o `lost` por mudança de direção registra op `effectuate` com outcome `uncertain` e libera a trava (a checagem de direção vem antes da de token/prazo); o `lost` por token divergente ou prazo vencido continua silencioso |
| `abandon_pending_checkout(business_id)` | só service role (E9, telas de planos): encerra a linha `pending` do checkout não concluído (critérios da limpeza manual da C4a: reserva vencida + marcadores de criação > 1h ou nulos) e limpa o `pending_plan` só se for o do checkout e não houver troca aberta; **não** restaura o vínculo (`not_linked` até o próximo pagamento mensal); `ok` / `not_open` / `in_progress` / `too_recent` / `unknown_business` |
| `apply_subscription_event(provider, event, provider_subscription_id, business_id, provider_status, provider_end_date, occurred_at)` | só service role (C4b-3, E8): **só decisão, nunca escreve estado local**; eventos `created`/`updated`/`inactivated`/`deleted` da vigente ou do histórico (C4f); `updated`/`inactivated` exigem o estado lido no provedor; resultados `applied` / `ignored_stale` / `rejected_*` / `reconcile_*` |
| `sp_midnight(date)`, `sp_month_index(timestamptz)` | só service role: meia-noite e mês civil em `America/Sao_Paulo`, independentes do TimeZone da sessão |
| `credit_grant_init()` / `credit_grant_open_ledger()` | triggers de `credit_grants`: saldo inicial e lançamento `grant` |
| `credit_ledger_apply()` | trigger de `credit_ledger`: valida negócio, mensagem e estorno, e aplica o lançamento em `remaining` |
| `register_click(token, user_agent, ip_hash, is_bot)` | só service role: grava o clique e devolve o `review_url` (RN-10) |
| `register_opt_out(business_id, phone, source)` | só service role: grava o opt-out e cancela os envios pendentes daquele telefone (RN-12) |

## Permissões (GRANT) e RLS

Desde 30/10/2026 o Supabase não concede privilégios automáticos em tabelas e funções novas do schema `public`. A migração `20261205030100_explicit_grants.sql` parte de zero e concede só o necessário; **toda tabela ou função nova precisa dos seus GRANTs na mesma migração**. O GRANT decide o que cada papel pode fazer; a RLS decide quais linhas.

| Tabela | `authenticated` (dono, com RLS) | `service_role` (servidor) | `anon` |
| --- | --- | --- | --- |
| `businesses` | SELECT; UPDATE só nas colunas editáveis (nome, tipo, contatos, Google, janela de envio, onboarding, termos); sem INSERT nem DELETE | tudo | nada |
| `templates` | SELECT (presets + próprios), INSERT, UPDATE | tudo | nada |
| `customers` | SELECT, DELETE (exclusão LGPD, cascata em atendimentos, mensagens e cliques) | tudo | nada |
| `subscriptions`, `whatsapp_connections`, `appointments`, `messages`, `click_events`, `review_snapshots`, `opt_outs`, `csv_imports` | só SELECT | tudo | nada |
| `webhook_events` | nada | tudo | nada |

| Função | Quem executa |
| --- | --- |
| `my_business_id()` | `authenticated`, `service_role` (usada nas políticas de RLS) |
| `connect_whatsapp` | `authenticated` |
| `sent_this_month`, `get_whatsapp_credentials`, `claim_due_messages`, `claim_message`, `register_click`, `register_opt_out` | só `service_role` |
| `handle_new_user`, `create_trial_subscription` | ninguém (funções de trigger) |

Testes: `scripts/test-db.sh` (permissões de cada papel + corrida na reserva da fila).

## Consultas do painel

- **Enviadas no período:** `count(*) from messages where status = 'sent' and not is_test and sent_at between :ini and :fim`.
- **Uso do limite:** `sent_this_month(:business_id)` ÷ `monthly_send_limit`.
- **Cliques:** mesmo recorte com `first_clicked_at is not null`; taxa = cliques ÷ enviadas.
- **Avaliações novas:** `total_reviews` do snapshot mais recente − `total_reviews` do último snapshot em ou antes de `:ini`.
- **Nota atual:** `rating` do snapshot mais recente.
