# Cobrança — `lib/billing`

Camada de pagamento independente do provedor. As regras de negócio (concessão de créditos, assinatura,
webhooks) usam só o contrato de `lib/billing/types.ts`; a implementação atual é o Asaas (`lib/billing/asaas.ts`).

## Configuração

| Variável | Obrigatória | Padrão |
| --- | --- | --- |
| `ASAAS_API_KEY` | sim | — (sem ela, `getBillingProvider()` lança `MissingConfigError` antes de qualquer requisição) |
| `ASAAS_BASE_URL` | não | `https://api-sandbox.asaas.com/v3` (produção: `https://api.asaas.com/v3`) |
| `ASAAS_USER_AGENT` | não | `Avalia.AI/1.0` (o Asaas exige User-Agent em contas criadas a partir de 13/06/2024) |

Chave de sandbox (`$aact_hmlg_`) com URL de produção, ou o contrário, é recusada na criação do cliente.
A chave vai só no cabeçalho `access_token` e nunca aparece em erros ou logs.

## Contrato (`BillingProvider`)

Valores em centavos; datas `YYYY-MM-DD`; retornos normalizados, sem dados pessoais
(cliente devolve só `id`, `externalReference`, `deleted`).

| Método | Asaas |
| --- | --- |
| `createCustomer`, `getCustomer`, `findCustomerByExternalReference` | `POST /customers`, `GET /customers/{id}`, `GET /customers?externalReference=` |
| `createSubscription`, `getSubscription`, `findSubscriptionByExternalReference` | `POST /subscriptions` (ciclo `MONTHLY`), `GET /subscriptions/{id}`, `GET /subscriptions?externalReference=` |
| `updateSubscription` (valor, descrição, `endDate`, `updatePendingCharges`) | `PUT /subscriptions/{id}` (`updatePendingPayments`); `endDate` limita a recorrência (C4b-3/E8: efetivação do cancelamento — `endDate = cancel_at − 1`; `endDate: null` limpa o fim na reversão) |
| `cancelSubscription` | `DELETE /subscriptions/{id}` (C4b-3/E8: só o caminho de parada imediata — ciclo pago já encerrado ou assinatura já cancelada localmente, M-1) |
| `createCharge`, `getCharge`, `findChargeByExternalReference` | `POST /payments`, `GET /payments/{id}`, `GET /payments?externalReference=`; `BillingCharge` traz `paymentDate` (data do pagamento, nula enquanto pendente) |
| `deleteCharge`, `restoreCharge` | `DELETE /payments/{id}`, `POST /payments/{id}/restore` (C4b-3/E8: remoção das cobranças futuras na efetivação; restore na limpeza da reversão) |
| `listSubscriptionCharges(subscriptionId, { status? })` | `GET /subscriptions/{id}/payments` (paginado; ordenado por vencimento) |

### Ressalvas da documentação do Asaas (pré-requisitos da etapa C4)

- **`updateSubscription` (alteração de valor):** o campo `value` **não aparece na especificação formal do corpo**
  do `PUT /subscriptions/{id}` (só na resposta), embora o texto da documentação mencione a alteração de valor.
  Em assinatura com **cartão de crédito**, alterar o valor (ou o vencimento) **exige tokenização habilitada**;
  sem ela, o Asaas recusa (`rejected`) e nada muda. `updatePendingPayments: false` (padrão) aplica a mudança só
  às próximas cobranças. **A alteração de valor precisa ser validada no sandbox antes da etapa C4**
  (upgrade/downgrade).
- **`cancelSubscription`:** o `DELETE /subscriptions/{id}` encerra a recorrência **imediatamente**. A documentação
  do Asaas **diverge** sobre as cobranças pendentes e vencidas: a referência do endpoint diz que são removidas
  junto; o FAQ diz que as já existentes continuam seguindo seu fluxo. A homologação E6 resolveu a divergência
  no sandbox (T9a/T6b): o DELETE remove as pendentes/vencidas e preserva a paga. O cancelamento **no fim do
  ciclo pago** é o da C4b-2/C4b-3: o pedido e a reversão são locais (C4b-2, etapa E7); a efetivação no provedor
  é o `PUT endDate` (C4b-3, etapa E8) — o `DELETE` imediato só é usado quando o ciclo pago já encerrou ou a
  assinatura já foi cancelada localmente (M-1 da auditoria E7), nunca para o cancelamento a pedido com ciclo vigente.

`BillingCharge.checkoutUrl` é a página de pagamento hospedada pelo Asaas (`invoiceUrl`): dados de cartão
não passam pelo servidor do Avalia.AI.

## Erros (`BillingError.kind`)

| kind | Significado | Pode repetir? |
| --- | --- | --- |
| `rejected`, `auth`, `not_found`, `rate_limited` | o Asaas respondeu recusando (4xx) ou a entrada é inválida | só depois de corrigir a causa (`rate_limited`: depois de esperar) |
| `unavailable` | leitura sem resposta conclusiva (rede, timeout, 5xx, resposta ilegível) | sim |
| `uncertain` | **escrita** sem resposta conclusiva — pode ter sido processada | **não**: reconciliar antes |
| `conflict` | mais de um registro ativo com o mesmo `externalReference` | não: resolver manualmente |
| `config` | configuração ausente ou inconsistente | — |

`BillingError.codes` traz só os códigos de erro do Asaas (ex.: `invalid_customer`); as descrições não são
guardadas porque podem repetir dados enviados (CPF/CNPJ, e-mail).

## Idempotência — limitações

A API do Asaas **não tem chave de idempotência**, e permite clientes duplicados. A orientação oficial é tratar
timeout como inconclusivo, consultar antes de repetir e manter o mesmo `externalReference`. Por isso:

- o cliente **nunca repete** requisições sozinho;
- toda criação exige `externalReference` (id interno estável);
- depois de `uncertain`, quem chama consulta `find*ByExternalReference`: se existir, usa o registro; se não,
  pode criar de novo com o mesmo `externalReference`;
- a consulta e a criação não são atômicas no Asaas: duas criações concorrentes com o mesmo `externalReference`
  podem gerar duplicidade. As próximas etapas devem serializar a operação no banco (ex.: registro interno único
  por operação antes de chamar o provedor).

## Cobranças de uma assinatura (`listSubscriptionCharges`)

- Retorna só cobranças **já geradas e não removidas**, ordenadas por vencimento — a listagem **exclui**
  removidas (divergência **D1**, homologação E6): as fontes confiáveis para uma cobrança removida são
  `GET /payments/{id}` e o evento `PAYMENT_DELETED`. A próxima cobrança da recorrência pode ainda não
  existir: o chamador nunca deve presumir uma data.
- Paginação: segue `hasMore` com `offset`/`limit` (`limit` 100, até 10 páginas); o próximo `offset` é o atual + itens recebidos (não presume páginas cheias). A documentação do endpoint não lista
  `offset`/`limit` na requisição; o cliente usa a convenção das demais listagens do Asaas — **confirmar no sandbox**.
- Só leitura: falhas são `unavailable`/`auth`/`not_found`, nunca `uncertain`.

## Normalização de eventos (`lib/billing/asaas-events.ts`)

`normalizeAsaasEvent(body)` — função pura: valida o corpo do webhook e devolve um evento neutro, **sem dados pessoais**
(só ids, valor em centavos, datas e forma de pagamento). Não decide efeitos sobre créditos: isso é `apply_payment_event`.

| Evento Asaas | Resultado |
| --- | --- |
| `PAYMENT_CONFIRMED` | cartão: `financial/confirmed`; Pix e boleto: `recorded` (sem efeito); outras formas: `reconcile/unsupported_method` |
| `PAYMENT_RECEIVED` | cartão, Pix e boleto: `financial/confirmed` (no cartão, o banco deduplica pelo id do pagamento); outras formas: `reconcile/unsupported_method` |
| `PAYMENT_OVERDUE` / `PAYMENT_REFUNDED` / `PAYMENT_DELETED` / `PAYMENT_RESTORED` | `financial/overdue` / `refunded` / `canceled` / `restored` |
| `PAYMENT_PARTIALLY_REFUNDED`, `PAYMENT_REFUND_IN_PROGRESS`, `PAYMENT_RECEIVED_IN_CASH_UNDONE` | `reconcile` (sem efeito automático) |
| `PAYMENT_CHARGEBACK_REQUESTED`, `PAYMENT_CHARGEBACK_DISPUTE`, `PAYMENT_AWAITING_CHARGEBACK_REVERSAL` | `dispute` (`requested` / `in_dispute` / `awaiting_reversal`), sem efeito nesta etapa |
| `SUBSCRIPTION_CREATED` / `SUBSCRIPTION_UPDATED` / `SUBSCRIPTION_INACTIVATED` / `SUBSCRIPTION_DELETED` | `subscription/created` / `updated` / `inactivated` / `deleted` (C4b-3/E8 — só decisão, sem efeito local; o provedor não emite `SUBSCRIPTION_CANCELED`) |
| `SUBSCRIPTION_SPLIT_*` | `ignored/irrelevant` (sem split no Avalia.AI) |
| eventos conhecidos sem efeito (criação, visualização, split, risco etc.) | `ignored/irrelevant` |
| qualquer outro | `ignored/unknown` |

Mapas de status e forma de pagamento só aceitam chaves próprias (`ownValue` / `Object.hasOwn`): valores como `constructor` ou `__proto__` viram `unknown`/`any`/`other`, nunca funções ou objetos.

