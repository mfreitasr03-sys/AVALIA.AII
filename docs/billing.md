# Cobrança — `lib/billing`

Camada de pagamento independente do provedor. As regras de negócio (concessão de créditos, assinatura,
webhooks) usam só o contrato de `lib/billing/types.ts`; a implementação atual é o Asaas (`lib/billing/asaas.ts`).

## Configuração

| Variável | Obrigatória | Padrão |
| --- | --- | --- |
| `ASAAS_API_KEY` | sim | — (sem ela, `getBillingProvider()` lança `MissingConfigError` antes de qualquer requisição) |
| `ASAAS_BASE_URL` | não | `https://api-sandbox.asaas.com/v3` (produção: `https://api.asaas.com/v3`) |
| `ASAAS_USER_AGENT` | não | `Anota.Ai/1.0` (o Asaas exige User-Agent em contas criadas a partir de 13/06/2024) |

Chave de sandbox (`$aact_hmlg_`) com URL de produção, ou o contrário, é recusada na criação do cliente.
A chave vai só no cabeçalho `access_token` e nunca aparece em erros ou logs.

## Contrato (`BillingProvider`)

Valores em centavos; datas `YYYY-MM-DD`; retornos normalizados, sem dados pessoais
(cliente devolve só `id`, `externalReference`, `deleted`).

| Método | Asaas |
| --- | --- |
| `createCustomer`, `getCustomer`, `findCustomerByExternalReference` | `POST /customers`, `GET /customers/{id}`, `GET /customers?externalReference=` |
| `createSubscription`, `getSubscription`, `findSubscriptionByExternalReference` | `POST /subscriptions` (ciclo `MONTHLY`), `GET /subscriptions/{id}`, `GET /subscriptions?externalReference=` |
| `updateSubscription` (valor, descrição, `updatePendingCharges`) | `PUT /subscriptions/{id}` (`updatePendingPayments`) |
| `cancelSubscription` | `DELETE /subscriptions/{id}` |
| `createCharge`, `getCharge`, `findChargeByExternalReference` | `POST /payments`, `GET /payments/{id}`, `GET /payments?externalReference=` |

### Ressalvas da documentação do Asaas (pré-requisitos da etapa C4)

- **`updateSubscription` (alteração de valor):** o campo `value` **não aparece na especificação formal do corpo**
  do `PUT /subscriptions/{id}` (só na resposta), embora o texto da documentação mencione a alteração de valor.
  Em assinatura com **cartão de crédito**, alterar o valor (ou o vencimento) **exige tokenização habilitada**;
  sem ela, o Asaas recusa (`rejected`) e nada muda. `updatePendingPayments: false` (padrão) aplica a mudança só
  às próximas cobranças. **A alteração de valor precisa ser validada no sandbox antes da etapa C4**
  (upgrade/downgrade).
- **`cancelSubscription`:** o `DELETE /subscriptions/{id}` encerra a recorrência **imediatamente**. A documentação
  do Asaas **diverge** sobre as cobranças pendentes e vencidas: a referência do endpoint diz que são removidas
  junto; o FAQ diz que as já existentes continuam seguindo seu fluxo. Nenhum dos dois comportamentos deve ser
  presumido. O **cancelamento no fim do ciclo** será implementado pela aplicação na etapa C4, executando o
  `DELETE` somente no momento adequado (fim do período pago).

`BillingCharge.checkoutUrl` é a página de pagamento hospedada pelo Asaas (`invoiceUrl`): dados de cartão
não passam pelo servidor do Anota.Ai.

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
