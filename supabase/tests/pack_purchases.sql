-- Testes da compra de pacotes (C4e). Rodado por scripts/test-db.sh.
-- Chamada e conferência em comandos separados (um comando não vê o efeito da própria chamada).
create function pg_temp.check(label text, ok boolean) returns void language plpgsql as $$
begin
  if not coalesce(ok, false) then raise exception 'FALHA: %', label; end if;
  raise notice 'ok: %', label;
end $$;
create function pg_temp.expect_error(label text, stmt text, code text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FALHA: deveria falhar: %', label;
exception
  when others then
    if sqlstate <> code then raise exception 'FALHA: % (esperado %, veio % — %)', label, code, sqlstate, sqlerrm; end if;
    raise notice 'ok (recusado %): %', code, label;
end $$;
create function pg_temp.biz(tag text) returns uuid language sql stable as $$ select id from businesses where name = 'Pack ' || $1 $$;
create function pg_temp.sub(tag text) returns subscriptions language sql stable as $$ select * from subscriptions where business_id = pg_temp.biz($1) $$;
create function pg_temp.pur(tag text) returns pack_purchases language sql stable as $$
  select * from pack_purchases where business_id = pg_temp.biz($1) order by created_at desc, id desc limit 1 $$;
create temp table pb (tag text, status text, purchase_id uuid, customer text, charge text, amount int, credits int, due date, token uuid);
grant all on pb to service_role;
create function pg_temp.begin(tag text, plan plan_t, method text default 'pix') returns void language sql as $$
  insert into pb select $1, b.* from begin_pack_purchase(pg_temp.biz($1), $2, $3) b $$;
create function pg_temp.last(tag text) returns pb language sql stable as $$ select * from pb where pb.tag = $1 order by ctid desc limit 1 $$;
create function pg_temp.tok(tag text) returns uuid language sql stable as $$ select (pg_temp.pur($1)).purchase_token $$;
create temp table pc (tag text, status text, token uuid, biz uuid, plan plan_t, amount int, credits int, customer text, charge text, started timestamptz);
grant all on pc to service_role;
create function pg_temp.claim(tag text) returns void language sql as $$
  insert into pc select $1, c.* from claim_pack_purchase((pg_temp.pur($1)).id) c $$;
create function pg_temp.claim_last(tag text) returns pc language sql stable as $$ select * from pc where pc.tag = $1 order by ctid desc limit 1 $$;

-- ---------------------------------------------------------------- preparação (dono do banco)
insert into auth.users values
  ('00000000-0000-0000-0000-000000000e41', '{"business_name":"Pack A"}'),
  ('00000000-0000-0000-0000-000000000e42', '{"business_name":"Pack B"}'),
  ('00000000-0000-0000-0000-000000000e43', '{"business_name":"Pack C"}'),
  ('00000000-0000-0000-0000-000000000e44', '{"business_name":"Pack D"}'),
  ('00000000-0000-0000-0000-000000000e45', '{"business_name":"Pack E"}'),
  ('00000000-0000-0000-0000-000000000e46', '{"business_name":"Pack F"}'),
  ('00000000-0000-0000-0000-000000000e47', '{"business_name":"Pack G"}');
-- A, D, E, G: cliente Asaas vinculado (checkout da C4a já feito)
update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_PK_A' where business_id = pg_temp.biz('A');
update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_PK_D' where business_id = pg_temp.biz('D');
update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_PK_E' where business_id = pg_temp.biz('E');
update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_PK_G' where business_id = pg_temp.biz('G');
-- B: sem cliente no provedor
update subscriptions set billing_provider = 'asaas', provider_customer_id = null where business_id = pg_temp.biz('B');
-- C: cliente de outro provedor
update subscriptions set billing_provider = 'stripe', provider_customer_id = 'cus_stripe_C' where business_id = pg_temp.biz('C');
-- F: conta excluída, mesmo com cliente vinculado
update subscriptions set billing_provider = 'asaas', provider_customer_id = 'cus_PK_F' where business_id = pg_temp.biz('F');
update businesses set deleted_at = now() where id = pg_temp.biz('F');

-- ================================================================ begin_pack_purchase
set role service_role;
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: ok, compra pending nova com valores do catálogo (5 créditos, 800)',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.pur('A')).status = 'pending'
  and (pg_temp.last('A')).amount = 800 and (pg_temp.last('A')).credits = 5
  and (pg_temp.last('A')).customer = 'cus_PK_A' and (pg_temp.last('A')).charge is null);