Eventos relevantes exigem `payment.id`, `customer`, `billingType`, `value` (> 0) e `dueDate`; sem eles, o resultado é
`{ ok: false, issues }` com só os caminhos dos campos (nunca os valores recebidos). Eventos de assinatura exigem
`subscription.id`, `customer`, `status`, `value` (> 0) e `nextDueDate` (o payload não traz `endDate` — o fim é lido
de volta pelo processador). Ordem e duplicidade são resolvidas no banco (`duplicate`, `ignored_stale`).

## Webhook e fila (C3c)

`POST /api/webhooks/asaas` (detalhes em `docs/api.md`) grava os eventos relevantes em `webhook_events` com
`toEventMetadata` (só metadados) e processa **só esse evento** (`processBillingEvent`, `lib/billing/process-events.ts`),
que trabalha só com os metadados gravados — qualquer evento pendente pode ser retomado pelo job da C3d.

- Ciclo da assinatura:
  - pagamento **já registrado** em `payments`: usa o ciclo gravado (`period_start`/`period_end`, convertidos para data
    de `America/Sao_Paulo`), sem consultar o Asaas — estorno, vencido e removido são aplicados mesmo com a assinatura
    removida ou a listagem vazia/404; o ciclo de um pagamento nunca muda;
  - pagamento **novo**: início = `originalDueDate` (ou `dueDate`) desta cobrança; fim = menor vencimento de outra
    cobrança já gerada e não removida da assinatura (`listSubscriptionCharges`). Sem ela, o processador
    consulta a assinatura (`getSubscription`) e usa o `nextDueDate` como fim do ciclo, se posterior ao
    vencimento — correção do achado **A-5** (etapa E7): a listagem exclui removidas (D1) e a próxima
    cobrança pode ainda não ter sido gerada (D6), então o ciclo não pode depender só dela. Sem essa
    confirmação, o evento fica pendente (nunca se presume uma data). Correção do achado **A-1** da
    auditoria E7: um fim vindo da listagem (ou do `nextDueDate`) só vale se estiver exatamente 1 mês
    após o vencimento — mesma diferença de índice mensal da guarda `rejected_period` do banco; se a
    cobrança seguinte foi removida e já existe uma posterior, a posterior é ignorada e o fim é
    confirmado pelo `nextDueDate`, e se ele também não der um ciclo de 1 mês o evento fica pendente.
- `externalReference` só é guardado nos formatos gerados pelo produto (uuid ou `pack:<business_id>:<purchase_id>` (dois uuids gerados pelo servidor));
  qualquer outro valor (texto livre, CPF, telefone, formatos incompletos) vira `null`.
- Eventos de assinatura (C4b-3/E8): o processador resolve o negócio pela assinatura vigente (ou pelo histórico,
  C4f), confere o cliente (`rejected_customer_mismatch`) e, para `updated`/`inactivated`, lê a assinatura de
  volta (`getSubscription` — D3: o payload é foto da entrega, não da operação; 404/`deleted` vira status
  `deleted`, nunca falha de leitura) antes de decidir em `apply_subscription_event`. Sem vínculo → `fail`
  (pendente, como no financeiro). Os resultados são `applied` / `ignored_stale` / `reconcile_*` / `rejected_*`
  (ver §C4b-3); nenhum evento de assinatura escreve estado local.
- `dateCreated` do Asaas (sem fuso) é convertido explicitamente como hora de `America/Sao_Paulo`
  (`saoPauloLocalToIso`); formato inválido → `null` (o banco usa o horário do processamento).
- Resultados: `applied` / `duplicate` / `ignored_stale` / `reconcile_*` / `rejected_*` (de `apply_payment_event` ou
  da resolução: `rejected_unknown_amount`, `rejected_customer_mismatch`, `rejected_invalid_metadata`).

## Recuperação da fila (C3d)

`GET|POST /api/jobs/billing-events` (`Bearer <CRON_SECRET>`, a cada 5 min — `supabase/cron/schedule-billing-events.sql`)
chama `recoverBillingEvents` (`lib/billing/recover-events.ts`): lotes de 25 por `claim_billing_events` (ordem de chegada,
`SKIP LOCKED`, `lock_token`), com o mesmo processador do webhook. Novo lote só se o anterior veio cheio e todo concluído
(um evento que falhou é liberado na hora e não pode ser reservado de novo na mesma execução); orçamento de 40 s.

- Webhook leve: `claim_billing_event(provider, external_id)` reserva só o evento recebido e **não** reserva se houver
  evento anterior pendente do mesmo pagamento — o job aplica os dois na ordem recebida. Entregas de outros eventos não
  gastam tentativas de pendentes antigos.
- Sem duplicidade: concorrência por `SKIP LOCKED` + `lock_token` (fencing); `apply_payment_event` é idempotente
  (`duplicate`) e o evento concluído nunca é reservado de novo.
- Separação (contagens na resposta, por `billing_events_attention`):
  - `retrying`: falha recuperável (vínculo ausente, próxima cobrança não gerada, Asaas/banco indisponível) — nova tentativa
    na próxima execução, até `billing_event_max_attempts()` (5, ~25 min);
  - `exhausted`: tentativas esgotadas, não é mais reservado. Corrigida a causa, reabrir manualmente (SQL Editor, service
    role): `select requeue_billing_event(<id>);` — zera tentativas e erro; a aplicação continua sendo do processador;
  - `reconciliation`: concluído com `reconcile_*`/`rejected_*`, sem efeito em créditos; conciliação humana
    (`resolved_at`). Nunca reprocessado.

## Início da assinatura (C4a)

`startSubscription(admin, provider, {businessId, plan, method, payer})` (`lib/billing/subscribe.ts`), sem tela:

1. `begin_subscription_checkout` → linha `pending` em `billing_subscriptions` (nova ou a mesma da tentativa anterior),
   vencimento da primeira cobrança (data America/Sao_Paulo do fim do trial, ou hoje se o trial acabou) e a **reserva de
   execução** do checkout (token + prazo de 120 s). Outra execução com a reserva vigente recebe `in_progress` sem chamar o
   Asaas: só um executor por vez faz busca → criação, então duas chamadas simultâneas não criam dois clientes nem duas
   assinaturas. Vencido o prazo, a próxima tentativa assume com token novo (e volta a procurar antes de criar).
2. Cliente: reaproveita `provider_customer_id`; senão procura por `externalReference = business_id`; senão cria.
3. `link_billing_subscription` grava o cliente (o processador confere o cliente do evento).
4. Assinatura: procura por `externalReference = id da linha`; senão cria (valor do catálogo `@avalia/shared`).
   Encontrada com outro cliente ou outro valor → `conflict` (conciliação manual).
5. `link_billing_subscription` grava a assinatura em `subscriptions.provider_subscription_id`. Evento que chegue antes
   fica pendente (sem vínculo) e é aplicado pelo job da C3d depois do vínculo; quem ativa é o pagamento confirmado.
6. Link de pagamento da primeira cobrança (`checkout`) ou `awaiting_charge` se ainda não gerada.

- Os vínculos exigem o token da reserva vigente (fencing): uma execução cuja reserva venceu e foi assumida recebe
  `lost` e não grava nada. A reserva é liberada ao fim (`release_subscription_checkout`); se a liberação falhar, ela
  vence pelo prazo. A ação que chama (C4b) precisa ter duração máxima menor que o prazo da reserva.
- **Criação protegida por marcador persistente.** O Asaas não é idempotente por `externalReference`, a busca por ela
  não tem garantia documentada de consistência imediata e uma chamada abortada pelo timeout do cliente (15 s por
  requisição) pode ser concluída depois pelo Asaas. Por isso, antes de cada criação (cliente ou assinatura) o marcador
  `customer_create_started_at` / `subscription_create_started_at` é gravado com o token (`mark_checkout_creation`):
  - busca pela referência encontra → usa e vincula (o vínculo limpa o marcador);
  - busca vazia e marcador já gravado (tentativa anterior sem confirmação, interrompida ou ainda em andamento)
    → **não cria**: `unconfirmed`;
  - recusa **comprovada** → marcador limpo; nova tentativa pode criar. Só contam: HTTP 400 com erros de validação do
    Asaas (`errors[].code`) e HTTP 401/403;
  - qualquer outro resultado → procura de novo; sem achar → `unconfirmed` (marcador mantido): 429 (pode vir de camada
    intermediária), 404, 408, 409, 422, outros 4xx, 400 sem erros do Asaas, 5xx, timeout, falha de rede, resposta
    ilegível ou erro inesperado.
- `unconfirmed` é recuperável: novas chamadas só consultam e vinculam quando o recurso aparecer na busca. Se nunca
  aparecer (a criação de fato não ocorreu), a liberação é **manual** e exige, cumulativamente:
  1. conferir no painel do Asaas que não existe cliente (referência = `business_id`) ou assinatura (referência = id da
     linha) nem cobrança dessa assinatura;
  2. marcador com pelo menos 1 hora (a ausência de reserva vigente não prova que a chamada antiga terminou);
  3. nenhuma reserva vigente;
  4. `select clear_checkout_creation('<id da linha>', 'customer' | 'subscription', null, true);`
     (sem confirmação → `not_confirmed`; marcador recente → `too_recent`; reserva vigente → `locked`).
  A limpeza manual também invalida o token da última reserva: um executor antigo não grava mais nenhum vínculo.
  Procedimento completo: **Conciliação de checkout `unconfirmed`** (abaixo).
- Resultados: `checkout`, `awaiting_charge`, `in_progress`, `unconfirmed` (com o passo), `refused` (`already_subscribed`, `plan_mismatch`, `previous_open`,
  `provider_conflict`, `unknown_business`, `invalid_payer`), `retry` (com o passo) e `conflict`.
