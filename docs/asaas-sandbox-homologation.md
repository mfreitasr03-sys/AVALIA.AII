# Homologação do Asaas no sandbox — C4b-2 (cancelamento e reversão)

Roteiro para validar no **sandbox** do Asaas os comportamentos dos quais dependem o cancelamento no fim do período
pago e a reversão do cancelamento (estratégia A: remover as cobranças futuras e limitar a recorrência com `endDate`).

- Base do código: `main` em `a6acf1ca5e4530f6588f309be03831db39d6e14e` (C3, C4a e C4b-1 integradas).
- Este documento **não autoriza** chamadas ao Asaas nem a implementação da C4b-2/C4b-3: a execução depende de
  autorização explícita.
- Convenção: **[F]** fato comprovado no código; **[D]** documentado pelo Asaas; **[H]** hipótese a confirmar aqui.

---

## 1. Estado atual do código

### 1.1 Implementado [F]

| Necessidade | Onde | Situação |
| --- | --- | --- |
| Consultar assinatura | `BillingProvider.getSubscription` (`lib/billing/asaas.ts`) | Existe; não lê `endDate` |
| Atualizar assinatura | `BillingProvider.updateSubscription` | Só valor, descrição e `updatePendingCharges` (`updatePendingPayments`) |
| Encerrar assinatura | `BillingProvider.cancelSubscription` | `DELETE /subscriptions/{id}` |
| Consultar cobrança | `getCharge`, `listSubscriptionCharges` | Existe; a listagem inclui removidas (`deleted`), até 1.000 cobranças |
| Webhook de cobranças | `app/api/webhooks/asaas/route.ts` + `asaas-events.ts` | `PAYMENT_DELETED` → evento `canceled` (pagamento `canceled`); `PAYMENT_RESTORED` → só conciliação (`reconcile_restored`) |
| Pagamento confirmado de pagamento já `canceled` | `apply_payment_event` (C3) | `ignored_stale` (sem franquia) |
| Pedido de cancelamento | `subscriptions.cancel_requested_at` (C4b-1) | Coluna existe, sem escritor; só bloqueia a troca de plano |

### 1.2 Ausente [F]

- Contrato do provedor: enviar/ler `endDate`; remover cobrança (`DELETE /payments/{id}`); restaurar cobrança
  (`POST /payments/{id}/restore`); ler a data de pagamento das cobranças (`paymentDate`).
- Webhook: eventos `SUBSCRIPTION_*` são ignorados como desconhecidos (`normalizeAsaasEvent`), sem gravação.
- Banco: `cancel_at`, funções de pedido/reversão/efetivação do cancelamento, histórico de operações de cancelamento.
- Regra de `apply_payment_event` para pagamento de ciclo iniciado em `cancel_at` ou depois (decisão aprovada, ainda
  não implementada).

---

## 2. Referências do Asaas e hipóteses

### 2.1 Documentado [D]

