# Avalia.AI — Especificação Funcional do MVP

> Fonte de verdade do produto. Versão 1.0 — dezembro de 2026.
> Toda regra de negócio tem um código `RN-xx`; o código e os testes devem citá-lo.

## 1. Visão geral

O Avalia.AI envia, pelo WhatsApp do próprio estabelecimento, um pedido de avaliação no Google para cada cliente atendido, X horas após o atendimento (padrão 2h), e mostra no painel quantas mensagens saíram, quantos clicaram e quantas avaliações novas apareceram.

- **Planos:** Essencial R$ 29,90/mês (20 mensagens por ciclo) ou Profissional R$ 59,90/mês (50 mensagens por ciclo), com pacotes adicionais; trial de 7 dias e 10 mensagens, sem cartão. Detalhes em §4.3.
- **Persona:** dono(a) de salão, barbearia, clínica de estética ou consultório odontológico, 1 a 3 unidades, 30–50 anos, não técnico, vive no WhatsApp, faturamento de R$ 15k–80k/mês, com perfil no Google (ou querendo ter).
- **Promessa:** "Seu cliente recebe o pedido de avaliação sozinho, depois do atendimento. Sem você fazer nada."

### 1.1 Escopo

| Entra no MVP | Fica para a v2 |
| --- | --- |
| Cadastro do estabelecimento + link do Google | Integração com Trinks, Booksy, Avec etc. |
| Conexão do WhatsApp do negócio por QR code (Z-API) | Multi-unidade e multiusuário |
| Cadastro de atendimentos manual e por CSV | Relatórios avançados, NPS, sentimento |
| 3 templates prontos + edição com variáveis | App nativo (MVP é PWA) |
| Agendamento automático do envio | Resposta automática a avaliações |
| Rastreio de clique por link curto | Instagram e Facebook |
| Painel: enviadas, cliques, avaliações novas | API oficial da Meta (migração planejada) |
| Assinatura recorrente com trial de 7 dias | Lembrete de reenvio |

### 1.2 Decisões de produto

1. **O envio sai do número do próprio negócio**, conectado por QR code (uma instância Z-API por cliente). O cliente final reconhece o remetente e o risco de bloqueio fica isolado por número.
2. **Todo cliente atendido recebe o pedido, sem filtro de satisfação.** A política do Google proíbe *review gating* (pedir só para quem está satisfeito) e avaliações em troca de brindes ou descontos. O produto não oferece nenhum dos dois, e a copy de marketing não deve sugerir isso.
3. **"Avaliou ✓" é uma estimativa por cliente.** A Places API devolve o total de avaliações do perfil, não quem avaliou. O painel mostra o ganho real no período (delta diário) e permite ao dono marcar manualmente "avaliou" em um atendimento.

## 2. Jornada e telas

O caminho crítico é: cadastro → onboarding de 4 passos → primeiro envio de teste no WhatsApp do próprio dono em menos de 10 minutos. Esse primeiro envio é o **evento de ativação**.

### 2.1 Jornada do primeiro acesso

1. Dono cria conta (e-mail + senha). O trigger de signup cria o negócio ("Meu negócio") e o trial de 7 dias, sem cartão.
2. **Passo 1 — Seu negócio:** nome, tipo (salão, barbearia ou clínica) e telefone. O tipo define o template sugerido.
3. **Passo 2 — Seu Google:** cola o link do perfil no Google. Se o link trouxer o `place_id`, o sistema gera o link direto de avaliação.
4. **Passo 3 — Sua mensagem:** texto pré-preenchido com o template do tipo, editável, com prévia.
5. **Passo 4 — Seu WhatsApp:** informa o ID da instância e o token da Z-API, ou escolhe "Configurar depois".
6. Onboarding concluído: grava `onboarding_completed_at` e abre o painel. (Envio de teste e ativação — RN-04 — entram junto com o disparo Z-API.)
7. Painel abre com o checklist "Pronto para rodar" e o atalho "Registrar atendimento".
8. No dia a dia: dono registra atendimentos (manual ou CSV no fim do dia). Envios saem sozinhos.
9. Dia 5 e dia 7 do trial: aviso no painel e por e-mail para assinar. Sem assinatura, envios pausam; dados ficam guardados.

### 2.2 Mapa de telas

