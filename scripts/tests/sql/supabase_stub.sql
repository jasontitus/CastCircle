-- The parts of a hosted Supabase project the migrations depend on. Run by a
-- superuser that is not "postgres": on Supabase the postgres role, which owns
-- the app's functions, is not a superuser either.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
create role supabase_auth_admin nologin;
create role supabase_storage_admin nologin;
create role postgres login bypassrls createrole;
grant anon, authenticated, service_role, supabase_storage_admin to postgres;
grant create on database cc to postgres;
alter schema public owner to postgres;

create schema auth;
create schema storage;
create schema extensions;
grant usage on schema public, auth, storage to anon, authenticated, service_role, postgres;
grant usage on schema public, auth to supabase_storage_admin;

create table auth.users(
  id uuid primary key default gen_random_uuid(),
  email text,
  raw_user_meta_data jsonb
);
alter table auth.users owner to supabase_auth_admin;
grant usage on schema auth to supabase_auth_admin;
grant all on auth.users to postgres;
create function auth.uid() returns uuid language sql stable as
  $$ select coalesce(
       nullif(current_setting('request.jwt.sub', true), ''),
       nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid $$;
create function auth.role() returns text language sql stable as
  $$ select current_user::text $$;

create table storage.buckets(id text primary key, name text, public boolean);
create table storage.objects(
  id uuid primary key default gen_random_uuid(),
  bucket_id text,
  name text,
  owner_id text,
  created_at timestamptz not null default now(),
  unique (bucket_id, name)
);
alter table storage.objects enable row level security;
alter table storage.objects owner to supabase_storage_admin;
alter table storage.buckets owner to supabase_storage_admin;
grant all on storage.objects, storage.buckets to postgres, service_role;
grant all on storage.objects to anon, authenticated;
create function storage.foldername(name text) returns text[]
  language sql immutable as
  $$ select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'), 1) - 1] $$;
-- Supabase refuses SQL deletes; only the Storage API sets this flag.
create function storage.protect_delete() returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('storage.allow_delete_query', true), '') <> 'true' then
    raise exception 'Direct deletion from storage tables is not allowed. Use the Storage API instead.'
      using errcode = '42501';
  end if;
  return null;
end;
$$;
create trigger protect_objects_delete before delete on storage.objects
  for each statement execute function storage.protect_delete();

create publication supabase_realtime;
alter publication supabase_realtime owner to postgres;

alter default privileges for role postgres in schema public
  grant all on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant execute on functions to anon, authenticated, service_role;