| Tema | Referência | Conteúdo (resumo) |
| --- | --- | --- |
| Remoção de cobrança | [Excluir cobrança](https://docs.asaas.com/reference/excluir-cobranca), [Remove payment](https://docs.asaas.com/reference/remove-payment) | Só cobranças pendentes ou vencidas podem ser removidas; depois de removida, não pode mais ser paga |
| Restauração | [Restaurar cobrança removida](https://docs.asaas.com/reference/restaurar-cobranca-removida) | Restaura pelo id original, sem gerar novo id; pode ser recusada se o estado não permitir |
| `endDate` | [Atualizar assinatura existente](https://docs.asaas.com/reference/atualizar-assinatura-existente), [Criar nova assinatura](https://docs.asaas.com/reference/assinaturas-1) | Campo "data limite para vencimento das cobranças"; a assinatura segue ativa até ser removida ou atingir `endDate`/`maxPayments` |
| Geração antecipada | [FAQ - Assinaturas](https://docs.asaas.com/docs/faq-assinaturas) | Cobranças da assinatura geradas, por padrão, 40 dias antes do vencimento |
| Alteração de valor em cartão | [Criando assinatura com cartão](https://docs.asaas.com/docs/criando-assinatura-com-cartao-de-credito) | Exige tokenização habilitada |
| Eventos de assinatura | [Eventos para assinaturas](https://docs.asaas.com/docs/eventos-para-assinaturas) | `SUBSCRIPTION_CREATED`, `_UPDATED`, `_INACTIVATED`, `_DELETED` |
| Remoção da assinatura | [Webhooks (assinaturas e parcelamentos)](https://docs.asaas.com/docs/webhooks-3), [Listar cobranças de uma assinatura](https://docs.asaas.com/reference/listar-cobrancas-de-uma-assinatura) | Ao remover a assinatura chegam `PAYMENT_DELETED` das cobranças; cobranças removidas com a assinatura deixam de ser listadas |
| Entrega de webhooks | [Introdução - Webhooks](https://docs.asaas.com/docs/sobre-os-webhooks) | O mesmo evento pode chegar mais de uma vez; eventos guardados por 14 dias |

### 2.2 Hipóteses a comprovar [H]

- H1. `endDate` impede a geração de novas cobranças com vencimento posterior a ele.
- H2. `endDate` não remove nem altera cobranças já geradas (pendentes, vencidas ou pagas).
- H3. `endDate` pode ser limpo (`null`) ou prorrogado, e a geração é retomada sem duplicar cobranças.
- H4. Remover uma cobrança de assinatura não encerra a assinatura nem é recriada pela recorrência.
- H5. A restauração devolve a cobrança a `PENDING` (ou `OVERDUE`), com mesmo id, valor e vencimento, inclusive com
  `endDate` ativo.
- H6. Cobrança paga não pode ser removida; a recusa tem status/códigos estáveis.
- H7. Operações repetidas têm respostas reconhecíveis ("já removida", "não removida").
- H8. `DELETE /subscriptions/{id}`: destino de cobranças pagas, pendentes e vencidas (a documentação diverge).
- H9. `PUT` de valor com `updatePendingPayments: true` altera as cobranças pendentes já geradas e não as pagas.

---

## 3. Preparação do sandbox

- **Credenciais:** somente a chave do **sandbox**, em variável de ambiente da máquina que executa
  (ex.: `ASAAS_API_KEY`). Nunca colar a chave em mensagens, chamados, logs ou neste documento.
- **Base URL:** `https://api-sandbox.asaas.com/v3`; cabeçalhos `access_token` (da variável) e `User-Agent`.
- **Cliente de teste:** nome fictício, CPF de teste válido para o sandbox, `externalReference` exclusiva do teste
  (ex.: `homolog-c4b2-<data>`). Não usar dados reais.
- **Webhook:** endpoint de captura dedicado ao sandbox, com todos os eventos `PAYMENT_*` e `SUBSCRIPTION_*`
  habilitados e token próprio; o painel de logs de webhooks do Asaas é a segunda fonte de evidência.
- **Assinatura base (AB):** Pix, `MONTHLY`, 29,90, `nextDueDate` = hoje + 5 dias. Pela regra dos 40 dias devem existir
  C1 (vencimento +5) e C2 (vencimento +35); confirmar na listagem antes de começar.
- **Registro de evidências** (por passo): data/hora; método e caminho; status HTTP e corpo da resposta (sem chave e
  sem CPF); `GET /subscriptions/{id}` e `GET /subscriptions/{id}/payments` antes e depois; ids, tipos e horários dos
  eventos recebidos (inclusive duplicados).
- **Observação diferida:** testes que dependem da geração automática são observados de novo **após 24 h**.

---

## 4. Matriz de testes T1–T10

Modelo de preenchimento (copiar abaixo de cada teste):

| Campo | Observado |
| --- | --- |
| Data/hora de execução | |
| Executor | |
| Ids (assinatura / cobranças) | |
| Status HTTP e códigos de erro | |
| Estado da assinatura após (`GET`) | |
| Estado de cada cobrança após (`GET`) | |
| Eventos recebidos (tipo, id, horário) | |
| Observação após 24 h (se aplicável) | |
| Hipóteses confirmadas / refutadas | |
| Resultado | ☐ Aprovado ☐ Reprovado ☐ Bloqueia a estratégia A |

### T1 — `PUT /subscriptions/{id}` com `endDate`

- **Pré-condições:** AB ativa; C1 e C2 pendentes.
- **Chamada:** `PUT /subscriptions/{id}` com `{"endDate": "<dia anterior ao vencimento de C2>"}`.
- **Observar:** `endDate` e `status` no `GET`; C2 mantida ou removida; nenhuma cobrança nova após 24 h; eventos
  `SUBSCRIPTION_UPDATED` e eventual `PAYMENT_DELETED`.
- **Evidência:** resposta do `PUT`; `GET`s antes/depois; listagem após 24 h; eventos.
- **Risco:** se não impedir novas cobranças, a renovação continua; se remover C2 silenciosamente, o histórico de
  operações diverge; se mudar o status, o cancelamento efetiva antes do fim do período pago. Hipóteses: H1, H2.

### T2 — Remoção de cobranças futuras

- **Pré-condições:** C2 pendente (AB, com ou sem T1).
- **Chamada:** `DELETE /payments/{C2}`.
- **Observar:** `deleted: true`; `GET` de C2 removida; assinatura ativa e `nextDueDate` inalterado; **após 24 h, nenhuma
  cobrança recriada com o mesmo vencimento**; `PAYMENT_DELETED` com `subscription`.
- **Evidência:** resposta; `GET` da cobrança e da assinatura; listagem após 24 h; evento.
- **Risco:** cobrança recriada pode ser paga após o cancelamento; cobrança removida e não restaurada interrompe a
  franquia do ciclo seguinte (desejado no cancelamento, indevido na reversão). Hipótese: H4.

### T3 — `DELETE /payments/{id}` por estado

- **Pré-condições:** C1 paga (simulação de pagamento do sandbox) e uma cobrança vencida (T6).
- **Chamadas:** `DELETE /payments/{C1}` e `DELETE /payments/{vencida}`.
- **Observar:** na paga, recusa com status e códigos exatos e cobrança intacta; na vencida, remoção e
  `PAYMENT_DELETED`; efeito na assinatura.
- **Evidência:** respostas completas (status + `errors[].code`); `GET`s; eventos.
- **Risco:** remover cobrança paga perderia histórico financeiro; o formato da recusa define a classificação
  (recusa comprovada × incerta) no código. Hipótese: H6.

### T4 — `POST /payments/{id}/restore`

- **Pré-condições:** C2 removida (T2), vencimento futuro.
- **Chamada:** `POST /payments/{C2}/restore`.
- **Observar:** mesmo id; status `PENDING`; valor e vencimento originais; volta à listagem; link de pagamento
  funcional; `PAYMENT_RESTORED`.
- **Variações:** (a) vencimento já passado; (b) com `endDate` ativo anterior ao vencimento; (c) após
  `DELETE /subscriptions/{id}`.
- **Evidência:** respostas; `GET`s; eventos de cada variação.
- **Risco:** restauração recusada inviabiliza a reversão; novo id quebra o vínculo dos eventos. Hipótese: H5.

### T5 — Limpar ou alterar `endDate`

- **Pré-condições:** T1 aplicado.
- **Chamadas (em ordem):** `PUT` com `{"endDate": null}`; se recusado, `PUT` sem o campo; `PUT` com data distante.
- **Observar:** valor final no `GET`; retomada da geração (cobrança do ciclo seguinte após 24 h, sem duplicar a C2
  restaurada); `SUBSCRIPTION_UPDATED`.
- **Evidência:** respostas; `GET`s; listagem após 24 h; eventos.
- **Risco:** sem limpar nem prorrogar, a reversão não restabelece a recorrência; retomada que recria cobrança já
  restaurada gera cobrança duplicada. Hipótese: H3.

### T6 — Cobranças vencidas

- **Pré-condições:** assinatura com cobrança vencida (vencimento hoje + 1, observada após o vencimento, ou recurso
  equivalente do sandbox).
- **Chamadas:** `PUT endDate` anterior ao vencimento da vencida; `DELETE` e `restore` da vencida;
  `DELETE /subscriptions/{id}` com a vencida existente.
- **Observar:** `endDate` não remove a vencida (obrigação anterior preservada); estado após a restauração (`OVERDUE`?);
  destino da vencida no `DELETE` da assinatura; `PAYMENT_OVERDUE`, `PAYMENT_DELETED`, `PAYMENT_RESTORED`.
- **Evidência:** respostas; `GET`s; eventos.
- **Risco:** perder cobrança vencida legítima ou mantê-la pagável após o cancelamento. Hipóteses: H2, H5, H8.

### T7 — Operações repetidas (idempotência)

- **Chamadas:** `DELETE /payments/{id}` em cobrança já removida; `restore` em cobrança ativa; `PUT` com o mesmo
  `endDate` duas vezes; `DELETE /subscriptions/{id}` duas vezes.
- **Observar:** status e códigos exatos de cada repetição; nenhum efeito novo nos `GET`s; eventos duplicados ou
  ausentes.
- **Evidência:** respostas completas; `GET`s; eventos.
- **Risco:** sem padrão confiável de "já feito", resposta incerta não pode ser repetida com segurança (exige conferir
  por `GET` sempre). Hipótese: H7.

### T8 — Eventos por operação

- **Pré-condições:** endpoint de captura ativo durante T1–T7 e T9–T10.
- **Observar:** tabela operação → eventos (tipo, id, `subscription`, `payment.status`, `deleted`), ordem e atraso,
  duplicados.
- **Evidência:** export do endpoint de captura e do painel de logs.
- **Risco:** evento não previsto altera pagamentos no banco (`PAYMENT_DELETED` → pagamento `canceled`; pagamento
  posterior → `ignored_stale`, sem franquia); evento esperado ausente deixa o banco desatualizado.

| Operação | Eventos esperados [H] | Eventos observados |
| --- | --- | --- |
| `PUT endDate` | `SUBSCRIPTION_UPDATED` | |
| `DELETE /payments/{id}` | `PAYMENT_DELETED` | |
| `POST /payments/{id}/restore` | `PAYMENT_RESTORED` | |
| `PUT endDate = null` / prorrogação | `SUBSCRIPTION_UPDATED`, `PAYMENT_CREATED` (geração) | |
| `DELETE /subscriptions/{id}` | `SUBSCRIPTION_DELETED`, `PAYMENT_DELETED` | |
| `PUT value` + `updatePendingPayments` | `SUBSCRIPTION_UPDATED`, `PAYMENT_UPDATED` | |

### T9 — `DELETE /subscriptions/{id}` (efetivação, C4b-3)

- **Pré-condições:** assinatura com cobrança paga, pendente futura e vencida.
- **Chamada:** `DELETE /subscriptions/{id}`.
- **Observar:** destino de cada cobrança; status final da assinatura; `SUBSCRIPTION_DELETED` e `PAYMENT_DELETED`;
  listagem após a remoção.
- **Evidência:** resposta; `GET`s de cada cobrança; listagem; eventos.
- **Risco:** documentação divergente sobre o destino das cobranças existentes. Hipótese: H8.

### T10 — `PUT` de valor com `updatePendingPayments` (dependência da C4b-1)

- **Pré-condições:** AB com C1 e C2 pendentes e uma cobrança paga.
- **Chamada:** `PUT /subscriptions/{id}` com `{"value": 59.90, "updatePendingPayments": true}`.
- **Observar:** C1 e C2 com o novo valor; cobrança paga intacta; `PAYMENT_UPDATED`.
- **Evidência:** resposta; `GET`s; eventos.
- **Risco:** se as pendentes não mudarem, a troca de plano fica em `mismatch` permanente. Hipótese: H9.

---

## 5. Controles adicionais

### X1 — Vínculo dos eventos com assinatura e cobrança

- **Objetivo:** todo evento recebido nos testes identifica a cobrança (`payment.id`) e, quando de assinatura, a
  assinatura (`payment.subscription` / `subscription.id`), com o mesmo id antes e depois de remoção/restauração.
- **Verificar:** em `PAYMENT_DELETED`, `PAYMENT_RESTORED`, `PAYMENT_UPDATED` e `SUBSCRIPTION_*`, os ids batem com os
  `GET`s; nenhum evento sem `subscription` para cobrança de assinatura.
- **Reprovação:** evento sem vínculo ou com id diferente do recurso afetado.

| Evento | `payment.id` | `subscription` | Confere com `GET`? |
| --- | --- | --- | --- |
| | | | ☐ Sim ☐ Não |

### X2 — Eventos duplicados e fora de ordem

- **Objetivo:** registrar entregas repetidas do mesmo `id` de evento e eventos que chegam fora da ordem das
  operações (ex.: `PAYMENT_RESTORED` antes de `PAYMENT_DELETED`).
- **Verificar:** para cada operação, ordem de chegada × ordem de execução; repetições do mesmo `id`; atraso entre
  operação e evento.
- **Reprovação:** evento fora de ordem que, aplicado na ordem de chegada, deixaria o pagamento em estado incorreto,
  sem forma de reconstruir pela consulta (`GET`).

| Operação (ordem) | Evento | Id | Horário de chegada | Duplicado? | Fora de ordem? |
| --- | --- | --- | --- | --- | --- |
| | | | | | |

### X3 — Pagamento durante a reversão

- **Objetivo:** observar o que acontece quando uma cobrança é paga entre a remoção (pedido de cancelamento) e a
  restauração (reversão), e quando é paga logo após a restauração.
- **Roteiro:** (a) remover C2; tentar pagar C2 pelo link (esperado: impossível); (b) restaurar C2 e pagar
  imediatamente (simulação do sandbox); (c) restaurar C2 com `endDate` ainda ativo e pagar.
- **Verificar:** estado de C2 em cada passo; eventos (`PAYMENT_RESTORED`, `PAYMENT_RECEIVED`/`CONFIRMED`) e sua ordem;
  se o pagamento ocorre com o valor e o vencimento originais.
- **Reprovação:** cobrança removida que ainda aceita pagamento; pagamento após restauração com id, valor ou
  vencimento diferentes; ausência de evento de pagamento.
- **Risco para a franquia:** o banco marca o pagamento como `canceled` no `PAYMENT_DELETED`; sem tratar a
  restauração, um pagamento após a reversão vira `ignored_stale` (sem franquia). O resultado define o tratamento
  de `PAYMENT_RESTORED` na C4b-2.

| Passo | Estado de C2 | Eventos | Pagamento aceito? |
| --- | --- | --- | --- |
| (a) | | | |
| (b) | | | |
| (c) | | | |

---

## 6. Critérios

### 6.1 Aprovação de um teste

Um teste só é aprovado quando, cumulativamente:

1. a resposta HTTP foi registrada **e** os `GET`s posteriores da assinatura e de **cada** cobrança afetada confirmam o
   estado esperado (HTTP 200 sozinho não aprova);
2. a listagem de cobranças é coerente com esse estado;
3. os eventos esperados foram recebidos e registrados por id, e nenhum evento inesperado alteraria pagamentos;
4. nos testes dependentes da geração automática (T1, T2, T5), a observação após 24 h não mostra divergência;
5. as respostas de repetição (T7) e de recusa (T3) foram registradas com status e códigos exatos.

### 6.2 Reprovação de um teste

Qualquer um: estado observado diferente do esperado; evidência incompleta (sem `GET` posterior, sem eventos ou sem
observação de 24 h quando exigida); evento inesperado com efeito financeiro; resposta sem status/códigos registrados.

### 6.3 Bloqueio da estratégia A

A estratégia A fica bloqueada (exige nova decisão de arquitetura) se ocorrer qualquer um:

- o Asaas recria uma cobrança removida (T2);
- a restauração é recusada para cobrança com vencimento futuro (T4);
- não é possível limpar nem prorrogar o `endDate` (T5);
- uma cobrança paga pode ser removida (T3);
- `endDate` remove ou altera cobranças já geradas (T1/T6);
- cobrança removida ainda aceita pagamento, ou a restaurada muda de id/valor/vencimento (X3);
- eventos sem vínculo confiável com assinatura e cobrança (X1).

---

## 7. Checklist final para autorizar a implementação da C4b-2

- [ ] Autorização explícita para executar as chamadas no sandbox registrada.
- [ ] T1–T10 executados, com o formulário preenchido e evidências anexadas.
- [ ] X1–X3 executados e preenchidos.
- [ ] Observações de 24 h concluídas (T1, T2, T5).
- [ ] Hipóteses H1–H9 marcadas como confirmadas ou refutadas.
- [ ] Nenhum critério de bloqueio da estratégia A (6.3) ocorrido — ou nova decisão registrada.
- [ ] Formato das recusas e das repetições (T3, T7) documentado para a classificação no código.
- [ ] Tabela operação → eventos (T8) consolidada, incluindo duplicados e fora de ordem (X2).
- [ ] Tratamento de `PAYMENT_DELETED`/`PAYMENT_RESTORED` na reversão definido a partir de X3.
- [ ] Nenhuma credencial, CPF ou dado real registrado nas evidências.
- [ ] Revisão dos resultados aprovada antes de iniciar a C4b-2.
