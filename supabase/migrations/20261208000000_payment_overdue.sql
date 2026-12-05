-- Anota.Ai — status "overdue" para pagamentos vencidos (C2, parte 1)
-- Separado: um valor novo de enum não pode ser usado na mesma transação em que foi criado.
alter type payment_status_t add value if not exists 'overdue';