| Código | Tela | Rota | Acesso |
| --- | --- | --- | --- |
| T01 | Login / Cadastro | `/login`, `/cadastro` | Público |
| T02 | Onboarding (4 passos) | `/onboarding` | Logado, onboarding pendente |
| T03 | Painel | `/dashboard` | Logado |
| T04 | Clientes e atendimentos (lista, novo, importar CSV) | `/clientes` | Logado |
| T05 | Mensagem (template, espera e horário) | `/configuracoes` (seção Mensagem e horário) | Logado |
| T06 | Configurações (negócio, Google, WhatsApp, conta) | `/configuracoes` | Logado |
| T07 | Planos e assinatura | `/planos` | Logado |
| T08 | Redirecionamento do link de avaliação | `/r/[token]` | Público |
| T09 | Descadastro do cliente final | Resposta SAIR no WhatsApp | Cliente final |

Navegação no celular: barra inferior com Painel, Clientes, botão central "+" (novo atendimento), Mensagem e Mais (Configurações, Planos, Sair).

## 3. Especificação por tela

### T01 — Login / Cadastro

| Campo | Tipo | Obrigatório | Validação |
| --- | --- | --- | --- |
| Nome | texto | sim | 2–80 caracteres |
| E-mail | e-mail | sim | formato válido, único |
| Senha | senha | sim | mínimo 8 caracteres |
| WhatsApp do dono | telefone | sim | DDD + número, normalizado para E.164 |
| Aceite dos Termos e da Política de Privacidade | checkbox | sim | grava data/hora e versão dos termos |

- Alternativa: "Entrar com Google" (Supabase Auth). Nesse caso o WhatsApp do dono é pedido no passo 1 do onboarding.
- Esqueci a senha: link mágico por e-mail.
- **RN-01:** criar conta cria `businesses` + `subscriptions` com status `trialing` e `trial_ends_at` = agora + 7 dias.

### T02 — Onboarding (`/onboarding`)

Barra de progresso de 4 passos. Cada passo grava ao avançar (`businesses.onboarding_step` = último passo concluído), então o dono pode sair e voltar no mesmo ponto. `?passo=N` reabre um passo já liberado; nunca deixa abrir ou salvar um passo cujos anteriores não foram concluídos (checado na tela e na server action). Todas as gravações em `businesses` são **UPDATE**: o negócio já existe desde o signup e o usuário não tem permissão de INSERT na tabela.

Regras de acesso: sem sessão → `/login?next=...`; onboarding pendente → qualquer acesso ao painel volta para `/onboarding`; onboarding concluído → `/onboarding` leva ao `/dashboard`.

**Passo 1 — Seu negócio** (obrigatório)

| Campo | Tipo | Obrigatório | Validação |
| --- | --- | --- | --- |
| Nome do negócio | texto | sim | 2–60 caracteres; vira `{nome_negocio}`. "Meu negócio" (padrão do signup) não aparece pré-preenchido |
| Tipo | rádio | sim | `salao` (Salão de beleza), `barbearia` (Barbearia), `estetica` (Clínica — estética ou odontologia) |
| Telefone do negócio | telefone | sim | DDD + número, normalizado para E.164 |

**Passo 2 — Seu Google** (obrigatório)

- Campo "Link do seu perfil no Google", com instrução de onde copiar (Compartilhar no Maps ou Pedir avaliações no Perfil da Empresa).
- Aceita só `https` em `google.com`, `google.com.br` (e subdomínios), `g.page`, `maps.app.goo.gl`, `goo.gl` e `g.co`.
- Com `placeid` no link: grava `google_place_id` e `review_url` = `https://search.google.com/local/writereview?placeid={place_id}`. Sem ele: grava o link como veio em `review_url` (RN-02).
- **RN-02:** sem `place_id`, "Avaliações novas" no painel funciona só por marcação manual, com aviso explicando o motivo.
- Próximo incremento: busca do perfil pela Places API, botão "Testar link" e primeiro `review_snapshot`.

**Passo 3 — Sua mensagem** (obrigatório)

- Textarea pré-preenchida com o template próprio do negócio, se existir, ou com o preset global do tipo escolhido no passo 1 (ver `templates-whatsapp.md`).
- Validação: contém `{link_avaliacao}`, de 20 a 600 caracteres. Contador de caracteres ao vivo.
- Prévia em balão de WhatsApp com "Ana", o nome real do negócio, link de exemplo e o rodapé de descadastro.
- Grava uma cópia em `templates` com `business_id` do negócio e `is_active = true` (atualiza a existente ao refazer o passo).

**Passo 4 — Seu WhatsApp** (opcional)

