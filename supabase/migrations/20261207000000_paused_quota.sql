-- Anota.Ai — status de mensagem em espera por falta de créditos (PR B, parte 1)
-- Separado: um valor novo de enum não pode ser usado na mesma transação em que foi criado.
alter type msg_status_t add value if not exists 'paused_quota';