- `method` é obrigatório e sem padrão: a forma de pagamento depende da validação da recorrência automática no Asaas.
- Multa e juros: o contrato não envia esses campos (decisão: sem multa e juros); confirmar no sandbox que a conta não
  aplica padrão, porque o plano é identificado pelo valor exato.
- Pagador: nome, CPF/CNPJ (normalizado para dígitos) e e-mail só vão ao Asaas; nunca são gravados nem registrados.
- Fora da C4a (divisão aprovada depois dela): troca de plano (C4b-1, implementada); pedido e reversão do
  cancelamento (C4b-2 — implementada na etapa E7, ver §C4b-2 abaixo) e sua efetivação no provedor
  (C4b-3, implementada na etapa E8, ver §C4b-3 abaixo); expiração, tolerância e uso de pacotes após o fim da assinatura
  (C4d — implementada na etapa E1, ver §C4d abaixo); compra de pacotes (C4e — implementada na etapa E4, ver
  §C4e abaixo); eventos de assinaturas anteriores pelo histórico (C4f — implementada na etapa E5, ver
  §C4f abaixo). A reassinatura reutiliza o
  cliente do Asaas e mantém o histórico; seus eventos tardios são tratados pela C4f. Telas de planos e cobrança:
  implementadas na etapa E9 (rota `/planos`, ver §Telas de planos e cobrança abaixo).

## Troca de plano agendada (C4b-1)

`lib/billing/plan-change.ts` (sem tela):

- `requestPlanChange(admin, provider, {businessId, plan, confirmUpgrade})`:
  1. lê a assinatura no Asaas: **cartão é recusado** (`card_not_supported`) até a tokenização ser validada no sandbox;
  2. `request_plan_change`: só assinatura `active`, sem pedido de cancelamento; **upgrade exige confirmação
     explícita**; grava o pedido e `pending_plan` na mesma transação (lock da C3);
  3. `syncPlanChange`: `PUT` do novo valor com `updatePendingPayments: true`.
- Vigência: no próximo ciclo, sem cobrança proporcional. O novo plano só passa a ser o atual quando o pagamento com o
  novo valor é confirmado (`apply_payment_event` da C3, que aceita o plano atual ou o `pending_plan`). Se o próximo
  ciclo já estiver pago, aquela cobrança não muda e a troca vale no ciclo seguinte.
- Cobrança paga nunca é alterada (o Asaas só atualiza pendentes; a verificação ignora as pagas).
- `syncPlanChange` é repetível com segurança: reserva com token, `PUT` (idempotente), **leitura de confirmação**
  (assinatura e todas as cobranças pendentes/vencidas com o valor-alvo). Só a leitura confirma (`done`); timeout,
  rede, 5xx ou valor divergente ficam pendentes; recusa comprovada (400 com erros do Asaas, 401/403) → `failed`
  (nova tentativa manual: `retry_plan_change_sync`). Cada tentativa fica em `subscription_plan_change_ops`.
- Repetir o mesmo pedido devolve `duplicate` e só sincroniza o que ainda não foi confirmado.
- `revertPlanChange`: só enquanto nenhuma cobrança com o novo valor foi paga — conferido no Asaas (mesmo antes do
  evento chegar) e no banco; devolve o valor anterior pelo mesmo mecanismo de sincronização.
- **Reversão × pagamento × sincronização** (migração `20261212000100_plan_change_revert_fix.sql`):
  - o `pending_plan` **não** é limpo ao iniciar a reversão: o novo plano continua aceito até o Asaas confirmar o
    valor anterior; só `finish_plan_change_sync` com `done` limpa (travando `subscriptions` antes do pedido);
  - a reversão é recusada (`new_value_paid`) e a confirmação dela falha (`mismatch`) se houver cobrança paga com o
    novo valor com vencimento a partir do **início do ciclo vigente** (`current_period_start`): cobrança do ciclo
    atual, vencida ou futura. Pagamentos históricos (ciclos anteriores) não bloqueiam;
  - pagamento do novo valor durante a reversão (ou depois de reversão recusada/incerta) é aplicado com franquia: o
    trigger marca o pedido `applied`, invalida o token da reversão e agenda nova sincronização com o valor do plano
    aplicado;
  - efeito externo: o `PUT` da reversão pode já ter sido enviado. O prazo da reserva antiga é mantido, então a nova
    sincronização só é reservada depois dele (`in_progress` até lá) e reescreve e confere por leitura o valor do
    plano aplicado. Enquanto essa sincronização não confirmar, um novo pedido recebe `change_pending`;
  - **quarentena** (migração `20261212000200_plan_change_quarantine.sql`): se houver operação de reversão sem
    confirmação (`uncertain`/`unavailable` em `subscription_plan_change_ops`), o pedido `applied` só é ressincronizado
    1 hora depois da última delas — `claim_plan_change_sync` devolve `quarantine` (`syncPlanChange` → `{sync:"quarantine"}`)
    sem reservar e sem efeito financeiro. Fim da espera: `plan_change_quarantine_until(<id>)`.
- **Retomada automática (E3):** o job `GET|POST /api/jobs/plan-change-sync` (`Bearer <CRON_SECRET>`, a cada
  5 minutos — `supabase/cron/schedule-plan-change-sync.sql`) chama `resumePendingPlanChangeSyncs`
  (`lib/billing/resume-plan-change-sync.ts`), que seleciona os pedidos com sincronização pendente e chama
  `syncPlanChange` para cada um (até 10 por execução, orçamento de 40s). A seleção espelha o que
  `claim_plan_change_sync` aceita reservar: `sync_state = 'pending'`, status `requested`/`synced`/`reverting`/
  `applied`, sem reserva vigente (`sync_locked_until` nulo ou vencido) e sem atividade há pelo menos
  5 minutos (`updated_at` — margem sobre a reserva de 120s, para não colidir com a tentativa original
  ainda em voo nem tentar em laço quente após uma falha). A segurança contra concorrência é a da própria
  C4b-1: a reserva com token (fencing) garante uma sincronização por vez — execuções simultâneas do job,
  ou o job contra qualquer outro chamador, recebem `in_progress` e não chamam o provedor; a quarentena de
  reversão incerta continua valendo (`quarantine`, sem reservar e sem efeito financeiro). Retomar um pedido
  já concluído é no-op (fora da seleção; se ele mudar entre a seleção e a reserva, `claim` devolve `nothing`).
  `sync_state = 'failed'` (recusa definitiva) **não** é retomado pelo job: continua recuperação manual
  (`retry_plan_change_sync`), no procedimento abaixo. Resposta do job só com contagens:
  `{ ok, selected, done, pending, failed, inProgress, quarantine, nothing, errors, ms }`.

### Recusa definitiva ao aplicar a troca (recuperação manual)

Uma recusa comprovada do Asaas (400 com erros de validação, 401/403) deixa o pedido em `requested` com
`sync_state = 'failed'` e o `pending_plan` gravado. O Asaas continua cobrando o valor anterior (aceito como plano
atual), mas o pedido em aberto bloqueia novos pedidos (`change_pending`).

1. Identificar: `select id, business_id, from_plan, to_plan, last_sync_error, created_at from subscription_plan_changes
   where status = 'requested' and sync_state = 'failed';` (detalhes em `subscription_plan_change_ops`).
2. Corrigir a causa no Asaas (ex.: forma de pagamento, tokenização) e, se a troca ainda for desejada:
   `select retry_plan_change_sync('<id>');` — o pedido volta a `pending` e o job de retomada (E3) o
   sincroniza sozinho em até ~10 minutos (o mesmo `PUT` idempotente + leitura); para sincronizar na hora,
   chamar `syncPlanChange` manualmente.
3. Se a troca não for mais possível: reverter (`revertPlanChange`), que devolve o valor anterior, confirma por leitura e
   só então limpa o `pending_plan` — liberando novos pedidos.

### Divergência de valor após troca de plano (procedimento do operador)

Sintoma: o Asaas cobra um valor diferente do preço do plano atual (ex.: um `PUT` antigo processado tardiamente).
O pagamento desse valor é registrado **sem franquia** e cai na conciliação. Nada é concedido automaticamente.

1. **Identificar** na `billing_events_attention` (service role):
   ```sql
   select a.id, a.external_id, a.payment_id, a.result, a.created_at, p.business_id, p.plan as plano_pago, p.amount_cents
     from billing_events_attention a
     join payments p on p.provider = a.provider and p.provider_payment_id = a.payment_id
    where a.attention = 'reconciliation' and a.result in ('reconcile_unexpected_plan', 'rejected_mismatch');
   ```
2. **Relacionar ao pedido de troca** do mesmo negócio:
   ```sql
   select c.id, c.status, c.sync_state, c.from_plan, c.to_plan, c.from_price_cents, c.to_price_cents,
          c.created_at, c.applied_at, c.reverted_at, s.plan as plano_atual
     from subscription_plan_changes c join subscriptions s on s.business_id = c.business_id
    where c.business_id = '<business_id>' order by c.created_at desc;
   -- tentativas: select * from subscription_plan_change_ops where change_id = '<id>' order by id;
   ```
3. **Conferir o valor no Asaas** (painel ou `GET /v3/subscriptions/<provider_subscription_id>` e
   `/payments`): valor da assinatura e das cobranças pendentes × preço do `plano_atual`. Registrar no chamado.