- "Conectar e concluir": ID da instância e token da Z-API (letras, números, `_` e `-`; 8–64 e 8–255 caracteres). Grava via função `connect_whatsapp`: o token vai para o Supabase Vault e `whatsapp_connections` fica com `status = 'pending_qr'` até a verificação da conexão.
- "Configurar depois": conclui o onboarding sem WhatsApp. Aviso: sem WhatsApp conectado, nenhuma mensagem é enviada.
- **RN-03:** sem WhatsApp conectado, mensagens vencidas ficam `waiting_connection` e o dono recebe alerta por e-mail.
- Os dois botões gravam `onboarding_step = 4` e `onboarding_completed_at` e levam ao `/dashboard`.
- Próximo incremento: conexão por QR code via conta integradora, status ao vivo, envio de teste e **RN-04** (o primeiro envio de teste bem-sucedido grava `businesses.activated_at`).

### T03 — Painel

- Filtro de período: 7 dias, 30 dias (padrão), mês atual.
- 4 indicadores: **Mensagens enviadas** (com uso do limite: "132 de 500 no mês"), **Cliques no link** (+ taxa de clique), **Avaliações novas no Google**, **Nota atual**.
- Lista "Últimos atendimentos" com 3 marcadores por linha: Enviado ✓ / Clicou ✓ / Avaliou ✓. "Avaliou" fica cinza com tooltip "Marque se o cliente avaliou" e pode ser clicado pelo dono.
- Alertas no topo, por prioridade: WhatsApp desconectado; trial acabando ou pagamento recusado; limite mensal perto do fim (≥ 90%); link do Google ausente.
- Estado vazio: "Registre seu primeiro atendimento" + botão.
- **RN-05:** os números do painel ignoram envios de teste.

### T04 — Clientes e atendimentos

**Lista:** busca por nome ou telefone; filtro por status do envio (Agendado, Enviado, Falhou, Cancelado, Ignorado). Colunas: cliente, WhatsApp mascarado (`(21) 9••••-7879`), data/hora do atendimento, envio previsto/realizado, status, clicou, avaliou.

**Novo atendimento (modal):**

| Campo | Tipo | Obrigatório | Validação |
| --- | --- | --- | --- |
| Nome do cliente | texto | sim | 2–60 caracteres; `{nome_cliente}` usa só o primeiro nome |
| WhatsApp | telefone | sim | DDD + número móvel; normaliza para E.164 |
| Data e hora do atendimento | data/hora | sim | padrão = agora; até 1h no futuro e até 7 dias no passado |
| "O cliente autorizou receber mensagens deste estabelecimento pelo WhatsApp" | checkbox | sim, para agendar | grava `consent_at` e `consent_source = 'manual'` |

- Ao salvar: cria ou reaproveita `customers` (pelo telefone) + `appointments` + `messages` agendada. Toast: "Envio agendado para 16:40".
- Cliente já existente com consentimento: o checkbox vem marcado e travado.
- **RN-17:** sem consentimento registrado, o atendimento é salvo mas a mensagem fica `skipped_no_consent`.
- Ações por linha: Cancelar envio (enquanto `scheduled`), Reenviar (se `failed`), Marcar avaliou, Excluir dados do cliente (RN-12).

**Importar CSV:**

- Modelo para download: `nome,whatsapp,data_atendimento,hora_atendimento`. Aceita separador `,` ou `;`, datas `DD/MM/AAAA` ou `AAAA-MM-DD`, hora opcional.
- Limite: 500 linhas e 1 MB por arquivo.
- Pré-visualização: linhas válidas, linhas com erro (motivo por linha) e duplicadas. O dono confirma antes de agendar.
- Declaração obrigatória na confirmação: "Declaro que todos os clientes desta lista autorizaram receber mensagens deste estabelecimento pelo WhatsApp." Grava `consent_at` = momento da confirmação e `consent_source = 'csv_declaration'`.
- **RN-06:** linha sem hora usa o horário padrão do negócio (18:00).
- **RN-07:** atendimento com mais de 72h no momento da importação entra como `skipped_stale` (pedido muito atrasado parece spam).

### T05 — Mensagem

- Editor do template com botões para inserir `{nome_cliente}`, `{nome_negocio}` e `{link_avaliacao}`.
- Validação: precisa conter `{link_avaliacao}`; máximo de 600 caracteres; emojis permitidos.
- Rodapé fixo, não editável, adicionado a toda mensagem: "Para não receber mais mensagens, responda SAIR."
- Prévia ao vivo.
- Configurações de envio: tempo de espera (1h–48h) e janela de envio (padrão 9h–20h, seg–sáb).
- "Restaurar template padrão".

