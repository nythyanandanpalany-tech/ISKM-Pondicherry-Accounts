-- 20260101000013_api_grants.sql
-- Supabase used to give signed-in users access to every new table in `public`, and the earlier migrations
-- relied on that. Newer projects no longer do it, so on a fresh one people could sign up and then every
-- screen failed with "permission denied". This says it outright. Which rows anyone sees is still decided
-- by row level security, which every table has. Nothing is given to `anon`: nobody uses the tables
-- before signing in. On a project that already has these grants, running this changes nothing.
do $$
declare t regclass;
begin
  for t in select c.oid::regclass from pg_class c
           where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p', 'v') loop
    -- Only the columns the hardening migration names may be updated on profiles.
    if t = 'public.profiles'::regclass then execute format('grant select, insert, delete on %s to authenticated', t);
    else execute format('grant select, insert, update, delete on %s to authenticated', t);
    end if;
    execute format('grant all on %s to service_role', t);
  end loop;
end $$;
grant usage, select on all sequences in schema public to authenticated, service_role;