select pg_temp.check('A: purchase_id = id da linha (a referência usa este id)',
  (pg_temp.last('A')).purchase_id = (pg_temp.pur('A')).id);
select pg_temp.check('A: vencimento = hoje (SP); reserva tomada com token',
  (pg_temp.last('A')).due = (now() at time zone 'America/Sao_Paulo')::date
  and (pg_temp.last('A')).token is not null and (pg_temp.last('A')).token = pg_temp.tok('A')
  and (pg_temp.pur('A')).purchase_locked_until > now());
-- ---------------------------------------------------------------- reserva de execução (corrida)
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: execução concorrente com reserva vigente → in_progress, sem token e sem nova linha',
  (pg_temp.last('A')).status = 'in_progress' and (pg_temp.last('A')).token is null
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('A')) = 1);
select pg_temp.check('release com token errado → false', not release_pack_purchase((pg_temp.pur('A')).id, gen_random_uuid()));
select pg_temp.check('release com o token vigente → true', release_pack_purchase((pg_temp.pur('A')).id, pg_temp.tok('A')));
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: nova tentativa reaproveita a MESMA compra pending',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.last('A')).purchase_id = (select purchase_id from pb where tag = 'A' order by ctid limit 1)
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('A')) = 1);
select pg_temp.begin('A', 'profissional');
select pg_temp.check('A: compra pendente com outro plano → plan_mismatch, nada muda',
  (pg_temp.last('A')).status = 'plan_mismatch' and (pg_temp.pur('A')).plan = 'essencial');
select pg_temp.begin('A', 'essencial', 'boleto');
select pg_temp.check('A: compra pendente com outra forma de pagamento → plan_mismatch',
  (pg_temp.last('A')).status = 'plan_mismatch' and (pg_temp.pur('A')).method = 'pix');
select pg_temp.expect_error('plano antigo fora de venda → 22023',
  $q$select * from begin_pack_purchase(pg_temp.biz('A'), 'monthly', 'pix')$q$, '22023');
select pg_temp.expect_error('forma de pagamento inválida → 22023',
  $q$select * from begin_pack_purchase(pg_temp.biz('A'), 'essencial', 'vale')$q$, '22023');
-- ---------------------------------------------------------------- recusas de negócio
select pg_temp.begin('B', 'essencial');
select pg_temp.check('B: sem cliente no provedor → no_customer, nenhuma linha criada',
  (pg_temp.last('B')).status = 'no_customer'
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('B')) = 0);
select pg_temp.begin('C', 'essencial');
select pg_temp.check('C: cliente de outro provedor → provider_conflict, nenhuma linha criada',
  (pg_temp.last('C')).status = 'provider_conflict'
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('C')) = 0);
select pg_temp.begin('F', 'essencial');
select pg_temp.check('F: conta excluída → unknown_business',
  (pg_temp.last('F')).status = 'unknown_business'
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('F')) = 0);
select pg_temp.check('negócio inexistente → unknown_business',
  (select status from begin_pack_purchase('00000000-0000-0000-0000-000000000999', 'essencial', 'pix')) = 'unknown_business');

-- ================================================================ marcador e vínculo (A)
select pg_temp.check('mark com token errado → lost',
  mark_pack_charge_creation((pg_temp.pur('A')).id, gen_random_uuid()) = 'lost');