### T06 — Configurações

- **Negócio:** nome, segmento, cidade, telefone.
- **Google:** perfil vinculado, link de avaliação, "Trocar perfil", "Testar link".
- **WhatsApp:** número conectado, status, "Reconectar" (novo QR), "Desconectar".
- **Conta:** e-mail, senha, WhatsApp do dono (recebe alertas), excluir conta (apaga todos os dados em até 30 dias).

### T07 — Planos e assinatura

- Status: Em teste (faltam N dias), Ativa, Pagamento pendente, Expirada, Cancelada.
- Planos: Essencial e Profissional (§4.3), saldo de créditos e compra de pacote. "Assinar" abre o checkout do provedor de pagamento.
- Assinante: link para o portal do Stripe (trocar cartão, ver faturas, cancelar).

### T08 — Redirecionamento (`/r/[token]`)

- Sem tela visível: registra o clique (RN-10) e redireciona com HTTP 302 para o `review_url` do negócio em menos de 300 ms.
- Token inválido: página simples "Link expirado".

### T09 — Descadastro (resposta SAIR no WhatsApp)

- O cliente final responde "SAIR", "PARAR" ou "STOP" (sem diferenciar maiúsculas e acentos) à mensagem do negócio.
- Cria `opt_outs` para aquele telefone naquele negócio e cancela envios agendados (RN-12).
- Não há página nem link de descadastro: por decisão de produto (E10), o opt-out é só pela resposta no WhatsApp — a rota `/sair/[token]` não será construída.

## 4. Regras de negócio transversais

### 4.1 Agendamento e envio

- **RN-08 — Horário do envio:** `scheduled_for` = `served_at` + `delay_minutes` (60–2880, padrão 120). Fora da janela permitida (padrão 9h–20h, seg–sáb, `America/Sao_Paulo`), vai para a próxima abertura da janela.
- **RN-09 — Antiduplicidade:** o mesmo telefone recebe no máximo 1 pedido por negócio a cada 30 dias. Um segundo atendimento no prazo é registrado, mas a mensagem fica `skipped_duplicate`. Envio incerto (`send_uncertain`) conta como possivelmente enviado.
- **RN-11 — Ritmo anti-bloqueio:** o worker roda a cada 1 minuto e envia no máximo 1 mensagem por negócio por execução (intervalo ≥ 20 s por número garantido pela própria cadência), e no máximo 150 por dia por número. Excedentes passam para a próxima abertura da janela.
- **RN-18 — Limite mensal:** no máximo 500 mensagens enviadas (`sent`) por negócio por mês-calendário, sem contar testes. Ao atingir o limite, novas mensagens ficam `skipped_quota` e o painel mostra alerta. Aos 90% o dono recebe aviso por e-mail.
- **RN-13 — Falhas:** erro de envio gera até 3 novas tentativas (após 5 min, 30 min e 2h). Depois, `failed` com o motivo e alerta no painel. Número sem WhatsApp vai direto para `failed`. Só há nova tentativa quando a Z-API **recusou** o envio (resposta 4xx). Resultado **incerto** (falha de rede, timeout, 5xx ou resposta ilegível) pode ter entregado a mensagem: vira `send_uncertain`, sem reenvio automático. O reenvio exige ação explícita do dono ("Reenviar mesmo assim" + confirmação do risco de duplicidade), garantida no banco (`claim_message` com `p_confirm_uncertain`). Mensagem presa em `sending` há mais de 10 min também vira `send_uncertain`.
- **RN-14 — WhatsApp desconectado:** o worker para de enviar daquele negócio; mensagens vencidas ficam `waiting_connection` e são reavaliadas a cada 15 min; o painel mostra o alerta (e-mail ao dono e lembrete de 24h: próximo incremento). Ao reconectar, a fila retoma respeitando RN-11; mensagens com mais de 72h de atraso em relação a atendimento + espera viram `skipped_stale`. Token recusado pela Z-API no envio leva a conexão para `error` sem gastar tentativa da mensagem.
- **Montagem da mensagem:** no momento do envio, o worker lê o template ativo e substitui `{nome_cliente}` (primeiro nome, capitalizado), `{nome_negocio}` e `{link_avaliacao}` (= `{SHORT_LINK_BASE}/r/{token}`, token aleatório de 8 caracteres por mensagem), e acrescenta o rodapé de descadastro. **O texto montado não é salvo** (LGPD); fica registrado apenas o `template_id`.

