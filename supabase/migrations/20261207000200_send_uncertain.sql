-- Anota.Ai — status de envio com resultado incerto (PR B, parte 3)
-- Separado: um valor novo de enum não pode ser usado na mesma transação em que foi criado.
alter type msg_status_t add value if not exists 'send_uncertain';
