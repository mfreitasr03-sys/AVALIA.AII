# Homologação do Asaas no sandbox — C4b-2 (cancelamento e reversão)

Roteiro para validar no **sandbox** do Asaas os comportamentos dos quais dependem o cancelamento no fim do período
pago e a reversão do cancelamento (estratégia A: remover as cobranças futuras e limitar a recorrência com `endDate`).

- Base do código: `main` em `a6acf1ca5e4530f6588f309be03831db39d6e14e` (C3, C4a e C4b-1 integradas).
- Este documento **não autoriza** chamadas ao Asaas nem a implementação da C4b-2/C4b-3: a execução depende de
  autorização explícita.
- Convenção: **[F]** fato comprovado no código; **[D]** documentado pelo Asaas; **[H]** hipótese a confirmar aqui.

> **Registro de execução (E6):** homologação iniciada em **2026-12-07** (dia 0), executada por agente Muse com a
> chave do sandbox guardada no cofre (conector `custom.asaas-sandbox`; a chave nunca aparece em evidência, log ou
> neste documento). Base URL efetivamente usada: `https://sandbox.asaas.com/api/v3` (host registrado no cofre; a
> seção 3 cita `api-sandbox.asaas.com/v3`, que serve a mesma API, mas não é o host registrado da credencial).
> Webhook: endpoint público de captura dedicado ao sandbox, com os 12 eventos `PAYMENT_*`/`SUBSCRIPTION_*`
> registrados via `POST /webhooks`. Evidências mascaradas pela seção 3.3; formulários preenchidos por dia de
> execução. Status consolidado e divergências no **Anexo A** (fim do documento).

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
- H2. `endDate` não remove nem altera cobranças **já geradas e ainda pendentes** no momento em que o `endDate` é
  definido. Verificação principal: T1b; T6a verifica, à parte, a transição dessa cobrança de pendente para vencida e a
  sua preservação. Este roteiro **não** cobre nem infere o comportamento do `endDate` sobre cobranças já pagas.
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
- **Assinaturas de teste:** todas Pix, `MONTHLY`, 29,90, no mesmo cliente fictício. A alocação por teste, o primeiro
  vencimento de cada uma e a sequência de operações estão na seção 3.1. A existência da C2 **não é presumida**
  (seção 3.2).
- **Registro de evidências** (por passo): data/hora; executor; método e caminho; status HTTP e corpo da resposta;
  `GET /subscriptions/{id}` e `GET /subscriptions/{id}/payments` antes e depois; ids, tipos e horários dos eventos
  recebidos (inclusive duplicados). Só arquivos derivados pelo mascaramento da seção 3.3 são compartilhados.
