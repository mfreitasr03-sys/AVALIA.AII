-- Anota.Ai — catálogo comercial (PR A, parte 1)
--
-- Novos planos vendáveis: essencial e profissional. Os valores antigos (monthly, annual) continuam
-- no enum para preservar o histórico de assinaturas; o app deixa de oferecê-los em novas vendas.
-- Fica numa migração separada porque um valor novo de enum não pode ser usado na mesma transação
-- em que foi criado.

alter type plan_t add value if not exists 'essencial';
alter type plan_t add value if not exists 'profissional';