4. **Reabrir a sincronização** (só com divergência confirmada no passo 3):
   `select reopen_plan_change_sync('<change_id>');` — `reopened`: o pedido `applied/done` volta a pendente, o token
   anterior é invalidado e plano, pagamentos e franquias não mudam; `locked`: há reserva vigente, aguardar;
   `not_applicable`: o pedido não está `applied/done`. A reabertura fica registrada em `subscription_plan_change_ops`
   (`kind = 'reopen'`); o banco não guarda quem executou — registre o operador no chamado. O pedido volta a
   `pending` e o job de retomada (E3) o sincroniza sozinho em até ~10 minutos (`PUT` + leitura); para
   sincronizar na hora, chamar `syncPlanChange` manualmente. Se
   devolver `quarantine`, aguardar o horário de `plan_change_quarantine_until`.
5. **Pagamento sem franquia**: decisão manual e registrada no chamado —
   - **ajuste autorizado**: conceder os créditos do ciclo por `credit_grants` com `source = 'adjustment'` (quantidade e
     validade do ciclo pago, com referência ao pagamento no chamado);
   - ou **estorno** do pagamento no Asaas (o evento de estorno é processado normalmente).
   Depois, marcar o evento como conciliado (`resolved_at`). Nunca reprocessar o evento para "forçar" a franquia.

## Cancelamento local (C4b-2)

Implementado na etapa E7 (migração `20261220000000_subscription_cancellation.sql`). O pedido e a
reversão do cancelamento são **só locais**: nada é enviado ao provedor nesta etapa (a efetivação —
`PUT endDate`, remoção de cobranças futuras — é a C4b-3/E8). O cliente continua pagando e usando o
produto até o fim do ciclo pago; o envio não muda no pedido (a C4d já barra em `canceled` e move
`paused_billing` > 72h para `skipped_stale`).

- **`requestCancellation(admin, {businessId})`** (`lib/billing/cancel-subscription.ts`, sem tela):
  `request_subscription_cancellation` só aceita assinatura `active`/`past_due` com vínculo (`not_active` /
  `not_linked` senão; `unknown_business` sem negócio) e grava `cancel_requested_at` + `cancel_at` na
  mesma transação, com a operação em `subscription_cancellation_ops` (`kind = 'request'`, `outcome = 'ok'`).
  Repetir o pedido devolve `duplicate` (sem nova operação). `cancel_at` (date, America/Sao_Paulo) é o
  **primeiro dia não coberto pelo ciclo pago** = `current_period_end` na data do pedido; o `endDate` do
  provedor (E8) é `cancel_at` − 1 dia. Um pedido novo **limpa** `cancel_provider_confirmed_at`: o flag é
  do pedido anterior (a reversão o mantém para a E8 limpar o `endDate`); sem a limpeza, o lifecycle
  poderia finalizar o novo pedido sem a E8 re-confirmar o `endDate` dele.
- **`revertCancellation(admin, {businessId})`**: `revert_subscription_cancellation` limpa o pedido +
  `cancel_at` e **mantém** `cancel_provider_confirmed_at` (para a E8 saber que precisa limpar o `endDate`
  no provedor). Sem pedido → `not_requested`; após a finalização → `already_canceled` (o caminho é
  reassinar, não reverter). **E9 (mitigação do M-1 da auditoria E8):** com a trava de efetivação da C4b-3
  vigente (`cancel_effectuate_locked_until > now()`), a reversão é recusada com `effectuation_in_progress`
  — a efetivação em curso no provedor não pode ser desfeita no meio do caminho; com a trava vencida, a
  reversão sucede. Reversão e reassinatura não se sobrepõem (reverter exige `active`/`past_due`;
  reassinar exige `canceled`/`expired`).
- **Finalização no lifecycle:** `run_subscription_lifecycle` finaliza o pedido quando, ao mesmo tempo,
  o pedido existe, `now() >= cancel_at` e o provedor confirmou (`cancel_provider_confirmed_at` não nulo)
  — nunca cancela localmente enquanto o provedor pode ainda cobrar. A finalização grava `canceled` +
  `canceled_at`, encerra as linhas de `billing_subscriptions` (mesmas regras da C4d), abandona os pedidos
  de troca de plano abertos (`requested`/`synced`/`reverting` → novo status terminal `abandoned`, e
  `applied` com `sync_state = 'pending'`) e registra a op `finalize`. O `pending_plan` **não** é limpo na
  finalização: `begin` o sobrescreve na reassinatura, e `request_plan_change` já é inalcançável atrás de
  `not_active` enquanto cancelada. Resposta do job ganha a contagem `cancel_finalized`.
  O mesmo abandono de órfãos vale no caminho `past_due` → `canceled` por tolerância vencida.
- **Reassinatura limpa o pedido:** `begin_subscription_checkout` (redefinição na migração da E7) limpa
  `cancel_requested_at`/`cancel_at`/`cancel_provider_confirmed_at` no caminho `ok` — senão o novo ciclo
  herdaria o bloqueio de troca de plano e a finalização do lifecycle.
- **Guardas corrigidas nesta etapa (achados do scan de 2026-12-08):**
  - **M-2 — troca de plano × cancelamento:** `claim_plan_change_sync` recusa quando `cancel_requested_at`
    está preenchido ou o status é `canceled` (retorno `nothing`, sem novo status no TS — `syncPlanChange`
    já o mapeia; a seleção do job de retomada não foi alterada — o pedido segue selecionado a cada 5 min e
    cada tentativa conclui como `nothing`, sem `PUT` ao provedor; ruído limitado, documentado). A ordem
    das travas do claim foi corrigida para subscriptions → pedido (antes travava só o pedido; o finish
    trava subscriptions primeiro — risco de deadlock). `request_plan_change` já recusava
    `cancel_requested` e não muda. A finalização (acima) abandona os órfãos, inclusive no caminho por
    tolerância, onde o órfão M-2 também existia.
  - **M-1 — concessão antes da guarda de `canceled`:** a guarda `s.status = 'canceled'` em
    `apply_payment_event` foi movida para **antes** do INSERT da concessão `plan_cycle` (antes a
    concessão era criada e só depois vinha o `reconcile_canceled_subscription`).
  - **A-5 — ciclo sem a listagem:** ver §Webhook e fila acima (`getSubscription` + `nextDueDate`).
- **Regra `cancel_at` em `apply_payment_event`:** pagamento de assinatura de ciclo iniciado em
  `cancel_at` ou depois **não concede nem avança** o período — o pagamento é registrado como `paid` e o
  retorno é `reconcile_payment_after_cancel` (novo). Vale para `confirmed` (só `subscription`; pacote
  não é afetado) e para `overdue` (registra vencido, sem transição para `past_due`); `refunded`/`canceled`
  não precisam da guarda (só atuam no pagamento; revogação sem concessão é no-op). O ciclo vigente
  (iniciado antes de `cancel_at`) ainda concede normalmente.
- **`PAYMENT_RESTORED` virou evento financeiro (etapa E7):** a normalização o moveu de `reconcile` para
  `financial/restored`, e `apply_payment_event` ganhou o ramo `restored`: pagamento `canceled` volta a
  `pending` (ou `overdue`, se o vencimento já passou, com a mesma transição de `past_due` do ramo
  `overdue` e a mesma guarda `cancel_at`); `paid`/`refunded`/`failed` → `ignored_stale`;
  já `pending`/`overdue` → `duplicate`. Motivo: a homologação E6 (X3c) provou que cobrança restaurada e
  paga depois deve conceder — antes viraria `ignored_stale` sem franquia. O ramo histórico só toca o
  pagamento. O ramo não verifica `expected_plan` (o plano é conferido na confirmação) nem a guarda de
  conta excluída (não concede nem reativa; a confirmação posterior passa pela guarda M-3). Divergências
  da E6 incorporadas: D8 (a simulação ignora `deleted` — o ramo trata `PAYMENT_RECEIVED` sobre cobrança
  removida defensivamente), D10 (restore não reativa a assinatura removida), D11 (restore preserva o
  status — cobrança vencida restaura como `overdue`), D13 (`EXPIRED` no lote não significa cobrança
  pendente removida).
- **Contrato do provedor (com chamadores desde a E8):** `endDate` em
  `UpdateSubscriptionInput` + leitura em `BillingSubscription` (o refine zod aceita só `endDate`;
  `null` limpa o fim); `deleteCharge`/`restoreCharge`; `paymentDate` em `BillingCharge`.
  `cancelSubscription` (`DELETE`) é usado só no caminho de parada imediata da C4b-3 (ver abaixo) —
  o cancelamento a pedido com ciclo vigente usa `PUT endDate`, não `DELETE`.
- Testes: SQL em `supabase/tests/cancellation.sql` (72 checks + 4 `expect_error`: pedido, reversão,
  M-2, regra `cancel_at`, M-1, ramo `restored`, finalização, idempotência, permissões) e
  `supabase/tests/lifecycle.sql` (5ª coluna `cancel_finalized`); unitários de
  `cancel-subscription.ts` e do contrato Asaas (`endDate`/`deleteCharge`/`restoreCharge`/`paymentDate`,
  `PAYMENT_RESTORED` financeiro); integração `billing-cancellation.integration.test.ts` (pedido sem
  chamada ao Asaas, duplicate + reversão, `trialing` → `not_active`, `PAYMENT_RESTORED` ponta a ponta,
  A-5 positivo e negativo, A-1 da auditoria E7 (cobrança seguinte removida com posterior já gerada),
  finalização pelo lifecycle).

## Efetivação do cancelamento no provedor (C4b-3)