select mark_pack_charge_creation((pg_temp.pur('A')).id, pg_temp.tok('A')) as res \gset mk_
select pg_temp.check('mark com o token vigente → marked, marcador gravado',
  :'mk_res' = 'marked' and (pg_temp.pur('A')).charge_create_started_at is not null);
select pg_temp.check('mark de novo → already_marked (criação anterior sem confirmação: NÃO criar)',
  mark_pack_charge_creation((pg_temp.pur('A')).id, pg_temp.tok('A')) = 'already_marked');
select pg_temp.check('link com token errado → lost',
  link_pack_charge((pg_temp.pur('A')).id, gen_random_uuid(), 'pay_A1', 'cus_PK_A') = 'lost');
select pg_temp.check('link com outro cliente → conflict, nada gravado',
  link_pack_charge((pg_temp.pur('A')).id, pg_temp.tok('A'), 'pay_A1', 'cus_OUTRO') = 'conflict'
  and (pg_temp.pur('A')).provider_charge_id is null and (pg_temp.pur('A')).status = 'pending');
select link_pack_charge((pg_temp.pur('A')).id, pg_temp.tok('A'), 'pay_A1', 'cus_PK_A') as res \gset lk_
select pg_temp.check('link → linked: charged, marcador limpo, linked_at gravado',
  :'lk_res' = 'linked'
  and (pg_temp.pur('A')).status = 'charged' and (pg_temp.pur('A')).provider_charge_id = 'pay_A1'
  and (pg_temp.pur('A')).charge_create_started_at is null and (pg_temp.pur('A')).linked_at is not null);
select pg_temp.check('mark em compra charged → already_linked',
  mark_pack_charge_creation((pg_temp.pur('A')).id, pg_temp.tok('A')) = 'already_linked');
select pg_temp.check('link idempotente com os mesmos valores → linked',
  link_pack_charge((pg_temp.pur('A')).id, pg_temp.tok('A'), 'pay_A1', 'cus_PK_A') = 'linked');
-- charged não é "pendente em aberto": uma compra nova é outra linha, com outra referência
select pg_temp.check('release da reserva de A', release_pack_purchase((pg_temp.pur('A')).id, pg_temp.tok('A')));
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: compra nova após charged → ok, linha nova',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.pur('A')).status = 'pending'
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('A')) = 2);

-- ================================================================ claim de reconciliação (A, 2ª compra)
select pg_temp.check('claim com reserva vigente (a do begin) → in_progress',
  (select status from claim_pack_purchase((pg_temp.pur('A')).id)) = 'in_progress');
select pg_temp.check('release da 2ª compra', release_pack_purchase((pg_temp.pur('A')).id, pg_temp.tok('A')));
select pg_temp.begin('A', 'essencial');
select pg_temp.check('A: begin de novo → ok, mesma compra, token novo',
  (pg_temp.last('A')).status = 'ok' and (pg_temp.last('A')).purchase_id = (pg_temp.pur('A')).id);
select pg_temp.check('mark da 2ª compra (simula criação incerta)',
  mark_pack_charge_creation((pg_temp.pur('A')).id, pg_temp.tok('A')) = 'marked');
select pg_temp.check('release após a marcação', release_pack_purchase((pg_temp.pur('A')).id, pg_temp.tok('A')));
select pg_temp.claim('A');
select pg_temp.check('claim → ok com os dados da compra e o marcador',
  (pg_temp.claim_last('A')).status = 'ok' and (pg_temp.claim_last('A')).biz = pg_temp.biz('A')
  and (pg_temp.claim_last('A')).amount = 800 and (pg_temp.claim_last('A')).credits = 5
  and (pg_temp.claim_last('A')).customer = 'cus_PK_A' and (pg_temp.claim_last('A')).charge is null
  and (pg_temp.claim_last('A')).started is not null and (pg_temp.claim_last('A')).token is not null);
select link_pack_charge((pg_temp.pur('A')).id, (pg_temp.claim_last('A')).token, 'pay_A2', 'cus_PK_A') as res \gset lk2_
select pg_temp.check('link pela reconciliação → linked',
  :'lk2_res' = 'linked' and (pg_temp.pur('A')).status = 'charged');