### 4.2 Rastreio e métricas

- **RN-10 — Clique:** cada acesso a `/r/[token]` grava um `click_events` (data/hora, user-agent, hash do IP). O primeiro clique preenche `messages.first_clicked_at`. Pré-visualizadores de link (bots do WhatsApp/Facebook) são detectados pelo user-agent e não contam.
- **RN-15 — Contagem de avaliações:** job diário (6h) consulta a Places API e grava `review_snapshots` (total e nota). "Avaliações novas" no período = snapshot mais recente − snapshot do início do período. A marcação manual "avaliou" fica em `messages.reviewed_marked_at` e aparece à parte, sem somar ao delta.

### 4.3 Trial e cobrança

- **RN-19 — Planos e créditos** (consumo implementado; cobrança e concessão por pagamento nos próximos incrementos):

  | Plano | Preço | Créditos por ciclo | Pacote adicional |
  | --- | --- | --- | --- |
  | Essencial | R$ 29,90/mês | 20 | 5 mensagens por R$ 8,00 |
  | Profissional | R$ 59,90/mês | 50 | 10 mensagens por R$ 10,00 |
  | Trial | grátis, 7 dias | 10 | — |

  - 1 crédito = 1 mensagem enviada. A cota acompanha o ciclo da assinatura e **não acumula** para o ciclo seguinte.
  - Pacotes vencem **30 dias após a compra**.
  - Upgrade, cobrança ou compra só com autorização do cliente. Quando os pacotes recorrentes tornarem o plano atual mais caro que o superior, o painel recomenda o upgrade (sem fazer nada sozinho).
  - Os planos antigos (Mensal R$ 29,90 e Anual R$ 250,00) saem de venda; assinaturas existentes com esses planos ficam preservadas no histórico.
  - Consumo: 1 crédito reservado de forma atômica imediatamente antes do envio, só com assinatura elegível (trial dentro do prazo, ativa ou em atraso) e concessão vigente. Ordem: cota do trial/ciclo antes dos pacotes; entre pacotes, o que vence antes. Sem crédito, a mensagem fica `paused_quota` e é reavaliada a cada 15 min. Mensagem de teste não consome.
  - Devolução: só quando a Z-API recusou o envio. Resultado incerto mantém o crédito consumido, e o reenvio confirmado da mesma mensagem não cobra de novo. Crédito nunca volta para concessão revogada, expirada ou vencida.
  - A RN-18 (500/mês) continua como proteção contra abuso.
  - Cada concessão de créditos tem origem (trial, ciclo, pacote, ajuste), validade e, quando paga, o pagamento que a gerou; cada consumo, estorno e expiração fica num livro só de inclusão. Um pagamento gera no máximo uma concessão.

- **RN-16 — Ciclo da assinatura:** `trialing` (7 dias) → `active` ao pagar → `past_due` quando a cobrança vence, com tolerância de 7 dias a partir do vencimento (sem cota nova) → `canceled`. `expired` quando o trial acaba sem pagamento.
- Envios funcionam em `trialing` (até o fim do trial), `active` e `past_due` (só dentro da tolerância, com o saldo que já existe). Em `expired` e `canceled`, novas mensagens ficam `paused_billing` e o painel fica em modo leitura.
- Ao assinar, mensagens `paused_billing` com menos de 72h voltam para a fila; as mais antigas viram `skipped_stale`.
- Os eventos de pagamento do provedor (Asaas), aplicados por `apply_payment_event`, são a única fonte de verdade do status da assinatura.

### 4.4 LGPD

- **RN-17 — Consentimento:** só dispara para cliente com `consent_at` preenchido. Origem registrada: `manual` (checkbox), `csv_declaration` (declaração na importação) ou `test` (o próprio dono).
- **RN-12 — Descadastro e exclusão:** resposta "SAIR", "PARAR" ou "STOP" (sem diferenciar maiúsculas e acentos) no WhatsApp cria `opt_outs` para o telefone naquele negócio; envios futuros ficam `skipped_opt_out`. "Excluir dados do cliente" apaga nome e telefone do cliente e todos os atendimentos e mensagens ligados a ele; o telefone continua em `opt_outs` se já estava lá.
- O negócio é o **controlador** dos dados dos clientes dele; o Avalia.AI é o **operador**. Os Termos de Uso trazem a cláusula de tratamento de dados.
- Dados do cliente final: só nome, WhatsApp, data do atendimento e consentimento. Nada de CPF, e-mail ou dados de saúde.
- Conteúdo das mensagens não é armazenado; só status, datas e template usado.
- IP de clique só como hash; `click_events` com mais de 90 dias são apagados.