Implementado na etapa E8 (migração `20261221000000_subscription_effectuate.sql`). O job
`POST /api/jobs/cancel-effectuate` (`Bearer <CRON_SECRET>`, a cada 5 min —
`supabase/cron/schedule-cancel-effectuate.sql`, mesmo padrão da C4b-1) chama
`resumePendingCancelEffectuations` (`lib/billing/effectuate-cancellation.ts`): seleção por estado
(pedido pendente sem confirmação **ou** pedido revertido com o flag setado), status
`active`/`past_due`/`canceled` (incluir `canceled` é o **M-1** da auditoria E7), idade mínima de
5 min em `updated_at`, teto de 10 por execução, orçamento de 40 s. Negócios com `mismatch` recente
(24 h) são pulados — o ruído de um negócio travado fica limitado a 1 op/dia e a auto-cura diária é
tentada. O provedor é instanciado uma vez antes do loop: falha de configuração vira 500 na rota,
sem ops escritas.

- **Reserva (fencing):** `claim_cancel_effectuation` devolve `ok` (direção + `cancel_at` + token de
  120 s) / `nothing` (nada a efetivar — inclui pedido + flag, que é finalização do lifecycle) /
  `in_progress` (reserva vigente). A direção `effectuate` é pedido pendente sem confirmação; a
  `cleanup` é pedido revertido com o flag setado (e recebe o `detail` da última op `effectuate`
  `done` — as cobranças removidas). `finish_cancel_effectuation` só registra o dono da reserva
  vigente e **re-checa o estado da direção** (pedido novo ou reversão entre o claim e o finish
  invalida a conclusão — `lost`, o próximo job reavalia do zero). **E9 (mitigação do M-1 da auditoria
  E8):** o `lost` por mudança de direção registra op `effectuate` com outcome `uncertain` (e libera a
  trava travada) — a corrida fica visível em `subscription_cancellation_ops` em vez de sumir; o `lost`
  por token divergente ou prazo vencido continua silencioso, como antes. `done` move o flag (`effectuate`:
  grava `cancel_provider_confirmed_at`; `cleanup`: limpa); qualquer outro outcome só registra a op.
- **Direção `effectuate` — caminho PUT** (status `active`/`past_due`, `endDate` alvo =
  `cancel_at` − 1 dia ≥ hoje SP): GET da assinatura primeiro — 404/`deleted` → `done` (o provedor
  já não tem a assinatura); status `expired`/`inactive` → `done` (recorrência já parada; o fim é
  registrado no `detail`); `endDate` existente < `cancel_at` → PUT pulado (o critério é o limite,
  não o valor exato); senão PUT `updateSubscription(id, {endDate: alvo})`. Depois: listar cobranças
  e **remover** as não-removidas com `dueDate >= cancel_at` e status `pending`/`overdue` (paga → 400,
  por isso só pendente/vencida — H6; vencida com `due < cancel_at` fica — é do ciclo vigente e
  ainda pode ser paga tarde, caminho E5.1). 400 `invalid_action` por cobrança (virou paga entre a
  lista e o DELETE) é tolerado e registrado como `skipped`. A remoção roda **em todos os caminhos**
  (inclusive com a assinatura já encerrada — D13: `EXPIRED` no lote não prova que não há pendente).
  Confirmar por leitura (GET): `endDate < cancel_at` → `done`; `endDate` nulo ou ≥ `cancel_at` →
  `mismatch`. O DELETE remove as pendentes/vencidas sozinho (E6 T9a/T6b) — sem remoção separada
  nesse caminho.
- **Direção `effectuate` — caminho DELETE** (status já `canceled` localmente — caso M-1 — **ou**
  `endDate` alvo < hoje SP, isto é, ciclo pago já encerrado): `cancelSubscription(id)` (DELETE
  imediato — corresponde ao estado local já decidido, não é "cancelamento a pedido"); confirmar
  por GET (404/`deleted`/inactive/expired → `done`; ainda `active` → `mismatch`).
- **Classificação de erros (difere do plan-change de propósito):** `uncertain` → `uncertain`;
  `unavailable`/`rate_limited` → `unavailable`; `not_found` → provedor sem a assinatura (`done`);
  `rejected` 400/`auth`/`conflict` → `mismatch` (**não há outcome terminal `refused` no effectuate**
  — o PUT é idempotente e a repetição converge: o próximo GET mostra o estado que explica a recusa).
  Erros inesperados → `unavailable`. Timeout, rede, 5xx ou leitura divergente **nunca** viram sucesso.
- **Direção `cleanup` (após reversão):** GET — 404/`deleted` → `mismatch` (flag mantido; throttle
  de 24 h; recuperação manual); senão **primeiro** limpar o `endDate` (PUT `{endDate: null}` — H3
  provou que limpa e retoma a geração; pular se já nulo), **depois** restaurar as cobranças do
  `detail` da última op `done` (GET por cobrança: se já não está `deleted`, pular como já
  restaurada; `restoreCharge` + verificar `deleted=false` na resposta; falha 400 → GET para
  conferir; se segue `deleted`, registrar como falha e seguir com as demais; se alguma ficar sem
  restaurar → `mismatch`). Confirmar por GET (`endDate == null`) → `done` + limpar o flag + op com
  `detail` `{direction: 'cleanup', restored, skipped, end_date_cleared}`. D10/D11: o restore nunca
  reativa a assinatura e preserva o status da cobrança.
- **Caso analisado e descartado (não implementado):** novo pedido dentro da janela de cleanup
  (reversão + novo pedido antes do job de 5 min) não cria lacuna — `cancel_at` novo é igual ao
  antigo (mesmo `current_period_end`, que só avança com pagamento confirmado de ciclo seguinte,
  impossível com a cobrança seguinte removida); o novo effectuate PUT o mesmo `endDate` e a
  listagem já exclui as removidas.
- **B-2 (auditoria E7) corrigido nesta etapa:** a guarda M-3 (conta excluída) foi estendida ao ramo
  `restored` de `apply_payment_event` — cobrança vencida restaurada de conta excluída continua
  restaurada, mas **não** transiciona a assinatura para `past_due`. A redefinição da função na
  migração da E8 difere da E7 **só** por essa guarda (verificado por diff).
- **Eventos `SUBSCRIPTION_*`:** o provedor emite `CREATED`/`UPDATED`/`INACTIVATED`/`DELETED`
  (docs Asaas 2026-08-27); **não existe `SUBSCRIPTION_CANCELED`** — a premissa da C4b-3 original
  estava errada e foi corrigida pela documentação oficial. Normalização em
  `lib/billing/asaas-events.ts` (objeto `subscription`: id, customer, status, value, nextDueDate,
  deleted, externalReference — **sem `endDate` no payload**); metadados em
  `lib/billing/asaas-webhook.ts` (`metadataSchema` virou união — financeiro + assinatura; eventos
  de assinatura **são gravados** e processados pela mesma fila, sem mudança na rota do webhook);
  decisão em `apply_subscription_event` (migração da E8), que **nunca escreve estado local** —
  os eventos são observações; o fluxo local é a autoridade. `updated`/`inactivated` leem a
  assinatura de volta (GET — D3) antes de decidir. Regras: `created` da vigente → `applied`
  (confirma o vínculo); `updated` com a assinatura ativa exige o fim esperado (`cancel_at` − 1
  com pedido pendente, senão null) — salvo quando a efetivação ou a limpeza ainda está pendente
  (o job é a autoridade do fim); inativa/expirada/removida no provedor → `applied` se o fim local
  já era esperado (pedido + flag, ou local já terminal), senão `reconcile_provider_inactive` /
  `reconcile_provider_deleted` (o provedor encerrou por conta própria — atenção humana; o job
  confirma o fim pela leitura e a finalização segue o flag, **nunca o evento**); `inactivated` com
  a assinatura ativa de novo → `ignored_stale`; `deleted` da vigente ativa → 
  `reconcile_provider_deleted`; da anterior (histórico) → `applied` (a remoção da anterior é
  esperada), demais eventos da anterior → `reconcile_historical_subscription`. Sem vínculo →
  `fail` (pendente); cliente divergente → `rejected_customer_mismatch`. O valor não é conferido
  (mudança de valor externa é esperada durante troca de plano pendente — o plano local só muda na
  confirmação do pagamento). Eventos de Split (`SUBSCRIPTION_SPLIT_*`) → `ignored/irrelevant`.
- Testes: SQL em `supabase/tests/effectuate.sql` (claim, finish, matriz de `apply_subscription_event`,
  B-2) + seção em `scripts/test-db.sh`; unitários de `effectuate-cancellation.ts` (caminhos
  PUT/DELETE/provedor-removido/cleanup/mismatch/uncertain, aritmética de `cancel_at` − 1 atravessando
  mês), `asaas-events.test.ts` (+ `SUBSCRIPTION_*`) e `asaas-webhook.test.ts` (+ metadados de
  assinatura); integração `billing-cancel-effectuate.integration.test.ts` (effectuate PUT, PUT
  pulado, caminho DELETE (M-1), provedor já sem assinatura, cleanup, cleanup com provedor removido,
  webhooks `SUBSCRIPTION_*`).

## Telas de planos e cobrança (E9)