select pg_temp.claim('A');
select pg_temp.check('claim de compra charged → nothing, com o id da cobrança',
  (pg_temp.claim_last('A')).status = 'nothing' and (pg_temp.claim_last('A')).charge = 'pay_A2');
select pg_temp.check('claim de compra inexistente → nothing, sem dados',
  (select status from claim_pack_purchase('00000000-0000-0000-0000-000000000998')) = 'nothing'
  and (select provider_charge_id from claim_pack_purchase('00000000-0000-0000-0000-000000000998')) is null);

-- ================================================================ recusa comprovada → failed (E)
select pg_temp.begin('E', 'profissional');
select pg_temp.check('E: ok com o pacote do profissional (10 créditos, 1000)',
  (pg_temp.last('E')).status = 'ok' and (pg_temp.last('E')).amount = 1000 and (pg_temp.last('E')).credits = 10);
select pg_temp.check('E: mark → marked', mark_pack_charge_creation((pg_temp.pur('E')).id, pg_temp.tok('E')) = 'marked');
select pg_temp.check('fail com token errado → lost',
  fail_pack_purchase((pg_temp.pur('E')).id, gen_random_uuid(), 'rejected (HTTP 400)') = 'lost');
select fail_pack_purchase((pg_temp.pur('E')).id, pg_temp.tok('E'), 'rejected (HTTP 400)') as res \gset fl_
select pg_temp.check('fail → failed: status, failed_at, marcador limpo e motivo técnico',
  :'fl_res' = 'failed'
  and (pg_temp.pur('E')).status = 'failed' and (pg_temp.pur('E')).failed_at is not null
  and (pg_temp.pur('E')).charge_create_started_at is null and (pg_temp.pur('E')).last_error = 'rejected (HTTP 400)');
select pg_temp.check('fail de novo → not_open', fail_pack_purchase((pg_temp.pur('E')).id, pg_temp.tok('E')) = 'not_open');
select pg_temp.check('mark em compra failed → not_open',
  mark_pack_charge_creation((pg_temp.pur('E')).id, pg_temp.tok('E')) = 'not_open');
select pg_temp.claim('E');
select pg_temp.check('claim de compra failed → nothing, sem dados',
  (pg_temp.claim_last('E')).status = 'nothing' and (pg_temp.claim_last('E')).biz is null);
-- sem resíduo bloqueante: a compra seguinte do mesmo negócio é aceita na hora
select pg_temp.check('release da compra failed', release_pack_purchase((pg_temp.pur('E')).id, pg_temp.tok('E')));
select pg_temp.begin('E', 'profissional');
select pg_temp.check('E: compra nova após failed → ok, outra linha e outra referência',
  (pg_temp.last('E')).status = 'ok'
  and (select count(*) from pack_purchases where business_id = pg_temp.biz('E')) = 2
  and (pg_temp.last('E')).purchase_id <> (select id from pack_purchases where business_id = pg_temp.biz('E') and status = 'failed'));

-- ================================================================ mesma cobrança em duas compras (G × A)
select pg_temp.begin('G', 'essencial');
select pg_temp.check('G: mark → marked', mark_pack_charge_creation((pg_temp.pur('G')).id, pg_temp.tok('G')) = 'marked');
select pg_temp.check('G: link com a cobrança já vinculada a A → conflict',
  link_pack_charge((pg_temp.pur('G')).id, pg_temp.tok('G'), 'pay_A1', 'cus_PK_G') = 'conflict'
  and (pg_temp.pur('G')).provider_charge_id is null);

-- ================================================================ limpeza manual do marcador (G)
select pg_temp.check('clear sem marcador antigo: reserva vigente → locked',
  clear_pack_charge_creation((pg_temp.pur('G')).id, true) = 'locked');
