-- Stubs do que o Supabase já traz (papéis, auth, vault) para rodar as migrações num Postgres 16 puro.
-- Usado só em testes locais: scripts/test-integration.sh e scripts/test-db.sh
create role anon; create role authenticated; create role service_role;
create schema auth;
create table auth.users (id uuid primary key, raw_user_meta_data jsonb);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
create schema vault;
create table vault.secrets (id uuid primary key default gen_random_uuid(), name text unique, secret text, description text);
create function vault.create_secret(new_secret text, new_name text default null, new_description text default '') returns uuid language sql as $$ insert into vault.secrets(secret,name,description) values ($1,$2,$3) returning id $$;
create view vault.decrypted_secrets as select id, name, secret as decrypted_secret from vault.secrets;
create function vault.update_secret(secret_id uuid, new_secret text default null, new_name text default null, new_description text default null, new_key_id uuid default null) returns void language sql as $$ update vault.secrets set secret = coalesce($2, secret) where id = $1 $$;
grant usage on schema public, auth to anon, authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;

-- Padrão atual do Supabase (changelog 45329, aplicado a todos os projetos em 30/10/2026):
-- tabelas, sequências e funções novas em public NÃO recebem grants automáticos para
-- anon, authenticated e service_role. As migrações precisam conceder tudo explicitamente.
-- Para testar o pior caso, também tiramos o EXECUTE padrão de PUBLIC em funções novas.
alter default privileges in schema public revoke execute on functions from public;

-- service_role do Supabase ignora RLS (mas não ignora GRANTs)
alter role service_role bypassrls;