Rota `/planos` (`apps/web/src/app/(app)/planos/`, link "Planos" no `MainNav`; server component com
`requireReadyBusiness`; resumo por `getBillingSummary` em `lib/billing/plan-summary.ts`, que lê tudo
pelo admin client — `subscriptions`, `billing_subscriptions`, `subscription_plan_changes`,
`pack_purchases`, `payments` e o saldo por `available_credits`). A página mostra o status da
assinatura (Em teste/Ativa/Pagamento pendente/Expirada/Cancelada), o plano (com o selo "antigo, fora
de venda" para `monthly`/`annual`), os créditos disponíveis (total + pacotes com validade), os dias de
trial ou o fim do ciclo, o pedido de cancelamento (com `cancel_at` e se a efetivação no provedor já foi
confirmada) e as últimas 5 cobranças. Os formulários são server actions com `useFormState` e redirecionam
para o link do provedor quando há checkout (`subscribeAction`, `buyPackAction`).

- **Assinar:** `subscribe-form.tsx` (plano + dados do pagador — nome, CPF/CNPJ, e-mail — que só vão ao
  Asaas); pagamento padrão **cartão de crédito** (decisão de produto de Marlon). O formulário aparece
  quando não há assinatura ou ela está `trialing`/`expired`/`canceled`.
- **Trocar de plano:** `plan-change-form.tsx` (para o outro plano; upgrade exige confirmação explícita);
  troca aberta aparece com o estado de sincronização e o botão de reversão (`revert-plan-change-form.tsx`).
  **Limitação real:** `requestPlanChange` recusa cartão (`card_not_supported`) — alterar o valor exige
  tokenização ainda não validada no sandbox; como a assinatura padrão é cartão, a troca é recusada para a
  maioria dos assinantes até a validação. A tela avisa antes e a ação devolve a recusa com a explicação.
  Plano antigo não tem troca: a tela orienta cancelar e assinar um plano à venda. Pedido de cancelamento
  bloqueia a troca (reverta o cancelamento primeiro).
- **Comprar pacote:** `buy-pack-form.tsx` (pacote do plano atual, 30 dias de validade); compra pendente
  aparece com o aviso de aguardar a confirmação do pagamento.
- **Cancelar / reverter:** `cancel-forms.tsx` (pedido: a assinatura continua ativa até o fim do ciclo pago;
  reversão: a limpeza no provedor leva até 5 minutos — e, com a trava de efetivação vigente, é recusada
  com `effectuation_in_progress`, "aguarde até 120 segundos", ver §C4b-2).
- **Checkout em voo (M1 da auditoria E5.1):** quando há linha `pending` em `billing_subscriptions`, a
  página mostra um alerta — nunca esconde o estado. Se a assinatura está ativa (pagamento tardio
  reativou a antiga com o checkout em voo), o alerta explica que concluir o checkout criaria uma segunda
  assinatura no provedor (dupla cobrança) e que a troca de plano fica indisponível até o próximo pagamento
  mensal confirmar a assinatura antiga; se não está ativa, o formulário de assinar continua com o plano
  do checkout pré-selecionado. Nos dois casos, o dono pode **descartar** o checkout
  (`abandon-checkout-form.tsx` → `abandonPendingCheckout` → `abandon_pending_checkout`, nova função da
  migração `20261222000000_e9_planos_mitigations.sql`, só service role): encerra a linha `pending` e limpa
  o `pending_plan` **só** se for o do checkout e não houver troca aberta — com os mesmos critérios de
  segurança da limpeza manual da C4a (reserva vencida + marcadores de criação > 1h ou nulos). O descarte
  **não** restaura o vínculo: a troca segue devolvendo `not_linked` até o próximo pagamento mensal
  reativar a linha antiga — a tela diz isso explicitamente. Retornos: `ok` / `not_open` (sem linha
  aberta) / `in_progress` (reserva vigente) / `too_recent` (marcador recente) / `unknown_business`.
  A decisão foi **não** estender o saneamento do lifecycle (a auditoria ofereceu "ou documentar o caminho
  manual"): o descarte é iniciado pelo dono, na tela, com os critérios de segurança já testados.
- **Mitigação do M-1 da auditoria E8 (médio, pré-produção):** as duas partes propostas foram implementadas
  (migração `20261222000000_e9_planos_mitigations.sql`): (a) a reversão recusa `effectuation_in_progress`
  enquanto a trava de 120 s do claim vigora; (b) o `finish` com `lost` por mudança de direção registra op
  `effectuate` com outcome `uncertain` e libera a trava travada — a checagem de direção passou a vir
  **antes** da de token/prazo (senão, com a trava vencida e a reversão feita no meio-tempo, o `lost` por
  prazo engoliria a mudança de direção sem registro). O `lost` por token divergente ou prazo vencido
  continua silencioso. A C4b-1 já tinha o padrão: `revert_plan_change` recusa `in_progress` com o lock
  vigente e `finish_plan_change_sync` registra a op antes da checagem de stale — a C4b-3 não tinha
  nenhum dos dois. O caso simétrico (pedido novo durante o cleanup) continua se auto-curando, agora com
  a op `uncertain` registrando a corrida.
- Testes: SQL em `supabase/tests/planos.sql` (44 checks + 4 `expect_error`: guarda da reversão, finish
  `lost` nos dois sentidos com op `uncertain`, `lost` por token silencioso, descarte em todos os estados,
  permissões) e atualização de `supabase/tests/effectuate.sql` (o `lost` por pedido sumido agora registra
  op `uncertain`); unitários de `abandon-checkout.ts` e extensão de `cancel-subscription.test.ts`
  (`effectuation_in_progress`); integração `billing-planos.integration.test.ts` (resumo ativo/em teste,
  M1 ponta a ponta, descarte recusado com reserva vigente, guarda da reversão fim a fim).

## Ciclo de vida e pacotes pós-fim (C4d)

Implementado na etapa E1 (migração `20261214000000_subscription_lifecycle.sql`):

- **Pacotes pós-fim (corrige a divergência banco × envio):** o pacote tem validade própria (30 dias) e
  vale em qualquer status da assinatura — regra que já existia no banco (`credit_grant_eligible`,
  C4a). O que faltava era o envio respeitá-la: `decide.ts` barrava por status antes dos créditos.
  Agora o worker consulta `available_pack_credits(business_id)` (saldo só de pacotes, mesma
  elegibilidade do banco) e passa o sinal por origem ao `decide`: negócio `expired`/`canceled`
  **com** pacote válido e saldo envia (a reserva atômica confirma — nesses status, só o pacote é
  elegível); **sem** pacote, continua `paused_billing` (RN-16). Nos demais status o comportamento
  não muda. Mensagens de teste do dono não usam pacote (continuam barradas em `expired`/`canceled`).
  - **Divergência D5 (spec RN-16 × data-model):** a RN-16 diz que em `expired`/`canceled` novas
    mensagens ficam `paused_billing`, e o data-model/C4a diz que o pacote vale em qualquer status.
    **Prevalece a regra do pacote** (decisão deliberada e testada na C4a): a frase da RN-16 vale
    para mensagens sem pacote. A spec precisará de emenda registrando essa exceção — a emenda é
    uma etapa documental própria; esta etapa não reescreve a spec.
- **Job de expiração/tolerância:** `GET|POST /api/jobs/subscription-lifecycle` (`Bearer <CRON_SECRET>`,
  a cada hora — `supabase/cron/schedule-subscription-lifecycle.sql`) chama `run_subscription_lifecycle()`:
  - `trialing` com `trial_ends_at` vencido → `expired`;
  - `past_due` com `grace_until` vencido (ou nulo) → `canceled` (RN-16), com `canceled_at`;
    `trialing` com trial vencido → `expired`. Ao transicionar para status terminal
    (`expired`/`canceled`), as linhas **`active` e `pending`** de `billing_subscriptions` sem
    reserva vigente (`checkout_locked_until` nulo/vencido) são encerradas (`ended`), o que destrava
    a reassinatura por `begin_subscription_checkout` (antes: `previous_open`/`already_subscribed`
    para sempre — qualquer linha aberta, inclusive uma `pending` de checkout abandonado, trava o
    `begin` em `canceled`/`expired`; a `pending` preservada **não** é uma tentativa retomável, pois
    sem `ok` do `begin` não há token novo e o vínculo exige o token da reserva vigente). Linha com
    reserva vigente (checkout em voo) **não** é encerrada; `pending` com marcador de criação
    (`*_create_started_at`) só é encerrada com marcador de mais de 1 hora (mesmo critério da
    limpeza manual da C4a), porque encerrar a linha inviabiliza `clear_checkout_creation`
    (`not_open`) justamente na janela em que uma criação no provedor pode estar em curso. A mesma
    varredura faz **saneamento** idempotente: negócio que já está em `expired`/`canceled` com linha
    aberta encerrável tem a linha encerrada (contada em `billing_rows_ended`), de modo que nenhuma
    linha fica travada para sempre. O encerramento é só local/histórico: a linha encerrada é
    histórico local, o vínculo vigente em `subscriptions` não é apagado, cancelar a recorrência no
    provedor continua sendo a C4b-3 e um pagamento tardio segue o tratamento existente de eventos
    (eventos de assinaturas anteriores são o território da C4f, implementada na etapa E5);
  - mensagens em `paused_billing` cujo atendimento + espera passou de 72h → `skipped_stale`
    (a spec atribui essa transição à reativação; o worker já a fazia ao reavaliar a mensagem, e a
    varredura a torna independente da cadência de reavaliação).
  - Resposta só com contagens: `{ ok, trialExpired, graceCanceled, billingRowsEnded, stalePaused, ms }`.
  - Testes SQL: `supabase/tests/lifecycle.sql` (trial vencido expira; tolerância vencida cancela e a
    reassinatura volta a ser aceita; reassinatura após trial expirado com linha `active` e com linha
    `pending`; saneamento de linha aberta em negócio já terminal; `reserve_credit` em
    `expired`/`canceled` consumindo só o pacote e `ineligible` sem pacote; pacote vencido com saldo
    de pacote 0; idempotência; permissões).
- **Emenda à constraint de vínculo de `billing_subscriptions` (correção de desenho da E1):** a
  constraint da C4a, `(status = 'pending') = (provider_subscription_id is null)`, supunha que só
  linhas `active` viram `ended` — uma `pending` encerrada (sem id por definição) a violava sempre
  (bug exposto pela suíte SQL ao encerrar a primeira `pending`). A própria migration da E1
  (ainda não aplicada em nenhum ambiente) substitui a constraint por
  `billing_subscriptions_status_link_check`, com a invariante separada por status: `pending` →
  `provider_subscription_id` nulo; `active` → id presente; `ended` → qualquer um dos dois
  (`active` encerrada tem id; `pending` encerrada não tem — tentativa encerrada sem assinatura
  no provedor). A constraint `(status = 'ended') = (ended_at is not null)` não muda, e nenhuma
  função depende da forma antiga: `begin`/`link`/`mark`/`clear`/`release` e a troca de plano
  testam o status explicitamente, sem inferir status da ausência do id nesta tabela.
- **Reativação do vínculo após pagamento tardio (correção E5.1, achado ALTO A-1 do scan de
  auditoria completa de 2026-12-08; migração `20261219000000_reactivate_link_on_late_payment.sql`,
  que redefine `apply_payment_event`):** o encerramento da linha na expiração do trial deixava
  um buraco: o cliente pagava a 1ª cobrança depois do trial (o vencimento dela é a própria data
  de fim do trial — caminho normal), `apply_payment_event` reativava a assinatura para `active`,
  mas a linha do histórico continuava `ended` — `request_plan_change` devolvia `not_linked` e
  `begin_subscription_checkout` devolvia `already_subscribed`, e o cliente pagante ficava travado
  para sempre na troca de plano. A correção é no `apply_payment_event`: no mesmo `IF` que reativa
  a assinatura (pagamento confirmado do ciclo vigente), a linha `ended` da própria assinatura
  vigente volta para `active` (com `ended_at` limpo), **só se não houver outra linha aberta do
  negócio** — a guarda cobre a corrida em que um novo checkout foi iniciado enquanto `expired`
  (sem ela, a reativação violaria o índice único de uma linha aberta por negócio e o evento
  falharia; com ela, a linha antiga fica encerrada e o checkout em voo segue). O ramo histórico
  (C4f) nunca reativa vínculo: ele só existe quando o id do evento difere do vigente. Assinatura
  `canceled` também não reativa por pagamento (o ramo confirmed retorna
  `reconcile_canceled_subscription` antes do `UPDATE` — a reassinatura por `begin` continua sendo
  o caminho, como a E1 provou). Invariante restaurada: linha aberta ⟺ assinatura não-terminal.
  Testes SQL: `supabase/tests/reactivation.sql` (cenário A-1 de ponta a ponta até o pedido de
  troca aceito; regressão E1/A1 sem pagamento; corrida com checkout em voo; regressão E5 de
  tardio de assinatura antiga; `canceled` preservado).
- **Guarda de conta excluída no pagamento confirmado (emenda M-3 no mesmo pacote E5.1,
  achado médio M-3 do scan; mesma migração `20261219000000`):** `apply_payment_event` não
  consultava `businesses.deleted_at`, então um pagamento tardio de conta excluída concedia
  crédito e reativava a assinatura (o envio seguia bloqueado pela E2.1, mas o cliente
  continuava sendo cobrado no Asaas e uma conta purgada podia voltar a `active` por boleto
  pago com atraso). A guarda fica no ramo `confirmed` do caminho corrente, logo após o
  pagamento ser registrado como `paid` e antes de qualquer concessão: com `deleted_at`
  preenchido, o evento retorna `reconcile_deleted_account` — fato registrado, sem crédito e
  sem reativação; o retorno `reconcile_*` flui para a view de atenção sem tocar o TS, e é o
  destino certo (dinheiro recebido de conta excluída é item de conciliação, possível
  devolução). Um único `IF` cobre pacote, cota de ciclo e reativação. **Estorno preservado:**
  o ramo `refunded` é outro `IF` e continua aplicado para conta excluída (dinheiro saindo,
  com revogação do saldo restante). O ramo histórico (C4f) já não concedia e não muda.
  Resíduo aceito e registrado: `overdue` de conta excluída só marcaria `past_due` + tolerância
  numa assinatura que ninguém mais usa (sem crédito, sem reativação, sem envio e sem troca de
  plano) — inerte, fora do escopo mínimo. Limite honesto: a guarda estanca o dano local; não
  cancela a recorrência no provedor (isso é a C4b-3) — a exclusão não deve ser vendida como
  "cancelamento da cobrança". Testes SQL: `supabase/tests/reactivation.sql`, seção M-3
  (pacote sem concessão; assinatura `past_due` sem reativação; estorno ainda aplicado com
  revogação; histórico inalterado).
- **Continua fora da C4d:** avisos de trial dos dias 5/7 (job `/api/jobs/trial`,
  ainda planejado).

## Compra de pacotes (C4e)

Implementada na etapa E4 (migração `20261217000000_pack_purchases.sql`):

`purchasePack(admin, provider, {businessId, plan, method})` (`lib/billing/pack-purchase.ts`), sem tela
(a tela é a E9):

1. `begin_pack_purchase` → linha da intenção em `pack_purchases` (nova ou a pendente reaproveitada),
   valor e créditos do pacote pelo catálogo (`plan_offer`, no banco), vencimento de hoje (data
   America/Sao_Paulo — cobrança avulsa vence na emissão) e a **reserva de execução** (token + prazo de
   120 s). Outra execução com a reserva vigente recebe `in_progress` sem chamar o Asaas.
2. Cobrança: procura por `externalReference = "pack:<business_id>:<purchase_id>"` (o id da linha é o
   `purchase_id`; é o formato que o webhook da C3 já reconhece); senão cria com esse mesmo valor,
   cliente, valor do catálogo e a forma de pagamento informada.
3. `link_pack_charge` grava o id da cobrança e marca a compra `charged`. O pagamento e a concessão do
   pacote continuam na C3: o webhook resolve o negócio pela referência, confere o cliente vinculado e
   `apply_payment_event` concede a cota `pack` (30 dias) uma única vez por pagamento. Evento que chegue
   antes do vínculo é aplicado do mesmo jeito — a concessão não depende de `pack_purchases`.

- **Anti-duplicidade (o desenho central da C4e).** O Asaas não é idempotente por `externalReference`,
  a busca por ela não tem consistência imediata garantida e uma chamada abortada por timeout pode ser
  concluída depois pelo provedor. Sem um marcador persistente, uma criação incerta de cobrança avulsa
  geraria cobrança duplicada. Por isso, espelhando a C4a:
  - **no máximo uma compra pendente por negócio** (índice único parcial): cliques repetidos e
    tentativas concorrentes convergem para a mesma linha e a mesma referência; compra pendente com
    outro plano ou outra forma de pagamento → `plan_mismatch`;
  - **marcador de criação** `charge_create_started_at`, gravado com o token (`mark_pack_charge_creation`)
    **antes** de chamar o provedor: busca encontra → usa e vincula; busca vazia com o marcador já
    gravado → **não cria**: `unconfirmed`; resultado incerto (timeout, rede, 5xx, 429, 422, 400 sem
    erros do Asaas, resposta ilegível, erro inesperado) → procura de novo e, sem achar, mantém o
    marcador (`unconfirmed`);
  - **recusa comprovada** (HTTP 400 com erros de validação do Asaas, 401/403) encerra a compra como
    `failed` (`fail_pack_purchase`, com o motivo técnico em `last_error`), sem resíduo bloqueante: uma
    compra nova é outra linha, com outra referência;
  - cobrança encontrada com outro cliente ou outro valor → `conflict` (conciliação manual, nada é
    vinculado nem sobrescrito).
- **Pré-condição:** a compra exige o cliente do provedor já vinculado pelo checkout da C4a
  (`subscriptions.provider_customer_id`). Pacote é adicional de um plano e criar o cliente (com os
  dados do pagador) é responsabilidade do checkout: sem cliente → `no_customer`; cliente de outro
  provedor → `provider_conflict`; negócio inexistente ou excluído → `unknown_business`. A tela da E9
  roda o checkout antes de oferecer o pacote.
- **Retomada de incertos:** `reconcilePackPurchase(admin, provider, purchaseId)` reserva a compra
  (`claim_pack_purchase`, fencing com token), procura a cobrança pela referência e vincula se ela
  existir — **nunca cria**. O job `GET|POST /api/jobs/pack-purchases` (`Bearer <CRON_SECRET>`, a cada
  5 minutos — `supabase/cron/schedule-pack-purchases.sql`) chama `resumeUnconfirmedPackPurchases`
  (`lib/billing/resume-pack-purchases.ts`), que seleciona as compras pendentes com marcador de
  criação de pelo menos 5 minutos, sem cobrança vinculada e sem reserva vigente (até 10 por execução,
  orçamento de 40s). Resposta só com contagens: `{ ok, selected, linked, alreadyCharged, unconfirmed,
  inProgress, nothing, conflicts, errors, ms }`.
- `unconfirmed` persistente (a cobrança nunca aparece na busca) é recuperável pela conciliação manual,
  nos mesmos termos do checkout: conferir no Asaas que não existe cobrança com a referência
  `pack:<business_id>:<purchase_id>`, marcador com pelo menos 1 hora, nenhuma reserva vigente e
  `select clear_pack_charge_creation('<purchase_id>', true);` — a compra volta a poder criar com a
  **mesma** referência na próxima tentativa (retornos: `cleared`, `not_marked`, `locked`, `too_recent`,
  `not_confirmed`, `not_open`).
- Resultados de `purchasePack`: `charged` (com `checkoutUrl` e `dueDate` da cobrança), `in_progress`,
  `unconfirmed`, `refused` (`no_customer`, `provider_conflict`, `unknown_business`, `plan_mismatch`,
  `provider_refused`), `retry` (com o passo) e `conflict` (com o passo).
- `method` é obrigatório e sem padrão, como na C4a: a forma de pagamento da compra avulsa é decisão de
  produto em aberto; quem chama informa.
- Testes: unitários de `purchasePack`/`reconcilePackPurchase` e do job de retomada (ordem
  marca → criação provada; criação incerta sem segunda chamada; recusa comprovada sem resíduo);
  SQL em `supabase/tests/pack_purchases.sql` (begin/marcador/vínculo/falha/claim/limpeza manual,
  invariantes, permissões); integração `billing-pack-purchase.integration.test.ts` (Asaas simulado:
  caminho feliz com concessão única, resposta perdida sem duplicar, retomada e recusa).

## Eventos tardios de assinaturas anteriores (C4f)

Implementado na etapa E5 (migração `20261218000000_late_events.sql` + roteamento em
`lib/billing/process-events.ts`):

- **Roteamento pelo histórico:** quando a assinatura do evento não é a vigente
  (`subscriptions.provider_subscription_id`), o processador consulta `billing_subscriptions` por
  `(provider, provider_subscription_id)` — único no banco, sem ambiguidade — e roteia ao negócio dono
  daquela assinatura, com a mesma conferência de cliente do caminho vigente
  (`rejected_customer_mismatch`). Sem linha no histórico, o evento segue `unlinked` como antes
  (pendente até esgotar, visível na view de atenção). O banco refaz a conferência dentro de
  `apply_payment_event`: assinatura diferente da vigente e fora do histórico **deste** negócio
  continua `rejected_subscription`.
- **Ciclo sem provedor:** para o alvo histórico, o processador nunca chama `listSubscriptionCharges`
  (a assinatura anterior pode nem existir mais no Asaas): pagamento já registrado usa o ciclo gravado;
  pagamento desconhecido vai sem ciclo, porque o banco conclui em conciliação antes de validar ciclo.
- **Matriz de efeitos** (ramo histórico de `apply_payment_event`; a vigente nunca é tocada — sem
  transição de status, sem `grace_until`, sem cota nova, sem mudar `provider_subscription_id`):

  | Evento | Pagamento existente | Pagamento desconhecido |
  | --- | --- | --- |
  | `refunded` | aplicado: status `refunded` + revogação do saldo restante da concessão daquele pagamento (`reconcile_refund_without_confirmation` se ele nunca foi pago) | `reconcile_historical_payment` |
  | `overdue` | aplicado só no pagamento (status `overdue`); a vigente **não** vira `past_due` | `reconcile_historical_payment` |
  | `canceled` | aplicado só no pagamento (mesmas respostas do caminho vigente) | `reconcile_historical_payment` |
  | `confirmed` | o fato é registrado no pagamento (`paid` + `paid_at`), **sem** concessão e sem avançar a vigente: `reconcile_historical_payment` | `reconcile_historical_payment` |

  Pagamento desconhecido **não é registrado** em `payments` e não gera crédito: a assinatura que
  pagaria já foi substituída/encerrada. O evento concluído com `reconcile_historical_payment` fica na
  `billing_events_attention` como `reconciliation`, para a decisão humana (estorno no provedor ou
  ajuste manual de crédito). O mesmo vale para a confirmação tardia de um pagamento existente: o
  dinheiro é fato, mas conceder cota de um ciclo de uma assinatura encerrada é decisão de conciliação,
  não automática.
- **Sem regressão na vigente:** o caminho da assinatura vigente é o mesmo de antes (a migração só
  desvia quando a assinatura do evento difere da vigente **e** consta do histórico do negócio);
  eventos de assinatura (`SUBSCRIPTION_*`) seguem o tratamento da C4b-3 (etapa E8, ver acima) —
  a vigente é resolvida pelo mesmo helper de resolução por assinatura do caminho financeiro.
- Testes: SQL em `supabase/tests/late_events.sql` (estorno tardio com revogação da cota, vencimento
  sem `past_due` na vigente, confirmação tardia sem concessão, pagamento desconhecido em conciliação,
  `rejected_mismatch`, histórico de outro negócio recusado e regressão do caminho vigente);
  integração `billing-late-events.integration.test.ts` (webhook de ponta a ponta, incluindo a prova
  de que o Asaas não é consultado pela assinatura anterior).

## Conciliação de checkout `unconfirmed` (procedimento do operador)

Regra fundamental: **uma busca vazia isolada não prova que a criação não ocorreu nem que não está em andamento.** O
Asaas não garante consistência imediata da busca por `externalReference` e pode concluir uma requisição que o nosso
lado abortou. Na dúvida, não limpe: o checkout continua recuperável (cada nova tentativa do cliente só consulta).

Quem executa: operador com acesso ao SQL Editor do Supabase (papel `service_role`/dono do banco) e ao painel ou à API
do Asaas. A função não está disponível para usuários do app (`authenticated`/`anon`).

### 1. Identificar o negócio e a etapa pendente

```sql
select b.id as row_id, b.business_id, biz.name as negocio, b.plan, b.status,
       b.customer_create_started_at, b.subscription_create_started_at,
       b.provider_customer_id, b.checkout_locked_until,
       s.provider_customer_id as cliente_vinculado
  from billing_subscriptions b
  join businesses biz on biz.id = b.business_id
  join subscriptions s on s.business_id = b.business_id
 where b.status <> 'ended'
   and (b.customer_create_started_at is not null or b.subscription_create_started_at is not null);
```

- `customer_create_started_at` preenchido → etapa **cliente**.
- `subscription_create_started_at` preenchido → etapa **assinatura** (o cliente já está vinculado: `provider_customer_id`).
- `checkout_locked_until` no futuro → há execução em curso: **pare** e volte depois.

### 2. Referências a consultar no Asaas

| Etapa | `externalReference` | Chave alternativa (independe da referência) |
| --- | --- | --- |
| Cliente | `business_id` | CPF/CNPJ do pagador (pedir ao dono do negócio; não é guardado no Avalia.AI) |
| Assinatura | `row_id` (id da linha em `billing_subscriptions`) | `provider_customer_id` já vinculado |

### 3. Conferências (todas obrigatórias, registrando data/hora de cada uma)

Pela API (`GET`, ambiente correto: sandbox ou produção) ou pelo painel, se ele exibir os mesmos dados:

- **Etapa cliente**
  1. `/v3/customers?externalReference=<business_id>`
  2. `/v3/customers?cpfCnpj=<somente dígitos>` — um cliente com esse documento criado no horário do marcador indica
     criação nossa ainda não localizada pela referência.
- **Etapa assinatura**
  1. `/v3/subscriptions?externalReference=<row_id>`
  2. `/v3/subscriptions?customer=<provider_customer_id>` — qualquer assinatura do cliente criada após o marcador.
  3. `/v3/payments?customer=<provider_customer_id>` — cobranças geradas (a assinatura gera a primeira na criação).
- Incluir registros removidos/inativos na análise: um recurso removido também prova que a criação ocorreu.

### 4. Decisão

| Situação | Interpretação | Ação |
| --- | --- | --- |
| Recurso encontrado pela referência | criação ocorreu | **Não limpar.** A próxima tentativa do cliente encontra e vincula (ou peça ao cliente para tentar de novo). |
| Encontrado só pela chave alternativa (documento, cliente, cobrança) | criação provável com referência ainda não indexada, ou divergência | **Não limpar.** Repetir a conferência mais tarde; se persistir sem referência, tratar como conflito (escalar; não criar outro). |
| Nada encontrado, marcador com menos de 1 hora | criação pode estar em andamento | **Não limpar** (a função recusa com `too_recent`). |
| Nada encontrado em **duas rodadas completas** de conferência, com pelo menos 15 minutos entre elas, marcador com 1 hora ou mais e sem reserva vigente | criação não ocorreu | Pode limpar (passo 5). |

### 5. Limpeza (só com todas as condições do passo 4 atendidas)

```sql
select clear_checkout_creation('<row_id>', 'customer' | 'subscription', null, true);
```

| Retorno | Significado |
| --- | --- |
| `cleared` | marcador limpo e token da última reserva invalidado; a próxima tentativa do cliente pode criar |
| `not_confirmed` | faltou `true` no último parâmetro (confirmação da conferência) |
| `too_recent` | marcador com menos de 1 hora |
| `locked` | há reserva vigente (execução em curso) |
| `not_marked` | não há marcador nessa etapa |
| `not_open` | linha inexistente ou encerrada |

### 6. Registro da evidência e da decisão

O banco não guarda o motivo da limpeza: registre no chamado/incidente, antes de executar o passo 5:

- `row_id`, `business_id`, etapa, valor do marcador (`*_create_started_at`);
- cada consulta feita (endpoint ou tela, parâmetros, data/hora e resultado, inclusive vazios) nas duas rodadas;
- decisão (limpar / aguardar / escalar), operador responsável e data/hora;
- retorno exato de `clear_checkout_creation`, quando executada.

Nunca registre CPF/CNPJ completo no chamado (use só os 3 últimos dígitos).