select pg_temp.check('release de G', release_pack_purchase((pg_temp.pur('G')).id, pg_temp.tok('G')));
select pg_temp.check('clear sem confirmação → not_confirmed',
  clear_pack_charge_creation((pg_temp.pur('G')).id, false) = 'not_confirmed');
select pg_temp.check('clear com marcador recente → too_recent',
  clear_pack_charge_creation((pg_temp.pur('G')).id, true) = 'too_recent');
reset role;
update pack_purchases set charge_create_started_at = now() - interval '2 hours' where id = (pg_temp.pur('G')).id;
set role service_role;
select clear_pack_charge_creation((pg_temp.pur('G')).id, true) as res \gset cl_
select pg_temp.check('clear com marcador > 1h e confirmação → cleared; token invalidado',
  :'cl_res' = 'cleared'
  and (pg_temp.pur('G')).charge_create_started_at is null and (pg_temp.pur('G')).purchase_token is null);
select pg_temp.check('clear sem marcador → not_marked',
  clear_pack_charge_creation((pg_temp.pur('G')).id, true) = 'not_marked');
select pg_temp.check('clear de compra charged → not_open',
  clear_pack_charge_creation((pg_temp.pur('A')).id, true) = 'not_open');

-- ================================================================ invariantes (dono do banco)
reset role;
select pg_temp.expect_error('charged sem cobrança viola a constraint de vínculo', $q$
  insert into pack_purchases (business_id, provider, plan, credits, amount_cents, method, status, provider_customer_id)
  select id, 'asaas', 'essencial', 5, 800, 'pix', 'charged', 'cus_B' from businesses where name = 'Pack B'$q$, '23514');
select pg_temp.expect_error('segunda compra pendente do mesmo negócio viola o índice único', $q$
  insert into pack_purchases (business_id, provider, plan, credits, amount_cents, method, provider_customer_id)
  select business_id, 'asaas', 'essencial', 5, 800, 'pix', 'cus_PK_E' from pack_purchases
   where business_id = (select id from businesses where name = 'Pack E') and status = 'pending'$q$, '23505');
select pg_temp.expect_error('trocar o id da cobrança vinculada é recusado pelo guard', $q$
  update pack_purchases set provider_charge_id = 'pay_TROCADO' where provider_charge_id = 'pay_A1'$q$, '23514');
select pg_temp.expect_error('trocar o plano da compra é recusado pelo guard', $q$
  update pack_purchases set plan = 'profissional' where provider_charge_id = 'pay_A1'$q$, '23514');

-- ================================================================ permissões
set role service_role;
select pg_temp.expect_error('service_role não apaga compras', $q$delete from pack_purchases$q$, '42501');
reset role;
set role authenticated;
select pg_temp.expect_error('dono não inicia compra direto', $q$select * from begin_pack_purchase(pg_temp.biz('A'), 'essencial', 'pix')$q$, '42501');
select pg_temp.expect_error('dono não reserva reconciliação', $q$select * from claim_pack_purchase(gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono não marca criação', $q$select mark_pack_charge_creation(gen_random_uuid(), gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono não grava vínculo', $q$select link_pack_charge(gen_random_uuid(), gen_random_uuid(), 'pay', 'cus')$q$, '42501');
select pg_temp.expect_error('dono não encerra compra', $q$select fail_pack_purchase(gen_random_uuid(), gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono não limpa marcador', $q$select clear_pack_charge_creation(gen_random_uuid(), true)$q$, '42501');
select pg_temp.expect_error('dono não libera reserva', $q$select release_pack_purchase(gen_random_uuid(), gen_random_uuid())$q$, '42501');
select pg_temp.expect_error('dono não lê compras', $q$select * from pack_purchases$q$, '42501');
reset role;
set role anon;
select pg_temp.expect_error('anon não inicia compra', $q$select * from begin_pack_purchase(pg_temp.biz('A'), 'essencial', 'pix')$q$, '42501');
select pg_temp.expect_error('anon não lê compras', $q$select * from pack_purchases$q$, '42501');
reset role;