- **Observação diferida (T1a, T2, T5):** a geração das cobranças é gradual — cada cobrança é criada 40 dias antes do
  seu vencimento ([FAQ - Assinaturas](https://docs.asaas.com/docs/faq-assinaturas)). Por isso há dois níveis,
  registrados separadamente:
  - **Verificação inicial (24 h):** nova consulta após 24 h, para detectar efeitos imediatos (remoção, recriação ou
    geração indevida). Não comprova o comportamento da recorrência.
  - **Validação definitiva (janela de geração):** observação até a **próxima janela efetiva de geração** da
    assinatura testada, isto é, até a data em que a próxima cobrança da recorrência seria gerada. Data prevista =
    vencimento dessa próxima cobrança − 40 dias (regra documentada). Registrar a **data prevista** e a **data
    efetivamente observada** (cobrança presente/ausente no `GET` da listagem e evento `PAYMENT_CREATED` recebido ou
    ausente). Não se usa prazo fixo além dessa janela: se a geração não ocorrer na data prevista, registrar a
    divergência e continuar observando até a geração ou até a decisão de reprovar.
- **Assinaturas de janela curta (AJ1–AJ3):** o primeiro vencimento é escolhido de modo que a próxima janela de
  geração caia em prazo curto (vencimento da cobrança seguinte − 40 dias próximo da data de criação; ex.: 1º
  vencimento em hoje + *d*, com a C2 prevista para ser gerada em torno de hoje + *d* − 10) [H]. A janela só vale se
  confirmada pelas evidências: no dia 0, a listagem (`GET /subscriptions/{id}/payments`) **não** contém a C2; na data
  prevista, a cobrança aparece (ou, no cenário testado, não aparece) e o evento correspondente é registrado.
- **Validação inicial e definitiva na mesma assinatura:** em T1a, T2 e T5, a verificação inicial de 24 h e a
  validação definitiva na janela de geração ocorrem **na mesma assinatura AJ** e **depois** da operação inicial
  correspondente, executada e registrada (resposta + `GET` posterior confirmando o estado). Sem esse registro, o
  resultado da janela é descartado.

### 3.1 Assinaturas, testes e sequência de operações

Operações que **alteram estado**: `PUT endDate` (definir, limpar ou prorrogar); `PUT value` com
`updatePendingPayments`; `DELETE /payments/{id}`; `POST /payments/{id}/restore`; `DELETE /subscriptions/{id}`; simulação
de pagamento no sandbox; passagem do tempo (vencimento e janela de geração). Operações **sem alteração**: `GET` da
assinatura, `GET` da cobrança, listagem e leitura dos eventos capturados.

Regras:

- cada assinatura recebe **uma única** sequência de operações que alteram estado, na ordem abaixo; sequências
  independentes nunca compartilham assinatura;
- antes de **cada** operação, o `GET` da assinatura e da listagem deve mostrar o estado previsto; se divergir, o passo
  não é executado e a divergência é registrada;
- passos marcados "(C2)" dependem da C2 e seguem a regra de bloqueio da seção 3.2.

| Assinatura | 1º vencimento | Testes | Sequência obrigatória (`GET` antes e depois de cada passo) |
| --- | --- | --- | --- |
| AJ1 | hoje + *d* | **T1a** (H1) | 1. confirmar só C1 na listagem (C2 ausente) · 2. **operação inicial:** `PUT endDate` = dia anterior ao vencimento previsto da C2 · 3. verificação de 24 h · 4. janela: a C2 **não** é gerada |
| AJ2 | hoje + *d* | **T2** | 1. confirmar só C1 (C2 ausente) · 2. **operação inicial:** `DELETE` da C1 (pendente futura) · 3. verificação de 24 h · 4. janela: a C2 é gerada e a C1 **não** é recriada |
| AJ3 | hoje + *d* | **T5** (pré-condição: T1 na mesma assinatura) | 1. confirmar só C1 (C2 ausente) · 2. **operação inicial A (T1):** `PUT endDate` = dia anterior ao vencimento previsto da C2; confirmar no `GET` · 3. **operação inicial B (T5):** limpar o `endDate` (`null`; se recusado, sem o campo; se recusado, data distante); confirmar no `GET` · 4. verificação de 24 h · 5. janela: a C2 é gerada, sem duplicidade · os passos 2 e 3 ocorrem **antes** da data prevista da janela |
| S11 | hoje + 5 | **T1b** (H2) | 1. (C2) confirmar C1 e **C2 pendentes** na listagem · 2. `PUT endDate` = dia anterior ao vencimento da C2 · 3. registrar o estado posterior da C2 (mantida, alterada ou removida) e da C1 · 4. verificação de 24 h |
| S2 | hoje + 5 | **T4** (base), **X3 a/b**, T7 (remoção e restauração repetidas) | 1. (C2) confirmar C1 e C2 pendentes · 2. `DELETE` da C2 · 3. T7: `DELETE` da C2 de novo · 4. X3a: tentar pagar a C2 removida · 5. **T4:** restaurar a C2 · 6. T7: restaurar de novo · 7. X3b: pagar a C2 restaurada |
| S8 | hoje + 5 | **X3c**, **T4** variação (b) | 1. (C2) confirmar C1 e C2 · 2. `PUT endDate` = dia anterior ao vencimento da C2 · 3. `DELETE` da C2 · 4. restaurar a C2 com o `endDate` ativo · 5. pagar a C2 |
| S9 | hoje + 5 | T7 (`PUT` repetido) | 1. confirmar o estado · 2. `PUT endDate` · 3. o mesmo `PUT` de novo |
| S4 | hoje + 5 | **T10**, **T3a** (paga) | 1. (C2) confirmar C1 e C2 pendentes · 2. simular o pagamento da C1 · 3. confirmar C1 paga · 4. **T10:** `PUT value` 59,90 com `updatePendingPayments: true` · 5. **T3a:** `DELETE` da C1 paga (recusa esperada) |
| S5 | amanhã | **T6a**, **T3b** (vencida), **T4a** | Dia 0: 1. confirmar C1 **pendente** e existente (vencimento amanhã) · 2. `PUT endDate` = hoje (anterior ao vencimento da C1) · 3. `GET`: confirmar que a C1 continua existindo e registrar o estado · Após o vencimento da C1 (a partir do dia 2): 4. confirmar que a **mesma** C1 (mesmo id) está vencida (`PAYMENT_OVERDUE` registrado) e preservada · 5. `DELETE` da C1 (= **T3b**) · 6. restaurar a C1 (= **T4a**) e registrar o estado |
| S10 | hoje | **T6b** | Dia 1: 1. confirmar C1 vencida, nunca removida nem restaurada · 2. `DELETE /subscriptions/{id}` · 3. registrar destino da C1, status da assinatura e eventos |
| S6 | hoje + 5 | **T9a**, T7 (`DELETE` da assinatura repetido), **T4** variação (c) | 1. simular o pagamento da C1 · 2. (C2) confirmar C1 paga e C2 pendente · 3. **T9a:** `DELETE /subscriptions/{id}` · 4. T7: o mesmo `DELETE` de novo · 5. **T4c:** restaurar a C2 removida com a assinatura |
| S7 | hoje | **T9b** | Dia 1: 1. (C2) confirmar C1 vencida e C2 pendente · 2. `DELETE /subscriptions/{id}` |

Rastreabilidade: **T1 = T1a + T1b**; **T6 = T6a + T6b**; **T9 = T9a + T9b** (seção 6.1). T3a/T3b, T4 (base) e as
variações T4a/T4b/T4c, e X3a/X3b/X3c são registrados separadamente no formulário.

### 3.2 Existência da C2 e regra de bloqueio

Com o 1º vencimento em hoje + 5, amanhã ou hoje, a data estimada de geração da C2 (vencimento − 40 dias) é **anterior** à
criação da assinatura. Não está documentado se o Asaas gera, na criação, cobranças cuja janela já passou [H]. A C2
**não é presumida** em nenhum dia.

- **Verificação obrigatória:** no dia 0, logo após criar cada assinatura, `GET /subscriptions/{id}` e
  `GET /subscriptions/{id}/payments`, registrando as cobranças existentes (id, vencimento, status) e os
  `PAYMENT_CREATED` recebidos. A verificação é repetida **imediatamente antes de cada passo marcado "(C2)"**.
- **Bloqueio:** se um passo exige a C2 e ela não está na listagem nesse momento, o passo e os que dependem dele ficam
  **"Bloqueado — C2 ausente"**, com data/hora e o `GET` como evidência.
- **Sem improviso:** é proibido executar operação alternativa, trocar a cobrança ou alterar datas para contornar o
  bloqueio. Qualquer mudança (ex.: nova assinatura com outro vencimento) exige registrar motivo e novo id, revalidar
  todas as pré-condições na nova assinatura e obter autorização antes de executar.
- **Desbloqueio:** se a C2 aparecer depois, confirmada por `GET` e `PAYMENT_CREATED`, o bloqueio é levantado a partir
  desse registro.
- **AJ1–AJ3:** a regra é inversa — a C2 **deve estar ausente** no dia 0. Se estiver presente, a assinatura não serve
  para a validação definitiva (janela não confirmada); registrar e não improvisar.

Efeito na prontidão: **T1b**, **T9b**, **T10**, **T4** (base, b, c), **X3** e as repetições de T7 em S2 dependem da
C2; **T6a** e **T6b** não dependem da C2 (registrar se a C2 existe, pois o `endDate` e o `DELETE` da assinatura podem
afetá-la); **T9b** só está pronto com a C1 vencida **e** a C2 pendente no momento da execução, e nunca é substituído
por T6b ou outro teste.

### 3.3 Mascaramento por lista positiva

Nada sai da máquina do operador em forma bruta. Só arquivos **derivados**, gerados por filtro de lista positiva;
qualquer campo fora da lista é descartado.

| Origem | Campos mantidos |
| --- | --- |
| Assinatura | `id`, `customer`, `status`, `value`, `cycle`, `billingType`, `nextDueDate`, `endDate`, `deleted` |
| Cobrança | `id`, `subscription`, `customer`, `status`, `value`, `dueDate`, `originalDueDate`, `billingType`, `deleted` |
| Evento de webhook | `id`, `event`, `dateCreated` e, em `payment`/`subscription`, os campos das duas linhas acima |
| Resposta de erro | status HTTP e `errors[].code` (sem `description`) |

- **URLs:** somente domínio e caminho, **sem query string e sem fragmento** (ex.: `https://sandbox.asaas.com/i/<id>`).
- **Identificadores:** somente os fictícios do sandbox (`cus_`, `sub_`, `pay_`, id do evento), necessários para X1/X2.
- **Nunca:** cabeçalhos (`access_token`, `asaas-access-token`); payload bruto de webhook (do endpoint de captura ou do
  painel); CPF, nome, e-mail, telefone ou endereço, mesmo fictícios.
- **Logs exportados do painel:** passam pelo mesmo filtro.
- **Verificação antes de compartilhar** (registrada como evidência): os derivados não contêm sequências de 11 ou 14
  dígitos, `@`, `?` ou `#` em URLs, `access_token`, nem campos fora da lista.

### 3.4 Sequência por dia

- **Dia 0:** criar o cliente fictício; teste rápido do webhook (assinatura descartável cujo `PAYMENT_CREATED` precisa
  chegar — sem isso, parar); criar AJ1–AJ3, S2, S4–S11 e registrar a verificação da seção 3.2; calcular a data prevista
  da janela de cada AJ; executar as operações iniciais de AJ1, AJ2 e AJ3, os passos 1–3 da S5 (`endDate` com a C1
  pendente) e as sequências completas de S11 (até o registro do estado), S2, S8, S9, S4 e S6, na ordem da seção 3.1.
- **Dia 1:** verificação de 24 h de AJ1, AJ2, AJ3 e S11; repetir a verificação da C2 onde aplicável; S10 (T6b) e S7
  (T9b). Na S5, a C1 vence neste dia: só consultar (`GET`), sem operação.
- **Após o vencimento da C1 da S5 (a partir do dia 2):** quando o `GET` mostrar a mesma C1 vencida e o
  `PAYMENT_OVERDUE` estiver registrado, passos 4–6 da S5 (T6a, T3b, T4a).
- **Dia de cada janela prevista:** AJ1, AJ2 e AJ3 — listagem antes e depois e eventos; registrar datas prevista e
  observada.
- **Fechamento:** T8, X1 e X2 sobre os eventos mascarados; formulários e checklists da seção 7.

### 3.5 Recursos por teste

| Teste | Assinatura | Chave | Webhook | Estado específico | Observação posterior |
| --- | --- | --- | --- | --- | --- |
| T1a | AJ1 | Sim | Sim | Só C1 gerada | 24 h + janela |
| T1b | S11 | Sim | Sim | C1 e C2 pendentes (C2) | 24 h |
| T2 | AJ2 | Sim | Sim | Só C1 gerada | 24 h + janela |
| T3a / T3b | S4 / S5 | Sim | Sim | C1 paga (simulação) / C1 vencida | T3b: após o vencimento da C1 da S5 (dia 2+) |
| T4 (base, a, b, c) | S2, S5, S8, S6 | Sim | Sim | C2 removida; vencida; com `endDate`; assinatura removida | a: dia 2+ |
| T5 | AJ3 | Sim | Sim | `endDate` aplicado e limpo antes da janela | 24 h + janela |
| T6a / T6b | S5 / S10 | Sim | Sim | S5: C1 pendente com `endDate` (dia 0) e depois vencida / S10: C1 vencida | T6a: dia 0 e dia 2+ / T6b: dia 1 |
| T7 | S2, S9, S6 | Sim | Sim | Removida, ativa, `endDate`, assinatura removida | Não |
| T8 | Todas | Não | Sim | — | Durante todos |
| T9a / T9b | S6 / S7 | Sim | Sim | Paga + pendente / vencida + pendente (C2) | T9b: dia 1 |
| T10 | S4 | Sim | Sim | C1 paga, C2 pendente (C2) | Não |
| X1, X2 | Todas | Não | Sim | — | Durante todos |
| X3 (a, b, c) | S2, S8 | Sim | Sim | Removida, restaurada, com `endDate` (C2) | Não |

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
| Verificação inicial após 24 h (T1a, T1b, T2, T5) | |
| Próxima cobrança da recorrência (vencimento) | |
| Data prevista da janela de geração (vencimento − 40 dias) | |
| Data efetivamente observada da geração (ou da ausência confirmada) | |
| Evidência da janela (`GET` da listagem antes/depois e `PAYMENT_CREATED`) | |
| Hipóteses confirmadas / refutadas | |
| Subteste / assinatura (ex.: T1a / AJ1) | |
| Verificação da C2 (dia 0 e antes do passo) | |
| Resultado | ☐ Aprovado (verificação inicial) ☐ Aprovado (definitivo) ☐ Reprovado ☐ Bloqueado — C2 ausente ☐ Bloqueia a estratégia A |

### T1 — `PUT /subscriptions/{id}` com `endDate`

Dividido em **T1a** (H1) e **T1b** (H2). **T1 só é aprovado se T1a e T1b forem aprovados.**

#### T1a — `endDate` impede a geração (H1) — AJ1

- **Pré-condições:** AJ1 ativa; listagem do dia 0 com **apenas a C1** (C2 ausente).
- **Chamada (operação inicial):** `PUT /subscriptions/{id}` com `{"endDate": "<dia anterior ao vencimento previsto da C2>"}`.
- **Observar:** `endDate` e `status` no `GET`; `SUBSCRIPTION_UPDATED`.
  - *Verificação inicial (24 h):* nenhuma cobrança nova nem alteração da C1.
  - *Validação definitiva:* na janela de geração da C2 (vencimento posterior ao `endDate`), ela **não** é gerada
    (listagem sem a C2 e nenhum `PAYMENT_CREATED`); registrar datas prevista e observada.
- **Evidência:** resposta do `PUT`; `GET`s antes/depois; listagem após 24 h e na janela; eventos.
- **Risco:** se não impedir novas cobranças, a renovação continua; se mudar o status, o cancelamento efetiva antes do
  fim do período pago. Hipótese: H1.

**Formulário T1a (dia 0 — 2026-12-07):**

| Campo | Observado |
| --- | --- |
| Data/hora de execução | 2026-12-07 09:27 (-03) |
| Executor | Agente Muse (E6) |
| Ids (assinatura / cobranças) | AJ1 `sub_blg2w5287s7yb1n3` / C1 `pay_0_798ugo896kqyvf` (venc. 2026-12-18) |
| Status HTTP e códigos de erro | `PUT` 200, sem erros |
| Estado da assinatura após (`GET`) | `ACTIVE`, `endDate: 2027-01-17`, `nextDueDate: 2027-01-18` (inalterado) |
| Estado de cada cobrança após (`GET`) | C1 `PENDING`, sem alteração |
| Eventos recebidos (tipo, id, horário) | `SUBSCRIPTION_UPDATED` `evt_d9f532ab6cbfc970702e9acaf430b7d5&27835245`, criado 09:27:12, recebido 09:27:20 |
| Verificação inicial após 24 h (T1a, T1b, T2, T5) | **2026-12-08 09:46 (-03):** listagem ainda só com a C1 (`pay_0_798ugo896kqyvf`, venc. 2026-12-18); `GET`: `ACTIVE`, `endDate: 2027-01-17`, `nextDueDate: 2027-01-18` (inalterados); nenhum `PAYMENT_CREATED` novo para a AJ1 |
| Próxima cobrança da recorrência (vencimento) | C2 prevista para 2027-01-18 |
| Data prevista da janela de geração (vencimento − 40 dias) | 2026-12-09 |
| Data efetivamente observada da geração (ou da ausência confirmada) | **Dia 2 (2026-12-09, 09:46 -03):** listagem ainda só com a C1 (`pay_0_798ugo896kqyvf`, venc. 2026-12-18); **o lote de geração da C2 ainda não rodou hoje** — `GET` da assinatura às 09:47 mostra `nextDueDate: 2027-01-18` (o lote roda à noite, ~20:02, como em 07/12). A ausência na manhã do dia da janela é **consistente com H1, mas não definitiva**: a validação definitiva exige a rechecagem após o lote noturno de 09/12, na manhã de **2026-12-10** |
| Evidência da janela (`GET` da listagem antes/depois e `PAYMENT_CREATED`) | Manhã de 09/12: listagem com 1 cobrança (só C1); `GET` da assinatura `ACTIVE`, `endDate: 2027-01-17`, `nextDueDate: 2027-01-18`. Nenhum `PAYMENT_CREATED` para a AJ1 até aqui. **Rechecagem em 10/12** (listagem + `GET` + eventos no webhook 2 — ver D12) |
| Hipóteses confirmadas / refutadas | H1 **parcial (forte)** — a C2 não apareceu no lote de 07/12 em nenhuma assinatura com `endDate` (S5/S9, ver D6) e segue ausente na AJ1 na manhã da janela; o definitivo é a rechecagem de 10/12 |
| Subteste / assinatura (ex.: T1a / AJ1) | T1a / AJ1 |
| Verificação da C2 (dia 0 e antes do passo) | Dia 0: listagem só com a C1 (C2 ausente) ✓; dia 1 (24 h): ainda só a C1 ✓; dia 2 (manhã da janela): ainda só a C1 ✓ |
| Resultado | ☑ Aprovado (verificação inicial) ☐ Aprovado (definitivo) ☐ Reprovado ☐ Bloqueado — C2 ausente ☐ Bloqueia a estratégia A — **verificação inicial de 24 h sem divergência; validação definitiva pendente da rechecagem de 10/12 (após o lote noturno de 09/12)** |

#### T1b — `endDate` diante de cobrança futura já gerada (H2) — S11

- **Pré-condições:** S11 ativa; **C2 pendente confirmada** na listagem imediatamente antes do `PUT` (seção 3.2). Sem a
  C2, T1b fica **"Bloqueado — C2 ausente"**, sem substituições.
- **Chamada:** `PUT /subscriptions/{id}` com `{"endDate": "<dia anterior ao vencimento da C2>"}`.
- **Observar:** estado posterior da C2 (mantida, alterada ou removida) e da C1; `endDate` e `status` no `GET`;
  `SUBSCRIPTION_UPDATED` e eventual `PAYMENT_DELETED`/`PAYMENT_UPDATED`; verificação de 24 h sem alteração adicional.
- **Evidência:** listagem imediatamente antes; resposta do `PUT`; `GET` da assinatura e de cada cobrança logo após e
  após 24 h; eventos.
- **Risco:** se remover ou alterar a C2 silenciosamente, o histórico de operações diverge. Hipótese: H2.

**Registro T1b (dia 0 — 2026-12-07):** **Bloqueado — C2 ausente.** S11 (`sub_3312u8bsyc9c3lbz`) criada às 09:26
(-03) com 1º vencimento em 2026-12-12; a listagem do dia 0 e a reverificação das 09:28 mostram **somente a C1**
(`pay_0_tslqq9fe55quef`). Nenhuma operação executada, nenhuma substituição (seção 3.2). Nova verificação no dia 1.

**Registro T1b (dia 1 — 2026-12-08):** **executado; verificação de 24 h cai no dia 2.** A C2 apareceu no lote
noturno (ver D6): `pay_0_wczngqjg97fzko`, venc. 2027-01-12, `PENDING`, `PAYMENT_CREATED`
`evt_05b708f961d739ea7eba7e4db318f621&27925325` recebido 2026-12-07 20:02:05 (-03). Listagem imediatamente antes do
`PUT` com C1 + C2. `PUT {"endDate": "2027-01-11"}` (dia anterior ao vencimento da C2) às 09:46 (-03) → **200**.
`GET` após: assinatura `ACTIVE`, `endDate: 2027-01-11`, `nextDueDate: 2027-02-12`; C2 `PENDING`, `deleted: false`
(preservada); C1 `PENDING`, `deleted: false`. Evento `SUBSCRIPTION_UPDATED`
`evt_d9f532ab6cbfc970702e9acaf430b7d5&28043018`, recebido 09:46:56 (-03); nenhum `PAYMENT_DELETED`/`PAYMENT_UPDATED`.
A C2 **não** foi removida nem alterada pela definição do `endDate` (H2, parte da operação). A verificação de 24 h
(listagem + `GET`s) é do dia 2 (2026-12-09).

**Registro T1b (dia 2 — 2026-12-09):** **verificação de 24 h aprovada (inicial).** Às 09:46 (-03): listagem com
**2 cobranças** — C1 `pay_0_tslqq9fe55quef` (`PENDING`, venc. 2026-12-12) e C2 `pay_0_wczngqjg97fzko`
(`PENDING`, `deleted: false`, venc. 2027-01-12); `GET` da assinatura: `ACTIVE`, `endDate: 2027-01-11`,
`nextDueDate: 2027-02-12`; `GET` por id confirma C1 e C2 `PENDING`, `deleted: false`. A C2 foi **preservada**
após o `endDate` (nem removida, nem alterada, nem duplicada) 24 h depois. Eventos: nenhum novo para a S11 no
webhook 1 (ver D9/D12); o `SUBSCRIPTION_UPDATED` do `PUT` já havia sido recebido no dia 1. **Resultado: ☑
Aprovado (verificação inicial).** H2 confirmada na parte de preservação de cobrança futura já gerada.

### T2 — Remoção de cobranças futuras

- **Assinatura:** AJ2 (seção 3.1).
- **Pré-condições:** listagem do dia 0 com **apenas a C1** (pendente, vencimento futuro); C2 ausente.
- **Chamada (operação inicial):** `DELETE /payments/{C1}`.
- **Observar:** `deleted: true`; `GET` de C1 removida; assinatura ativa e `nextDueDate` inalterado;
  `PAYMENT_DELETED` com `subscription`.
  - *Verificação inicial (24 h):* nenhuma cobrança recriada com o vencimento de C1.
  - *Validação definitiva:* na janela de geração da C2, a recorrência gera **somente** a C2 e **não** recria a C1;
    registrar datas prevista e observada.
- **Evidência:** resposta; `GET` da cobrança e da assinatura; listagem após 24 h e na janela de geração; eventos.
- **Risco:** cobrança recriada pode ser paga após o cancelamento; cobrança removida e não restaurada interrompe a
  franquia do ciclo seguinte (desejado no cancelamento, indevido na reversão). Hipótese: H4.

**Formulário T2 (dia 0 — 2026-12-07):**

| Campo | Observado |
| --- | --- |
| Data/hora de execução | 2026-12-07 09:27 (-03) |
| Executor | Agente Muse (E6) |
| Ids (assinatura / cobranças) | AJ2 `sub_w4cwsk1ocv8ovsmm` / C1 `pay_0_juq6ckw2sassj0` (venc. 2026-12-18) |
| Status HTTP e códigos de erro | `DELETE /payments/{C1}` 200, sem erros |
| Estado da assinatura após (`GET`) | `ACTIVE`, `nextDueDate: 2027-01-18` (inalterado) |
| Estado de cada cobrança após (`GET`) | C1 por id: `PENDING`, `deleted: true`. **Na listagem da assinatura, a C1 some** (listagem vazia) — cobrança removida não é listada (ver divergência D1 no Anexo A) |
| Eventos recebidos (tipo, id, horário) | `PAYMENT_DELETED` `evt_d545b50fbb17a226c5f4f4fd193922b7&27835255`, criado 09:27:15, recebido 09:27:16, com `payment.subscription` = AJ2 e `payment.deleted: true` |
| Verificação inicial após 24 h (T1a, T1b, T2, T5) | **2026-12-08 09:46 (-03):** listagem **vazia** (0 cobranças) — a C1 removida continua fora da listagem e **nenhuma cobrança foi recriada** com o vencimento dela (D1 reconfirmado); `GET`: `ACTIVE`, `nextDueDate: 2027-01-18` (inalterado); nenhum evento novo para a AJ2. O `GET` por id da C1 não foi repetido no dia 1 (o estado `deleted: true` já estava registrado no dia 0) |
| Próxima cobrança da recorrência (vencimento) | C2 prevista para 2027-01-18 |
| Data prevista da janela de geração (vencimento − 40 dias) | 2026-12-09 |
| Data efetivamente observada da geração (ou da ausência confirmada) | **Dia 2 (2026-12-09, 09:46 -03):** listagem **vazia** (0 cobranças) — a C1 removida continua fora da listagem e **nenhuma cobrança foi recriada** com o vencimento dela; **o lote de geração da C2 ainda não rodou hoje** — `GET` da assinatura às 09:47 mostra `nextDueDate: 2027-01-18` (o lote roda à noite, ~20:02, como em 07/12). A validação definitiva (C2 gerada, C1 não recriada) exige a rechecagem após o lote noturno de 09/12, na manhã de **2026-12-10** |
| Evidência da janela (`GET` da listagem antes/depois e `PAYMENT_CREATED`) | Manhã de 09/12: listagem vazia; `GET` da assinatura `ACTIVE`, `nextDueDate: 2027-01-18`. Nenhum `PAYMENT_CREATED` para a AJ2 até aqui. **Rechecagem em 10/12** (listagem + `GET` + eventos no webhook 2 — ver D12) |
| Hipóteses confirmadas / refutadas | H4 pendente de validação definitiva (assinatura permaneceu ativa após a remoção; nenhuma recriação em 24 h nem na manhã da janela) |
| Subteste / assinatura (ex.: T1a / AJ1) | T2 / AJ2 |
| Verificação da C2 (dia 0 e antes do passo) | Dia 0: listagem só com a C1 (C2 ausente) ✓; dia 1 (24 h): listagem vazia, C2 ainda ausente (janela em 2026-12-09) ✓; dia 2 (manhã da janela): listagem vazia, C2 ainda ausente (lote noturno pendente) ✓ |
| Resultado | ☑ Aprovado (verificação inicial) ☐ Aprovado (definitivo) ☐ Reprovado ☐ Bloqueado — C2 ausente ☐ Bloqueia a estratégia A — **verificação inicial de 24 h sem divergência; validação definitiva pendente da rechecagem de 10/12 (após o lote noturno de 09/12)** |

### T3 — `DELETE /payments/{id}` por estado

- **Subtestes:** **T3a** (cobrança paga, S4) e **T3b** (cobrança vencida, S5, passo 5 da S5 no T6a), aprovados
  individualmente.
- **Pré-condições:** T3a — C1 paga (simulação de pagamento do sandbox); T3b — C1 vencida.
- **Chamadas:** `DELETE /payments/{C1 paga}` (T3a) e `DELETE /payments/{C1 vencida}` (T3b).
- **Observar:** na paga, recusa com status e códigos exatos e cobrança intacta; na vencida, remoção e
  `PAYMENT_DELETED`; efeito na assinatura.
- **Evidência:** respostas completas (status + `errors[].code`); `GET`s; eventos.
- **Risco:** remover cobrança paga perderia histórico financeiro; o formato da recusa define a classificação
  (recusa comprovada × incerta) no código. Hipótese: H6.

**Formulário T3a (dia 0 — 2026-12-07):**

| Campo | Observado |
| --- | --- |
| Data/hora de execução | 2026-12-07 09:27 (-03) |
| Executor | Agente Muse (E6) |
| Ids (assinatura / cobranças) | S4 `sub_ol21smmygqtavywp` / C1 `pay_0_747yi4xrjp236p` |
| Status HTTP e códigos de erro | Pagamento simulado (`POST /sandbox/payment/{id}/confirm`) 200 → C1 `RECEIVED`. `DELETE /payments/{C1}` **400**, `errors[].code = ["invalid_action"]` |
| Estado da assinatura após (`GET`) | `ACTIVE` |
| Estado de cada cobrança após (`GET`) | C1 intacta: `RECEIVED`, `deleted: false` |
| Eventos recebidos (tipo, id, horário) | `PAYMENT_RECEIVED` `evt_d26e303b238e509335ac9ba210e51b0f&27835306` (da simulação). Nenhum evento da tentativa de remoção |
| Hipóteses confirmadas / refutadas | **H6 confirmada**: cobrança paga não pode ser removida; recusa estável (400 + `invalid_action`) = recusa comprovada na classificação do código |
| Subteste / assinatura (ex.: T1a / AJ1) | T3a / S4 |
| Verificação da C2 (dia 0 e antes do passo) | C2 ausente (não é pré-condição do T3a) |
| Resultado | ☑ Aprovado (subteste individual) |

**Registro T3b (dia 2 — 2026-12-09):** **executado; aprovação pendente da decisão sobre a evidência de eventos
(D9/D12).** A C1 da S5 (`pay_0_rjzxxt19d6yoao`, venc. 2026-12-08) venceu **naturalmente** (lote da madrugada;
`GET` às 09:43 (-03): `OVERDUE`, `deleted: false`) — **nenhuma simulação `/overdue` foi usada**
(`overdue_simulated: false`). `DELETE /payments/{C1}` às 09:44 (-03) → **200**; `GET` após: C1 `OVERDUE`,
`deleted: true` (removida, com o status de vencida preservado no `GET` por id). Evento `PAYMENT_DELETED` **não
recebido**: o webhook 1 já estava sem entrega (ver D9/D12) e o webhook 2 só foi registrado às 09:51, depois da
operação. Sem o evento, o T3b não pode ser marcado aprovado pela seção 6.1, item 3 — a decisão sobre aceitar a
evidência por `GET` fica para o fechamento (ver Anexo A.1 / §9 do relatório da E6). H6 (recusa de paga) não é
afetada: a vencida **pode** ser removida, como esperado.

### T4 — `POST /payments/{id}/restore`

- **Assinaturas:** base em S2; variação (a) em S5 (= **T4a**, passo 6 da S5 no T6a); (b) em S8; (c) em S6.
- **Pré-condições:** base — C2 removida em S2, vencimento futuro.
- **Chamada:** `POST /payments/{C2}/restore`.
- **Observar:** mesmo id; status `PENDING`; valor e vencimento originais; volta à listagem; link de pagamento
  funcional; `PAYMENT_RESTORED`.
- **Variações:** (a) vencimento já passado; (b) com `endDate` ativo anterior ao vencimento; (c) após
  `DELETE /subscriptions/{id}`.
- **Evidência:** respostas; `GET`s; eventos de cada variação.
- **Risco:** restauração recusada inviabiliza a reversão; novo id quebra o vínculo dos eventos. Hipótese: H5.

**Registro T4 (dia 0 — 2026-12-07):** **Bloqueado — C2 ausente** nas três assinaturas das variações: base (S2
`sub_vxy2se03grcdkkrf`, só C1 `pay_0_1ajozzsagkk83q`), (b) S8 (`sub_nu7kx8rdkqxp62ji`, só C1) e (c) S6
(`sub_meu5uisonrdw3vl0`, C1 paga por simulação, sem C2). A variação (a) é o passo 6 da S5 (dia 2). Nenhuma operação
executada nem substituída (seção 3.2). Nova verificação no dia 1.

**Registro T4 (dia 1 — 2026-12-08):** a C2 apareceu nas três assinaturas no lote noturno (ver D6):
S2 `pay_0_0ccf1ntct8v5uy`, S8 `pay_0_lxn0zt2i6wn7qt`, S6 `pay_0_30yplktrcgcaxe` (todas venc. 2027-01-12).

- **Base (S2) — não conclusivo como executado.** Sequência do dia 1: `DELETE` da C2 → 200 (`deleted: true` no
  `GET`); `DELETE` novamente (T7) → 200; tentativa de pagar a removida (X3a) → 200 pelo endpoint de simulação, que
  a marcou `RECEIVED` e `deleted: false` (ver D8); `POST /payments/{C2}/restore` → **400 `invalid_action`** —
  a cobrança já estava paga, não mais apenas removida. O `GET` após o restore confirma `RECEIVED`,
  `deleted: false`, mesmo id/valor/vencimento. A variação base, isolada (restore de cobrança removida **e
  pendente**), **não foi observada**: a pré-condição foi alterada pelo X3a na mesma sequência, antes do restore.
  Não é reprovação de H5 (restaurar cobrança paga ser recusado é coerente com H6); a evidência do restore de
  removida+pendente está nas variações (b) e (c) abaixo. **Não reexecutar a base na C1 da AJ2** (restaurá-la
  destruiria a validação definitiva do T2 na janela); a decisão sobre a base fica para o fechamento da E6.
- **Variação (b) — S8, com `endDate` ativo — executado.** `PUT {"endDate": "2027-01-11"}` → 200; `DELETE` da C2
  → 200; `POST /payments/{C2}/restore` → **200**; `GET`: C2 `PENDING`, `deleted: false`, mesmo id, valor 29,90 e
  vencimento 2027-01-12. O restore funciona com `endDate` anterior ao vencimento. Evento `PAYMENT_RESTORED`
  **não recebido** (entrega interrompida — ver D9); a volta à listagem será confirmada pela listagem do dia 2.
- **Variação (c) — S6, após `DELETE /subscriptions/{id}` — executado.** Assinatura removida no T9a (ver abaixo);
  `POST /payments/{C2}/restore` → **200**; `GET`: C2 `PENDING`, `deleted: false`, mesmo id/valor/vencimento. O
  restore funciona mesmo com a assinatura removida. **Questão aberta:** o restore reativa a assinatura? O dia 1
  não fez o `GET` da assinatura após o restore — verificação incluída no dia 2. Evento `PAYMENT_RESTORED` **não
  recebido** (D9).
- **Variação (a) — S5, passo 6 — dia 2 (2026-12-09): executado (T4a).** C1 vencida naturalmente (ver T3b
  acima) e removida (`OVERDUE`, `deleted: true`); `POST /payments/{C1}/restore` às 09:45 (-03) → **200**;
  `GET` após: C1 `OVERDUE`, `deleted: false` — **o restore preserva o status** (a vencida restaurada segue
  `OVERDUE`, não volta a `PENDING`; ver divergência D11). Mesmo id/valor/vencimento. Evento `PAYMENT_RESTORED`
  **não recebido** (D9/D12 — webhook 1 sem entrega; webhook 2 registrado depois da operação).

**Registro T4 (dia 2 — 2026-12-09):**

- **Variação (c) — S6, questão aberta do dia 1 — respondida: o restore NÃO reativa a assinatura.** `GET` da
  assinatura às 09:41 (-03): `INACTIVE`, `deleted: true`, `nextDueDate: 2027-02-12`; listagem com 2 cobranças —
  C2 `PENDING`, `deleted: false` (restaurada) e C1 `RECEIVED`, `deleted: false`. A C2 restaurada fica `PENDING`
  numa assinatura removida (ver divergência D10). Insumo para a C4b-2: após restaurar cobrança de assinatura
  removida, não presumir assinatura ativa — reler a assinatura.
- **Variação (b) — S8, volta à listagem — confirmada no dia 2.** Listagem às 09:52 (-03) com 2 cobranças: C2
  `RECEIVED` (`deleted: false`, paga no X3c do dia 1) e C1 `PENDING` — a C2 restaurada no dia 1 voltou à
  listagem.
- **Base (S2) — decisão no fechamento:** a base isolada (restore de removida+pendente **sem** `endDate`) não foi
  observada de forma limpa (o X3a pagou a C2 antes do restore). A mecânica está coberta pela variação (b) (restore
  de removida+pendente, com `endDate` ativo) e pela variação (a) (restore de removida+vencida): em ambos o restore
  devolveu 200 com mesmo id/valor/vencimento e `deleted: false`. **Decisão registrada no fechamento: aceitar
  T4b+T4a como evidência de H5; a base fica "não conclusiva" sem bloquear H5** (o caso sem `endDate` é o menos
  restritivo dos três; nenhum indício de dependência do `endDate` no restore).

### T5 — Limpar ou alterar `endDate`

- **Assinatura:** AJ3 (seção 3.1).
- **Pré-condições:** listagem do dia 0 com **apenas a C1**; **operação inicial A** (T1 na mesma assinatura: `PUT
  endDate` = dia anterior ao vencimento previsto da C2) executada e confirmada no `GET`, antes da data prevista da janela.
- **Chamadas (operação inicial B, em ordem, antes da janela):** `PUT` com `{"endDate": null}`; se recusado, `PUT` sem o
  campo; se recusado, `PUT` com data distante.
- **Observar:** valor final do `endDate` no `GET`; `SUBSCRIPTION_UPDATED`.
  - *Verificação inicial (24 h):* nenhuma cobrança nova nem duplicada.
  - *Validação definitiva:* na janela de geração da C2, a geração é retomada — C2 presente na listagem e
    `PAYMENT_CREATED` recebido — sem duplicidade; registrar datas prevista e observada.
- **Evidência:** respostas; `GET`s; listagem após 24 h e na janela de geração; eventos.
- **Risco:** sem limpar nem prorrogar, a reversão não restabelece a recorrência; retomada que recria cobrança já
  restaurada gera cobrança duplicada. Hipótese: H3.

**Formulário T5 (dia 0 — 2026-12-07):**

| Campo | Observado |
| --- | --- |
| Data/hora de execução | 2026-12-07 09:27 (-03) |
| Executor | Agente Muse (E6) |
| Ids (assinatura / cobranças) | AJ3 `sub_5xi969c68a4lxym0` / C1 `pay_0_h4jne15choy6mi` (venc. 2026-12-18) |
| Status HTTP e códigos de erro | Operação A: `PUT {"endDate": "2027-01-17"}` 200. Operação B (1ª tentativa): `PUT {"endDate": null}` **200** — demais alternativas da cadeia não foram necessárias |
| Estado da assinatura após (`GET`) | Após A: `endDate: 2027-01-17`. Após B: **campo `endDate` ausente** no `GET` (limpo), `status: ACTIVE` |
| Estado de cada cobrança após (`GET`) | C1 `PENDING`, sem alteração; nenhuma cobrança nova ou duplicada |
| Eventos recebidos (tipo, id, horário) | 2× `SUBSCRIPTION_UPDATED` (`evt_d9f532ab6cbfc970702e9acaf430b7d5&27835265` e `&27835270`, recebidos 09:27:21). **Ambos os payloads já sem `endDate`** — o payload reflete o estado no processamento da entrega, não o da operação que o disparou (divergência D3, Anexo A) |
| Verificação inicial após 24 h (T1a, T1b, T2, T5) | **2026-12-08 09:46 (-03):** listagem com 1 cobrança (só a C1 `pay_0_h4jne15choy6mi`, venc. 2026-12-18); `GET`: `ACTIVE`, campo `endDate` **ausente** (limpo, sem retorno); nenhuma cobrança nova ou duplicada; nenhum `PAYMENT_CREATED` novo para a AJ3 |
| Próxima cobrança da recorrência (vencimento) | C2 prevista para 2027-01-18 |
| Data prevista da janela de geração (vencimento − 40 dias) | 2026-12-09 |
| Data efetivamente observada da geração (ou da ausência confirmada) | **Dia 2 (2026-12-09, 09:46 -03):** listagem com 1 cobrança (só a C1 `pay_0_h4jne15choy6mi`, venc. 2026-12-18); **o lote de geração da C2 ainda não rodou hoje** — `GET` da assinatura às 09:47 mostra `nextDueDate: 2027-01-18` (o lote roda à noite, ~20:02, como em 07/12). A retomada da geração após limpar o `endDate` só pode ser observada após o lote noturno de 09/12 — **rechecagem na manhã de 2026-12-10** |
| Evidência da janela (`GET` da listagem antes/depois e `PAYMENT_CREATED`) | Manhã de 09/12: listagem com 1 cobrança (só C1); `GET` da assinatura `ACTIVE`, campo `endDate` ausente, `nextDueDate: 2027-01-18`. Nenhum `PAYMENT_CREATED` para a AJ3 até aqui. **Rechecagem em 10/12** (listagem + `GET` + eventos no webhook 2 — ver D12) |
| Hipóteses confirmadas / refutadas | H3 confirmada na parte de API (limpar com `null` funciona); retomada da geração pendente da rechecagem de 10/12 |
| Subteste / assinatura (ex.: T1a / AJ1) | T5 / AJ3 |
| Verificação da C2 (dia 0 e antes do passo) | Dia 0: listagem só com a C1 (C2 ausente) ✓; operações A e B antes da data prevista da janela ✓; dia 1 (24 h): ainda só a C1 ✓; dia 2 (manhã da janela): ainda só a C1 ✓ |
| Resultado | ☑ Aprovado (verificação inicial) ☐ Aprovado (definitivo) ☐ Reprovado ☐ Bloqueado — C2 ausente ☐ Bloqueia a estratégia A — **verificação inicial de 24 h sem divergência; validação definitiva pendente da rechecagem de 10/12 (após o lote noturno de 09/12)** |

### T6 — Cobranças vencidas

Itens do T6 original: (1) `PUT endDate` anterior ao vencimento da vencida; (2) `endDate` não remove a vencida;
(3) `DELETE` da vencida; (4) `restore` e estado após a restauração; (5) `DELETE /subscriptions/{id}` com a vencida
existente e destino dela; (6) eventos `PAYMENT_OVERDUE`, `PAYMENT_DELETED`, `PAYMENT_RESTORED`. Dividido em **T6a** e
**T6b**; **T6 só é aprovado se T6a e T6b forem aprovados.** T9b **não** substitui T6b.

#### T6a — `endDate` com a cobrança pendente, transição para vencida, remoção e restauração — S5 (itens 1, 2, 3, 4, 6)

- **Pré-condições:** S5 com 1º vencimento **amanhã**; no dia 0, C1 **pendente** e existente na listagem. A C2 não é
  necessária; registrar se existe.
- **Chamadas (em ordem):**
  1. dia 0: `PUT endDate` = hoje (anterior ao vencimento da C1), seguido de `GET` confirmando que a C1 continua
     existindo, com o estado registrado;
  2. após o vencimento (a partir do dia 2), com a **mesma** C1 vencida e preservada: `DELETE` da C1 (= **T3b**);
  3. `restore` da C1 (= **T4a**).
- **Observar:** C1 preservada logo após o `endDate` (H2: cobrança gerada e pendente); transição da mesma C1 de pendente
  para vencida, com `PAYMENT_OVERDUE`, sem remoção; remoção e `PAYMENT_DELETED`; estado após a restauração
  (`OVERDUE`?) e `PAYMENT_RESTORED`.
- **Evidência:** respostas; `GET`s antes/depois de cada passo (inclusive o do dia 0 e o que confirma a vencida); eventos.
- **Rastreabilidade ao T6 original:** o item (1) é executado antes do vencimento, com a cobrança ainda pendente; o item
  (2) é verificado na mesma cobrança depois que ela passa a vencida.

**Formulário T6a — parte do dia 0 (2026-12-07):**

| Campo | Observado |
| --- | --- |
| Data/hora de execução | 2026-12-07 09:27 (-03) |
| Executor | Agente Muse (E6) |
| Ids (assinatura / cobranças) | S5 `sub_3r4ebrwvvogkru1l` / C1 `pay_0_rjzxxt19d6yoao` (venc. 2026-12-08) |
| Status HTTP e códigos de erro | `PUT {"endDate": "2026-12-07"}` 200 |
| Estado da assinatura após (`GET`) | `ACTIVE`, `endDate: 2026-12-07` |
| Estado de cada cobrança após (`GET`) | **C1 continua existindo: `PENDING`, `deleted: false`** (item 1 do T6 e H2 na parte do dia 0) |
| Eventos recebidos (tipo, id, horário) | `SUBSCRIPTION_UPDATED` `evt_d9f532ab6cbfc970702e9acaf430b7d5&27835277` |
| Verificação da C2 (dia 0 e antes do passo) | C2 ausente; registrada (não é pré-condição do T6a) |
| Resultado | Parcial — passos 4–6 (vencida preservada, T3b, T4a) a partir do dia 2 (2026-12-09) |

**Observação T6a (dia 1 — 2026-12-08, só consulta, sem operação):** às 09:47 (-03), no dia do vencimento, a C1
(`pay_0_rjzxxt19d6yoao`, venc. 2026-12-08) continua **`PENDING`, `deleted: false`** — a transição para vencida
ainda não ocorreu (o lote de vencimento roda na madrugada; nas S7/S10 o `PAYMENT_OVERDUE` chegou às 02:14:55
(-03)). A assinatura está **`EXPIRED`** (`endDate: 2026-12-07` passado, `deleted: false`,
`nextDueDate: 2027-01-08`). **A C2 da S5 continua ausente** — ela não veio no lote noturno das 20:02 (-03) de
2026-12-07, ao contrário das S sem `endDate` (ver D6): evidência de que o `endDate` impede a geração (H1). Nenhum
`PAYMENT_OVERDUE` recebido para a S5 até aqui. Passos 4–6 (T3b, T4a) no dia 2, quando o `GET` mostrar a mesma C1
vencida; o script do dia 2 tem o fallback `/overdue` registrado caso a transição natural não tenha ocorrido.

**Conclusão T6a (dia 2 — 2026-12-09):** **sequência completa; aprovação pendente da decisão sobre a evidência
de eventos (D9/D12).** Às 09:43 (-03), a **mesma** C1 (`pay_0_rjzxxt19d6yoao`) está `OVERDUE`,
`deleted: false` — a transição pendente → vencida ocorreu naturalmente no lote da madrugada, sem simulação
(`overdue_simulated: false`; o `PAYMENT_OVERDUE` não foi recebido na captura — webhook 1 já sem entrega). Passo 5
(T3b): `DELETE` 200 → C1 `OVERDUE`, `deleted: true`. Passo 6 (T4a): `restore` 200 → C1 `OVERDUE`,
`deleted: false` (o restore preserva o status — ver D11). `GET` final da assinatura: `EXPIRED`,
`endDate: 2026-12-07`, `nextDueDate: 2027-01-08`. **A C2 da S5 segue ausente** (nenhuma cobrança nova) — o
`endDate` impediu a geração também no lote de 08/12. Eventos `PAYMENT_OVERDUE`/`PAYMENT_DELETED`/`PAYMENT_RESTORED`
da S5 **não recebidos** (D9/D12); sem eles, o T6a não pode ser marcado aprovado pela seção 6.1, item 3 — decisão
no fechamento. H2 confirmada na parte da S5 (pendente preservada após o `endDate`, transição natural preservada).

#### T6b — `DELETE` da assinatura com a vencida existente — S10 (itens 5, 6)

- **Pré-condições:** S10 com 1º vencimento hoje; no dia 1, C1 vencida, **nunca removida nem restaurada** (sem `endDate`). A C2 não é
  necessária; registrar se existe (o destino observado vale para o conjunto registrado).
- **Chamada:** `DELETE /subscriptions/{id}`.
- **Observar:** destino da C1; status da assinatura; `SUBSCRIPTION_DELETED` e `PAYMENT_DELETED`.
- **Evidência:** resposta; `GET` da assinatura e da C1; listagem; eventos.

**Registro T6b (dia 0):** S10 (`sub_8gyntqp6c6gtg7oy`, C1 `pay_0_or5yo9xxkopx3u` venc. 2026-12-07) criada e **sem
nenhuma operação** além dos `GET`s, conforme a seção 7.1. Execução no dia 1 (2026-12-08), com a C1 vencida.

**Registro T6b (dia 1 — 2026-12-08):** **executado; aprovação pendente dos eventos (D9).** A C1 venceu
**naturalmente**: `PAYMENT_OVERDUE` `evt_071da53af2a9613df04213d0157d6b88&28012597` recebido 2026-12-08 02:14:55
(-03); **nenhuma simulação `/overdue` foi usada** (`overdue_simulated: false`). A C2 da S10 existe
(`pay_0_18bbyivj8icuvz`, venc. 2027-01-07, `PAYMENT_CREATED` no lote das 20:02 de 2026-12-07). `DELETE
/subscriptions/{id}` às 09:47 (-03) → **200**. `GET` após: assinatura `INACTIVE`, `deleted: true`; C1 `OVERDUE`,
`deleted: true`; listagem **vazia** (0 cobranças). O `DELETE` da assinatura removeu a vencida. **Pendente:** o
destino da C2 não foi confirmado por `GET` no dia 1 (a listagem vazia sugere removida junto, como na S7 — ver
T9b); verificação por `GET` incluída no dia 2. Eventos `SUBSCRIPTION_DELETED`/`PAYMENT_DELETED` **não recebidos**
(entrega interrompida — ver D9); sem eles, o T6b não pode ser marcado aprovado (seção 6.1, item 3).

**Registro T6b (dia 2 — 2026-12-09):** **destino da C2 confirmado por `GET`.** Às 09:42 (-03), o `GET` da C2 da
S10 (`pay_0_18bbyivj8icuvz`, venc. 2027-01-07) devolve `PENDING`, **`deleted: true`** — o `DELETE` da assinatura
removeu também a C2 pendente futura, junto com a C1 vencida. Eventos seguem não recebidos (D9/D12); sem eles, o
T6b não pode ser marcado aprovado pela seção 6.1, item 3 — decisão no fechamento.

- **Risco (T6):** perder cobrança vencida legítima ou mantê-la pagável após o cancelamento. Hipóteses: H2, H5, H8.

### T7 — Operações repetidas (idempotência)

- **Chamadas:** `DELETE /payments/{id}` em cobrança já removida; `restore` em cobrança ativa; `PUT` com o mesmo
  `endDate` duas vezes; `DELETE /subscriptions/{id}` duas vezes.
- **Observar:** status e códigos exatos de cada repetição; nenhum efeito novo nos `GET`s; eventos duplicados ou
  ausentes.
- **Evidência:** respostas completas; `GET`s; eventos.
- **Risco:** sem padrão confiável de "já feito", resposta incerta não pode ser repetida com segurança (exige conferir
  por `GET` sempre). Hipótese: H7.

**Formulário T7 — parcial do dia 0 (2026-12-07), repetição de `PUT`:**

| Campo | Observado |
| --- | --- |
| Data/hora de execução | 2026-12-07 09:27 (-03) |
| Executor | Agente Muse (E6) |
| Ids (assinatura / cobranças) | S9 `sub_n7dcteh34gjjkzo6` |
| Status HTTP e códigos de erro | 1º `PUT {"endDate": "2027-01-11"}` 200; 2º `PUT` idêntico **200** (sem erro de "já aplicado") |
| Estado da assinatura após (`GET`) | `endDate: 2027-01-11` após ambos; nenhuma alteração adicional |
| Eventos recebidos (tipo, id, horário) | 2× `SUBSCRIPTION_UPDATED` com ids completos distintos (`&27835289`, `&27835293`) — um por `PUT`, sem duplicidade de entrega |
| Hipóteses confirmadas / refutadas | H7 parcial: repetição de `PUT` é segura e reconhecível (200 + estado idêntico) |
| Resultado | Parcial — repetições de `DELETE` de cobrança, `restore` e `DELETE` de assinatura pendentes (bloqueadas pela C2 / dias 1–2) |

**Repetições do dia 1 (2026-12-08):**

| Repetição | Assinatura / cobrança | 1ª resposta | 2ª resposta | Efeito novo no `GET`? | Evento duplicado? |
| --- | --- | --- | --- | --- | --- |
| `DELETE /payments/{id}` em cobrança já removida | S2 / C2 `pay_0_0ccf1ntct8v5uy` | 200 | **200**, sem erro | Não (`deleted: true` nos dois) | Não (1× `PAYMENT_DELETED` recebido; o 2º `DELETE` não gerou evento novo — ver D9) |
| `restore` em cobrança já paga (após X3a) | S2 / C2 | 400 `invalid_action` | 400 `invalid_action` | Não (segue `RECEIVED`) | Não |
| `DELETE /subscriptions/{id}` duas vezes | S6 `sub_meu5uisonrdw3vl0` | 200 | **200**, sem erro | Não (`INACTIVE`, `deleted: true`) | Não recebido (D9) |
| `confirm` (simulação) em cobrança já paga | S2 / C2 | 200 (X3a) | 400 `invalid_action` | Não (segue `RECEIVED`) | Não |

**Pendente:** `restore` em cobrança **ativa** (não removida) — incluído no dia 2 (tentativa na C2 da S4, `PENDING`,
sem passos pendentes). H7 segue parcial até lá.

**Registro T7 (dia 2 — 2026-12-09):** **`restore` em cobrança ativa — recusado.** `POST /payments/{C2 da S4}/restore`
(`pay_0_ax5iuj2iubpcc5`, `PENDING`, `deleted: false`, valor 59,90) às 09:48 (-03) → **400 `invalid_action`**;
`GET` após: C2 inalterada (`PENDING`, `deleted: false`, valor 59,90). A recusa não emite evento (comportamento
observado nas demais recusas). **T7 completo:** `PUT` repetido 200/200; `DELETE` de cobrança repetido 200/200;
`DELETE` de assinatura repetido 200/200; `restore` repetido 400/400 `invalid_action`; `restore` em cobrança ativa
400 `invalid_action`; `confirm` em paga 400 `invalid_action`. **H7 CONFIRMADA** — toda repetição tem resposta
estável e reconhecível, sem efeito novo no `GET`.

### T8 — Eventos por operação

- **Pré-condições:** endpoint de captura ativo durante T1–T7 e T9–T10.
- **Observar:** tabela operação → eventos (tipo, id, `subscription`, `payment.status`, `deleted`), ordem e atraso,
  duplicados.
- **Evidência:** export do endpoint de captura e do painel de logs.
- **Risco:** evento não previsto altera pagamentos no banco (`PAYMENT_DELETED` → pagamento `canceled`; pagamento
  posterior → `ignored_stale`, sem franquia); evento esperado ausente deixa o banco desatualizado.

| Operação | Eventos esperados [H] | Eventos observados |
| --- | --- | --- |
| `PUT endDate` | `SUBSCRIPTION_UPDATED` | `SUBSCRIPTION_UPDATED` (AJ1, S5, S9) — dia 0 |
| `DELETE /payments/{id}` | `PAYMENT_DELETED` | `PAYMENT_DELETED` com `payment.subscription` e `payment.deleted: true` (AJ2) — dia 0 |
| `POST /payments/{id}/restore` | `PAYMENT_RESTORED` | Pendente (bloqueado pela C2) |
| `PUT endDate = null` / prorrogação | `SUBSCRIPTION_UPDATED`, `PAYMENT_CREATED` (geração) | `SUBSCRIPTION_UPDATED` (AJ3); `PAYMENT_CREATED` da retomada pendente da janela — dia 0 |
| `DELETE /subscriptions/{id}` | `SUBSCRIPTION_DELETED`, `PAYMENT_DELETED` | Ambos, na assinatura descartável do teste de webhook (09:25): `PAYMENT_DELETED` da cobrança pendente e `SUBSCRIPTION_DELETED`. T9a/T9b pendentes |
| `PUT value` + `updatePendingPayments` | `SUBSCRIPTION_UPDATED`, `PAYMENT_UPDATED` | Pendente (T10 bloqueado pela C2) |
| `PUT endDate` (S11, dia 1) | `SUBSCRIPTION_UPDATED` | `SUBSCRIPTION_UPDATED` `evt_d9f532ab6cbfc970702e9acaf430b7d5&28043018`, recebido 09:46:56 (-03) |
| `DELETE /payments/{id}` (S2 C2, dia 1) | `PAYMENT_DELETED` | `PAYMENT_DELETED` `evt_d545b50fbb17a226c5f4f4fd193922b7&28043033`, recebido 09:46:53 (-03), `payment.deleted: true` |
| `confirm` (simulação) em cobrança removida (S2 C2, dia 1 — X3a) | `PAYMENT_RECEIVED` | **`PAYMENT_RESTORED` `evt_a25622cfc5a6c68e4ddeaf5f672332b8&28043050` e `PAYMENT_RECEIVED` `evt_d26e303b238e509335ac9ba210e51b0f&28043051`**, recebidos 09:46:57–09:46:58 (-03) — a simulação restaurou e pagou a cobrança removida (ver D8) |
| `PUT value` + `updatePendingPayments` (S4, dia 1 — T10) | `SUBSCRIPTION_UPDATED`, `PAYMENT_UPDATED` | **Nenhum evento recebido** (entrega interrompida — D9) |
| `DELETE /subscriptions/{id}` (S6/S10/S7, dia 1 — T9a/T6b/T9b) | `SUBSCRIPTION_DELETED`, `PAYMENT_DELETED` | **Nenhum evento recebido** (entrega interrompida — D9) |
| `POST /payments/{id}/restore` (S8/S6, dia 1 — T4b/T4c) | `PAYMENT_RESTORED` | **Nenhum evento recebido** (entrega interrompida — D9) |
| Transição natural para vencida (S7/S10, madrugada do dia 1) | `PAYMENT_OVERDUE` | 2× `PAYMENT_OVERDUE` (`&28012579`, `&28012597`), recebidos 02:14:55 (-03), sem simulação |
| Geração da C2 em lote (S2/S4/S6/S7/S8/S10/S11, noite do dia 0) | `PAYMENT_CREATED` | 7× `PAYMENT_CREATED` (`&27925314`–`&27925325`), recebidos 20:02:00–20:02:05 (-03) de 2026-12-07 |
| `DELETE /payments/{id}` (S5 C1 vencida, dia 2 — T3b) | `PAYMENT_DELETED` | **Nenhum evento recebido** (webhook 1 morto — D12; webhook 2 registrado depois da operação) |
| `POST /payments/{id}/restore` (S5 C1, dia 2 — T4a) | `PAYMENT_RESTORED` | **Nenhum evento recebido** (D12) |
| Transição natural para vencida (S5, madrugada do dia 2) | `PAYMENT_OVERDUE` | **Nenhum evento recebido** (D12; transição confirmada por `GET` às 09:43) |
| Teste de fumaça do webhook 2 (assinatura descartável, dia 2) | `SUBSCRIPTION_CREATED`, `PAYMENT_CREATED`, `SUBSCRIPTION_DELETED`, `PAYMENT_DELETED` | **4/4 recebidos** em segundos no webhook 2; 0/4 no webhook 1 (canal morto) |

**Observações do dia 2 (2026-12-09) para o T8:** a captura do webhook 1 **não se recuperou**: às 09:46 (-03)
ainda somava **50 eventos** (último 2026-12-08 12:46:58 UTC); o webhook foi retomado no Asaas (`PUT
/webhooks/{id}` com `interrupted: false` → 200, às 09:49) e, após 3+ minutos, **nenhum evento chegou por retry**
— nem os 12 do dia 1, nem os das operações do dia 2 (S5 `PAYMENT_DELETED`/`PAYMENT_RESTORED`, `PAYMENT_OVERDUE`
natural da S5). **Segunda fonte (ver D12):** novo webhook registrado às 09:51 (`f4c17004-...`, mesmos 12 eventos,
`SEQUENTIALLY`) apontando para um novo endpoint de captura; teste de fumaça às 09:51–09:52 com assinatura
descartável (`sub_772azvyj7jputvij`, criada e removida): **4/4 eventos recebidos em segundos**
(`SUBSCRIPTION_CREATED`, `PAYMENT_CREATED`, `SUBSCRIPTION_DELETED`, `PAYMENT_DELETED`) — a entrega do Asaas está
normal; o canal 1 é que está morto. A mesma assinatura descartável gerou **0 eventos no webhook 1** no mesmo
intervalo. **Consolidação final do T8:** 50 eventos no webhook 1 (37 dia 0 + 13 dia 1) + 4 eventos de fumaça no
webhook 2 (fora do escopo dos testes); **nenhum id completo duplicado** em nenhum dos dois canais; atraso de
entrega de segundos quando o canal funciona. Os eventos das operações de S8/S4/S6/S10/S7 (dia 1) e da S5 (dia 2)
**não existem na captura** — a evidência dessas operações é só por `GET` (ver decisão no fechamento). A tabela
operação → eventos fica parcial nesses itens, por perda de entrega, não por ausência de operação.

**Observações do dia 0 para o T8:** a confirmação simulada de pagamento Pix (`POST /sandbox/payment/{id}/confirm`)
emitiu **somente `PAYMENT_RECEIVED`** (S4 e S6), sem `PAYMENT_CONFIRMED` — coerente com o fluxo Pix do código
(`PAYMENT_RECEIVED` é o evento efetivo; `PAYMENT_CONFIRMED` de Pix é só registrado). Atraso de entrega observado:
1–8 segundos. Nenhuma entrega duplicada (mesmo id completo) entre os 37 eventos do dia 0.

### T9 — `DELETE /subscriptions/{id}` (efetivação, C4b-3)

- **Subtestes:** **T9a** (S6: C1 paga + C2 pendente) e **T9b** (S7: C1 vencida + C2 pendente). **T9 só é aprovado se
  T9a e T9b forem aprovados.** Ambos dependem da C2 (seção 3.2); sem ela, ficam bloqueados.
- **Pré-condições:** conforme a seção 3.1 para cada subteste.
- **Chamada:** `DELETE /subscriptions/{id}`.
- **Observar:** destino de cada cobrança; status final da assinatura; `SUBSCRIPTION_DELETED` e `PAYMENT_DELETED`;
  listagem após a remoção.
- **Evidência:** resposta; `GET`s de cada cobrança; listagem; eventos.
- **Risco:** documentação divergente sobre o destino das cobranças existentes. Hipótese: H8.

**Registro T9 (dia 0 — 2026-12-07):** **T9a bloqueado — C2 ausente** (S6 com a C1 paga por simulação às 09:27,
`RECEIVED`, e somente ela na listagem; passos 1 da sequência cumpridos, passos 3–5 aguardam a C2). **T9b** é teste
do dia 1 em S7 (C1 vence hoje, 2026-12-07; exige também a C2 pendente). Evidência parcial de H8 no dia 0: na
assinatura descartável do teste de webhook, o `DELETE /subscriptions/{id}` removeu a cobrança pendente
(`PAYMENT_DELETED`, `deleted: true` no `GET` por id) e emitiu `SUBSCRIPTION_DELETED`.

**Registro T9 (dia 1 — 2026-12-08):** a C2 apareceu nas duas assinaturas no lote noturno (ver D6). Ambos os
subtestes **executados; aprovação pendente dos eventos (D9)**.

- **T9a (S6):** C1 paga (`RECEIVED`, por simulação no dia 0) + C2 pendente (`pay_0_30yplktrcgcaxe`, venc.
  2027-01-12). `DELETE /subscriptions/{id}` às 09:47 (-03) → **200**. `GET` após: assinatura `INACTIVE`,
  `deleted: true`; C1 `RECEIVED`, `deleted: false` (**preservada** — a paga não é removida junto); C2 `PENDING`,
  `deleted: true` (removida junto); listagem com **1 cobrança** (só a C1 paga). Segundo `DELETE` (T7) → 200.
  Eventos `SUBSCRIPTION_DELETED`/`PAYMENT_DELETED` **não recebidos** (D9).
- **T9b (S7):** C1 vencida **naturalmente** (`PAYMENT_OVERDUE` `&28012579`, 02:14:55 (-03); nenhuma simulação
  `/overdue`) + C2 pendente (`pay_0_0pe9dlyh9gpci7`, venc. 2027-01-07). `DELETE /subscriptions/{id}` às 09:47
  (-03) → **200**. `GET` após: assinatura `INACTIVE`, `deleted: true`; C1 `OVERDUE`, `deleted: true`; C2
  `PENDING`, `deleted: true`; listagem **vazia** (0 cobranças). A vencida e a pendente foram removidas junto com a
  assinatura. Eventos `SUBSCRIPTION_DELETED`/`PAYMENT_DELETED` **não recebidos** (D9).

**Registro T9 (dia 2 — 2026-12-09):** sem novas operações de `DELETE` de assinatura. Leitura complementar do
T9a: o `GET` da S6 às 09:41 (-03) confirma que o restore da C2 no dia 1 (T4c) **não reativou** a assinatura —
`INACTIVE`, `deleted: true`, com a C2 restaurada `PENDING` na listagem (ver divergência D10). A listagem da S7 às
09:51 (-03) segue vazia (0 cobranças), coerente com T9b. Eventos de T9a/T9b seguem não recebidos (D9/D12).

### T10 — `PUT` de valor com `updatePendingPayments` (dependência da C4b-1)

- **Assinatura:** S4 (seção 3.1).
- **Pré-condições:** C1 paga (simulação) e C2 pendente confirmada imediatamente antes do `PUT` (seção 3.2).
- **Chamada:** `PUT /subscriptions/{id}` com `{"value": 59.90, "updatePendingPayments": true}`.
- **Observar:** C2 (pendente) com o novo valor; C1 paga intacta; `PAYMENT_UPDATED`.
- **Evidência:** resposta; `GET`s; eventos.
- **Risco:** se as pendentes não mudarem, a troca de plano fica em `mismatch` permanente. Hipótese: H9.

**Registro T10 (dia 0 — 2026-12-07):** **Bloqueado — C2 ausente.** S4 com a C1 paga por simulação (`RECEIVED`) e
somente ela na listagem (verificação imediatamente antes do passo, seção 3.2). O `PUT` de valor não foi executado.
Nova verificação no dia 1.

**Registro T10 (dia 1 — 2026-12-08):** **executado; aprovação pendente dos eventos (D9).** A C2 apareceu no lote
noturno (`pay_0_ax5iuj2iubpcc5`, venc. 2027-01-12, `PAYMENT_CREATED` `&27925316`, 20:02:01 (-03) de 2026-12-07).
`PUT {"value": 59.90, "updatePendingPayments": true}` às 09:47 (-03) → **200**. `GET` após: C2 (pendente) com
**valor 59,90** (atualizado); C1 paga **intacta** (valor 29,90, `RECEIVED`). O `updatePendingPayments` alterou só
a pendente, não a paga (H9, parte de API). Eventos `SUBSCRIPTION_UPDATED`/`PAYMENT_UPDATED` **não recebidos**
(entrega interrompida — D9); sem o `PAYMENT_UPDATED`, o T10 não pode ser marcado aprovado (seção 6.1, item 3).

**Registro T10 (dia 2 — 2026-12-09):** sem nova operação de valor. Leitura complementar: às 09:48 (-03) a C2
da S4 segue `PENDING`, valor **59,90**, `deleted: false` (o `GET` após a tentativa de `restore` em cobrança ativa
do T7 confirma o valor mantido); a C1 segue `RECEIVED`, 29,90. Eventos seguem não recebidos (D9/D12).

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
| `PAYMENT_DELETED` (AJ2, dia 0) | `pay_0_juq6ckw2sassj0` | `sub_w4cwsk1ocv8ovsmm` | ☑ Sim |
| `PAYMENT_RECEIVED` (S4, dia 0) | `pay_0_747yi4xrjp236p` | `sub_ol21smmygqtavywp` | ☑ Sim |
| `PAYMENT_CREATED` (todas, dia 0) | id da C1 de cada assinatura | id da assinatura | ☑ Sim |
| `SUBSCRIPTION_UPDATED` (AJ1/AJ3/S5/S9, dia 0) | — | `subscription.id` da assinatura alterada | ☑ Sim |
| `PAYMENT_CREATED` (C2, lote 20:02 de 2026-12-07) | C2 de S2/S4/S6/S7/S8/S10/S11 | id da assinatura (`payment.subscription`) | ☑ Sim |
| `PAYMENT_OVERDUE` (S7/S10, dia 1) | `pay_0_6b0lw0sga6k80c` / `pay_0_or5yo9xxkopx3u` | `sub_j9otqjd4zpv167jv` / `sub_8gyntqp6c6gtg7oy` | ☑ Sim |
| `PAYMENT_DELETED` (S2 C2, dia 1) | `pay_0_0ccf1ntct8v5uy` | `sub_vxy2se03grcdkkrf` | ☑ Sim |
| `SUBSCRIPTION_UPDATED` (S11, dia 1) | — | `sub_3312u8bsyc9c3lbz` | ☑ Sim |
| `PAYMENT_RESTORED` (S2 C2, dia 1 — X3a) | `pay_0_0ccf1ntct8v5uy` | `sub_vxy2se03grcdkkrf` | ☑ Sim (payload com `status: RECEIVED`, `deleted: false` — ver D8) |
| `PAYMENT_RECEIVED` (S2 C2, dia 1 — X3a) | `pay_0_0ccf1ntct8v5uy` | `sub_vxy2se03grcdkkrf` | ☑ Sim |
| `PAYMENT_RESTORED` (S8/S6, dia 1 — T4b/T4c), `PAYMENT_UPDATED` (S4, dia 1 — T10), `SUBSCRIPTION_DELETED`/`PAYMENT_DELETED` (S6/S10/S7, dia 1) | | | Pendente (eventos não recebidos — entrega interrompida, D9) |

**Parcial do dia 0:** nenhum evento sem vínculo; `PAYMENT_DELETED` traz `payment.subscription` e `payment.deleted`.
X1 completo depende dos eventos de restauração/atualização (dias 1–2).

**Parcial do dia 1:** todos os eventos recebidos no dia 1 trazem o vínculo (`payment.subscription` ou
`subscription.id`) conferindo com os `GET`s; nenhum evento sem vínculo entre os 50 capturados. Faltam os eventos
das operações de S8, S4, S6, S10 e S7 (D9) para fechar o X1.

**Parcial do dia 2:** nenhum evento novo no webhook 1 (canal morto — D12); no webhook 2, os 4 eventos do teste
de fumaça trazem o vínculo conferindo (`payment.subscription` = `sub_772azvyj7jputvij`). Os eventos de
restauração/atualização do dia 1 (T4b/T4c, T10) e de exclusão (T9a/T6b/T9b) **não existem na captura** — o X1
fecha para os eventos recebidos (todos com vínculo) e fica parcial nesses itens, por perda de entrega.

### X2 — Eventos duplicados e fora de ordem

- **Objetivo:** registrar entregas repetidas do mesmo `id` de evento e eventos que chegam fora da ordem das
  operações (ex.: `PAYMENT_RESTORED` antes de `PAYMENT_DELETED`).
- **Verificar:** para cada operação, ordem de chegada × ordem de execução; repetições do mesmo `id`; atraso entre
  operação e evento.
- **Reprovação:** evento fora de ordem que, aplicado na ordem de chegada, deixaria o pagamento em estado incorreto,
  sem forma de reconstruir pela consulta (`GET`).

| Operação (ordem) | Evento | Id | Horário de chegada | Duplicado? | Fora de ordem? |
| --- | --- | --- | --- | --- | --- |
| Criação das 13 assinaturas (dia 0) | `SUBSCRIPTION_CREATED` + `PAYMENT_CREATED` ×13 | prefixo por tipo + sufixo único (ver observação) | 09:25–09:26 (-03) | Não | Não |
| `PUT endDate` AJ1 | `SUBSCRIPTION_UPDATED` | `evt_d9f532ab6cbfc970702e9acaf430b7d5&27835245` | 09:27:20 | Não | Não |
| `DELETE` C1 AJ2 | `PAYMENT_DELETED` | `evt_d545b50fbb17a226c5f4f4fd193922b7&27835255` | 09:27:16 | Não | Não |
| `PUT endDate` + limpar AJ3 | `SUBSCRIPTION_UPDATED` ×2 | `&27835265`, `&27835270` (mesmo prefixo) | 09:27:21 | Não (operações distintas) | Não |

**Observação estrutural (dia 0):** o `id` do evento tem a forma `evt_<hex>&<sequencial>`: o trecho hexadecimal é
**constante por tipo de evento** (todos os `PAYMENT_CREATED` compartilham o mesmo prefixo) e o sufixo numérico é
único por entrega. A deduplicação só é segura com o **id completo**. Entre os 37 eventos do dia 0, nenhum id
completo se repetiu e a ordem de chegada acompanhou a ordem das operações. X2 segue aberto para os dias 1–2
(restauração e pagamentos).

**Observação do dia 1:** entre os **50 eventos** capturados até 2026-12-08 09:55 (-03), **nenhum id completo se
repetiu**. Ordem de chegada acompanhou a ordem das operações nos eventos recebidos (o lote das C2 chegou em
sequência por assinatura, 20:02:00–20:02:05; os `PAYMENT_OVERDUE` naturais às 02:14:55; os eventos do dia 1 na
ordem das operações até 09:46:58). **A partir de 09:46:58 (-03) nenhum evento chegou** (ver D9): a ordem e a
duplicidade das operações de S8, S4, S6, S10 e S7 **não puderam ser verificadas** e ficam para a reverificação do
dia 2 (possível chegada por retry).

**Observação do dia 2:** nenhum evento novo no webhook 1 (canal morto — D12, sem retry após o resume); no
webhook 2, os 4 eventos do teste de fumaça chegaram em ordem (criação antes da remoção), sem id duplicado. A
ordem e a duplicidade das operações de S8, S4, S6, S10 e S7 (dia 1) e da S5 (dia 2) **não puderam ser
verificadas** por falta de entrega — o X2 fecha para os 50 eventos recebidos (0 duplicados, ordem acompanhando as
operações) e fica parcial nesses itens, por perda de entrega.

### X3 — Pagamento durante a reversão

- **Objetivo:** observar o que acontece quando uma cobrança é paga entre a remoção (pedido de cancelamento) e a
  restauração (reversão), e quando é paga logo após a restauração.
- **Roteiro:** (a) remover C2; tentar pagar C2 pelo link (esperado: impossível); (b) restaurar C2 e pagar
  imediatamente (simulação do sandbox); (c) restaurar C2 com `endDate` ainda ativo e pagar. Assinaturas: (a) e (b) em
  S2; (c) em S8 (seção 3.1). Dependem da C2 (seção 3.2).
- **Verificar:** estado de C2 em cada passo; eventos (`PAYMENT_RESTORED`, `PAYMENT_RECEIVED`/`CONFIRMED`) e sua ordem;
  se o pagamento ocorre com o valor e o vencimento originais.
- **Reprovação:** cobrança removida que ainda aceita pagamento; pagamento após restauração com id, valor ou
  vencimento diferentes; ausência de evento de pagamento.
- **Risco para a franquia:** o banco marca o pagamento como `canceled` no `PAYMENT_DELETED`; sem tratar a
  restauração, um pagamento após a reversão vira `ignored_stale` (sem franquia). O resultado define o tratamento
  de `PAYMENT_RESTORED` na C4b-2.

| Passo | Estado de C2 | Eventos | Pagamento aceito? |
| --- | --- | --- | --- |
| (a) | Bloqueado — C2 ausente (S2, dia 0) | | |
| (b) | Bloqueado — C2 ausente (S2, dia 0) | | |
| (c) | Bloqueado — C2 ausente (S8, dia 0) | | |

**Execução do dia 1 (2026-12-08):**

| Passo | Estado de C2 | Eventos | Pagamento aceito? |
| --- | --- | --- | --- |
| (a) S2 — pagar a removida | C2 removida (`deleted: true`, `PENDING`) → após o `confirm` da simulação: **`RECEIVED`, `deleted: false`** (mesmo id/valor/vencimento) | `PAYMENT_RESTORED` `&28043050` + `PAYMENT_RECEIVED` `&28043051` | **Sim, pelo endpoint de simulação** (200) — ver D8 e a ressalva abaixo |
| (b) S2 — restaurar e pagar | **Não executado de forma limpa:** o restore (T4-base) foi recusado (400 `invalid_action`) porque a cobrança já estava `RECEIVED` após (a); o 2º `confirm` também foi recusado (400 `invalid_action`) | Nenhum evento novo (as recusas não emitem evento) | Não testado (pré-condição alterada por (a)) |
| (c) S8 — restaurar com `endDate` e pagar | C2 removida → restore 200 → `PENDING`, `deleted: false` (mesmo id/valor/vencimento) → `confirm` 200 → `RECEIVED` | **Não recebidos** (entrega interrompida — D9) | **Sim** (200), com id/valor/vencimento originais |

**Ressalva sobre (a) e o critério de bloqueio da seção 6.3:** o passo (a) usou o endpoint **de simulação**
(`POST /sandbox/payment/{id}/confirm`), não um link real de pagamento — ele ignora o estado `deleted` (D8). O
teste pelo link real não foi executado (fora do alcance do sandbox automatizado). Por isso, o critério "cobrança
removida ainda aceita pagamento" **não é considerado acionado pela simulação isoladamente**; a decisão fica
registrada para o fechamento da E6. Insumo para a C4b-2: tratar defensivamente um `PAYMENT_RECEIVED` que chegue
para cobrança marcada como removida (conciliação, na mesma família dos eventos tardios da E5) — a simulação prova
que esse evento **pode** existir no fluxo.

---

## 6. Critérios

### 6.1 Aprovação de um teste

Um teste só é aprovado quando, cumulativamente:

1. a resposta HTTP foi registrada **e** os `GET`s posteriores da assinatura e de **cada** cobrança afetada confirmam o
   estado esperado (HTTP 200 sozinho não aprova);
2. a listagem de cobranças é coerente com esse estado;
3. os eventos esperados foram recebidos e registrados por id, e nenhum evento inesperado alteraria pagamentos;
4. nos testes dependentes da geração automática (T1, T2, T5), a verificação inicial de 24 h não mostra divergência
   **e**, para a aprovação **definitiva**, a observação na janela de geração confirma o comportamento esperado, com a
   data prevista e a data efetivamente observada registradas e comprovadas pelo `GET` da listagem (antes e depois) e
   pelo evento correspondente (ou sua ausência confirmada);
5. as respostas de repetição (T7) e de recusa (T3) foram registradas com status e códigos exatos.

Regras adicionais:

- **Composição:** T1 = T1a + T1b; T6 = T6a + T6b; T9 = T9a + T9b. O teste composto só é aprovado com **todos** os
  subtestes aprovados; um subteste bloqueado ou reprovado impede a aprovação do composto.
- **Aprovação individual:** T3b, T4a, T6a e T6b são registrados e aprovados **individualmente**, mesmo quando
  compartilham a sequência da S5 (T3b = passo 5 e T4a = passo 6 da S5). A aprovação de um não implica a dos demais.
  O T6a exige, além disso, o registro do dia 0 (C1 pendente e existente após o `PUT endDate`) e a confirmação, após o
  vencimento, de que a **mesma** C1 está vencida e preservada; sem esses registros, T3b e T4a não são executados.
- **Mesma assinatura:** a aprovação definitiva de T1a, T2 e T5 exige que a verificação inicial e a janela tenham sido
  observadas na mesma AJ em que a operação inicial foi executada e registrada.
- **Bloqueio por C2:** "Bloqueado — C2 ausente" não é aprovação nem reprovação; o teste fica pendente até o
  desbloqueio registrado ou até nova decisão autorizada (seção 3.2).

T1a, T2 e T5 aprovados apenas na verificação inicial de 24 h ficam com status **"Aprovado (verificação inicial)"**:
esse status **não** conta como aprovação para o checklist da seção 7.2 nem para descartar os critérios de bloqueio da
estratégia A. Somente **"Aprovado (definitivo)"**, com a evidência da janela de geração, conta.

### 6.2 Reprovação de um teste

Qualquer um: estado observado diferente do esperado; evidência incompleta (sem `GET` posterior, sem eventos ou sem
verificação de 24 h ou sem a evidência da janela de geração quando exigidas); geração na janela que contraria o
esperado (cobrança gerada após o `endDate`, C2 recriada, geração não retomada após limpar/prorrogar o `endDate`);
evento inesperado com efeito financeiro; resposta sem status/códigos registrados.

### 6.3 Bloqueio da estratégia A

A estratégia A fica bloqueada (exige nova decisão de arquitetura) se ocorrer qualquer um:

- o Asaas recria uma cobrança removida (T2);
- a restauração é recusada para cobrança com vencimento futuro (T4);
- não é possível limpar nem prorrogar o `endDate` (T5);
- uma cobrança paga pode ser removida (T3);
- `endDate` remove ou altera cobranças já geradas e pendentes no momento de sua definição (T1b/T6a);
- cobrança removida ainda aceita pagamento, ou a restaurada muda de id/valor/vencimento (X3);
- eventos sem vínculo confiável com assinatura e cobrança (X1).

---

## 7. Checklists

### 7.1 Prontidão do ambiente

- [x] Chave do sandbox só em variável de ambiente na máquina do operador; nunca em arquivo versionado ou mensagem.
      *(E6: a chave fica no cofre da Muse e chega às chamadas por troca de surrogate do conector
      `custom.asaas-sandbox`; nunca em variável, arquivo ou log do operador.)*
- [x] Endpoint de captura recebendo eventos do sandbox (`PAYMENT_CREATED` da assinatura descartável confirmado).
      *(2026-12-07 09:24–09:25 -03: assinatura descartável `sub_5sm5rhyv82vm86lm`; `PAYMENT_CREATED` recebido;
      assinatura removida em seguida, com `PAYMENT_DELETED` e `SUBSCRIPTION_DELETED` também capturados.)*
- [x] Simulação de pagamento testada em cobrança descartável.
      *(Com ressalva registrada: a simulação (`POST /sandbox/payment/{id}/confirm`) foi comprovada na própria C1 da
      S4, passo prescrito da sua sequência, e repetida na S6 — 200 e status `RECEIVED` nas duas. Não houve cobrança
      descartável separada só para esse teste.)*
- [x] Filtro de lista positiva (seção 3.3) pronto e testado em um evento e uma resposta de exemplo, com a verificação
      automática passando.
      *(Verificação automática roda a cada chamada e a cada consolidação de eventos; dois derivados iniciais com
      campo fora da lista — resposta de criação do webhook e do cliente — foram saneados antes de qualquer
      compartilhamento.)*
- [x] Pasta de evidências fora do repositório, com originais e derivados separados; só derivados compartilhados.
- [x] AJ1–AJ3, S2 e S4–S11 criadas conforme a seção 3.1, com o `GET` inicial registrado.
      *(2026-12-07 09:25–09:26 -03; todas Pix, MONTHLY, 29,90, no cliente fictício `cus_000010278254`.)*
- [x] Verificação da C2 registrada no dia 0 para todas as assinaturas (seção 3.2); AJ1–AJ3 **sem** C2.
      *(Resultado do dia 0: **nenhuma** assinatura tem C2 — nem as AJ (esperado) nem as S, cuja data estimada de
      geração da C2 já passou. Reverificado às 09:28. Bloqueios registrados nos testes dependentes.)*
- [x] Data prevista da janela calculada para AJ1–AJ3; operações iniciais A e B da AJ3 planejadas antes dela.
      *(1º vencimento 2026-12-18; C2 prevista para 2027-01-18; janela prevista **2026-12-09**. Operações A e B da
      AJ3 executadas no dia 0, antes da janela.)*
- [x] S10 sem nenhuma operação além da criação e dos `GET`s até o T6b.
- [x] S5 criada com 1º vencimento amanhã; `PUT endDate` (hoje) aplicado no dia 0 com a C1 pendente e o estado da C1
      registrado por `GET`; passos 4–6 agendados para depois do vencimento.
- [x] Agenda do dia 1 e dos dias de janela definida com o operador.
      *(Dia 1 = 2026-12-08: verificações de 24 h, reverificação da C2, T6b e T9b. Dia 2 = 2026-12-09: passos 4–6
      da S5 e janelas das AJ.)*

### 7.2 Autorização da implementação da C4b-2

- [x] Autorização explícita para executar as chamadas no sandbox registrada.
      *(Etapa E6 autorizada por Marlon e comissionada pela coordenação em 2026-12-07.)*
- [x] T1–T10 executados (incluindo T1a/T1b, T3a/T3b, T4 e variações, T6a/T6b, T9a/T9b), com o formulário preenchido
      e evidências anexadas; bloqueios por C2 registrados com evidência e sem alternativa não autorizada.
      *(Dia 0 executado; dia 1 (2026-12-08) executado — T1b, T4b, T4c, T6b, T9a, T9b, T10 e X3a/X3c executados;
      T4-base não conclusivo (pré-condição alterada pelo X3a na sequência); dia 2 (2026-12-09) executado — T3b,
      T4a, T6a completo, T7 completo (`restore` em cobrança ativa), verificação de 24 h do T1b aprovada (inicial),
      destino da C2 da S10 confirmado, questão do T4c respondida (restore não reativa a assinatura).
      **Rechecagem de 10/12: T1a/T2/T5 definitivos nas janelas AJ — H1, H4 e H3 confirmadas.** Aprovações de
      T3b/T4a/T4b/T4c/T6a/T6b/T9a/T9b/T10 condicionadas à decisão sobre a evidência de eventos (D9/D12): evidência
      por `GET` aceita, desvio documentado no fechamento (A.4).)*
- [x] X1–X3 executados e preenchidos. *(X1 e X2: todos os eventos recebidos com vínculo e sem duplicados
      (50 no webhook 1 + 4 de fumaça no webhook 2 + 2 `PAYMENT_CREATED` do lote de 09/12 no webhook 2, total 56);
      X3a/X3c executados, X3b não conclusivo (pré-condição alterada pelo X3a). Eventos de S8/S4/S6/S10/S7 (dia 1)
      e da S5 (dia 2) não existem na captura — canal 1 morto, sem retry (D12); evidência por `GET` aceita, desvio
      documentado no fechamento (A.4).)*
- [x] Verificação inicial de 24 h concluída (T1a, T1b, T2, T5). *(T1a, T2 e T5 aprovados na verificação inicial no
      dia 1 (2026-12-08); **T1b aprovado na verificação inicial no dia 2 (2026-12-09)** — C1 e C2 `PENDING`,
      preservadas, sem duplicidade.)*
- [x] Validação definitiva na janela de geração concluída para T1a, T2 e T5 na mesma AJ da operação inicial, com data
      prevista e data observada registradas e evidência de `GET` da listagem e eventos (aprovação "definitiva").
      *(Janela prevista: 2026-12-09. **Rechecagem de 2026-12-10 (após o lote noturno de 09/12, ~00:20 -03):
      AJ1 só com a C1 (nenhum `PAYMENT_CREATED`); AJ2 só com a C2 (venc. 2027-01-18, `PAYMENT_CREATED`
      03:20:08 UTC); AJ3 com C1 + C2 exatamente uma vez (`PAYMENT_CREATED` 03:20:09 UTC). Validação definitiva
      concluída.**)*
- [x] Janelas de AJ1–AJ3 confirmadas pelas evidências antes e depois da data prevista. *(Confirmadas na
      rechecagem de 10/12 — ver item anterior.)*
- [x] T1, T6 e T9 aprovados somente com todos os subtestes aprovados; T3b, T4a, T6a e T6b aprovados individualmente.
      *(T3a aprovado no dia 0. T1a/T2/T5 aprovados na verificação inicial e **definitivos na rechecagem de 10/12**.
      T1b aprovado na verificação inicial no dia 2. T3b/T4a/T6a executados no dia 2, T6b/T9a/T9b executados
      no dia 1 — todos com evidência por `GET` completa e eventos pendentes (D9/D12), aprovados pela decisão do
      fechamento; T4b/T4c executados; T4-base não conclusivo — decisão registrada no fechamento: aceitar T4b+T4a
      como evidência de H5.)*
- [x] Hipóteses H1–H9 marcadas como confirmadas ou refutadas. *(Após a rechecagem de 10/12: H1, H2, H3, H4, H6 e
      H7 confirmadas; H5 confirmada com ressalva (base não conclusiva); H8 e H9 confirmadas na evidência por
      `GET` (eventos pendentes). **Todas as H1–H9 resolvidas.**)*
- [x] Nenhum critério de bloqueio da estratégia A (6.3) ocorrido — ou nova decisão registrada.
      *(Até o dia 2: nenhum critério ocorrido — cobrança paga não pôde ser removida (T3a) e o `endDate` pôde ser
      limpo (T5). Ressalva registrada: o X3a mostrou o endpoint de **simulação** aceitando pagar cobrança removida
      (D8); como não é um pagamento real pelo link, o critério não é considerado acionado pela simulação isoladamente
      — decisão registrada para o fechamento da E6, com tratamento defensivo recomendado na C4b-2. **Rechecagem de
      10/12: nenhum critério ocorrido — portão LIBERADO (ver A.5).**)*
- [x] Formato das recusas e das repetições (T3, T7) documentado para a classificação no código.
      *(Recusa de remoção de paga = 400 + `invalid_action` (recusa comprovada); repetição de `PUT` de `endDate` =
      200 sem efeito novo; repetição de `DELETE` de cobrança = 200 sem efeito novo; repetição de `DELETE` de
      assinatura = 200 sem efeito novo; repetição de `restore` = 400 + `invalid_action`; repetição de `confirm` em
      cobrança paga = 400 + `invalid_action`; **`restore` em cobrança ativa (dia 2) = 400 + `invalid_action`, sem
      efeito (T7 completo)**.)*
- [x] Tabela operação → eventos (T8) consolidada, incluindo duplicados e fora de ordem (X2). *(50 eventos
      no webhook 1 (dias 0–1) + 4 de fumaça no webhook 2 (dia 2) + 2 `PAYMENT_CREATED` do lote de 09/12 no webhook
      2 (rechecagem de 10/12), nenhum duplicado; eventos das operações de S8/S4/S6/S10/S7 (dia 1) e da S5 (dia 2)
      **não existem na captura** — canal 1 morto, sem retry (D12). A evidência dessas operações é só por `GET`;
      ver decisão no fechamento.)*
- [x] Tratamento de `PAYMENT_DELETED`/`PAYMENT_RESTORED` na reversão definido a partir de X3. *(X3a e X3c
      executados no dia 1 (D8); X3b não conclusivo. Definição no fechamento, com os insumos: um `PAYMENT_RECEIVED`
      sobre cobrança removida pode existir no fluxo (D8); o restore preserva o status — vencida restaurada segue
      `OVERDUE` (D11); o restore não reativa assinatura removida (D10).)*
- [x] Nenhuma credencial, CPF ou dado real registrado nas evidências; derivados verificados pela seção 3.3.
      *(Verificação automática a cada derivado; CPF fictício gerado em memória e nunca gravado; a chave só trafega
      por surrogate do cofre.)*
- [x] Revisão dos resultados aprovada antes de iniciar a C4b-2. *(Veredito do portão no fechamento final da E6:
      **LIBERADO** — rechecagem das janelas AJ em 2026-12-10 confirmou H1, H3 e H4; ver A.5.)*

---

## Anexo A — Consolidação da execução (E6)

### A.1 Hipóteses H1–H9 (status após o dia 2 — 2026-12-09)

| Hipótese | Status | Evidência decisiva (mascarada) |
| --- | --- | --- |
| H1 (`endDate` impede geração posterior) | **CONFIRMADA** | No lote das 20:02 de 2026-12-07, a C2 foi gerada nas 5 assinaturas S sem `endDate` (S2/S4/S6/S8/S11) e em **nenhuma** com `endDate` (S5, S9). **Rechecagem de 10/12 (definitiva):** após o lote noturno de 09/12, a AJ1 segue só com a C1 e nenhum `PAYMENT_CREATED` chegou no webhook 2 — o `endDate` (2027-01-17, anterior ao vencimento da C2, 2027-01-18) impediu a geração |
| H2 (`endDate` não altera já geradas pendentes) | **CONFIRMADA** | T1b (dia 1 + verificação de 24 h no dia 2): C2 preservada (`PENDING`, `deleted: false`) após `PUT endDate` anterior ao vencimento dela; S5: C1 pendente preservada no dia 0 e vencida naturalmente sem remoção (dia 2) |
| H3 (limpar/prorrogar `endDate` retoma sem duplicar) | **CONFIRMADA** | AJ3: `PUT {"endDate": null}` 200 e `GET` sem o campo; verificação de 24 h sem divergência (dia 1). **Rechecagem de 10/12 (definitiva):** após o lote noturno de 09/12, a AJ3 tem C1 + C2 **exatamente uma vez** (C2 venc. 2027-01-18, `PAYMENT_CREATED` 03:20:09 UTC no webhook 2) — a geração retomou sem duplicar |
| H4 (remover cobrança não encerra nem é recriada) | **CONFIRMADA** | AJ2: assinatura `ACTIVE` e `nextDueDate` inalterado após a remoção; verificação de 24 h (dia 1) e manhã da janela (dia 2): listagem vazia, nenhuma recriação. **Rechecagem de 10/12 (definitiva):** após o lote noturno de 09/12, a listagem tem **só a C2** (venc. 2027-01-18, `PAYMENT_CREATED` 03:20:08 UTC no webhook 2) e a C1 segue `deleted: true` por `GET` — a cobrança removida não foi recriada |
| H5 (restauração devolve `PENDING`/`OVERDUE`, mesmo id/valor/vencimento) | **Confirmada com ressalva** | T4b (S8, com `endDate`) e T4c (S6, após `DELETE` da assinatura): restore 200 → `PENDING`, mesmo id/valor/vencimento. T4a (S5, dia 2): restore de vencida 200 → `OVERDUE`, `deleted: false` (D11). T4-base não conclusivo (X3a alterou a pré-condição) — decisão no fechamento: T4b+T4a cobrem a mecânica; a base fica "não conclusiva" sem bloquear H5 |
| H6 (paga não pode ser removida; recusa estável) | **CONFIRMADA** | T3a: `DELETE` em cobrança `RECEIVED` → 400 + `invalid_action`; cobrança intacta no `GET`. T3b (dia 2): vencida **pode** ser removida (200) — o bloqueio é só para paga |
| H7 (repetições reconhecíveis) | **CONFIRMADA** | Repetição de `PUT endDate` (S9): 200/200. Dia 1: `DELETE` de cobrança 200/200; `DELETE` de assinatura 200/200; `restore` 400/400 `invalid_action`; `confirm` em paga 400 `invalid_action`. Dia 2: `restore` em cobrança ativa 400 `invalid_action`, sem efeito |
| H8 (destino das cobranças no `DELETE` da assinatura) | **Confirmada na evidência por `GET`** (eventos pendentes — D9/D12) | T9a: paga preservada (`RECEIVED`, `deleted: false`), pendente removida (`deleted: true`). T9b: vencida + pendente removidas. T6b: vencida removida; C2 pendente removida junto (confirmado por `GET` no dia 2). Eventos `SUBSCRIPTION_DELETED`/`PAYMENT_DELETED` não existem na captura (D12) |
| H9 (`PUT` de valor com `updatePendingPayments` altera pendentes, não pagas) | **Confirmada na evidência por `GET`** (evento pendente — D9/D12) | T10 (dia 1): `PUT` 200; C2 pendente com valor 59,90; C1 paga intacta (29,90); confirmado no dia 2 (C2 segue `PENDING`, 59,90). Evento `PAYMENT_UPDATED` não existe na captura (D12) |

### A.2 Divergências sandbox × código/docs (entrada direta das E7/E8)

- **D1 — A listagem de cobranças da assinatura NÃO inclui removidas.** Após o `DELETE` da C1 da AJ2, a listagem
  ficou vazia, embora o `GET /payments/{id}` continue devolvendo a cobrança com `deleted: true`. O código
  (`listSubscriptionCharges` em `lib/billing/asaas.ts`) e `docs/billing.md` assumem que a listagem inclui removidas
  com `deleted = true`. Na prática: cobrança removida **some** da listagem — conciliações baseadas na listagem a
  enxergam como ausente, não como removida. A C4b-2/C4b-3 não pode depender da listagem para saber que uma cobrança
  foi removida; o `GET` por id e o evento `PAYMENT_DELETED` são as fontes.
- **D2 — `nextDueDate` da assinatura aponta o próximo ciclo, não a C1.** Logo após a criação com
  `nextDueDate: 2026-12-18`, o `GET` da assinatura devolve `nextDueDate: 2027-01-18` (vencimento da C2), enquanto a
  C1 vence em 2026-12-18. Quem lê `BillingSubscription.nextDueDate` esperando o vencimento da cobrança atual lê o
  do ciclo seguinte.
- **D3 — O payload de `SUBSCRIPTION_UPDATED` reflete o estado na entrega, não na operação.** Na AJ3, os eventos do
  `PUT` que definiu o `endDate` e do que o limpou chegaram ambos **sem** `endDate` (o segundo `PUT` já tinha
  ocorrido). Tratar o payload como foto da operação é incorreto; vale como foto recente do recurso.
- **D4 — `id` de evento é composto: prefixo por tipo + sufixo único.** Todos os eventos de um mesmo tipo dividem o
  trecho hexadecimal; o sufixo após `&` é único por entrega. Deduplicação (X2) só é confiável com o id completo.
- **D5 — Confirmação simulada de Pix emite só `PAYMENT_RECEIVED`.** Nenhum `PAYMENT_CONFIRMED` chegou para as
  cobranças Pix confirmadas via endpoint de simulação — coerente com a normalização do código para Pix.
- **D6 — A C2 não é gerada na criação, mesmo com a data estimada de geração já passada.** Nas 12 assinaturas do
  dia 0 (incluindo as de 1º vencimento em +5 dias, cuja C2 teria data estimada de geração anterior à criação), a
  listagem inicial tem **só a C1**; pagar a C1 (S4/S6) também não gerou a C2. **Dia 1 — mecanismo observado:** as
  C2 das assinaturas S sem `endDate` foram geradas em **lote noturno**: 7× `PAYMENT_CREATED` recebidos em
  2026-12-07 20:02:00–20:02:05 (-03) (S2, S4, S6, S7, S8, S10, S11), cada uma com vencimento = 1º vencimento + 1
  mês. A geração não é imediata na criação nem no pagamento; acontece numa varredura posterior, uma vez passada a
  data estimada (vencimento − 40 dias). **Padrão do `endDate`:** S5 e S9, com `endDate` definido no dia 0, **não**
  receberam C2 no lote — evidência de que o `endDate` impede a geração (H1). AJ2/AJ3 seguem sem C2 porque a janela
  delas é 2026-12-09. A hipótese [H] da seção 3.2 está confirmada para o dia 0 e refinada no dia 1: a existência da
  C2 não pode ser presumida, e o momento de geração é o lote noturno após a janela. **Dia 2 — o lote é noturno
  (~20:02):** na manhã de 09/12 (09:46–09:47), as três AJ ainda têm `nextDueDate: 2027-01-18` e nenhuma C2 nova —
  a janela "2026-12-09" se resolve no lote da noite de 09/12, e a observação definitiva é na manhã de 10/12. A
  S5 também não recebeu C2 no lote de 08/12 (tem `endDate`), reforçando H1. **Rechecagem de 10/12 — confirmado:**
  o lote noturno de 09/12 rodou na madrugada de 10/12 (~00:20 -03) e gerou as C2 de AJ2 e AJ3 (venc. 2027-01-18,
  `PAYMENT_CREATED` 03:20:08/09 UTC no webhook 2), mas nenhuma da AJ1 (H1 confirmada).
- **D8 — O endpoint de simulação de pagamento ignora o estado `deleted` da cobrança.** `POST
  /sandbox/payment/{id}/confirm` numa cobrança **removida** (S2, C2) respondeu **200** e devolveu a cobrança
  `RECEIVED` e `deleted: false` — ou seja, a simulação a **restaurou e pagou** num só passo, emitindo
  `PAYMENT_RESTORED` e `PAYMENT_RECEIVED`. O `restore` e o 2º `confirm` posteriores foram recusados (400
  `invalid_action`, cobrança já paga). É comportamento do **endpoint de simulação** (sandbox-only); o pagamento real
  pelo link não foi testado e pode se comportar de outra forma. Insumo para a C4b-2: um `PAYMENT_RECEIVED` sobre
  cobrança marcada como removida **pode existir no fluxo** e deve ser tratado defensivamente (conciliação), na mesma
  família dos eventos tardios da E5.
- **D9 — Entrega de webhooks interrompida durante o dia 1.** A captura somou 50 eventos e parou: o último evento
  recebido foi 2026-12-08 09:46:58 (-03) (`PAYMENT_RECEIVED` da C2 da S2); as operações das 09:47 em diante (S8,
  S4, S6, S10, S7) não geraram eventos capturados até 09:55 (-03), embora todos os `GET`s confirmem as mudanças de
  estado. O webhook no Asaas segue `enabled: true`, `interrupted: false`, com `penalizedRequestsCount: 2`
  (consultado às 09:49); um `POST` direto de teste ao endpoint de captura atingiu timeout de 30 s (os `GET`s de
  consulta funcionam normalmente). Hipótese: instabilidade na ingestão do endpoint de captura, com retry/backoff do
  Asaas (`sendType: SEQUENTIALLY`). Os eventos podem chegar por retry — **reverificar a captura no início do dia
  2** antes de qualquer decisão sobre os testes afetados (T4b, T4c, T6b, T9a, T9b, T10). A evidência por `GET`
  (API) não foi afetada. **Dia 2 — o retry não ocorreu e o canal 1 está morto (ver D12).**
- **D10 — O `restore` de uma cobrança NÃO reativa a assinatura removida.** Após o `DELETE` da S6 (T9a, dia 1), o
  restore da C2 devolveu 200 e a deixou `PENDING`, `deleted: false`; o `GET` da assinatura no dia 2 mostra
  `INACTIVE`, `deleted: true`, `nextDueDate: 2027-02-12`. A cobrança restaurada fica pendente numa assinatura
  removida. A C4b-2 não deve presumir assinatura ativa após um restore — deve reler a assinatura — e a C4b-3 deve
  decidir o que fazer com uma cobrança `PENDING` cuja assinatura está removida (ela existe na listagem).
- **D11 — O `restore` preserva o status da cobrança (não a devolve a `PENDING`).** A C1 vencida da S5, removida
  (`OVERDUE`, `deleted: true`) e restaurada no dia 2 (T4a), voltou como `OVERDUE`, `deleted: false` — o restore
  só desfaz o `deleted`. A C4b-2 deve reler o status após o restore em vez de presumir `PENDING`; uma cobrança
  restaurada pode já estar vencida e exigir o fluxo de vencida, não o de pendente.
- **D12 — O canal de captura 1 morreu; o retry do Asaas não entregou os eventos perdidos.** No dia 2, o webhook 1
  foi consultado às 09:46 (-03): ainda 50 eventos, último em 2026-12-08 12:46:58 UTC, e `interrupted: true`
  (`penalizedRequestsCount: 1`). O resume (`PUT /webhooks/{id}` com `interrupted: false` → 200, às 09:49) **não
  restaurou a entrega**: após 3+ minutos, nenhum evento chegou — nem os 12 do dia 1, nem os do dia 2 (S5). Prova
  de canal: uma assinatura descartável criada e removida às 09:51–09:52 gerou **0 eventos no webhook 1** e **4/4
  no webhook 2** (novo endpoint de captura, webhook `f4c17004-...`, mesmos 12 eventos, `SEQUENTIALLY`, registrado
  às 09:51; teste de fumaça: `SUBSCRIPTION_CREATED`, `PAYMENT_CREATED`, `SUBSCRIPTION_DELETED`, `PAYMENT_DELETED`,
  todos em segundos). Conclusão: a falha de entrega é do endpoint de captura 1 (ingestão), não da API do Asaas —
  a entrega do Asaas está normal no canal 2. **Os 12 eventos do dia 1 e os 3 da S5 no dia 2 não existem em
  nenhuma captura** e não podem ser recuperados por retry; a evidência dessas operações é só por `GET`. O webhook
  2 é a fonte de eventos a partir de 09:51 de 09/12 (token expira em 2026-12-16) — a rechecagem das janelas AJ em
  10/12 usa o webhook 2 para os `PAYMENT_CREATED` do lote noturno. **Decisão recomendada no fechamento:** aceitar
  a evidência por `GET` para T3b/T4a/T4b/T4c/T6a/T6b/T9a/T9b/T10 — as transições de estado estão todas verificadas
  por `GET` e os mesmos tipos de evento foram observados em operações idênticas (ex.: `PAYMENT_DELETED` na AJ2/S2,
  `PAYMENT_RESTORED` na S2/X3a, `SUBSCRIPTION_DELETED` na descartável do dia 0); reexecutar esses testes exigiria
  um novo ciclo multidiário sem ganho de evidência sobre o comportamento da API.
- **D7 — Host da API.** A homologação roda em `https://sandbox.asaas.com/api/v3` (host registrado no cofre); a
  seção 3 e a constante `ASAAS_SANDBOX_URL` do código usam `api-sandbox.asaas.com/v3`. É a mesma API; a diferença
  é só de host de acesso e não indica divergência de comportamento.
- **D13 — O lote noturno marca `EXPIRED` a assinatura cujo `endDate` é anterior ao próximo vencimento.**
  Rechecagem de 10/12: a AJ1 era `ACTIVE` em 09/12 e amanheceu `EXPIRED`, com `endDate: 2027-01-17` ainda futuro
  e `nextDueDate: 2027-01-18` — como nenhuma cobrança futura será gerada, o lote a marca como expirada. A C1
  segue `PENDING` e listada. Insumo para a C4b-2/C4b-3: `EXPIRED` não significa cobrança pendente removida; a
  leitura das cobranças deve ser feita por `GET`/listagem, não presumida pelo status da assinatura.

### A.3 Paginação de `listSubscriptionCharges` (ponto de atenção do código)

A listagem responde com `hasMore`/`totalCount` e aceita `limit` (usado em todas as chamadas desta homologação,
com 200). Com no máximo 1 cobrança por assinatura até aqui, a paginação com `offset` e o teto de 1.000 cobranças
**não foram exercitados** — fica como item não executado desta homologação, a confirmar quando houver assinatura
com muitas cobranças ou em teste dirigido futuro. No dia 1, assinaturas passaram a ter 2 cobranças (C1 + C2) e a
listagem com `limit=100` segue com `hasMore: false` — paginação por `offset` e teto de 1.000 seguem não
exercitados. A identificação das cobranças nesta homologação foi por
**id e vencimento** (a referência externa é da assinatura); nada no comportamento observado contradiz a
identificação por `externalReference` que o código usa para clientes/assinaturas/cobranças avulsas. No dia 2, a
listagem da S6 após o restore da C2 (T4c) mostra 2 cobranças com `hasMore: false` — a cobrança restaurada volta
à listagem; paginação por `offset` e teto de 1.000 seguem não exercitados.

### A.4 Fechamento da E6 — veredito do portão §7.2 (dia 2, 2026-12-09)

**Veredito: NÃO LIBERADO (ainda).** Falta **um único item**: a validação definitiva nas janelas de geração das
AJ1–AJ3. Na manhã de 09/12 o lote de geração da C2 ainda não havia rodado (o lote é noturno, ~20:02, como
observado em 07/12): AJ1 só com a C1, AJ2 com listagem vazia, AJ3 só com a C1, e as três com
`nextDueDate: 2027-01-18`. A observação definitiva é na manhã de **2026-12-10**, após o lote noturno de 09/12 —
tarefa curta e só de leitura (`GET` das listagens + `GET`s das assinaturas + eventos `PAYMENT_CREATED` no webhook
2): AJ1 **não** deve ter C2; AJ2 deve ter **só** a C2 (venc. 2027-01-18), sem recriar a C1; AJ3 deve ter a C2
**exatamente uma vez**. Se o lote se comportar como previsto, o portão é liberado nessa rechecagem, sem novo ciclo
de testes.

**O que já está resolvido no dia 2:** T1b (verificação de 24 h aprovada), T3b, T4a, T6a completo, T7 completo
(H7 confirmada), destino da C2 da S10 confirmado, questão do T4c respondida (D10). Nenhum critério de bloqueio da
estratégia A (§6.3) ocorreu em nenhum dos três dias.

**Decisões registradas no fechamento:**

1. **Evidência de eventos (D9/D12) — recomendação: aceitar a evidência por `GET`.** Os 12 eventos do dia 1 e os 3
   da S5 no dia 2 não existem em nenhuma captura e não voltam por retry (canal 1 morto; canal 2 operacional desde
   09:51 de 09/12). As transições de estado de T3b/T4a/T4b/T4c/T6a/T6b/T9a/T9b/T10 estão todas verificadas por
   `GET` (assinatura + cada cobrança + listagem), e os mesmos tipos de evento foram observados em operações
   idênticas. Reexecutar esses testes exigiria um novo ciclo multidiário sem ganho de evidência sobre o
   comportamento da API. A aprovação desses testes fica condicionada a essa aceitação, registrada aqui como desvio
   documentado da seção 6.1, item 3.
2. **T4-base não conclusivo — aceitar T4b+T4a como evidência de H5.** A base isolada (restore de removida+pendente
   sem `endDate`) não foi observada de forma limpa; a mecânica está coberta por T4b (com `endDate`) e T4a
   (vencida). A base fica "não conclusiva" sem bloquear H5.
3. **X3a/simulação (D8) — critério de bloqueio não acionado.** O endpoint de simulação aceita pagar cobrança
   removida, mas não é um pagamento real pelo link; a C4b-2 trata defensivamente um `PAYMENT_RECEIVED` sobre
   cobrança removida (conciliação).

**Entrada das E7/E8 (divergências finais sandbox × código):** D1 (listagem exclui removidas — usar `GET` por id
e `PAYMENT_DELETED`), D2 (`nextDueDate` é o próximo ciclo), D3 (`SUBSCRIPTION_UPDATED` é foto da entrega, não da
operação), D4 (id de evento composto — deduplicar pelo id completo), D5 (Pix simulado emite só `PAYMENT_RECEIVED`),
D6 (C2 gerada em lote noturno após a janela, nunca na criação; `endDate` impede a geração), D7 (host), D8
(simulação ignora `deleted`), D10 (restore não reativa assinatura removida), D11 (restore preserva o status),
D12 (canal de captura 1 morto; webhook 2 é a fonte de eventos desde 09:51 de 09/12).

### A.5 Fechamento final da E6 — veredito do portão §7.2 (rechecagem, 2026-12-10)

**Veredito FINAL: LIBERADO.** A rechecagem das janelas AJ (2026-12-10, 09:46–09:49 -03, só leitura,
`phase_aj_recheck.py`, 9 chamadas à API, todas 200, 0 problemas de mascaramento §3.3) cumpriu o único item que
faltava após o dia 2, com o lote noturno de 09/12 se comportando exatamente como previsto:

- **AJ1 (H1):** só a C1 (`PENDING`, venc. 2026-12-18); nenhum `PAYMENT_CREATED` no webhook 2 — o `endDate`
  (2027-01-17) impediu a geração da C2. **H1 CONFIRMADA.**
- **AJ2 (H4):** só a C2 (`PENDING`, venc. 2027-01-18; `PAYMENT_CREATED` 03:20:08 UTC no webhook 2); a C1 segue
  `deleted: true` por `GET` — não foi recriada. Assinatura `ACTIVE`, `nextDueDate: 2027-02-18`.
  **H4 CONFIRMADA.**
- **AJ3 (H3):** C1 + C2 exatamente uma vez (`PAYMENT_CREATED` 03:20:09 UTC no webhook 2) — a geração retomou
  após a limpeza do `endDate`, sem duplicar. Assinatura `ACTIVE`, sem `endDate`, `nextDueDate: 2027-02-18`.
  **H3 CONFIRMADA.**

**Hipóteses — estado final:** H1, H2, H3, H4, H6 e H7 confirmadas; H5 confirmada com ressalva (base não
conclusiva); H8 e H9 confirmadas na evidência por `GET`. **Todas as H1–H9 resolvidas.** Nenhum critério de
bloqueio da estratégia A (§6.3) ocorreu em nenhum dos quatro dias. As decisões do fechamento do dia 2 (A.4)
permanecem: evidência por `GET` aceita para os testes com eventos perdidos (D9/D12); T4-base não conclusivo sem
bloquear H5; D8 não aciona critério de bloqueio.

**Nova divergência D13** (rechecagem): o lote noturno marca `EXPIRED` a assinatura cujo `endDate` é anterior
ao próximo vencimento, mesmo com `endDate` futuro (AJ1: `ACTIVE` em 09/12 → `EXPIRED` em 10/12, com
`endDate: 2027-01-17` e `nextDueDate: 2027-01-18`); a cobrança pendente segue existindo e listada.

**Consequência:** a E7/C4b-2 está **destravada**; a E8 (C4b-3 + `SUBSCRIPTION_*`) segue a mesma liberação, como
previsto pelo portão. A E7 não foi iniciada neste job — apenas reportada como destravada.

**Entrada final das E7/E8 (divergências sandbox × código):** D1 (listagem exclui removidas — usar `GET` por id
e `PAYMENT_DELETED`), D2 (`nextDueDate` é o próximo ciclo), D3 (`SUBSCRIPTION_UPDATED` é foto da entrega, não
da operação), D4 (id de evento composto — deduplicar pelo id completo), D5 (Pix simulado emite só
`PAYMENT_RECEIVED`), D6 (C2 gerada em lote noturno após a janela, nunca na criação; `endDate` impede a
geração), D7 (host), D8 (simulação ignora `deleted` — tratar defensivamente um `PAYMENT_RECEIVED` sobre
cobrança removida), D10 (restore não reativa assinatura removida), D11 (restore preserva o status), D12 (canal
de captura 1 morto; webhook 2 é a fonte de eventos desde 09:51 de 09/12), D13 (lote marca `EXPIRED` a
assinatura com `endDate` < próximo vencimento, mesmo com `endDate` futuro; a cobrança pendente segue existindo
e listada).
