-- Avalia.AI — E12v.2 (Evolution, validação): valores novos de enum do ledger.
--
-- Migration SÓ-DE-ENUM (precedente M-5 / E12v.1): scripts/test-db.sh aplica cada
-- arquivo em transação única e um valor de enum novo não pode ser usado na mesma
-- transação em que é criado. Nenhum dos valores abaixo é usado neste arquivo;
-- quem os usa é 20261224000200 (trigger/RPCs de compensação, §4.8 da spec E12v).
--
--   ledger_entry_t  += 'compensate'    lançamento que fecha um consumo 'lost'
--                                      (+1 na concessão de origem, sem ressuscitar saldo)
--   credit_source_t += 'compensation'  concessão nova que devolve o crédito perdido
--
-- Aditiva e segura para produção: só acrescenta valores a enums; nenhum dado,
-- nenhuma linha e nenhum comportamento muda ao aplicar.

alter type ledger_entry_t add value if not exists 'compensate';
alter type credit_source_t add value if not exists 'compensation';
