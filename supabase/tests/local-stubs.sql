-- Stubs do que o Supabase já traz (papéis, auth, vault) para rodar as migrações num Postgres 16 puro.
-- Usado só em testes locais: scripts/test-integration.sh
create role anon; create role authenticated; create role service_role;
create schema auth;
create table auth.users (id uuid primary key, raw_user_meta_data jsonb);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
create schema vault;
create table vault.secrets (id uuid primary key default gen_random_uuid(), name text unique, secret text, description text);
create function vault.create_secret(new_secret text, new_name text default null, new_description text default '') returns uuid language sql as $$ insert into vault.secrets(secret,name,description) values ($1,$2,$3) returning id $$;
create view vault.decrypted_secrets as select id, name, secret as decrypted_secret from vault.secrets;
create function vault.update_secret(secret_id uuid, new_secret text default null, new_name text default null, new_description text default null, new_key_id uuid default null) returns void language sql as $$ update vault.secrets set secret = coalesce($2, secret) where id = $1 $$;
grant usage on schema public, auth to anon, authenticated;
-- privilégios padrão que o Supabase dá a anon/authenticated em tabelas e funções novas
alter default privileges in schema public grant all on tables to anon, authenticated;
alter default privileges in schema public grant all on functions to anon, authenticated;
alter default privileges in schema public grant all on sequences to anon, authenticated;
-- service_role do Supabase ignora RLS
alter role service_role bypassrls;
grant usage on schema public to service_role;
alter default privileges in schema public grant all on tables to service_role;
alter default privileges in schema public grant all on functions to service_role;
alter default privileges in schema public grant all on sequences to service_role;
