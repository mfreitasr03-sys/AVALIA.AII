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

#### T1b — `endDate` diante de cobrança futura já gerada (H2) — S11

- **Pré-condições:** S11 ativa; **C2 pendente confirmada** na listagem imediatamente antes do `PUT` (seção 3.2). Sem a
  C2, T1b fica **"Bloqueado — C2 ausente"**, sem substituições.
- **Chamada:** `PUT /subscriptions/{id}` com `{"endDate": "<dia anterior ao vencimento da C2>"}`.
- **Observar:** estado posterior da C2 (mantida, alterada ou removida) e da C1; `endDate` e `status` no `GET`;
  `SUBSCRIPTION_UPDATED` e eventual `PAYMENT_DELETED`/`PAYMENT_UPDATED`; verificação de 24 h sem alteração adicional.
- **Evidência:** listagem imediatamente antes; resposta do `PUT`; `GET` da assinatura e de cada cobrança logo após e
  após 24 h; eventos.
- **Risco:** se remover ou alterar a C2 silenciosamente, o histórico de operações diverge. Hipótese: H2.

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

#### T6b — `DELETE` da assinatura com a vencida existente — S10 (itens 5, 6)

- **Pré-condições:** S10 com 1º vencimento hoje; no dia 1, C1 vencida, **nunca removida nem restaurada** (sem `endDate`). A C2 não é
  necessária; registrar se existe (o destino observado vale para o conjunto registrado).
- **Chamada:** `DELETE /subscriptions/{id}`.
- **Observar:** destino da C1; status da assinatura; `SUBSCRIPTION_DELETED` e `PAYMENT_DELETED`.
- **Evidência:** resposta; `GET` da assinatura e da C1; listagem; eventos.

- **Risco (T6):** perder cobrança vencida legítima ou mantê-la pagável após o cancelamento. Hipóteses: H2, H5, H8.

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

- **Subtestes:** **T9a** (S6: C1 paga + C2 pendente) e **T9b** (S7: C1 vencida + C2 pendente). **T9 só é aprovado se
  T9a e T9b forem aprovados.** Ambos dependem da C2 (seção 3.2); sem ela, ficam bloqueados.
- **Pré-condições:** conforme a seção 3.1 para cada subteste.
- **Chamada:** `DELETE /subscriptions/{id}`.
- **Observar:** destino de cada cobrança; status final da assinatura; `SUBSCRIPTION_DELETED` e `PAYMENT_DELETED`;
  listagem após a remoção.
- **Evidência:** resposta; `GET`s de cada cobrança; listagem; eventos.
- **Risco:** documentação divergente sobre o destino das cobranças existentes. Hipótese: H8.

### T10 — `PUT` de valor com `updatePendingPayments` (dependência da C4b-1)

- **Assinatura:** S4 (seção 3.1).
- **Pré-condições:** C1 paga (simulação) e C2 pendente confirmada imediatamente antes do `PUT` (seção 3.2).
- **Chamada:** `PUT /subscriptions/{id}` com `{"value": 59.90, "updatePendingPayments": true}`.
- **Observar:** C2 (pendente) com o novo valor; C1 paga intacta; `PAYMENT_UPDATED`.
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

- [ ] Chave do sandbox só em variável de ambiente na máquina do operador; nunca em arquivo versionado ou mensagem.
- [ ] Endpoint de captura recebendo eventos do sandbox (`PAYMENT_CREATED` da assinatura descartável confirmado).
- [ ] Simulação de pagamento testada em cobrança descartável.
- [ ] Filtro de lista positiva (seção 3.3) pronto e testado em um evento e uma resposta de exemplo, com a verificação
      automática passando.
- [ ] Pasta de evidências fora do repositório, com originais e derivados separados; só derivados compartilhados.
- [ ] AJ1–AJ3, S2 e S4–S11 criadas conforme a seção 3.1, com o `GET` inicial registrado.
- [ ] Verificação da C2 registrada no dia 0 para todas as assinaturas (seção 3.2); AJ1–AJ3 **sem** C2.
- [ ] Data prevista da janela calculada para AJ1–AJ3; operações iniciais A e B da AJ3 planejadas antes dela.
- [ ] S10 sem nenhuma operação além da criação e dos `GET`s até o T6b.
- [ ] S5 criada com 1º vencimento amanhã; `PUT endDate` (hoje) aplicado no dia 0 com a C1 pendente e o estado da C1
      registrado por `GET`; passos 4–6 agendados para depois do vencimento.
- [ ] Agenda do dia 1 e dos dias de janela definida com o operador.

### 7.2 Autorização da implementação da C4b-2

- [ ] Autorização explícita para executar as chamadas no sandbox registrada.
- [ ] T1–T10 executados (incluindo T1a/T1b, T3a/T3b, T4 e variações, T6a/T6b, T9a/T9b), com o formulário preenchido
      e evidências anexadas; bloqueios por C2 registrados com evidência e sem alternativa não autorizada.
- [ ] X1–X3 executados e preenchidos.
- [ ] Verificação inicial de 24 h concluída (T1a, T1b, T2, T5).
- [ ] Validação definitiva na janela de geração concluída para T1a, T2 e T5 na mesma AJ da operação inicial, com data
      prevista e data observada registradas e evidência de `GET` da listagem e eventos (aprovação "definitiva").
- [ ] Janelas de AJ1–AJ3 confirmadas pelas evidências antes e depois da data prevista.
- [ ] T1, T6 e T9 aprovados somente com todos os subtestes aprovados; T3b, T4a, T6a e T6b aprovados individualmente.
- [ ] Hipóteses H1–H9 marcadas como confirmadas ou refutadas.
- [ ] Nenhum critério de bloqueio da estratégia A (6.3) ocorrido — ou nova decisão registrada.
- [ ] Formato das recusas e das repetições (T3, T7) documentado para a classificação no código.
- [ ] Tabela operação → eventos (T8) consolidada, incluindo duplicados e fora de ordem (X2).
- [ ] Tratamento de `PAYMENT_DELETED`/`PAYMENT_RESTORED` na reversão definido a partir de X3.
- [ ] Nenhuma credencial, CPF ou dado real registrado nas evidências; derivados verificados pela seção 3.3.
- [ ] Revisão dos resultados aprovada antes de iniciar a C4b-2.