## 5. Estados da mensagem

| Status | Significado | Próximos estados |
| --- | --- | --- |
| `scheduled` | Aguardando o horário | `sending`, `waiting_connection`, `paused_billing`, `canceled`, `skipped_*` |
| `waiting_connection` | WhatsApp do negócio desconectado (RN-14) | `scheduled`, `skipped_stale` |
| `paused_billing` | Trial vencido ou assinatura cancelada (RN-16) | `scheduled`, `skipped_stale` |
| `send_uncertain` | Envio pode ter sido aceito pela Z-API (resposta perdida ou envio interrompido); conta como enviado para a RN-09 | `sending` só com confirmação explícita do dono |
| `paused_quota` | Sem créditos utilizáveis (RN-19) | `sending` quando houver crédito, `skipped_stale` |
| `sending` | Enviando para a Z-API | `sent`, `scheduled` (nova tentativa), `failed` |
| `sent` | Aceita pela Z-API | final (entrega e leitura viram `delivered_at` e `read_at`) |
| `failed` | Falhou após 3 tentativas ou número inválido | `scheduled` (reenvio manual) |
| `canceled` | Cancelada pelo dono | final |
| `skipped_duplicate` | RN-09 | final |
| `skipped_opt_out` | RN-12 | final |
| `skipped_stale` | Mais de 72h de atraso (RN-07, RN-14) | final |
| `skipped_no_consent` | Sem consentimento (RN-17) | `scheduled` se o consentimento for registrado em até 72h |
| `skipped_quota` | Limite mensal atingido (RN-18) | final |

Antes de enviar, o worker checa nesta ordem (`lib/sending/decide.ts`): consentimento → opt-out → duplicidade → atraso > 72h (exceto disparo manual) → assinatura (inclui trial vencido) → créditos (RN-19) → limite mensal → conexão do WhatsApp → link do Google e template → janela de envio → limite diário.

Reserva: `claim_due_messages` pega até 50 mensagens vencidas, no máximo 1 por negócio, com `FOR UPDATE SKIP LOCKED` (duas execuções nunca pegam a mesma). Mensagem presa em `sending` há mais de 10 min vira `failed` com instrução de conferir e usar "Disparar agora" — não é reenviada sozinha, porque a Z-API pode ter entregue antes de o worker cair.

**Disparar agora** (T04): ignora o tempo de espera e o atraso, mas respeita consentimento, opt-out, duplicidade, assinatura, limite, conexão e horário (fora do horário, reagenda para a próxima abertura). Vale para `scheduled`, `waiting_connection`, `paused_billing`, `failed` e `skipped_quota`, e zera as tentativas.

## 5.1 Estados da conexão do WhatsApp

| Status | Quando | Saída |
| --- | --- | --- |
| `pending_qr` | credenciais salvas ou "Reconectar" (Z-API aceitou o ID e o token) | `connected` ao ler o QR (webhook ou consulta de status) |
| `connected` | Z-API confirma a conexão | `disconnected` (webhook ou status), `error` (token recusado) |
| `disconnected` | celular desconectou | `pending_qr` ao reconectar, `connected` se voltar sozinho |
| `error` | Z-API recusou o ID ou o token (`last_error` explica) | `pending_qr` ao salvar credenciais válidas e reconectar |
| `banned` | reservado para bloqueio do número | `pending_qr` ao reconectar |

Implementação: `lib/whatsapp/connection-state.ts` (transições puras) + `lib/whatsapp/service.ts`. Os webhooks da Z-API são registrados automaticamente na primeira conexão (`update-every-webhooks`), com o segredo na URL.

## 6. Métricas de sucesso do MVP

- Ativação: % de cadastros com `activated_at` preenchido e pelo menos 1 mensagem real `sent` em 7 dias.
- Conversão trial → pago.
- Churn mensal (meta < 5%).
- Avaliações novas por negócio por mês (delta de `review_snapshots`).

## 7. Pontos em aberto

- [ ] Registrar o domínio do link curto.
- [ ] Confirmar o modelo de conta integradora da Z-API (criação de uma instância por negócio via API) e o custo por instância frente ao ticket de R$ 29,90.
- [ ] Revisar Termos de Uso e cláusula de operador com advogado antes de cobrar o primeiro cliente.
