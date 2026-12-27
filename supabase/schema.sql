-- ExpenseFlow — complete database setup for Supabase.
-- Paste this whole file into Supabase -> SQL Editor -> New query -> Run. It is safe to run again.
-- (Same content as supabase/migrations/*.sql, concatenated in order.)

-- ======================================================================
-- 20260101000000_schema.sql
-- ======================================================================
-- ExpenseFlow v2 schema (workspace-based). Run once in Supabase: SQL Editor -> New query -> paste -> Run.

create table if not exists profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text,
  full_name text,
  username text unique,
  created_at timestamptz default now()
);
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles (id, email, full_name)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name', split_part(new.email,'@',1)));
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

create table if not exists workspaces (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  currency text not null default '₹',
  date_format text not null default 'DD/MM/YYYY',
  org_type text not null default 'Temple',
  monthly_budget numeric(14,2),
  primary_purchaser text,
  letterhead text,
  created_by uuid default auth.uid(),
  created_at timestamptz default now()
);

create table if not exists members (
  workspace_id uuid references workspaces(id) on delete cascade,
  user_id uuid references profiles(id) on delete cascade,
  role text not null check (role in ('owner','admin','editor','viewer')),
  see_all boolean not null default false,       -- editors/viewers: see whole workspace instead of own entries
  can_download boolean not null default false,  -- editors/viewers: may export
  created_at timestamptz default now(),
  primary key (workspace_id, user_id)
);

-- helper functions (security definer so policies never recurse)
create or replace function ws_role(w uuid) returns text language sql stable security definer set search_path = public as $$
  select role from members where workspace_id = w and user_id = auth.uid() $$;
create or replace function is_member(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where workspace_id = w and user_id = auth.uid()) $$;
create or replace function can_write(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ws_role(w) in ('owner','admin','editor'), false) $$;
create or replace function can_manage(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ws_role(w) in ('owner','admin'), false) $$;
create or replace function sees_all(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where workspace_id = w and user_id = auth.uid() and (role in ('owner','admin') or see_all)) $$;

create table if not exists categories (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  name text not null,
  kind text not null default 'expense' check (kind in ('expense','income')),
  monthly_limit numeric(14,2),
  unique (workspace_id, kind, name)
);
create table if not exists items (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  category_id uuid not null references categories(id) on delete cascade,
  name text not null,
  monthly_limit numeric(14,2),
  unique (category_id, name)
);
create table if not exists people (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  name text not null,
  unique (workspace_id, name)
);

create table if not exists entries (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  type text not null default 'expense' check (type in ('expense','income')),
  entry_date date not null default current_date,
  amount numeric(14,2) not null check (amount >= 0),
  category_id uuid references categories(id) on delete set null,
  item_id uuid references items(id) on delete set null,
  person_id uuid references people(id) on delete set null,   -- who paid (expense) / received from (income)
  payment_mode text not null default 'Cash',
  note text,
  reference_no text,                    -- income receipt number / UPI UTR; used for bank matching
  receipt_available boolean not null default false,
  bill_path text,                       -- IMAGE 2: the bill / invoice
  payment_proof_path text,              -- IMAGE 1: screenshot of the payment
  claim_status text check (claim_status in ('submitted','approved','settled')),
  claim_settled_at timestamptz,
  created_by uuid not null default auth.uid() references profiles(id),
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);
create index if not exists entries_ws_date on entries (workspace_id, entry_date desc);

create table if not exists entry_log (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null,
  entry_id uuid,
  action text not null,        -- updated | deleted
  snapshot jsonb,
  by_user uuid default auth.uid(),
  at timestamptz default now()
);

create table if not exists bank_transactions (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  txn_date date not null,
  description text,
  reference text,
  amount numeric(14,2) not null,
  direction text not null default 'debit' check (direction in ('debit','credit')),
  matched_entry_id uuid unique references entries(id) on delete set null,
  created_at timestamptz default now()
);

create or replace function log_entry_change() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    new.updated_at = now();
    insert into entry_log (workspace_id, entry_id, action, snapshot) values (old.workspace_id, old.id, 'updated', to_jsonb(old));
    return new;
  else
    insert into entry_log (workspace_id, entry_id, action, snapshot) values (old.workspace_id, old.id, 'deleted', to_jsonb(old));
    return old;
  end if;
end $$;
drop trigger if exists entries_log on entries;
create trigger entries_log before update or delete on entries for each row execute function log_entry_change();

-- RPCs
create or replace function create_workspace(p_name text, p_org text default 'Temple') returns uuid
language plpgsql security definer set search_path = public as $$
declare w uuid; c uuid; n text;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  insert into workspaces (name, org_type, created_by) values (p_name, p_org, auth.uid()) returning id into w;
  insert into members (workspace_id, user_id, role) values (w, auth.uid(), 'owner');
  foreach n in array array['Groceries & Provisions','Vegetables & Annadanam','Puja Supplies','Utilities','Maintenance & Repairs','Festival & Events','Travel','Printing & Stationery','Salaries & Honorarium','Suspense','Other'] loop
    insert into categories (workspace_id, name, kind) values (w, n, 'expense'); end loop;
  foreach n in array array['Donation','Hundi','Seva','Other Income'] loop
    insert into categories (workspace_id, name, kind) values (w, n, 'income'); end loop;
  perform seed_default_items(w);          -- categories alone left every Item dropdown empty
  return w;
end $$;

create or replace function add_member(p_ws uuid, p_email text, p_role text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can add members'; end if;
  select id into u from profiles where lower(email) = lower(p_email);
  if u is null then raise exception 'No user with that email. Ask them to sign up first.'; end if;
  insert into members (workspace_id, user_id, role) values (p_ws, u, p_role)
  on conflict (workspace_id, user_id) do update set role = excluded.role;
end $$;

-- Row level security
alter table profiles enable row level security;       alter table workspaces enable row level security;
alter table members enable row level security;        alter table categories enable row level security;
alter table items enable row level security;          alter table people enable row level security;
alter table entries enable row level security;        alter table entry_log enable row level security;
alter table bank_transactions enable row level security;

drop policy if exists "profiles read" on profiles;
create policy "profiles read" on profiles for select to authenticated using (
  id = auth.uid() or exists (select 1 from members a join members b on a.workspace_id = b.workspace_id where a.user_id = auth.uid() and b.user_id = profiles.id));
drop policy if exists "profiles update own" on profiles;
create policy "profiles update own" on profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "ws read" on workspaces;
create policy "ws read" on workspaces for select to authenticated using (is_member(id));
drop policy if exists "ws update" on workspaces;
create policy "ws update" on workspaces for update to authenticated using (can_manage(id)) with check (can_manage(id));
drop policy if exists "ws delete" on workspaces;
create policy "ws delete" on workspaces for delete to authenticated using (ws_role(id) = 'owner');

drop policy if exists "members read" on members;
create policy "members read" on members for select to authenticated using (is_member(workspace_id));
drop policy if exists "members update" on members;
create policy "members update" on members for update to authenticated using (can_manage(workspace_id) and role <> 'owner') with check (can_manage(workspace_id) and role <> 'owner');
drop policy if exists "members delete" on members;
create policy "members delete" on members for delete to authenticated using ((can_manage(workspace_id) and role <> 'owner') or user_id = auth.uid());

drop policy if exists "cat read" on categories;
create policy "cat read" on categories for select to authenticated using (is_member(workspace_id));
drop policy if exists "cat write" on categories;
create policy "cat write" on categories for all to authenticated using (can_manage(workspace_id)) with check (can_manage(workspace_id));
drop policy if exists "items read" on items;
create policy "items read" on items for select to authenticated using (is_member(workspace_id));
drop policy if exists "items write" on items;
create policy "items write" on items for all to authenticated using (can_manage(workspace_id)) with check (can_manage(workspace_id));
drop policy if exists "people read" on people;
create policy "people read" on people for select to authenticated using (is_member(workspace_id));
drop policy if exists "people insert" on people;
create policy "people insert" on people for insert to authenticated with check (can_write(workspace_id));
drop policy if exists "people manage" on people;
create policy "people manage" on people for update using (can_manage(workspace_id)) with check (can_manage(workspace_id));
drop policy if exists "people delete" on people;
create policy "people delete" on people for delete to authenticated using (can_manage(workspace_id));

drop policy if exists "entries read" on entries;
create policy "entries read" on entries for select to authenticated using (is_member(workspace_id) and (sees_all(workspace_id) or created_by = auth.uid()));
drop policy if exists "entries insert" on entries;
create policy "entries insert" on entries for insert to authenticated with check (can_write(workspace_id) and created_by = auth.uid());
drop policy if exists "entries update" on entries;
create policy "entries update" on entries for update to authenticated
  using (can_manage(workspace_id) or (can_write(workspace_id) and created_by = auth.uid() and (claim_status is null or claim_status = 'submitted')))
  with check (can_manage(workspace_id) or (can_write(workspace_id) and created_by = auth.uid() and (claim_status is null or claim_status = 'submitted')));
drop policy if exists "entries delete" on entries;
create policy "entries delete" on entries for delete to authenticated
  using (can_manage(workspace_id) or (can_write(workspace_id) and created_by = auth.uid() and (claim_status is null or claim_status = 'submitted')));

drop policy if exists "log read" on entry_log;
create policy "log read" on entry_log for select to authenticated using (can_manage(workspace_id));
drop policy if exists "bank all" on bank_transactions;
create policy "bank all" on bank_transactions for all to authenticated using (can_manage(workspace_id)) with check (can_manage(workspace_id));

-- Private storage bucket. Files live under <workspace_id>/<random>.<ext>
insert into storage.buckets (id, name, public) values ('receipts','receipts', false) on conflict do nothing;
drop policy if exists "receipts insert" on storage.objects;
create policy "receipts insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'receipts' and can_write(((storage.foldername(name))[1])::uuid));
drop policy if exists "receipts read" on storage.objects;
create policy "receipts read" on storage.objects for select to authenticated
  using (bucket_id = 'receipts' and is_member(((storage.foldername(name))[1])::uuid));
drop policy if exists "receipts delete" on storage.objects;
create policy "receipts delete" on storage.objects for delete to authenticated
  using (bucket_id = 'receipts' and can_write(((storage.foldername(name))[1])::uuid));

-- idempotent-policies

-- ======================================================================
-- 20260101000001_store_chats.sql
-- ======================================================================
-- ExpenseFlow v2.1: Store, Chats, feedback inbox, Advanced view, modules, sample data.
-- Run AFTER schema.sql (SQL Editor -> New query -> paste -> Run).

alter table profiles add column if not exists advanced boolean not null default false;
alter table workspaces add column if not exists modules jsonb not null default '{"store":true,"chats":true}';
alter table workspaces add column if not exists is_demo boolean not null default false;
alter table entries add column if not exists fund_source text;
alter table entries add column if not exists beneficiary text;
-- allow account deletion without losing the workspace's entries
alter table entries alter column created_by drop not null;
alter table entries drop constraint if exists entries_created_by_fkey;
alter table entries add constraint entries_created_by_fkey foreign key (created_by) references profiles(id) on delete set null;

-- ===== STORE =====
create table if not exists stores (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  name text not null,
  created_at timestamptz default now(),
  unique (workspace_id, name)
);
create table if not exists store_items (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  store_id uuid not null references stores(id) on delete cascade,
  name text not null,
  unit text not null default 'pcs',          -- litres, bags, kg ...
  min_qty int not null default 0,            -- low-stock alert level
  unique (store_id, name)
);
create table if not exists stock_moves (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  store_item_id uuid not null references store_items(id) on delete cascade,
  direction text not null check (direction in ('in','out')),
  qty int not null check (qty > 0),
  move_date date not null default current_date,
  note text,
  created_by uuid default auth.uid() references profiles(id) on delete set null,
  created_at timestamptz default now()
);
create index if not exists stock_moves_item on stock_moves (store_item_id, move_date desc);

create or replace view store_stock with (security_invoker = on) as
  select store_item_id, workspace_id,
         coalesce(sum(case when direction = 'in' then qty else -qty end), 0)::int as qty
  from stock_moves group by store_item_id, workspace_id;

create or replace function guard_stock() returns trigger language plpgsql as $$
declare cur int;
begin
  perform 1 from store_items where id = new.store_item_id for update;   -- serialize concurrent moves
  if new.direction = 'out' then
    select coalesce(sum(case when direction = 'in' then qty else -qty end), 0) into cur from stock_moves where store_item_id = new.store_item_id;
    if cur < new.qty then raise exception 'Not enough stock: only % available', cur; end if;
  end if;
  return new;
end $$;
drop trigger if exists stock_guard on stock_moves;
create trigger stock_guard before insert on stock_moves for each row execute function guard_stock();

create or replace function guard_stock_delete() returns trigger language plpgsql as $$
declare cur int;
begin
  if old.direction = 'in' then
    select coalesce(sum(case when direction = 'in' then qty else -qty end), 0) into cur from stock_moves where store_item_id = old.store_item_id;
    if cur - old.qty < 0 then raise exception 'Cannot delete: later stock-outs depend on this stock-in'; end if;
  end if;
  return old;
end $$;
drop trigger if exists stock_guard_delete on stock_moves;
create trigger stock_guard_delete before delete on stock_moves for each row execute function guard_stock_delete();

alter table stores enable row level security; alter table store_items enable row level security; alter table stock_moves enable row level security;
drop policy if exists "stores read" on stores;
create policy "stores read" on stores for select to authenticated using (is_member(workspace_id));
drop policy if exists "stores write" on stores;
create policy "stores write" on stores for all to authenticated using (can_manage(workspace_id)) with check (can_manage(workspace_id));
drop policy if exists "sitems read" on store_items;
create policy "sitems read" on store_items for select to authenticated using (is_member(workspace_id));
drop policy if exists "sitems write" on store_items;
create policy "sitems write" on store_items for all to authenticated using (can_manage(workspace_id)) with check (can_manage(workspace_id));
drop policy if exists "moves read" on stock_moves;
create policy "moves read" on stock_moves for select to authenticated using (is_member(workspace_id));
drop policy if exists "moves insert" on stock_moves;
create policy "moves insert" on stock_moves for insert to authenticated with check (can_write(workspace_id) and created_by = auth.uid());
drop policy if exists "moves delete" on stock_moves;
create policy "moves delete" on stock_moves for delete to authenticated using (can_manage(workspace_id));

-- ===== CHATS =====
create table if not exists chat_threads (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid references workspaces(id) on delete cascade,
  kind text not null check (kind in ('workspace','private','group')),
  title text,
  created_by uuid default auth.uid(),
  created_at timestamptz default now()
);
create unique index if not exists one_workspace_thread on chat_threads (workspace_id) where kind = 'workspace';
create table if not exists chat_members (
  thread_id uuid references chat_threads(id) on delete cascade,
  user_id uuid references profiles(id) on delete cascade,
  last_read_at timestamptz not null default now(),
  primary key (thread_id, user_id)
);
create table if not exists chat_messages (
  id uuid primary key default gen_random_uuid(),
  thread_id uuid not null references chat_threads(id) on delete cascade,
  sender_id uuid default auth.uid() references profiles(id) on delete set null,
  body text not null check (length(body) between 1 and 4000),
  created_at timestamptz not null default now()
);
create index if not exists chat_messages_thread on chat_messages (thread_id, created_at desc);

create or replace function can_chat(t uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from chat_threads th where th.id = t and (
    (th.kind = 'workspace' and is_member(th.workspace_id)) or
    exists (select 1 from chat_members cm where cm.thread_id = t and cm.user_id = auth.uid())))
$$;

alter table chat_threads enable row level security; alter table chat_members enable row level security; alter table chat_messages enable row level security;
drop policy if exists "threads read" on chat_threads;
create policy "threads read" on chat_threads for select to authenticated using (can_chat(id));
drop policy if exists "cm read" on chat_members;
create policy "cm read" on chat_members for select to authenticated using (can_chat(thread_id));
drop policy if exists "cm insert own" on chat_members;
create policy "cm insert own" on chat_members for insert to authenticated with check (user_id = auth.uid() and can_chat(thread_id));
drop policy if exists "cm update own" on chat_members;
create policy "cm update own" on chat_members for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "cm delete own" on chat_members;
create policy "cm delete own" on chat_members for delete to authenticated using (user_id = auth.uid());
drop policy if exists "msg read" on chat_messages;
create policy "msg read" on chat_messages for select to authenticated using (can_chat(thread_id));
drop policy if exists "msg insert" on chat_messages;
create policy "msg insert" on chat_messages for insert to authenticated with check (can_chat(thread_id) and sender_id = auth.uid());

-- people you chat with must be readable
drop policy if exists "profiles read" on profiles;
create policy "profiles read" on profiles for select to authenticated using (
  id = auth.uid()
  or exists (select 1 from members a join members b on a.workspace_id = b.workspace_id where a.user_id = auth.uid() and b.user_id = profiles.id)
  or exists (select 1 from chat_members a join chat_members b on a.thread_id = b.thread_id where a.user_id = auth.uid() and b.user_id = profiles.id));

create or replace function ensure_workspace_thread(p_ws uuid) returns uuid language plpgsql security definer set search_path = public as $$
declare t uuid;
begin
  if not is_member(p_ws) then raise exception 'Not a member'; end if;
  select id into t from chat_threads where workspace_id = p_ws and kind = 'workspace';
  if t is null then
    insert into chat_threads (workspace_id, kind, title) values (p_ws, 'workspace', (select name from workspaces where id = p_ws))
    on conflict (workspace_id) where kind = 'workspace' do nothing;
    select id into t from chat_threads where workspace_id = p_ws and kind = 'workspace';
  end if;
  insert into chat_members (thread_id, user_id) values (t, auth.uid()) on conflict do nothing;
  return t;
end $$;

create or replace function start_private_chat(p_username text) returns uuid language plpgsql security definer set search_path = public as $$
declare other uuid; t uuid;
begin
  select id into other from profiles where lower(username) = lower(ltrim(trim(p_username), '@'));
  if other is null then raise exception 'No user with that username'; end if;
  if other = auth.uid() then raise exception 'That is you'; end if;
  select th.id into t from chat_threads th where th.kind = 'private'
    and exists (select 1 from chat_members where thread_id = th.id and user_id = auth.uid())
    and exists (select 1 from chat_members where thread_id = th.id and user_id = other) limit 1;
  if t is null then
    insert into chat_threads (kind, created_by) values ('private', auth.uid()) returning id into t;
    insert into chat_members (thread_id, user_id) values (t, auth.uid()), (t, other);
  end if;
  return t;
end $$;

create or replace function create_group(p_title text, p_usernames text[]) returns uuid language plpgsql security definer set search_path = public as $$
declare t uuid; u text; other uuid;
begin
  insert into chat_threads (kind, title, created_by) values ('group', p_title, auth.uid()) returning id into t;
  insert into chat_members (thread_id, user_id) values (t, auth.uid());
  foreach u in array p_usernames loop
    select id into other from profiles where lower(username) = lower(ltrim(trim(u), '@'));
    if other is null then raise exception 'No user with username %', u; end if;
    insert into chat_members (thread_id, user_id) values (t, other) on conflict do nothing;
  end loop;
  return t;
end $$;

do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table chat_messages;
  end if;
exception when others then null; end $$;

-- ===== FEEDBACK INBOX (read it in Supabase -> Table editor -> feedback) =====
create table if not exists feedback (
  id uuid primary key default gen_random_uuid(),
  user_id uuid default auth.uid() references profiles(id) on delete set null,
  workspace_id uuid,
  kind text not null check (kind in ('support','feature','interface','bug')),
  subject text not null,
  body text not null check (length(body) <= 4000),
  created_at timestamptz default now()
);
alter table feedback enable row level security;
drop policy if exists "feedback insert" on feedback;
create policy "feedback insert" on feedback for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "feedback read own" on feedback;
create policy "feedback read own" on feedback for select to authenticated using (user_id = auth.uid());

-- ===== SAMPLE DATA + ACCOUNT DELETION =====
create or replace function create_sample_workspace() returns uuid language plpgsql security definer set search_path = public as $$
declare w uuid; c1 uuid; c2 uuid; c3 uuid; i1 uuid; p1 uuid; p2 uuid; d int;
begin
  w := create_workspace('Sri Rama Temple Trust [demo]');
  update workspaces set is_demo = true, monthly_budget = 60000 where id = w;
  select id into c1 from categories where workspace_id = w and name = 'Vegetables & Annadanam';
  select id into c2 from categories where workspace_id = w and name = 'Puja Supplies';
  select id into c3 from categories where workspace_id = w and name = 'Donation';
  update categories set monthly_limit = 25000 where id = c1;
  update categories set monthly_limit = 15000 where id = c2;
  insert into items (workspace_id, category_id, name) values (w, c1, 'Rice') returning id into i1;
  insert into people (workspace_id, name) values (w, 'Ramesh') returning id into p1;
  insert into people (workspace_id, name) values (w, 'Sita Devi') returning id into p2;
  for d in 0..6 loop
    insert into entries (workspace_id, type, entry_date, amount, category_id, item_id, person_id, payment_mode, note, created_by)
    values (w, 'expense', current_date - d, 800 + d * 150, c1, i1, p1, case when d % 2 = 0 then 'UPI' else 'Cash' end, 'Sample purchase', auth.uid());
  end loop;
  insert into entries (workspace_id, type, entry_date, amount, category_id, person_id, payment_mode, note, claim_status, created_by)
    values (w, 'expense', current_date - 1, 1200, c2, p2, 'Cash', 'Flowers & incense (own pocket)', 'submitted', auth.uid());
  insert into entries (workspace_id, type, entry_date, amount, category_id, person_id, payment_mode, reference_no, created_by)
    values (w, 'income', current_date, 5000, c3, p2, 'UPI', 'R-1001', auth.uid());
  return w;
end $$;

create or replace function remove_sample_data() returns void language sql security definer set search_path = public as $$
  delete from workspaces where is_demo and ws_role(id) = 'owner'
$$;

create or replace function delete_account() returns void language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from members m where m.user_id = auth.uid() and m.role = 'owner'
             and exists (select 1 from members o where o.workspace_id = m.workspace_id and o.user_id <> auth.uid())) then
    raise exception 'You own a workspace that has other members. Delete that workspace or remove the members first.';
  end if;
  delete from workspaces where id in (select workspace_id from members where user_id = auth.uid() and role = 'owner');
  delete from auth.users where id = auth.uid();
end $$;

-- idempotent-policies

-- ======================================================================
-- 20260101000002_storage_usage.sql
-- ======================================================================
-- Storage meter for the free plan (1 GB of files). Run after 002_store_chats.sql.
create or replace function storage_usage_total() returns bigint
language plpgsql security definer set search_path = public, storage as $$
begin
  if not exists (select 1 from members where user_id = auth.uid() and role in ('owner','admin')) then
    raise exception 'Only owners and admins can see storage usage';
  end if;
  return coalesce((select sum((metadata->>'size')::bigint) from storage.objects where bucket_id = 'receipts'), 0);
end $$;

-- ======================================================================
-- 20260101000003_chat_thread_list.sql
-- ======================================================================
-- The chats screen asks for every thread it may show in one call: the workspace thread
-- (created on first use) plus every private/group thread the signed-in user belongs to.
-- security definer so the lookup can read chat_members for other people in the same thread.
create or replace function list_chat_threads(p_ws uuid) returns setof chat_threads
language plpgsql security definer set search_path = public as $$
begin
  if not is_member(p_ws) then raise exception 'Not a member'; end if;
  perform ensure_workspace_thread(p_ws);
  return query
    select th.* from chat_threads th
    where (th.kind = 'workspace' and th.workspace_id = p_ws)
       or exists (select 1 from chat_members cm where cm.thread_id = th.id and cm.user_id = auth.uid());
end $$;

-- ======================================================================
-- 20260101000004_hardening.sql
-- ======================================================================
-- ExpenseFlow v2.2 — security and housekeeping hardening.
-- Run AFTER 20260101000003_chat_thread_list.sql (SQL Editor -> New query -> paste -> Run).
-- Safe to run again.
--
-- What this fixes, and why each one matters:
--   1. An invitation could be intercepted: members may write their own profile row, and invitations
--      were resolved through profiles.email.
--   2. add_member accepted any role, including 'owner', which the members policies otherwise forbid.
--   3. Creating or joining a set of books needed no confirmed email address.
--   4. The photo bucket had no size or file-type limit at all.
--   5. The storage meter reported every workspace's photos to every admin.
--   6. A deleted workspace left its audit log behind for ever.
--   7. Indexes for the filters the screens actually run.

-- ----------------------------------------------------------------------------------------
-- 1. profiles.email belongs to Supabase Auth, not to the member
-- ----------------------------------------------------------------------------------------
-- "profiles update own" allows a member to write any column of their own row, and add_member used
-- to look invitees up by profiles.email. Together that was enough to be invited in someone else's
-- place: set your own email to the treasurer's address, then wait for an admin to add "them".
-- Column privileges are the narrow fix — the client may still edit the three columns the Settings
-- screen offers, and nothing else. A column added later is read-only until it is listed here.
revoke update on profiles from authenticated;
revoke update on profiles from anon;
grant update (full_name, username, advanced) on profiles to authenticated;

-- The address does legitimately change when a user changes it in Supabase Auth, which is the only
-- place it can be changed. security definer, so this write is not subject to the grants above.
create or replace function sync_profile_email() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update profiles set email = new.email where id = new.id and email is distinct from new.email;
  return new;
end $$;
drop trigger if exists on_auth_user_email_changed on auth.users;
create trigger on_auth_user_email_changed after update of email on auth.users
  for each row execute function sync_profile_email();

-- ----------------------------------------------------------------------------------------
-- 2 + 3. Invitations resolve against the authoritative, confirmed address
-- ----------------------------------------------------------------------------------------
create or replace function email_confirmed() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from auth.users where id = auth.uid() and email_confirmed_at is not null)
$$;

create or replace function add_member(p_ws uuid, p_email text, p_role text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can add members'; end if;
  if not email_confirmed() then
    raise exception 'Please confirm your own email address first — check your inbox for the link.';
  end if;
  -- 'owner' is deliberately absent: the members policies forbid handing the role out, and this
  -- function used to be the way round that, because its ON CONFLICT could overwrite any role.
  if p_role not in ('admin','editor','viewer') then
    raise exception 'Role must be admin, editor or viewer';
  end if;
  -- auth.users, not profiles: that column is Supabase's own and no member can write it. Requiring
  -- a confirmed address also proves the invitee actually holds the mailbox being invited.
  select id into u from auth.users
    where lower(email) = lower(trim(p_email)) and email_confirmed_at is not null;
  if u is null then
    raise exception 'No confirmed account with that email. Ask them to sign up and click the link in their confirmation email first.';
  end if;
  insert into members (workspace_id, user_id, role) values (p_ws, u, p_role)
  on conflict (workspace_id, user_id) do update set role = excluded.role
    where members.role <> 'owner';   -- never demote or overwrite the owner
end $$;

create or replace function create_workspace(p_name text, p_org text default 'Temple') returns uuid
language plpgsql security definer set search_path = public as $$
declare w uuid; n text;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if not email_confirmed() then
    raise exception 'Please confirm your email address first — check your inbox for the link.';
  end if;
  insert into workspaces (name, org_type, created_by) values (p_name, p_org, auth.uid()) returning id into w;
  insert into members (workspace_id, user_id, role) values (w, auth.uid(), 'owner');
  foreach n in array array['Groceries & Provisions','Vegetables & Annadanam','Puja Supplies','Utilities','Maintenance & Repairs','Festival & Events','Travel','Printing & Stationery','Salaries & Honorarium','Suspense','Other'] loop
    insert into categories (workspace_id, name, kind) values (w, n, 'expense'); end loop;
  foreach n in array array['Donation','Hundi','Seva','Other Income'] loop
    insert into categories (workspace_id, name, kind) values (w, n, 'income'); end loop;
  perform seed_default_items(w);          -- categories alone left every Item dropdown empty
  return w;
end $$;

-- ----------------------------------------------------------------------------------------
-- 4. The photo bucket enforces its own size and type limits
-- ----------------------------------------------------------------------------------------
-- Policies decide *who* may upload, never *what*. Without these the bucket accepted a file of any
-- type and any size from any member — the previous Firebase edition refused anything over 3 MB or
-- not an image/PDF, and that guarantee was lost in the move.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('receipts', 'receipts', false, 3145728,
        array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- ----------------------------------------------------------------------------------------
-- 5. The storage meter counts only the workspaces you manage
-- ----------------------------------------------------------------------------------------
create or replace function storage_usage_total() returns bigint
language plpgsql security definer set search_path = public, storage as $$
declare mine text[];
begin
  select coalesce(array_agg(workspace_id::text), '{}') into mine
    from members where user_id = auth.uid() and role in ('owner','admin');
  if array_length(mine, 1) is null then
    raise exception 'Only owners and admins can see storage usage';
  end if;
  -- Previously this summed the whole bucket, so one temple's gauge included every other
  -- temple's photos on the same project.
  return coalesce((select sum((metadata->>'size')::bigint) from storage.objects
                   where bucket_id = 'receipts' and (storage.foldername(name))[1] = any(mine)), 0);
end $$;

-- ----------------------------------------------------------------------------------------
-- 6. A deleted workspace takes its audit log with it
-- ----------------------------------------------------------------------------------------
-- entry_log deliberately has no foreign key to workspaces: the BEFORE DELETE trigger on entries
-- writes a row while the workspace is already on its way out, and a key would make deleting a
-- workspace fail outright. An AFTER DELETE trigger runs once the cascade has finished, so it can
-- clear up both the old rows and the ones the cascade just wrote.
create or replace function purge_workspace_log() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from entry_log where workspace_id = old.id;
  return old;
end $$;
drop trigger if exists workspaces_purge_log on workspaces;
create trigger workspaces_purge_log after delete on workspaces
  for each row execute function purge_workspace_log();

-- ----------------------------------------------------------------------------------------
-- 7. Deleting a workspace must not be blocked by its own stock history
-- ----------------------------------------------------------------------------------------
-- The stock guard refuses to remove a stock-in that later stock-outs depend on. During a cascade
-- (deleting a workspace, a store, an item, or closing an account) the rows go in an order Postgres
-- chooses, so that guard would fire part-way through a consistent deletion and abort the lot:
-- any workspace that had ever used the Store could not be deleted at all.
--
-- Deferring it to commit time fixes both cases. By then the cascade has finished, so either the
-- item has gone with it — nothing left to go negative — or this was a single deletion and the
-- remaining movements are the final answer.
create or replace function guard_stock_delete() returns trigger
language plpgsql security definer set search_path = public as $$
declare remaining int;
begin
  -- The item itself is being removed, so its running total no longer means anything.
  if not exists (select 1 from store_items where id = old.store_item_id) then return null; end if;
  select coalesce(sum(case when direction = 'in' then qty else -qty end), 0) into remaining
    from stock_moves where store_item_id = old.store_item_id;
  if remaining < 0 then
    raise exception 'Cannot delete: later stock-outs depend on this stock-in';
  end if;
  return null;
end $$;
drop trigger if exists stock_guard_delete on stock_moves;
create constraint trigger stock_guard_delete after delete on stock_moves
  deferrable initially deferred for each row execute function guard_stock_delete();

-- ----------------------------------------------------------------------------------------
-- 8. Housekeeping
-- ----------------------------------------------------------------------------------------
-- The form caps the subject at 200 characters; only the database can insist on it.
alter table feedback drop constraint if exists feedback_subject_len;
alter table feedback add constraint feedback_subject_len check (length(subject) between 1 and 200);

-- Indexes for the filters the screens run: claims, a member restricted to their own entries,
-- the daily/monthly report, the bank list, one entry's history, and the "bills missing" count.
create index if not exists entries_ws_claim        on entries (workspace_id, claim_status) where claim_status is not null;
create index if not exists entries_ws_creator_date on entries (workspace_id, created_by, entry_date desc);
create index if not exists entries_ws_type_date    on entries (workspace_id, type, entry_date);
create index if not exists entries_ws_bill_missing on entries (workspace_id) where receipt_available and bill_path is null;
create index if not exists bank_ws_date            on bank_transactions (workspace_id, txn_date desc);
create index if not exists entry_log_entry         on entry_log (workspace_id, entry_id, at desc);

-- ---------------------------------------------------------------------------
-- Default items under each seeded category.
--
-- create_workspace seeded the categories but nothing beneath them, so the Add-entry
-- dialog's Item dropdown sat disabled on "No items" for every category until an admin
-- added them one at a time in Settings. These are the usual ones for a temple; an admin
-- can still delete or add to them. Idempotent, so it is also the backfill for a workspace
-- created before this existed:  select seed_default_items('<workspace-id>');
create or replace function seed_default_items(p_ws uuid) returns void
language plpgsql security definer set search_path = public as $$
declare seed jsonb := '{
  "Groceries & Provisions":  ["Rice","Wheat & Flour","Dal & Pulses","Sugar & Jaggery","Spices","Oil & Ghee"],
  "Vegetables & Annadanam":  ["Vegetables","Fruits","Milk & Curd","Rice","Cooking Gas"],
  "Puja Supplies":           ["Flowers & Garlands","Incense & Camphor","Ghee for Lamps","Tulsi","Kumkum & Chandan","Coconut & Banana"],
  "Utilities":               ["Electricity","Water","Gas Cylinder","Internet & Phone"],
  "Maintenance & Repairs":   ["Plumbing","Electrical","Painting","Carpentry","Cleaning Supplies"],
  "Festival & Events":       ["Decorations","Prasadam Distribution","Sound & Lighting","Pandal & Tent","Invitations"],
  "Travel":                  ["Fuel","Auto & Taxi","Train & Bus"],
  "Printing & Stationery":   ["Receipt Books","Banners & Posters","Office Stationery"],
  "Salaries & Honorarium":   ["Pujari Honorarium","Cook","Staff Salary","Security"],
  "Donation":                ["General Donation","Annadanam Donation","Gaushala Donation","Festival Donation"],
  "Hundi":                   ["Main Hundi","Gaushala Hundi"],
  "Seva":                    ["Annadanam Seva","Archana Seva","Abhishekam Seva","Vastra Seva"]
}'::jsonb;
  k text; v jsonb; cid uuid;
begin
  if not can_manage(p_ws) then raise exception 'Only an owner or admin may seed items'; end if;
  for k, v in select key, value from jsonb_each(seed) loop
    -- Only the categories this workspace actually kept; a deleted one is not recreated.
    select id into cid from categories where workspace_id = p_ws and name = k limit 1;
    if cid is not null then
      insert into items (workspace_id, category_id, name)
      select p_ws, cid, x from jsonb_array_elements_text(v) as x
      on conflict (category_id, name) do nothing;
    end if;
  end loop;
end $$;
revoke all on function seed_default_items(uuid) from public;
grant execute on function seed_default_items(uuid) to authenticated;

-- ======================================================================
-- 20260101000005_vouchers.sql
-- ======================================================================
-- ExpenseFlow v2.3 — numbered vouchers (Change 3A of the accounting module).
-- Run AFTER 20260101000004_hardening.sql (SQL Editor -> New query -> paste -> Run).
-- Safe to run again.
--
-- What this adds:
--   1. Every entry dated on or after the workspace's `vouchers_from` (1 November 2026) becomes a
--      numbered voucher:  <financial year>/<type>/<month>/V<serial>   e.g. 2026-2027/BV/11/V001
--        CV  cash voucher      (expense paid in cash)
--        BV  bank voucher      (expense paid any other way: UPI, bank transfer, cheque, card)
--        CR  cash receipt      (income received in cash)
--        BR  bank receipt      (income received any other way)
--        JV  journal voucher   (NEW — no cash or bank moves; see 3 below)
--      The financial year runs April–March. The serial restarts every month, separately for each
--      type. Numbers are handed out by a trigger, never by the browser, so two people saving at the
--      same moment can never receive the same one.
--   2. Entries already made in November 2026 are numbered by this migration, in date order.
--   3. Journal vouchers: an entry of type 'journal' debits one head and credits another (or credits
--      "Outstanding expenses" for a bill that has not been paid yet). Only owners and admins may
--      create, change or delete one.
--   4. `no_bill` marks an expense that has no bill — a self-voucher. It is derived, so it can never
--      disagree with the "Receipt / bill available?" answer and the bill photo.

-- ----------------------------------------------------------------------------------------
-- 1. Where the numbering starts
-- ----------------------------------------------------------------------------------------
-- Per workspace, so another centre using the same project can pick its own date (or NULL = never).
alter table workspaces add column if not exists vouchers_from date default date '2026-11-01';

-- ----------------------------------------------------------------------------------------
-- 2. Entry columns
-- ----------------------------------------------------------------------------------------
alter table entries add column if not exists voucher_type  text check (voucher_type in ('CV','BV','CR','BR','JV'));
alter table entries add column if not exists voucher_fy    text;      -- '2026-2027'
alter table entries add column if not exists voucher_month smallint;  -- calendar month of the entry date, 1-12
alter table entries add column if not exists voucher_seq   integer;
alter table entries add column if not exists voucher_no    text;      -- '2026-2027/BV/11/V001'

alter table entries add column if not exists jv_kind text check (jv_kind in ('unpaid_bill','transfer','correction'));
alter table entries add column if not exists dr_category_id uuid references categories(id);   -- NO ACTION: a head that has journal postings cannot be deleted
alter table entries add column if not exists cr_category_id uuid references categories(id);

-- An expense with no bill: nothing attached and "bill available?" answered No. A bill that is
-- promised but not yet uploaded (receipt_available and no photo) is a different thing — that one
-- is still "Bills missing".
alter table entries add column if not exists no_bill boolean
  generated always as (type = 'expense' and not receipt_available and bill_path is null) stored;

alter table entries drop constraint if exists entries_type_check;
alter table entries drop constraint if exists entries_type_ok;
alter table entries add constraint entries_type_ok check (type in ('expense','income','journal'));

-- A journal voucher is a positive amount moved from one head to another, with a narration saying why. 'unpaid_bill' credits the
-- liability "Outstanding expenses", which is not one of the workspace's categories, so it has no
-- credit head of its own. Nothing else may carry journal fields.
alter table entries drop constraint if exists entries_journal_shape;
alter table entries add constraint entries_journal_shape check (
  (type = 'journal' and amount > 0 and length(btrim(coalesce(note, ''))) > 0 and jv_kind is not null and dr_category_id is not null and (
     (jv_kind = 'unpaid_bill' and cr_category_id is null)
     or (jv_kind <> 'unpaid_bill' and cr_category_id is not null and cr_category_id <> dr_category_id)))
  or (type <> 'journal' and jv_kind is null and dr_category_id is null and cr_category_id is null)
);

create unique index if not exists entries_voucher_no on entries (workspace_id, voucher_no) where voucher_no is not null;

-- ----------------------------------------------------------------------------------------
-- 3. The serial counters
-- ----------------------------------------------------------------------------------------
-- One row per (workspace, financial year, type, month). Only the trigger below touches it:
-- row level security is on and there is no policy, so no browser request can read or write it.
create table if not exists voucher_counters (
  workspace_id uuid not null references workspaces(id) on delete cascade,
  vfy          text not null,
  vkind        text not null,
  vmonth       smallint not null,
  last         integer not null default 0,
  primary key (workspace_id, vfy, vkind, vmonth)
);
alter table voucher_counters enable row level security;

-- ----------------------------------------------------------------------------------------
-- 4. Numbering
-- ----------------------------------------------------------------------------------------
-- April–March: 2026-11-19 -> '2026-2027', 2027-02-10 -> '2026-2027', 2027-04-01 -> '2027-2028'.
create or replace function voucher_fy(d date) returns text language sql immutable as $$
  select case when extract(month from d) >= 4
              then extract(year from d)::int     || '-' || (extract(year from d)::int + 1)
              else (extract(year from d)::int - 1) || '-' || extract(year from d)::int end
$$;

-- Cash is cash; UPI, bank transfer, cheque, card and anything else passes through a bank.
create or replace function voucher_kind(p_type text, p_mode text) returns text language sql immutable as $$
  select case p_type
    when 'journal' then 'JV'
    when 'expense' then case when lower(btrim(p_mode)) = 'cash' then 'CV' else 'BV' end
    else                case when lower(btrim(p_mode)) = 'cash' then 'CR' else 'BR' end
  end
$$;

create or replace function assign_voucher() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  from_date date; k text; fy text; m int; n int;
begin
  -- These columns belong to the database. Whatever a client sent is thrown away: an insert starts
  -- blank, and an update keeps what was there unless the number has to change (below).
  if tg_op = 'UPDATE' then
    new.voucher_type := old.voucher_type;   new.voucher_fy  := old.voucher_fy;
    new.voucher_month := old.voucher_month; new.voucher_seq := old.voucher_seq;
    new.voucher_no := old.voucher_no;
  else
    new.voucher_type := null; new.voucher_fy := null; new.voucher_month := null;
    new.voucher_seq := null;  new.voucher_no := null;
  end if;

  select vouchers_from into from_date from workspaces where id = new.workspace_id;
  if from_date is null or new.entry_date < from_date then
    -- Before the accounting module starts (or this workspace has not switched it on): no voucher.
    new.voucher_type := null; new.voucher_fy := null; new.voucher_month := null;
    new.voucher_seq := null;  new.voucher_no := null;
    return new;
  end if;

  k  := voucher_kind(new.type, new.payment_mode);
  fy := voucher_fy(new.entry_date);
  m  := extract(month from new.entry_date)::int;

  if new.voucher_no is not null and new.voucher_type = k and new.voucher_fy = fy and new.voucher_month = m then
    return new;   -- nothing the number is built from has changed, so the number stays
  end if;

  -- First number, or the entry moved to another type / month / year (cash became UPI, the date was
  -- corrected). It is issued a new number from the right series; the old one is never reused, and
  -- is kept in entry_log, which snapshots the row before every update.
  insert into voucher_counters as c (workspace_id, vfy, vkind, vmonth, last)
    values (new.workspace_id, fy, k, m, 1)
    on conflict (workspace_id, vfy, vkind, vmonth) do update set last = c.last + 1
    returning c.last into n;

  new.voucher_type  := k;
  new.voucher_fy    := fy;
  new.voucher_month := m;
  new.voucher_seq   := n;
  -- lpad would truncate past 999, so only pad the short ones.
  new.voucher_no    := fy || '/' || k || '/' || lpad(m::text, 2, '0') || '/V'
                       || case when n < 100 then lpad(n::text, 3, '0') else n::text end;
  return new;
end $$;
revoke all on function assign_voucher() from public;

-- Alphabetically after entries_log, which stamps updated_at and writes the history row first.
drop trigger if exists entries_voucher on entries;
create trigger entries_voucher before insert or update on entries
  for each row execute function assign_voucher();

-- ----------------------------------------------------------------------------------------
-- 5. Number the entries that already exist (the November ones)
-- ----------------------------------------------------------------------------------------
-- Oldest first, so V001 is the earliest of its month. entries_log is paused so this housekeeping
-- does not show up as an "updated" line in every entry's history; updated_at is left alone too.
-- Already-numbered entries are skipped, so running this again changes nothing.
alter table entries disable trigger entries_log;
do $$
declare r record;
begin
  for r in
    select e.id from entries e join workspaces w on w.id = e.workspace_id
     where w.vouchers_from is not null and e.entry_date >= w.vouchers_from and e.voucher_no is null
     order by e.workspace_id, e.entry_date, e.created_at, e.id
  loop
    update entries set voucher_no = null where id = r.id;   -- the trigger does the numbering
  end loop;
end $$;
alter table entries enable trigger entries_log;

-- ----------------------------------------------------------------------------------------
-- 6. Only owners and admins handle journal vouchers
-- ----------------------------------------------------------------------------------------
-- Same rules as before for everything else; a journal is additionally closed to editors, whose
-- own-entry branch now excludes it.
drop policy if exists "entries insert" on entries;
create policy "entries insert" on entries for insert to authenticated
  with check (can_write(workspace_id) and created_by = auth.uid() and (type <> 'journal' or can_manage(workspace_id)));

drop policy if exists "entries update" on entries;
create policy "entries update" on entries for update to authenticated
  using (can_manage(workspace_id)
         or (can_write(workspace_id) and created_by = auth.uid() and type <> 'journal' and (claim_status is null or claim_status = 'submitted')))
  with check (can_manage(workspace_id)
         or (can_write(workspace_id) and created_by = auth.uid() and type <> 'journal' and (claim_status is null or claim_status = 'submitted')));

drop policy if exists "entries delete" on entries;
create policy "entries delete" on entries for delete to authenticated
  using (can_manage(workspace_id)
         or (can_write(workspace_id) and created_by = auth.uid() and type <> 'journal' and (claim_status is null or claim_status = 'submitted')));

-- ======================================================================
-- 20260101000006_books.sql
-- ======================================================================
-- ExpenseFlow v2.4 — books and reports (Change 3B of the accounting module).
-- Run AFTER 20260101000005_vouchers.sql (SQL Editor -> New query -> paste -> Run).
-- Safe to run again.
--
-- The reports themselves are computed in the app from the numbered vouchers (lib/accounts.ts), so
-- this migration only adds what the vouchers do not already say:
--   1. Which of the three books a head belongs to (Temple / Goshala / Books), whether it is capital
--      spending rather than an expense, and whether it sits in the Construction section.
--   2. Which bank account a bank voucher or receipt went through.
--   3. Which unpaid-bill journal a payment settles, so paying a bill that was already booked as an
--      expense is not counted twice.
--   4. Opening balances, for the balance-sheet accounts Prabhu will supply later.

-- ----------------------------------------------------------------------------------------
-- 1. Heads: book, capital, construction
-- ----------------------------------------------------------------------------------------
alter table categories add column if not exists book text not null default 'temple' check (book in ('temple','goshala','books'));
alter table categories add column if not exists is_capital boolean not null default false;   -- capital spending: an asset, not charged to expenses
alter table categories add column if not exists section text check (section in ('construction'));

-- Sensible defaults from the name, for heads that already exist and heads added later. They are
-- only defaults: Accounts -> Setup changes any of them, and an UPDATE is never second-guessed.
create or replace function categories_default_books() returns trigger language plpgsql as $$
begin
  if new.book = 'temple' then
    if new.name ~* 'g(au|o)s(h)?ala' then new.book := 'goshala';
    elsif new.name ~* 'purchase of books?|books? purchase|^books?$' then new.book := 'books'; end if;
  end if;
  if new.kind = 'expense' and new.name ~* 'construction' then
    if new.section is null then new.section := 'construction'; end if;
    if not new.is_capital then new.is_capital := true; end if;
  elsif new.kind = 'expense' and new.name ~* 'fixed assets?' and not new.is_capital then
    new.is_capital := true;
  end if;
  return new;
end $$;
drop trigger if exists categories_defaults on categories;
create trigger categories_defaults before insert on categories for each row execute function categories_default_books();

update categories set book = 'goshala' where book = 'temple' and name ~* 'g(au|o)s(h)?ala';
update categories set book = 'books'   where book = 'temple' and name ~* 'purchase of books?|books? purchase|^books?$';
update categories set section = 'construction', is_capital = true where kind = 'expense' and name ~* 'construction' and section is null;
update categories set is_capital = true where kind = 'expense' and name ~* 'fixed assets?' and not is_capital;

-- ----------------------------------------------------------------------------------------
-- 2. Bank accounts
-- ----------------------------------------------------------------------------------------
create table if not exists bank_accounts (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 80),
  created_at timestamptz default now(),
  unique (workspace_id, name)
);
alter table bank_accounts enable row level security;
drop policy if exists "bank accounts read" on bank_accounts;
create policy "bank accounts read" on bank_accounts for select to authenticated using (is_member(workspace_id));
drop policy if exists "bank accounts write" on bank_accounts;
create policy "bank accounts write" on bank_accounts for all to authenticated
  using (can_manage(workspace_id)) with check (can_manage(workspace_id));

-- NO ACTION: a bank account that vouchers went through cannot be deleted.
alter table entries add column if not exists bank_account_id uuid references bank_accounts(id);

-- ----------------------------------------------------------------------------------------
-- 3. Paying a bill that was booked by a journal
-- ----------------------------------------------------------------------------------------
-- A journal of kind 'unpaid_bill' has already charged the expense and credited "Outstanding
-- expenses". The payment that follows must clear that liability, not charge the expense again.
-- NO ACTION: a journal that has payments against it cannot be deleted.
alter table entries add column if not exists settles_entry_id uuid references entries(id);
create index if not exists entries_settles on entries (settles_entry_id) where settles_entry_id is not null;

create or replace function check_entry_links() returns trigger
language plpgsql security definer set search_path = public as $$
declare jv_amount numeric; paid numeric;
begin
  -- A bank account only means something for money that went through a bank, and must be ours.
  if new.type = 'journal' or lower(btrim(new.payment_mode)) = 'cash' then
    new.bank_account_id := null;
  elsif new.bank_account_id is not null
        and not exists (select 1 from bank_accounts b where b.id = new.bank_account_id and b.workspace_id = new.workspace_id) then
    raise exception 'That bank account belongs to a different set of books';
  end if;

  -- Settling an unpaid bill: owners and admins only (editors cannot even see the journals).
  if new.settles_entry_id is not null then
    if new.type <> 'expense' then raise exception 'Only an expense can settle an unpaid bill'; end if;
    if not can_manage(new.workspace_id) then raise exception 'Only owners and admins can settle an unpaid bill'; end if;
    select amount into jv_amount from entries
     where id = new.settles_entry_id and workspace_id = new.workspace_id and type = 'journal' and jv_kind = 'unpaid_bill'
       for update;                                   -- serialise two people paying the same bill
    if not found then raise exception 'That is not an unpaid-bill journal voucher of this workspace'; end if;
    select coalesce(sum(amount), 0) into paid from entries where settles_entry_id = new.settles_entry_id and id <> new.id;
    if paid + new.amount > jv_amount then
      raise exception 'That is more than is still unpaid on this bill (% of % already paid)', paid, jv_amount;
    end if;
  end if;

  -- The other way round: an unpaid-bill journal cannot be cut below what has been paid against it.
  if tg_op = 'UPDATE' and new.type = 'journal' then
    select coalesce(sum(amount), 0) into paid from entries where settles_entry_id = new.id;
    if paid > new.amount then raise exception 'Payments of % are already recorded against this journal', paid; end if;
  end if;
  return new;
end $$;
revoke all on function check_entry_links() from public;
-- Alphabetically before entries_log and entries_voucher, which see the cleaned-up row.
drop trigger if exists entries_links on entries;
create trigger entries_links before insert or update on entries for each row execute function check_entry_links();

-- ----------------------------------------------------------------------------------------
-- 4. Opening balances
-- ----------------------------------------------------------------------------------------
-- One signed amount per book and account: debit positive, credit negative. `account` is a fixed
-- name for the standing accounts, or bank:<id> / head:<id> for a bank account or a head.
-- Accounting starts on workspaces.vouchers_from, so these say where each account stood on that day
-- (and, for income and expense heads, what had already accrued earlier in that financial year).
create table if not exists opening_balances (
  workspace_id uuid not null references workspaces(id) on delete cascade,
  book text not null check (book in ('temple','goshala','books')),
  account text not null check (
    account in ('cash','loans_advances','bbt_recoverable','capital_fund','loans_received','outstanding')
    or account ~ '^(bank|head):[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
  amount numeric(14,2) not null,
  primary key (workspace_id, book, account)
);
alter table opening_balances enable row level security;
drop policy if exists "opening read" on opening_balances;
create policy "opening read" on opening_balances for select to authenticated using (can_manage(workspace_id));
drop policy if exists "opening write" on opening_balances;
create policy "opening write" on opening_balances for all to authenticated
  using (can_manage(workspace_id)) with check (can_manage(workspace_id));

-- ======================================================================
-- 20260101000007_week_settlement.sql
-- ======================================================================
-- ExpenseFlow v2.5 — weekly settlement (Change 3C of the accounting module).
-- Run AFTER 20260101000006_books.sql (SQL Editor -> New query -> paste -> Run).
-- Safe to run again.
--
-- A calendar week (Monday to Sunday) is "settled" when:
--   1. bank matched          every bank voucher of the week is matched to a statement row, and no
--                            statement row of the week is left unmatched
--   2. cash counted          the cash in hand was counted at the end of the week and agrees with the
--                            cash book
--   3. trial balance tallies for every book
--   4. bills attached        no expense of the week is still waiting for its bill
--
-- Checks 1, 3 and 4 are worked out from the vouchers every time (lib/settlement.ts); only the cash
-- count and the act of settling are written down, here. Settling locks nothing — there is no
-- month-locking — it records that the week was checked, and the screen says so if a week that was
-- settled has since changed.

create table if not exists week_settlements (
  workspace_id uuid not null references workspaces(id) on delete cascade,
  week_start date not null check (extract(isodow from week_start) = 1),   -- a Monday
  cash_counted numeric(14,2) check (cash_counted >= 0),
  cash_note text check (cash_note is null or length(cash_note) <= 500),
  counted_by uuid, counted_at timestamptz,
  settled_by uuid, settled_at timestamptz,
  -- What the week looked like when it was settled, so a later change can be pointed out.
  snapshot jsonb,
  primary key (workspace_id, week_start),
  constraint week_settled_needs_count check (settled_at is null or cash_counted is not null)
);
alter table week_settlements enable row level security;
drop policy if exists "week settlements read" on week_settlements;
create policy "week settlements read" on week_settlements for select to authenticated using (can_manage(workspace_id));
drop policy if exists "week settlements write" on week_settlements;
create policy "week settlements write" on week_settlements for all to authenticated
  using (can_manage(workspace_id)) with check (can_manage(workspace_id));

-- Who counted and who settled is stamped here, never taken from the browser.
create or replace function week_settlements_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
declare india_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  if new.week_start > india_today then raise exception 'That week has not started yet'; end if;

  if tg_op = 'INSERT' or new.cash_counted is distinct from old.cash_counted or new.cash_note is distinct from old.cash_note then
    new.counted_by := case when new.cash_counted is null then null else auth.uid() end;
    new.counted_at := case when new.cash_counted is null then null else now() end;
    -- A new count reopens a settled week: it was settled on the old figure.
    if tg_op = 'UPDATE' and old.settled_at is not null and new.settled_at is not distinct from old.settled_at then
      new.settled_at := null; new.settled_by := null; new.snapshot := null;
    end if;
  else
    new.counted_by := coalesce(old.counted_by, new.counted_by);
    new.counted_at := coalesce(old.counted_at, new.counted_at);
  end if;

  if new.settled_at is not null and (tg_op = 'INSERT' or old.settled_at is null or new.settled_at is distinct from old.settled_at) then
    if new.week_start + 6 > india_today then raise exception 'A week can only be settled once it has ended (on its Sunday or later)'; end if;
    new.settled_at := now(); new.settled_by := auth.uid();
  elsif new.settled_at is null then
    new.settled_by := null; new.snapshot := null;
  end if;
  return new;
end $$;
revoke all on function week_settlements_stamp() from public;
drop trigger if exists week_settlements_stamp on week_settlements;
create trigger week_settlements_stamp before insert or update on week_settlements for each row execute function week_settlements_stamp();

-- ======================================================================
-- 20260101000008_roles.sql
-- ======================================================================
-- ExpenseFlow v2.6 — users and roles (accounting module, change 3D).
-- Run AFTER 20260101000007_week_settlement.sql (SQL Editor -> New query -> paste -> Run). Safe to run again.
--
--   Super admin     everything, in every workspace: can edit and delete any entry, sees every user,
--                   and decides everyone's role (profiles.super_admin; set only through admin_* below)
--   Main accountant sees everything, adds entries and journal vouchers, keeps the books, the bank
--                   statement and the weekly settlement — but cannot edit or delete an entry
--   Entry user      adds entries and sees only their own; cannot edit or delete (the role is 'editor')
--   Full view       a per-member switch (members.see_all) the super admin can turn on for anyone
--
-- Owners and admins keep what they had. Nobody can make themselves a super admin: the column is not
-- writable from the browser, and only an existing super admin may grant it. The very first one is
-- granted with the service key (scripts/bootstrap-super-admin.mjs).

-- ----------------------------------------------------------------------------------------
-- 1. The super admin flag, and the new role
-- ----------------------------------------------------------------------------------------
alter table profiles add column if not exists super_admin boolean not null default false;
-- Column privileges from the hardening migration already keep this column read-only for members;
-- restated so that the rule stays true even if someone re-grants the table later.
revoke update on profiles from authenticated;
grant update (full_name, username, advanced) on profiles to authenticated;

alter table members drop constraint if exists members_role_check;
alter table members add constraint members_role_check check (role in ('owner','admin','accountant','editor','viewer'));

-- ----------------------------------------------------------------------------------------
-- 2. The helpers every policy goes through
-- ----------------------------------------------------------------------------------------
create or replace function is_super_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select super_admin from profiles where id = auth.uid()), false)
$$;

-- A super admin acts as owner of every workspace, whether or not they are a member of it.
create or replace function ws_role(w uuid) returns text language sql stable security definer set search_path = public as $$
  select case when is_super_admin() and exists (select 1 from workspaces where id = w) then 'owner'
              else (select role from members where workspace_id = w and user_id = auth.uid()) end $$;
create or replace function is_member(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where workspace_id = w and user_id = auth.uid())
      or (is_super_admin() and exists (select 1 from workspaces where id = w)) $$;
create or replace function can_write(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ws_role(w) in ('owner','admin','accountant','editor'), false) $$;
create or replace function can_manage(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ws_role(w) in ('owner','admin'), false) $$;
-- The books: journals, ledgers, the bank statement, reconciliation and the weekly settlement.
create or replace function can_account(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ws_role(w) in ('owner','admin','accountant'), false) $$;
create or replace function sees_all(w uuid) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ws_role(w) in ('owner','admin','accountant'), false)
      or exists (select 1 from members where workspace_id = w and user_id = auth.uid() and see_all) $$;

-- ----------------------------------------------------------------------------------------
-- 3. Entries: entry users add, only owners/admins/super admins edit or delete
-- ----------------------------------------------------------------------------------------
drop policy if exists "entries insert" on entries;
create policy "entries insert" on entries for insert to authenticated
  with check (can_write(workspace_id) and created_by = auth.uid() and (type <> 'journal' or can_account(workspace_id)));

drop policy if exists "entries update" on entries;
create policy "entries update" on entries for update to authenticated
  using (can_manage(workspace_id)) with check (can_manage(workspace_id));

drop policy if exists "entries delete" on entries;
create policy "entries delete" on entries for delete to authenticated
  using (can_manage(workspace_id));

-- A photo can be added by anyone who can add an entry, but only removed by someone who may edit one.
drop policy if exists "receipts delete" on storage.objects;
create policy "receipts delete" on storage.objects for delete to authenticated
  using (bucket_id = 'receipts' and can_manage(((storage.foldername(name))[1])::uuid));

-- ----------------------------------------------------------------------------------------
-- 4. The main accountant keeps the books
-- ----------------------------------------------------------------------------------------
drop policy if exists "log read" on entry_log;
create policy "log read" on entry_log for select to authenticated using (can_account(workspace_id));

drop policy if exists "bank all" on bank_transactions;
create policy "bank all" on bank_transactions for all to authenticated
  using (can_account(workspace_id)) with check (can_account(workspace_id));

drop policy if exists "week settlements read" on week_settlements;
create policy "week settlements read" on week_settlements for select to authenticated using (can_account(workspace_id));
drop policy if exists "week settlements write" on week_settlements;
create policy "week settlements write" on week_settlements for all to authenticated
  using (can_account(workspace_id)) with check (can_account(workspace_id));

-- Opening balances are read for every report; changing them stays with owners and admins.
drop policy if exists "opening read" on opening_balances;
create policy "opening read" on opening_balances for select to authenticated using (can_account(workspace_id));

-- Paying an unpaid bill is part of keeping the books, so the accountant may do it too.
create or replace function check_entry_links() returns trigger
language plpgsql security definer set search_path = public as $$
declare jv_amount numeric; paid numeric;
begin
  if new.type = 'journal' or lower(btrim(new.payment_mode)) = 'cash' then
    new.bank_account_id := null;
  elsif new.bank_account_id is not null
        and not exists (select 1 from bank_accounts b where b.id = new.bank_account_id and b.workspace_id = new.workspace_id) then
    raise exception 'That bank account belongs to a different set of books';
  end if;

  if new.settles_entry_id is not null then
    if new.type <> 'expense' then raise exception 'Only an expense can settle an unpaid bill'; end if;
    if not can_account(new.workspace_id) then raise exception 'Only owners, admins and the accountant can settle an unpaid bill'; end if;
    select amount into jv_amount from entries
     where id = new.settles_entry_id and workspace_id = new.workspace_id and type = 'journal' and jv_kind = 'unpaid_bill'
       for update;
    if not found then raise exception 'That is not an unpaid-bill journal voucher of this workspace'; end if;
    select coalesce(sum(amount), 0) into paid from entries where settles_entry_id = new.settles_entry_id and id <> new.id;
    if paid + new.amount > jv_amount then
      raise exception 'That is more than is still unpaid on this bill (% of % already paid)', paid, jv_amount;
    end if;
  end if;

  if tg_op = 'UPDATE' and new.type = 'journal' then
    select coalesce(sum(amount), 0) into paid from entries where settles_entry_id = new.id;
    if paid > new.amount then raise exception 'Payments of % are already recorded against this journal', paid; end if;
  end if;
  return new;
end $$;
revoke all on function check_entry_links() from public;

-- ----------------------------------------------------------------------------------------
-- 5. Things that went by the owner row and must not sweep up a super admin
-- ----------------------------------------------------------------------------------------
-- ws_role() now says 'owner' for a super admin everywhere, so this would have deleted every
-- temple's sample workspace instead of only the caller's own.
create or replace function remove_sample_data() returns void language sql security definer set search_path = public as $$
  delete from workspaces w where w.is_demo
    and exists (select 1 from members m where m.workspace_id = w.id and m.user_id = auth.uid() and m.role = 'owner')
$$;

create or replace function storage_usage_total() returns bigint
language plpgsql security definer set search_path = public, storage as $$
declare mine text[];
begin
  if is_super_admin() then
    select coalesce(array_agg(id::text), '{}') into mine from workspaces;
  else
    select coalesce(array_agg(workspace_id::text), '{}') into mine
      from members where user_id = auth.uid() and role in ('owner','admin');
    if array_length(mine, 1) is null then
      raise exception 'Only owners and admins can see storage usage';
    end if;
  end if;
  return coalesce((select sum((metadata->>'size')::bigint) from storage.objects
                   where bucket_id = 'receipts' and (storage.foldername(name))[1] = any(mine)), 0);
end $$;

drop policy if exists "profiles read" on profiles;
create policy "profiles read" on profiles for select to authenticated using (
  id = auth.uid()
  or is_super_admin()
  or exists (select 1 from members a join members b on a.workspace_id = b.workspace_id where a.user_id = auth.uid() and b.user_id = profiles.id)
  or exists (select 1 from chat_members a join chat_members b on a.thread_id = b.thread_id where a.user_id = auth.uid() and b.user_id = profiles.id));

-- Workspace admins may now hand out the accountant role as well.
create or replace function add_member(p_ws uuid, p_email text, p_role text) returns void
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can add members'; end if;
  if not email_confirmed() and not is_super_admin() then
    raise exception 'Please confirm your own email address first — check your inbox for the link.';
  end if;
  if p_role not in ('admin','accountant','editor','viewer') then
    raise exception 'Role must be admin, accountant, editor or viewer';
  end if;
  select id into u from auth.users
    where lower(email) = lower(trim(p_email)) and email_confirmed_at is not null;
  if u is null then
    raise exception 'No confirmed account with that email. Ask them to sign up and click the link in their confirmation email first.';
  end if;
  insert into members (workspace_id, user_id, role) values (p_ws, u, p_role)
  on conflict (workspace_id, user_id) do update set role = excluded.role
    where members.role <> 'owner';
end $$;

-- ----------------------------------------------------------------------------------------
-- 6. The super admin's Users and Permissions screens
-- ----------------------------------------------------------------------------------------
-- Every change made here is kept, with who made it.
create table if not exists role_log (
  id uuid primary key default gen_random_uuid(),
  at timestamptz not null default now(),
  by_user uuid default auth.uid() references profiles(id) on delete set null,
  user_id uuid references profiles(id) on delete cascade,
  workspace_id uuid references workspaces(id) on delete cascade,
  change text not null
);
create index if not exists role_log_at on role_log (at desc);
alter table role_log enable row level security;
drop policy if exists "role log read" on role_log;
create policy "role log read" on role_log for select to authenticated using (is_super_admin());
-- No insert/update/delete policies: only the functions below write it.

create or replace function admin_list_users()
returns table (id uuid, email text, full_name text, super_admin boolean, confirmed boolean,
               created_at timestamptz, last_sign_in_at timestamptz, memberships jsonb)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_super_admin() then raise exception 'Only a super admin can list the users'; end if;
  return query
    select p.id, u.email::text, p.full_name, p.super_admin, u.email_confirmed_at is not null,
           u.created_at, u.last_sign_in_at,
           coalesce((select jsonb_agg(jsonb_build_object('workspace_id', m.workspace_id, 'workspace', w.name, 'role', m.role,
                                                         'see_all', m.see_all, 'can_download', m.can_download) order by w.name)
                       from members m join workspaces w on w.id = m.workspace_id where m.user_id = p.id), '[]'::jsonb)
      from profiles p join auth.users u on u.id = p.id
     order by p.super_admin desc, lower(coalesce(nullif(p.full_name, ''), u.email));
end $$;

create or replace function admin_set_super_admin(p_user uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_super_admin() then raise exception 'Only a super admin can change who is a super admin'; end if;
  if not exists (select 1 from profiles where id = p_user) then raise exception 'No such user'; end if;
  if not p_on and not exists (select 1 from profiles where super_admin and id <> p_user) then
    raise exception 'There must always be at least one super admin';
  end if;
  update profiles set super_admin = p_on where id = p_user and super_admin is distinct from p_on;
  if found then
    insert into role_log (user_id, change) values (p_user, case when p_on then 'made super admin' else 'super admin removed' end);
  end if;
end $$;

-- Add someone to a workspace, or change their role and switches there.
create or replace function admin_set_member(p_ws uuid, p_user uuid, p_role text, p_see_all boolean default false, p_can_download boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare old members%rowtype;
begin
  if not is_super_admin() then raise exception 'Only a super admin can change permissions here'; end if;
  if p_role not in ('owner','admin','accountant','editor','viewer') then
    raise exception 'Role must be owner, admin, accountant, editor or viewer';
  end if;
  if not exists (select 1 from workspaces where id = p_ws) then raise exception 'No such workspace'; end if;
  if not exists (select 1 from profiles where id = p_user) then raise exception 'No such user'; end if;
  select * into old from members where workspace_id = p_ws and user_id = p_user;
  if old.role = 'owner' and p_role <> 'owner'
     and not exists (select 1 from members where workspace_id = p_ws and role = 'owner' and user_id <> p_user) then
    raise exception 'A workspace needs an owner. Make someone else its owner first.';
  end if;
  insert into members (workspace_id, user_id, role, see_all, can_download) values (p_ws, p_user, p_role, p_see_all, p_can_download)
  on conflict (workspace_id, user_id) do update
    set role = excluded.role, see_all = excluded.see_all, can_download = excluded.can_download;
  if old.user_id is null then
    insert into role_log (user_id, workspace_id, change) values (p_user, p_ws, 'added as ' || p_role);
  elsif (old.role, old.see_all, old.can_download) is distinct from (p_role, p_see_all, p_can_download) then
    insert into role_log (user_id, workspace_id, change) values (p_user, p_ws,
      concat_ws(', ',
        case when old.role <> p_role then 'role ' || old.role || ' → ' || p_role end,
        case when old.see_all <> p_see_all then 'full view ' || case when p_see_all then 'on' else 'off' end end,
        case when old.can_download <> p_can_download then 'download ' || case when p_can_download then 'on' else 'off' end end));
  end if;
end $$;

create or replace function admin_remove_member(p_ws uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r text;
begin
  if not is_super_admin() then raise exception 'Only a super admin can change permissions here'; end if;
  select role into r from members where workspace_id = p_ws and user_id = p_user;
  if r is null then return; end if;
  if r = 'owner' and not exists (select 1 from members where workspace_id = p_ws and role = 'owner' and user_id <> p_user) then
    raise exception 'A workspace needs an owner. Make someone else its owner first.';
  end if;
  delete from members where workspace_id = p_ws and user_id = p_user;
  insert into role_log (user_id, workspace_id, change) values (p_user, p_ws, 'removed (was ' || r || ')');
end $$;

revoke all on function admin_list_users() from public;
revoke all on function admin_set_super_admin(uuid, boolean) from public;
revoke all on function admin_set_member(uuid, uuid, text, boolean, boolean) from public;
revoke all on function admin_remove_member(uuid, uuid) from public;
grant execute on function admin_list_users() to authenticated;
grant execute on function admin_set_super_admin(uuid, boolean) to authenticated;
grant execute on function admin_set_member(uuid, uuid, text, boolean, boolean) to authenticated;
grant execute on function admin_remove_member(uuid, uuid) to authenticated;

-- ======================================================================
-- 20260101000009_daily_report.sql
-- ======================================================================
-- ExpenseFlow v2.7 — the daily report for Mangalarti (accounting module, change 3E).
-- Run AFTER 20260101000008_roles.sql (SQL Editor -> New query -> paste -> Run). Safe to run again.
--
-- Every morning at 3:30 India time — an hour before Mangalarti — the previous day's income and expense
-- go to the temple's Telegram group: one message for all books together, then one each for Temple,
-- Goshala and Books. Each message is, in order: (1) total income and total expense, (2) a breakdown by
-- head, (3) donor names with amounts. A day (or a book) with no entries sends nothing.
--
-- It all runs inside the database, so nothing depends on a server staying awake:
--   * daily_report_text() writes a message; the app's preview calls the very same function.
--   * pg_cron calls run_daily_reports() at 22:00 UTC, which is 03:30 IST (India has no daylight saving).
--   * pg_net posts each message to Telegram's sendMessage.
--   * The bot token lives in the `private` schema, which the browser's API cannot reach at all. It can be
--     set or replaced by an owner/admin, never read back.

-- ----------------------------------------------------------------------------------------
-- 1. Extensions (both are on Supabase's free plan). Skipped where unavailable, e.g. the test database,
--    which brings stand-ins of its own (supabase/tests/stubs.sql).
-- ----------------------------------------------------------------------------------------
do $$ begin
  if exists (select 1 from pg_available_extensions where name = 'pg_net') then create extension if not exists pg_net; end if;
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then create extension if not exists pg_cron; end if;
end $$;

-- ----------------------------------------------------------------------------------------
-- 2. Settings, the secret, and what was sent
-- ----------------------------------------------------------------------------------------
create table if not exists report_settings (
  workspace_id uuid primary key references workspaces(id) on delete cascade,
  enabled boolean not null default false,
  telegram_chat_id text,
  language text not null default 'en' check (language in ('en')),   -- Tamil to follow when Prabhu says
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid() references profiles(id) on delete set null
);
alter table report_settings enable row level security;
drop policy if exists "report settings read" on report_settings;
create policy "report settings read" on report_settings for select to authenticated using (can_manage(workspace_id));
-- Written only through set_daily_report().

create schema if not exists private;
revoke all on schema private from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on schema private from anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'revoke all on schema private from authenticated'; end if;
end $$;
create table if not exists private.report_secrets (
  workspace_id uuid primary key references public.workspaces(id) on delete cascade,
  telegram_token text not null
);
revoke all on private.report_secrets from public;

create table if not exists report_deliveries (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references workspaces(id) on delete cascade,
  report_date date,
  book text check (book in ('all','temple','goshala','books')),
  kind text not null check (kind in ('scheduled','manual','test')),
  message text not null,
  request_id bigint,                 -- pg_net's id; its reply is copied into status/error once it arrives
  status int,
  error text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references profiles(id) on delete set null
);
-- The 3:30 job sends each day's report once, however often it is run.
create unique index if not exists report_deliveries_once on report_deliveries (workspace_id, report_date, book) where kind = 'scheduled';
create index if not exists report_deliveries_recent on report_deliveries (workspace_id, created_at desc);
alter table report_deliveries enable row level security;
drop policy if exists "report deliveries read" on report_deliveries;
create policy "report deliveries read" on report_deliveries for select to authenticated using (can_manage(workspace_id));

-- ----------------------------------------------------------------------------------------
-- 3. Writing the message
-- ----------------------------------------------------------------------------------------
-- Rupees with Indian grouping (₹1,23,456), paise only when there are any.
create or replace function inr(n numeric) returns text language plpgsql immutable as $$
declare whole text := trunc(abs(n))::bigint::text; paise int := round((abs(n) - trunc(abs(n))) * 100); head text; tail text;
begin
  if length(whole) > 3 then
    tail := right(whole, 3); head := left(whole, length(whole) - 3);
    while length(head) > 2 loop tail := right(head, 2) || ',' || tail; head := left(head, length(head) - 2); end loop;
    whole := head || ',' || tail;
  end if;
  return case when n < 0 then '-' else '' end || '₹' || whole || case when paise > 0 then '.' || lpad(paise::text, 2, '0') else '' end;
end $$;

-- The day's income and expense lines of one book ('all' for every book). No permission check here: it is
-- only ever called by the functions below, which check first.
create or replace function _daily_report_rows(p_ws uuid, p_day date, p_book text)
returns table (type text, amount numeric, head text, donor text)
language sql stable security definer set search_path = public as $$
  select e.type, e.amount, coalesce(c.name, 'Uncategorised'), p.name
    from entries e
    left join categories c on c.id = e.category_id
    left join people p on p.id = e.person_id
   where e.workspace_id = p_ws and e.entry_date = p_day and e.type in ('income','expense')
     and (p_book = 'all' or coalesce(c.book, 'temple') = p_book)
$$;
revoke all on function _daily_report_rows(uuid, date, text) from public;

create or replace function _daily_report_text(p_ws uuid, p_day date, p_book text) returns text
language plpgsql stable security definer set search_path = public as $$
declare msg text; inc numeric; exp numeric; n int; r record; title text; label text;
begin
  select count(*), coalesce(sum(x.amount) filter (where x.type = 'income'), 0), coalesce(sum(x.amount) filter (where x.type = 'expense'), 0)
    into n, inc, exp from _daily_report_rows(p_ws, p_day, p_book) x;
  if n = 0 then return null; end if;   -- nothing that day: send nothing

  select name into title from workspaces where id = p_ws;
  label := case p_book when 'all' then 'All books' when 'temple' then 'Temple' when 'goshala' then 'Goshala' else 'Books' end;
  msg := 'Hare Krishna 🙏' || E'\n' || title || ' — Daily report · ' || label || E'\n'
      || to_char(p_day, 'FMDay, FMDD Mon YYYY') || E'\n\n'
      || 'Total income: ' || inr(inc) || E'\n'
      || 'Total expense: ' || inr(exp) || E'\n';

  if inc > 0 then
    msg := msg || E'\nIncome by head\n';
    for r in select x.head, sum(x.amount) s from _daily_report_rows(p_ws, p_day, p_book) x where x.type = 'income'
              group by x.head order by sum(x.amount) desc, x.head loop
      msg := msg || '• ' || r.head || ': ' || inr(r.s) || E'\n';
    end loop;
  end if;
  if exp > 0 then
    msg := msg || E'\nExpense by head\n';
    for r in select x.head, sum(x.amount) s from _daily_report_rows(p_ws, p_day, p_book) x where x.type = 'expense'
              group by x.head order by sum(x.amount) desc, x.head loop
      msg := msg || '• ' || r.head || ': ' || inr(r.s) || E'\n';
    end loop;
  end if;
  if inc > 0 then
    msg := msg || E'\nDonors\n';
    for r in select coalesce(x.donor, 'Name not recorded') d, sum(x.amount) s from _daily_report_rows(p_ws, p_day, p_book) x
              where x.type = 'income' group by x.donor order by x.donor is null, sum(x.amount) desc, x.donor loop
      msg := msg || '• ' || r.d || ': ' || inr(r.s) || E'\n';
    end loop;
  end if;
  -- Telegram's limit is 4096 characters; a day that long is cut, not lost.
  return left(rtrim(msg, E'\n'), 4000);
end $$;
revoke all on function _daily_report_text(uuid, date, text) from public;

-- The messages for one day, in sending order. The app's preview reads exactly this.
create or replace function daily_report_messages(p_ws uuid, p_day date)
returns table (book text, message text) language plpgsql stable security definer set search_path = public as $$
begin
  if not can_account(p_ws) then raise exception 'Only owners, admins and the main accountant can see the daily report'; end if;
  return query
    select b.bk, x.m from unnest(array['all','temple','goshala','books']) with ordinality as b(bk, ord)
      cross join lateral (select _daily_report_text(p_ws, p_day, b.bk) as m) x
     where x.m is not null order by b.ord;
end $$;

-- ----------------------------------------------------------------------------------------
-- 4. Settings: set by owners and admins; the token can be replaced but never read back
-- ----------------------------------------------------------------------------------------
create or replace function daily_report_config(p_ws uuid)
returns table (enabled boolean, telegram_chat_id text, has_token boolean, token_hint text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can see the daily report settings'; end if;
  return query
    select coalesce(s.enabled, false), s.telegram_chat_id, t.telegram_token is not null,
           case when t.telegram_token is null then null
                else split_part(t.telegram_token, ':', 1) || ':…' || right(t.telegram_token, 4) end
      from (select p_ws as w) x
      left join report_settings s on s.workspace_id = x.w
      left join private.report_secrets t on t.workspace_id = x.w;
end $$;

-- p_token: null keeps the saved one, '' removes it.
create or replace function set_daily_report(p_ws uuid, p_enabled boolean, p_chat_id text, p_token text default null) returns void
language plpgsql security definer set search_path = public as $$
declare tok text := nullif(btrim(coalesce(p_token, '')), ''); chat text := nullif(btrim(coalesce(p_chat_id, '')), '');
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can change the daily report'; end if;
  if tok is not null and tok !~ '^[0-9]{5,}:[A-Za-z0-9_-]{30,}$' then
    raise exception 'That does not look like a Telegram bot token (it is the line @BotFather gives, like 123456789:AAF…)';
  end if;
  if chat is not null and chat !~ '^(-?[0-9]{5,}|@[A-Za-z][A-Za-z0-9_]{4,})$' then
    raise exception 'The group chat id is a number such as -1001234567890 (or @channelname)';
  end if;
  if p_token is not null then
    if tok is null then delete from private.report_secrets where workspace_id = p_ws;
    else insert into private.report_secrets (workspace_id, telegram_token) values (p_ws, tok)
         on conflict (workspace_id) do update set telegram_token = excluded.telegram_token; end if;
  end if;
  if p_enabled and (chat is null or not exists (select 1 from private.report_secrets where workspace_id = p_ws)) then
    raise exception 'Add the bot token and the group chat id before switching the daily report on';
  end if;
  insert into report_settings (workspace_id, enabled, telegram_chat_id, updated_at, updated_by)
  values (p_ws, p_enabled, chat, now(), auth.uid())
  on conflict (workspace_id) do update set enabled = excluded.enabled, telegram_chat_id = excluded.telegram_chat_id,
    updated_at = now(), updated_by = auth.uid();
end $$;

-- ----------------------------------------------------------------------------------------
-- 5. Sending
-- ----------------------------------------------------------------------------------------
create or replace function _telegram_send(p_ws uuid, p_text text) returns bigint
language plpgsql security definer set search_path = public as $$
declare tok text; chat text;
begin
  select telegram_token into tok from private.report_secrets where workspace_id = p_ws;
  select telegram_chat_id into chat from report_settings where workspace_id = p_ws;
  if tok is null or chat is null then raise exception 'The Telegram bot token and group chat id are not set'; end if;
  return net.http_post(
    url := 'https://api.telegram.org/bot' || tok || '/sendMessage',
    body := jsonb_build_object('chat_id', chat, 'text', p_text, 'disable_web_page_preview', true),
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 15000);
end $$;
revoke all on function _telegram_send(uuid, text) from public;

-- Returns how many messages went out. A scheduled run skips what it already sent for that day.
create or replace function _send_daily_report(p_ws uuid, p_day date, p_kind text) returns int
language plpgsql security definer set search_path = public as $$
declare r record; sent int := 0; d uuid;
begin
  for r in select b.book, _daily_report_text(p_ws, p_day, b.book) m
             from unnest(array['all','temple','goshala','books']) with ordinality as b(book, ord) order by b.ord loop
    continue when r.m is null;
    d := null;
    insert into report_deliveries (workspace_id, report_date, book, kind, message)
    values (p_ws, p_day, r.book, p_kind, r.m)
    on conflict (workspace_id, report_date, book) where kind = 'scheduled' do nothing
    returning id into d;
    continue when d is null;
    update report_deliveries set request_id = _telegram_send(p_ws, r.m) where id = d;
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke all on function _send_daily_report(uuid, date, text) from public;

-- The 3:30 job: yesterday, India time, for every workspace that has the report switched on.
create or replace function run_daily_reports() returns int
language plpgsql security definer set search_path = public as $$
declare w uuid; total int := 0; yesterday date := (now() at time zone 'Asia/Kolkata')::date - 1;
begin
  for w in select s.workspace_id from report_settings s
            where s.enabled and s.telegram_chat_id is not null
              and exists (select 1 from private.report_secrets t where t.workspace_id = s.workspace_id) loop
    begin
      total := total + _send_daily_report(w, yesterday, 'scheduled');
    exception when others then
      insert into report_deliveries (workspace_id, report_date, kind, message, error) values (w, yesterday, 'scheduled', '(not sent)', sqlerrm);
    end;
  end loop;
  return total;
end $$;
revoke all on function run_daily_reports() from public;

-- "Send this day now", for a missed or corrected day. Not limited to once.
create or replace function send_daily_report_now(p_ws uuid, p_day date) returns int
language plpgsql security definer set search_path = public as $$
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can send the daily report'; end if;
  return _send_daily_report(p_ws, p_day, 'manual');
end $$;

create or replace function send_daily_report_test(p_ws uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m text;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can send the daily report'; end if;
  m := 'Hare Krishna 🙏' || E'\n' || (select name from workspaces where id = p_ws)
    || E' — the daily report is connected.\nFrom tomorrow it arrives here at 3:30 AM with the previous day''s income and expense.';
  insert into report_deliveries (workspace_id, kind, message, request_id) values (p_ws, 'test', m, _telegram_send(p_ws, m));
end $$;

create or replace function _json_text(p text, k text) returns text language plpgsql immutable as $$
begin return p::jsonb->>k; exception when others then return null; end $$;

-- Recent sends with Telegram's answer. pg_net keeps replies for a few hours, so they are copied here
-- the first time they are seen.
create or replace function daily_report_log(p_ws uuid)
returns table (id uuid, created_at timestamptz, kind text, report_date date, book text, status int, error text, by_name text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can see what was sent'; end if;
  update report_deliveries d
     set status = r.status_code,
         error = case when r.status_code between 200 and 299 then null
                      else coalesce(nullif(r.error_msg, ''), _json_text(r.content, 'description'), 'HTTP ' || r.status_code) end
    from net._http_response r
   where d.workspace_id = p_ws and d.status is null and d.request_id = r.id
     and (r.status_code is not null or nullif(r.error_msg, '') is not null);
  return query
    select d.id, d.created_at, d.kind, d.report_date, d.book, d.status, d.error, p.full_name
      from report_deliveries d left join profiles p on p.id = d.created_by
     where d.workspace_id = p_ws order by d.created_at desc limit 30;
end $$;

-- ----------------------------------------------------------------------------------------
-- 6. The schedule: 22:00 UTC = 03:30 IST. cron.schedule() replaces a job of the same name.
-- ----------------------------------------------------------------------------------------
do $$ begin
  if exists (select 1 from pg_namespace where nspname = 'cron') then
    perform cron.schedule('daily-report-mangalarti', '0 22 * * *', 'select public.run_daily_reports()');
  end if;
end $$;

-- ======================================================================
-- 20260101000010_chart_logs_main_admin.sql
-- ======================================================================
-- ExpenseFlow v2.8 — the main super admin, the activity log, and the chart of accounts (section H).
-- Run AFTER 20260101000009_daily_report.sql (SQL Editor -> New query -> paste -> Run). Safe to run again.
--
--   1. Every super admin has the same powers — except over the MAIN super admin (the account the
--      bootstrap script names), whose access nobody else can change and whose account cannot be deleted.
--   2. activity_log: every action of every user, written by the database itself (triggers), so nothing
--      done through the app — or around it — goes unrecorded. Super admins read all of it; owners and
--      admins read their own workspace's.
--   3. The chart of accounts from the FY2025-26 final accounts. A super admin approves it per workspace,
--      which creates its heads with the right book and capital flags; old heads can then be merged into
--      the chart's, carrying their vouchers with them.

-- ========================================================================================
-- 1. The main super admin
-- ========================================================================================
alter table profiles add column if not exists main_super_admin boolean not null default false;
create unique index if not exists profiles_one_main_super_admin on profiles ((true)) where main_super_admin;
alter table profiles drop constraint if exists profiles_main_is_super;
alter table profiles add constraint profiles_main_is_super check (not main_super_admin or super_admin);
-- Not writable from the browser: the column grants allow only full_name, username and advanced.
revoke update on profiles from authenticated;
grant update (full_name, username, advanced) on profiles to authenticated;

create or replace function is_main_super_admin(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select main_super_admin from profiles where id = u), false) $$;

-- Another super admin may do anything — except change the main super admin's access.
create or replace function _protect_main(p_user uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if is_main_super_admin(p_user) and p_user is distinct from auth.uid() then
    raise exception 'The main super admin''s access cannot be changed by anyone else';
  end if;
end $$;
revoke all on function _protect_main(uuid) from public;

create or replace function admin_set_super_admin(p_user uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_super_admin() then raise exception 'Only a super admin can change who is a super admin'; end if;
  if not exists (select 1 from profiles where id = p_user) then raise exception 'No such user'; end if;
  if not p_on and is_main_super_admin(p_user) then raise exception 'The main super admin always keeps full access'; end if;
  if not p_on and not exists (select 1 from profiles where super_admin and id <> p_user) then
    raise exception 'There must always be at least one super admin';
  end if;
  update profiles set super_admin = p_on where id = p_user and super_admin is distinct from p_on;
  if found then
    insert into role_log (user_id, change) values (p_user, case when p_on then 'made super admin' else 'super admin removed' end);
  end if;
end $$;

create or replace function admin_set_member(p_ws uuid, p_user uuid, p_role text, p_see_all boolean default false, p_can_download boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare old members%rowtype;
begin
  if not is_super_admin() then raise exception 'Only a super admin can change permissions here'; end if;
  perform _protect_main(p_user);
  if p_role not in ('owner','admin','accountant','editor','viewer') then
    raise exception 'Role must be owner, admin, accountant, editor or viewer';
  end if;
  if not exists (select 1 from workspaces where id = p_ws) then raise exception 'No such workspace'; end if;
  if not exists (select 1 from profiles where id = p_user) then raise exception 'No such user'; end if;
  select * into old from members where workspace_id = p_ws and user_id = p_user;
  if old.role = 'owner' and p_role <> 'owner'
     and not exists (select 1 from members where workspace_id = p_ws and role = 'owner' and user_id <> p_user) then
    raise exception 'A workspace needs an owner. Make someone else its owner first.';
  end if;
  insert into members (workspace_id, user_id, role, see_all, can_download) values (p_ws, p_user, p_role, p_see_all, p_can_download)
  on conflict (workspace_id, user_id) do update
    set role = excluded.role, see_all = excluded.see_all, can_download = excluded.can_download;
  if old.user_id is null then
    insert into role_log (user_id, workspace_id, change) values (p_user, p_ws, 'added as ' || p_role);
  elsif (old.role, old.see_all, old.can_download) is distinct from (p_role, p_see_all, p_can_download) then
    insert into role_log (user_id, workspace_id, change) values (p_user, p_ws,
      concat_ws(', ',
        case when old.role <> p_role then 'role ' || old.role || ' → ' || p_role end,
        case when old.see_all <> p_see_all then 'full view ' || case when p_see_all then 'on' else 'off' end end,
        case when old.can_download <> p_can_download then 'download ' || case when p_can_download then 'on' else 'off' end end));
  end if;
end $$;

create or replace function admin_remove_member(p_ws uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r text;
begin
  if not is_super_admin() then raise exception 'Only a super admin can change permissions here'; end if;
  perform _protect_main(p_user);
  select role into r from members where workspace_id = p_ws and user_id = p_user;
  if r is null then return; end if;
  if r = 'owner' and not exists (select 1 from members where workspace_id = p_ws and role = 'owner' and user_id <> p_user) then
    raise exception 'A workspace needs an owner. Make someone else its owner first.';
  end if;
  delete from members where workspace_id = p_ws and user_id = p_user;
  insert into role_log (user_id, workspace_id, change) values (p_user, p_ws, 'removed (was ' || r || ')');
end $$;

-- Workspace owners and admins cannot change or remove the main super admin's membership either.
drop policy if exists "members update" on members;
create policy "members update" on members for update to authenticated
  using (can_manage(workspace_id) and role <> 'owner' and (not is_main_super_admin(user_id) or user_id = auth.uid()))
  with check (can_manage(workspace_id) and role <> 'owner');
drop policy if exists "members delete" on members;
create policy "members delete" on members for delete to authenticated
  using ((can_manage(workspace_id) and role <> 'owner' and not is_main_super_admin(user_id)) or user_id = auth.uid());

-- The main super admin's account cannot be deleted.
create or replace function delete_account() returns void language plpgsql security definer set search_path = public as $$
begin
  if is_main_super_admin(auth.uid()) then
    raise exception 'The main super admin''s account cannot be deleted';
  end if;
  if exists (select 1 from members m where m.user_id = auth.uid() and m.role = 'owner'
             and exists (select 1 from members o where o.workspace_id = m.workspace_id and o.user_id <> auth.uid())) then
    raise exception 'You own a workspace that has other members. Delete that workspace or remove the members first.';
  end if;
  delete from workspaces where id in (select workspace_id from members where user_id = auth.uid() and role = 'owner');
  delete from auth.users where id = auth.uid();
end $$;
create or replace function _guard_main_delete() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.main_super_admin then raise exception 'The main super admin''s account cannot be deleted'; end if;
  return old;
end $$;
drop trigger if exists profiles_guard_main on profiles;
create trigger profiles_guard_main before delete on profiles for each row execute function _guard_main_delete();

drop function if exists admin_list_users();
create function admin_list_users()
returns table (id uuid, email text, full_name text, super_admin boolean, main_super_admin boolean, confirmed boolean,
               created_at timestamptz, last_sign_in_at timestamptz, memberships jsonb)
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_super_admin() then raise exception 'Only a super admin can list the users'; end if;
  return query
    select p.id, u.email::text, p.full_name, p.super_admin, p.main_super_admin, u.email_confirmed_at is not null,
           u.created_at, u.last_sign_in_at,
           coalesce((select jsonb_agg(jsonb_build_object('workspace_id', m.workspace_id, 'workspace', w.name, 'role', m.role,
                                                         'see_all', m.see_all, 'can_download', m.can_download) order by w.name)
                       from members m join workspaces w on w.id = m.workspace_id where m.user_id = p.id), '[]'::jsonb)
      from profiles p join auth.users u on u.id = p.id
     order by p.main_super_admin desc, p.super_admin desc, lower(coalesce(nullif(p.full_name, ''), u.email));
end $$;
revoke all on function admin_list_users() from public;
grant execute on function admin_list_users() to authenticated;

-- ========================================================================================
-- 2. The activity log
-- ========================================================================================
-- No foreign keys: a record of what someone did must outlive the user, the workspace and the row.
create table if not exists activity_log (
  id bigserial primary key,
  at timestamptz not null default now(),
  actor uuid,
  actor_name text,
  workspace_id uuid,
  workspace_name text,
  area text not null,
  action text not null check (action in ('added','changed','deleted','signed in','signed up','sent')),
  summary text not null,
  details jsonb
);
create index if not exists activity_log_at on activity_log (at desc);
create index if not exists activity_log_ws_at on activity_log (workspace_id, at desc);
create index if not exists activity_log_actor_at on activity_log (actor, at desc);
alter table activity_log enable row level security;
drop policy if exists "activity read" on activity_log;
create policy "activity read" on activity_log for select to authenticated
  using (is_super_admin() or (workspace_id is not null and can_manage(workspace_id)));
-- No write policies: only the triggers below write it, and nobody can edit or delete a line.

-- Money and dates as people read them, for the summaries.
create or replace function _dmy(d text) returns text language sql immutable as $$
  select case when d is null then null else to_char(d::date, 'DD/MM/YYYY') end $$;
create or replace function _head_name(id text) returns text language sql stable security definer set search_path = public as $$
  select name from categories where id = nullif($1, '')::uuid $$;
create or replace function _user_name(id text) returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(full_name, ''), email) from profiles where id = nullif($1, '')::uuid $$;

create or replace function _activity(p_ws uuid, p_area text, p_action text, p_summary text, p_details jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into activity_log (actor, actor_name, workspace_id, workspace_name, area, action, summary, details)
  values (auth.uid(), _user_name(auth.uid()::text), p_ws, (select name from workspaces where id = p_ws), p_area, p_action, p_summary, p_details);
end $$;
revoke all on function _activity(uuid, text, text, text, jsonb) from public;

create or replace function log_activity() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  n jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  r jsonb := coalesce(n, o);
  act text := case tg_op when 'INSERT' then 'added' when 'UPDATE' then 'changed' else 'deleted' end;
  verb text := case tg_op when 'INSERT' then 'Added' when 'UPDATE' then 'Changed' else 'Deleted' end;
  diff jsonb := '{}'; k text; ws uuid; area text; what text; changes text;
begin
  -- Only what a person did directly: rows a cascade or another trigger touched are part of that one action.
  if pg_trigger_depth() > 1 then return null; end if;
  -- Rows that went with a deleted workspace, head, store or user are part of that one deletion, not
  -- separate actions (a cascade's row triggers fire at the same depth as a direct delete).
  if tg_op = 'DELETE' then
    if tg_table_name <> 'workspaces' and o ? 'workspace_id' and not exists (select 1 from workspaces where id = (o->>'workspace_id')::uuid) then return null; end if;
    if tg_table_name = 'items' and not exists (select 1 from categories where id = (o->>'category_id')::uuid) then return null; end if;
    if tg_table_name = 'store_items' and not exists (select 1 from stores where id = (o->>'store_id')::uuid) then return null; end if;
    if tg_table_name = 'stock_moves' and not exists (select 1 from store_items where id = (o->>'store_item_id')::uuid) then return null; end if;
    if tg_table_name = 'members' and not exists (select 1 from profiles where id = (o->>'user_id')::uuid) then return null; end if;
  end if;

  if tg_op = 'UPDATE' then
    for k in select key from jsonb_each(n) loop
      continue when k in ('updated_at', 'snapshot', 'voucher_seq', 'voucher_month', 'voucher_fy', 'claim_settled_at');
      if n->k is distinct from o->k then diff := diff || jsonb_build_object(k, jsonb_build_array(o->k, n->k)); end if;
    end loop;
    if diff = '{}' then return null; end if;
    select string_agg(replace(key, '_', ' '), ', ') into changes from jsonb_object_keys(diff) key;
  end if;

  ws := case tg_table_name when 'workspaces' then (r->>'id')::uuid else nullif(r->>'workspace_id', '')::uuid end;

  case tg_table_name
  when 'entries' then
    area := 'Entries';
    what := initcap(r->>'type') || ' ' || coalesce(r->>'voucher_no', _dmy(r->>'entry_date')) || ' · ' || inr((r->>'amount')::numeric)
         || coalesce(' · ' || _head_name(coalesce(r->>'category_id', r->>'dr_category_id')), '');
    if tg_op = 'UPDATE' and diff ? 'category_id' then
      changes := replace(changes, 'category id', 'head ' || coalesce(_head_name(o->>'category_id'), '—') || ' → ' || coalesce(_head_name(n->>'category_id'), '—'));
    end if;
  when 'categories' then area := 'Heads'; what := r->>'kind' || ' head ' || (r->>'name') || ' (' || (r->>'book') || ' book)';
  when 'items' then area := 'Heads'; what := 'item ' || (r->>'name') || coalesce(' under ' || _head_name(r->>'category_id'), '');
  when 'people' then area := 'People'; what := 'person ' || (r->>'name');
  when 'members' then
    area := 'Members & roles';
    what := coalesce(_user_name(r->>'user_id'), 'a member') || ' as ' || (r->>'role')
         || case when (r->>'see_all')::boolean and r->>'role' in ('editor','viewer') then ' (full view)' else '' end;
    if tg_op = 'UPDATE' then
      what := coalesce(_user_name(r->>'user_id'), 'a member');
      changes := concat_ws(', ',
        case when diff ? 'role' then 'role ' || (o->>'role') || ' → ' || (n->>'role') end,
        case when diff ? 'see_all' then 'full view ' || case when (n->>'see_all')::boolean then 'on' else 'off' end end,
        case when diff ? 'can_download' then 'download ' || case when (n->>'can_download')::boolean then 'on' else 'off' end end);
    end if;
  when 'profiles' then
    area := 'Users'; what := coalesce(nullif(r->>'full_name', ''), r->>'email');
    if tg_op = 'UPDATE' and diff ? 'super_admin' then
      perform _activity(null, area, act, case when (n->>'super_admin')::boolean then 'Made ' || what || ' a super admin'
                                              else 'Took super admin away from ' || what end, diff);
      return null;
    end if;
  when 'workspaces' then
    area := 'Workspace'; what := 'workspace ' || (r->>'name');
    if tg_op = 'UPDATE' and diff ? 'chart_approved_at' and n->>'chart_approved_at' is not null then
      perform _activity(ws, 'Heads', act, 'Approved the chart of accounts', null);
      return null;
    end if;
  when 'bank_accounts' then area := 'Bank'; what := 'bank account ' || (r->>'name');
  when 'bank_transactions' then
    area := 'Bank'; what := 'statement row ' || _dmy(r->>'txn_date') || ' · ' || inr((r->>'amount')::numeric) || coalesce(' · ' || nullif(r->>'description', ''), '');
    if tg_op = 'UPDATE' and diff ? 'matched_entry_id' then
      perform _activity(ws, area, act, case when n->>'matched_entry_id' is null then 'Unmatched ' || what
        else 'Matched ' || what || ' to ' || coalesce((select coalesce(voucher_no, 'an entry') from entries where id = (n->>'matched_entry_id')::uuid), 'an entry') end, diff);
      return null;
    end if;
  when 'opening_balances' then
    area := 'Books setup';
    what := 'opening balance ' || case
        when r->>'account' = 'cash' then 'Cash in hand'
        when r->>'account' like 'bank:%' then 'Bank – ' || coalesce((select name from bank_accounts where id::text = substr(r->>'account', 6)), 'removed account')
        when r->>'account' like 'head:%' then coalesce(_head_name(substr(r->>'account', 6)), 'removed head')
        else initcap(replace(r->>'account', '_', ' ')) end
      || ' (' || (r->>'book') || ') ' || inr((r->>'amount')::numeric);
  when 'week_settlements' then
    area := 'Weekly settlement'; what := 'week of ' || _dmy(r->>'week_start');
    if tg_op = 'UPDATE' and diff ? 'settled_at' then
      perform _activity(ws, area, act, case when n->>'settled_at' is null then 'Reopened ' else 'Settled ' end || what, diff);
      return null;
    elsif r->>'cash_counted' is not null and (tg_op = 'INSERT' or diff ? 'cash_counted') then
      perform _activity(ws, area, act, 'Counted cash ' || inr((r->>'cash_counted')::numeric) || ' for the ' || what, diff);
      return null;
    end if;
  when 'report_settings' then
    area := 'Daily report'; what := 'Telegram settings (' || case when (r->>'enabled')::boolean then 'on' else 'off' end || ')';
  when 'report_secrets' then
    -- Never the token itself.
    perform _activity(ws, 'Daily report', act, case tg_op when 'DELETE' then 'Removed the Telegram bot token' else 'Saved a new Telegram bot token' end, null);
    return null;
  when 'report_deliveries' then
    if tg_op <> 'INSERT' then return null; end if;
    perform _activity(ws, 'Daily report', 'sent', case r->>'kind' when 'test' then 'Sent a Telegram test message'
      else 'Sent the daily report for ' || _dmy(r->>'report_date') || ' (' || coalesce(r->>'book', '') || ')'
           || case r->>'kind' when 'scheduled' then ' at 3:30 AM' else ' by hand' end end, null);
    return null;
  when 'stores' then area := 'Store'; what := 'store ' || (r->>'name');
  when 'store_items' then area := 'Store'; what := 'store item ' || (r->>'name');
  when 'stock_moves' then
    area := 'Store';
    what := 'stock ' || (r->>'direction') || ' ' || (r->>'qty') || ' of ' || coalesce((select name from store_items where id = (r->>'store_item_id')::uuid), 'an item');
  else area := initcap(replace(tg_table_name, '_', ' ')); what := tg_table_name;
  end case;

  perform _activity(ws, area, act,
    verb || ' ' || what || case when tg_op = 'UPDATE' and changes is not null and changes <> '' then ' — ' || changes else '' end,
    case when tg_op = 'UPDATE' then diff when tg_op = 'DELETE' then o else null end);
  return null;
end $$;
revoke all on function log_activity() from public;

do $$
declare t text;
begin
  foreach t in array array['entries','categories','items','people','members','profiles','workspaces','bank_accounts','bank_transactions',
                           'opening_balances','week_settlements','report_settings','report_deliveries','stores','store_items','stock_moves'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists zz_activity on public.%I', t);
      execute format('create trigger zz_activity after insert or update or delete on public.%I for each row execute function log_activity()', t);
    end if;
  end loop;
  execute 'drop trigger if exists zz_activity on private.report_secrets';
  execute 'create trigger zz_activity after insert or update or delete on private.report_secrets for each row execute function log_activity()';
end $$;

-- Signing up and signing in come from Supabase Auth.
create or replace function log_auth_activity() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into activity_log (actor, actor_name, area, action, summary)
    values (new.id, coalesce(new.raw_user_meta_data->>'full_name', new.email), 'Sign-in', 'signed up', 'Signed up as ' || new.email);
  elsif new.last_sign_in_at is distinct from old.last_sign_in_at and new.last_sign_in_at is not null then
    insert into activity_log (actor, actor_name, area, action, summary)
    values (new.id, coalesce(_user_name(new.id::text), new.email), 'Sign-in', 'signed in', 'Signed in');
  end if;
  return null;
end $$;
revoke all on function log_auth_activity() from public;
drop trigger if exists zz_activity_auth on auth.users;
create trigger zz_activity_auth after insert or update of last_sign_in_at on auth.users for each row execute function log_auth_activity();

-- ========================================================================================
-- 3. The chart of accounts (from the FY2025-26 final accounts), approved by a super admin
-- ========================================================================================
alter table workspaces add column if not exists chart_approved_at timestamptz;
alter table workspaces add column if not exists chart_approved_by uuid references profiles(id) on delete set null;

-- grp: income / expense / capital heads are created on approval; assets and liabilities are standing
-- accounts of the books (lib/accounts.ts) or bank accounts.
create or replace function chart_of_accounts()
returns table (ord int, grp text, name text, kind text, book text, is_capital boolean, section text)
language sql immutable as $$
  values
    ( 1, 'income',    'Donations – received in bank',      'income',  'temple',  false, null),
    ( 2, 'income',    'Donations – received in cash',      'income',  'temple',  false, null),
    ( 3, 'income',    'Sale of books',                     'income',  'temple',  false, null),
    ( 4, 'income',    'Interest on savings bank accounts', 'income',  'temple',  false, null),
    (10, 'expense',   'Allowance (staff / devotees)',      'expense', 'temple',  false, null),
    (11, 'expense',   'Annadanam',                         'expense', 'temple',  false, null),
    (12, 'expense',   'Purchase of books',                 'expense', 'books',   false, null),
    (13, 'expense',   'Gaushala',                          'expense', 'goshala', false, null),
    (14, 'expense',   'Festival',                          'expense', 'temple',  false, null),
    (15, 'expense',   'Fees, electricity & other charges', 'expense', 'temple',  false, null),
    (16, 'expense',   'Travelling',                        'expense', 'temple',  false, null),
    (17, 'expense',   'Deity & Puja',                      'expense', 'temple',  false, null),
    (18, 'expense',   'Medical',                           'expense', 'temple',  false, null),
    (19, 'expense',   'Office',                            'expense', 'temple',  false, null),
    (20, 'expense',   'Miscellaneous',                     'expense', 'temple',  false, null),
    (21, 'expense',   'Bank charges',                      'expense', 'temple',  false, null),
    (30, 'capital',   'Construction – Building',           'expense', 'temple',  true,  'construction'),
    (31, 'capital',   'Fixed assets purchased',            'expense', 'temple',  true,  null),
    (40, 'asset',     'Cash in hand',                      null,      null,      false, null),
    (41, 'asset',     'Bank – Ujjivan Small Finance Bank', null,      null,      false, null),
    (42, 'asset',     'Bank – IDFC FIRST',                 null,      null,      false, null),
    (43, 'asset',     'Loans & advances',                  null,      null,      false, null),
    (44, 'asset',     'Recoverable from BBT trade book (until BBT decision)', null, null, false, null),
    (50, 'liability', 'Capital Fund',                      null,      null,      false, null),
    (51, 'liability', 'Outstanding expenses (bills not yet paid – needed for accrual)', null, null, false, null),
    (52, 'liability', 'Loans received',                    null,      null,      false, null)
$$;

-- The chart, with whether each line is already in this workspace, and who approved it.
create or replace function chart_status(p_ws uuid)
returns table (ord int, grp text, name text, kind text, book text, is_capital boolean, present boolean,
               approved_at timestamptz, approved_by text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can see the chart of accounts'; end if;
  return query
    select c.ord, c.grp, c.name, c.kind, c.book, c.is_capital,
           case when c.kind is not null then exists (select 1 from categories h where h.workspace_id = p_ws and h.kind = c.kind and lower(h.name) = lower(c.name))
                when c.name like 'Bank – %' then exists (select 1 from bank_accounts b where b.workspace_id = p_ws and lower(b.name) = lower(substr(c.name, 8)))
                else true end,
           w.chart_approved_at, _user_name(w.chart_approved_by::text)
      from chart_of_accounts() c cross join workspaces w where w.id = p_ws order by c.ord;
end $$;

-- Approving creates the missing heads and banks, and puts every chart head in its book. Returns how many were added.
create or replace function approve_chart_of_accounts(p_ws uuid) returns int
language plpgsql security definer set search_path = public as $$
declare c record; added int := 0;
begin
  if not is_super_admin() then raise exception 'Only a super admin can approve the chart of accounts'; end if;
  if not exists (select 1 from workspaces where id = p_ws) then raise exception 'No such workspace'; end if;
  for c in select * from chart_of_accounts() loop
    if c.kind is not null then
      update categories set book = c.book, is_capital = c.is_capital, section = c.section
       where workspace_id = p_ws and kind = c.kind and lower(name) = lower(c.name)
         and (book, is_capital, section) is distinct from (c.book, c.is_capital, c.section);
      if not exists (select 1 from categories where workspace_id = p_ws and kind = c.kind and lower(name) = lower(c.name)) then
        insert into categories (workspace_id, name, kind, book, is_capital, section) values (p_ws, c.name, c.kind, c.book, c.is_capital, c.section);
        added := added + 1;
      end if;
    elsif c.name like 'Bank – %' and not exists (select 1 from bank_accounts where workspace_id = p_ws and lower(name) = lower(substr(c.name, 8))) then
      insert into bank_accounts (workspace_id, name) values (p_ws, substr(c.name, 8));
      added := added + 1;
    end if;
  end loop;
  -- Approving an unchanged chart again records nothing new.
  update workspaces set chart_approved_at = now(), chart_approved_by = auth.uid() where id = p_ws and (chart_approved_at is null or added > 0);
  return added;
end $$;

-- Heads outside the chart, with how many vouchers use them, so they can be merged into the chart's.
create or replace function chart_other_heads(p_ws uuid)
returns table (id uuid, name text, kind text, entries int)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can see the chart of accounts'; end if;
  return query
    select h.id, h.name, h.kind,
           (select count(*)::int from entries e where e.workspace_id = p_ws and h.id in (e.category_id, e.dr_category_id, e.cr_category_id))
      from categories h
     where h.workspace_id = p_ws
       and not exists (select 1 from chart_of_accounts() c where c.kind = h.kind and lower(c.name) = lower(h.name))
     order by h.kind, h.name;
end $$;

-- Move everything from one head into another, then remove the old head. Voucher numbers do not change.
create or replace function merge_head(p_from uuid, p_into uuid) returns int
language plpgsql security definer set search_path = public as $$
declare f categories%rowtype; t categories%rowtype; it record; same uuid; moved int;
begin
  if not is_super_admin() then raise exception 'Only a super admin can merge heads'; end if;
  select * into f from categories where id = p_from;
  select * into t from categories where id = p_into;
  if f.id is null or t.id is null then raise exception 'No such head'; end if;
  if f.id = t.id then raise exception 'Choose a different head to merge into'; end if;
  if f.workspace_id <> t.workspace_id then raise exception 'Both heads must be in the same workspace'; end if;
  if f.kind <> t.kind then raise exception 'An income head can only be merged into an income head, and an expense head into an expense head'; end if;
  if exists (select 1 from entries where type = 'journal' and dr_category_id in (p_from, p_into) and cr_category_id in (p_from, p_into)) then
    raise exception 'A journal voucher moves money between these two heads; merging would make both sides the same head';
  end if;

  select count(*) into moved from entries where p_from in (category_id, dr_category_id, cr_category_id);
  update entries set category_id = p_into where category_id = p_from;
  update entries set dr_category_id = p_into where dr_category_id = p_from;
  update entries set cr_category_id = p_into where cr_category_id = p_from;
  for it in select * from items where category_id = p_from loop
    select id into same from items where category_id = p_into and lower(name) = lower(it.name);
    if same is not null then
      update entries set item_id = same where item_id = it.id;
      delete from items where id = it.id;
    else
      update items set category_id = p_into where id = it.id;
    end if;
  end loop;
  insert into opening_balances (workspace_id, book, account, amount)
    select workspace_id, book, 'head:' || p_into, amount from opening_balances where workspace_id = f.workspace_id and account = 'head:' || p_from
  on conflict (workspace_id, book, account) do update set amount = opening_balances.amount + excluded.amount;
  delete from opening_balances where workspace_id = f.workspace_id and account = 'head:' || p_from;
  delete from categories where id = p_from;
  perform _activity(f.workspace_id, 'Heads', 'changed', 'Merged head ' || f.name || ' into ' || t.name || ' (' || moved || ' voucher' || case when moved = 1 then '' else 's' end || ' moved)', null);
  return moved;
end $$;

-- ======================================================================
-- 20260101000011_telegram_recording.sql
-- ======================================================================
-- ExpenseFlow v2.9 — recording entries from the Telegram group.
-- Run AFTER 20260101000010_chart_logs_main_admin.sql (SQL Editor -> New query -> paste -> Run). Safe to run again.
--
-- People post bills and payments in the group; the bot answers each one with what it understood, and an entry
-- is made only when somebody allowed to presses Save. How the pieces fit:
--   * Telegram posts each group message to the app's /api/telegram/webhook, with a secret only Telegram and this
--     database know. The app has no key of its own to the database: it passes that secret to the tg_* functions
--     below, and they refuse anything without it.
--   * telegram_people says which Telegram account is which user of the app. Someone not matched to a user who may
--     add entries cannot record anything.
--   * telegram_drafts holds what the bot has asked about. Saving one makes an ordinary entry, in the name of the
--     person who posted it, so voucher numbers, the books, the logs and every check work exactly as in the app.

-- ----------------------------------------------------------------------------------------
-- 1. Internal functions are internal
-- ----------------------------------------------------------------------------------------
-- Supabase grants every new function in `public` to anon and authenticated by name, so the earlier migrations'
-- "revoke ... from public" did not close these to the API: anyone holding the site's public key could have called
-- the ones that skip the permission check. Section 7 closes them, and this migration's own helpers, by name.

-- ----------------------------------------------------------------------------------------
-- 2. Tables
-- ----------------------------------------------------------------------------------------
create table if not exists private.app_settings (key text primary key, value text not null);
revoke all on private.app_settings from public;
-- Where Telegram delivers messages. It is not a choice on the screen, because whoever receives them receives the
-- secret too. Another centre changes it here.
insert into private.app_settings (key, value) values ('app_url', 'https://iskm-pondicherry-accounts.vercel.app') on conflict do nothing;

create table if not exists private.telegram_hooks (
  workspace_id uuid primary key references public.workspaces(id) on delete cascade,
  secret text not null unique
);
revoke all on private.telegram_hooks from public;

create table if not exists telegram_recording (
  workspace_id uuid primary key references workspaces(id) on delete cascade,
  enabled boolean not null default false,
  request_id bigint,             -- pg_net's id for the last setWebhook / deleteWebhook
  last_heard_at timestamptz,     -- when the bot last received a message from the group
  updated_at timestamptz not null default now()
);
alter table telegram_recording enable row level security;   -- read through telegram_recording_status()

create table if not exists telegram_people (
  workspace_id uuid not null references workspaces(id) on delete cascade,
  tg_user_id bigint not null,
  tg_name text not null,
  user_id uuid references profiles(id) on delete set null,  -- null: seen in the group, not allowed to record
  told_at timestamptz,                                      -- when the bot told them they are not set up yet
  created_at timestamptz not null default now(),
  primary key (workspace_id, tg_user_id)
);
alter table telegram_people enable row level security;
drop policy if exists "telegram people read" on telegram_people;
create policy "telegram people read" on telegram_people for select to authenticated using (can_manage(workspace_id));

create table if not exists telegram_drafts (
  id bigserial primary key,
  workspace_id uuid not null references workspaces(id) on delete cascade,
  tg_user_id bigint not null,
  posted_by uuid not null references profiles(id) on delete cascade,
  message_id bigint not null,        -- the message it came from, and which of its lines
  line_no int not null default 0,
  media_group text,
  bot_message_id bigint,             -- the bot's answer, which corrections reply to
  type text not null default 'expense' check (type in ('expense','income')),
  amount numeric(14,2) check (amount > 0),
  entry_date date not null,
  category_id uuid references categories(id) on delete set null,
  item_id uuid references items(id) on delete set null,
  payment_mode text check (payment_mode in ('Cash','UPI','Bank Transfer','Cheque','Card','Other')),
  bank_account_id uuid references bank_accounts(id) on delete set null,
  person_name text,
  reference_no text,
  note text,
  bill_file jsonb,                   -- {"id": Telegram's file id, "ext": "jpg"}; fetched only when saved
  proof_file jsonb,
  bill_path text,                    -- where it is stored, handed out when saving starts
  proof_path text,
  status text not null default 'open' check (status in ('open','saved','cancelled')),
  entry_id uuid references entries(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (workspace_id, message_id, line_no)   -- Telegram repeats a message it is not sure arrived
);
create index if not exists telegram_drafts_recent on telegram_drafts (workspace_id, tg_user_id, id desc);
alter table telegram_drafts enable row level security;
drop policy if exists "telegram drafts read" on telegram_drafts;
create policy "telegram drafts read" on telegram_drafts for select to authenticated using (can_account(workspace_id));

-- ----------------------------------------------------------------------------------------
-- 3. Switching it on and off (owners and admins)
-- ----------------------------------------------------------------------------------------
create or replace function _telegram_hook(p_ws uuid, p_token text, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare s text; req bigint;
begin
  if p_on then
    s := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into private.telegram_hooks (workspace_id, secret) values (p_ws, s) on conflict (workspace_id) do update set secret = excluded.secret;
    req := net.http_post(
      url := 'https://api.telegram.org/bot' || p_token || '/setWebhook',
      -- One at a time, so a photo and the message explaining it are read in order. Messages from before it was
      -- switched on are dropped, not recorded.
      body := jsonb_build_object('url', (select value from private.app_settings where key = 'app_url') || '/api/telegram/webhook',
        'secret_token', s, 'max_connections', 1, 'drop_pending_updates', true, 'allowed_updates', jsonb_build_array('message', 'callback_query')),
      headers := '{"Content-Type":"application/json"}'::jsonb, timeout_milliseconds := 15000);
  else
    delete from private.telegram_hooks where workspace_id = p_ws;
    if p_token is not null then
      req := net.http_post(url := 'https://api.telegram.org/bot' || p_token || '/deleteWebhook', body := '{}'::jsonb,
        headers := '{"Content-Type":"application/json"}'::jsonb, timeout_milliseconds := 15000);
    end if;
  end if;
  insert into telegram_recording (workspace_id, enabled, request_id) values (p_ws, p_on, req)
  on conflict (workspace_id) do update set enabled = excluded.enabled, request_id = excluded.request_id, updated_at = now();
end $$;

create or replace function set_telegram_recording(p_ws uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare tok text; chat text;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can change recording from Telegram'; end if;
  select telegram_token into tok from private.report_secrets where workspace_id = p_ws;
  select telegram_chat_id into chat from report_settings where workspace_id = p_ws;
  if p_on then
    if tok is null or chat is null then raise exception 'Save the bot token and the group chat id first'; end if;
    if chat !~ '^-[0-9]+$' then raise exception 'Recording needs a group: its chat id is a number starting with a minus sign'; end if;
    -- Telegram delivers a bot's messages to one place only, so a bot records into one workspace.
    if exists (select 1 from private.report_secrets t join telegram_recording r using (workspace_id)
                where t.telegram_token = tok and t.workspace_id <> p_ws and r.enabled) then
      raise exception 'This bot is already recording for another workspace. Switch it off there first, or use a second bot.';
    end if;
  end if;
  perform _telegram_hook(p_ws, tok, p_on);
  perform _activity(p_ws, 'Telegram', 'changed', 'Recording from the Telegram group switched ' || case when p_on then 'on' else 'off' end, null);
end $$;

-- A replaced token has to be connected again, and a removed one stops recording.
create or replace function telegram_token_changed() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from telegram_recording where workspace_id = old.workspace_id and enabled) then
    if tg_op = 'DELETE' then perform _telegram_hook(old.workspace_id, old.telegram_token, false);
    elsif new.telegram_token <> old.telegram_token then perform _telegram_hook(new.workspace_id, new.telegram_token, true); end if;
  end if;
  return null;
end $$;
drop trigger if exists telegram_token_changed on private.report_secrets;
create trigger telegram_token_changed after update or delete on private.report_secrets for each row execute function telegram_token_changed();

create or replace function telegram_recording_status(p_ws uuid)
returns table (enabled boolean, last_heard_at timestamptz, connected boolean, error text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can see the Telegram settings'; end if;
  return query
    select r.enabled, r.last_heard_at, r.last_heard_at >= r.updated_at or coalesce(h.status_code between 200 and 299, false),
           case when h.status_code not between 200 and 299 or nullif(h.error_msg, '') is not null
                then coalesce(nullif(h.error_msg, ''), _json_text(h.content, 'description'), 'HTTP ' || h.status_code) end
      from telegram_recording r left join net._http_response h on h.id = r.request_id
     where r.workspace_id = p_ws;
end $$;

create or replace function _may_record(p_ws uuid, p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members where workspace_id = p_ws and user_id = p_user and role in ('owner','admin','accountant','editor'))
      or exists (select 1 from profiles where id = p_user and super_admin) $$;

-- Which user of the app a Telegram account is; null takes the permission away.
create or replace function set_telegram_person(p_ws uuid, p_tg_user bigint, p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare who text;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can say who may record from Telegram'; end if;
  if p_user is not null and not _may_record(p_ws, p_user) then raise exception 'That person cannot add entries in this workspace'; end if;
  update telegram_people set user_id = p_user, told_at = null where workspace_id = p_ws and tg_user_id = p_tg_user returning tg_name into who;
  if who is null then raise exception 'That person has not written in the group yet'; end if;
  perform _activity(p_ws, 'Telegram', 'changed', case when p_user is null then who || ' may no longer record from Telegram'
    else who || ' on Telegram may record as ' || _user_name(p_user::text) end, null);
end $$;

-- ----------------------------------------------------------------------------------------
-- 4. What the webhook may do, each time proving itself with Telegram's secret
-- ----------------------------------------------------------------------------------------
create or replace function _tg_ws(p_key text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare w uuid;
begin
  select h.workspace_id into w from private.telegram_hooks h join telegram_recording r using (workspace_id) where h.secret = p_key and r.enabled;
  if w is null then raise exception 'Not connected'; end if;
  return w;
end $$;

create or replace function _tg_user(p_ws uuid, p_tg_user bigint) returns uuid
language sql stable security definer set search_path = public as $$
  select user_id from telegram_people where workspace_id = p_ws and tg_user_id = p_tg_user and _may_record(p_ws, user_id) $$;

create or replace function _tg_draft(d telegram_drafts) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(d) || jsonb_build_object(
    'head', (select name from categories where id = d.category_id),
    'bank', (select name from bank_accounts where id = d.bank_account_id),
    'poster', _user_name(d.posted_by::text),
    -- The same money entered already, in the app or from another message.
    'same_as', (select coalesce(e.voucher_no, _dmy(e.entry_date::text)) from entries e
                 where d.status = 'open' and e.workspace_id = d.workspace_id and e.type = d.type
                   and ((e.amount = d.amount and e.entry_date = d.entry_date) or (d.reference_no is not null and e.reference_no = d.reference_no))
                 order by e.created_at desc limit 1)) $$;

-- The first call for every message: checks the secret and the group, and says who is speaking and what they may choose from.
create or replace function tg_session(p_key text, p_chat bigint, p_tg_user bigint, p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); me uuid;
begin
  if not exists (select 1 from report_settings where workspace_id = w and telegram_chat_id = p_chat::text) then return null; end if;
  update telegram_recording set last_heard_at = now() where workspace_id = w;
  insert into telegram_people (workspace_id, tg_user_id, tg_name) values (w, p_tg_user, left(coalesce(nullif(btrim(p_name), ''), 'Someone'), 80))
  on conflict (workspace_id, tg_user_id) do update set tg_name = excluded.tg_name;
  me := _tg_user(w, p_tg_user);
  return jsonb_build_object(
    'token', (select telegram_token from private.report_secrets where workspace_id = w),
    'user', me,
    'told', (select told_at is not null from telegram_people where workspace_id = w and tg_user_id = p_tg_user),
    'currency', (select currency from workspaces where id = w),
    'today', (now() at time zone 'Asia/Kolkata')::date)
    || case when me is null then '{}'::jsonb else jsonb_build_object(
    'heads', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'kind', kind) order by name), '[]') from categories where workspace_id = w),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'category_id', category_id) order by name), '[]') from items where workspace_id = w),
    'banks', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name), '[]') from bank_accounts where workspace_id = w),
    'people', (select coalesce(jsonb_agg(name order by name), '[]') from people where workspace_id = w),
    -- A photo and its explanation often come as two messages.
    'last', (select _tg_draft(d) from telegram_drafts d where d.workspace_id = w and d.tg_user_id = p_tg_user
              and d.created_at > now() - interval '10 minutes' order by d.id desc limit 1)) end;
end $$;

create or replace function tg_told(p_key text, p_tg_user bigint) returns void
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key);
begin update telegram_people set told_at = now() where workspace_id = w and tg_user_id = p_tg_user; end $$;

-- Turning on some group settings makes Telegram give the group a new id; follow it.
create or replace function tg_group_moved(p_key text, p_from bigint, p_to bigint) returns void
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key);
begin update report_settings set telegram_chat_id = p_to::text where workspace_id = w and telegram_chat_id = p_from::text; end $$;

-- A new draft, or null if this message already has one.
create or replace function tg_draft_new(p_key text, p_tg_user bigint, p_message bigint, p_line int, p_media_group text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); me uuid := _tg_user(w, p_tg_user); d telegram_drafts;
begin
  if me is null then raise exception 'Not allowed to record'; end if;
  insert into telegram_drafts (workspace_id, tg_user_id, posted_by, message_id, line_no, media_group, entry_date)
  values (w, p_tg_user, me, p_message, p_line, p_media_group, (now() at time zone 'Asia/Kolkata')::date)
  on conflict (workspace_id, message_id, line_no) do nothing returning * into d;
  -- Unless the bot never got as far as answering it: then this is the second try.
  if d.id is null then
    select * into d from telegram_drafts where workspace_id = w and message_id = p_message and line_no = p_line and bot_message_id is null and status = 'open';
  end if;
  return case when d.id is null then null else _tg_draft(d) end;
end $$;

-- The draft, if this person may act on it: whoever posted it, or someone who keeps the books.
create or replace function _tg_mine(p_ws uuid, p_tg_user bigint, p_id bigint) returns telegram_drafts
language plpgsql security definer set search_path = public as $$
declare d telegram_drafts; me uuid := _tg_user(p_ws, p_tg_user);
begin
  select * into d from telegram_drafts where id = p_id and workspace_id = p_ws for update;
  if d.id is null then raise exception 'That entry is no longer here'; end if;
  if me is null or (d.tg_user_id <> p_tg_user
     and not exists (select 1 from members where workspace_id = p_ws and user_id = me and role in ('owner','admin','accountant'))
     and not exists (select 1 from profiles where id = me and super_admin)) then
    raise exception 'Only % or the accountant can do that', _user_name(d.posted_by::text);
  end if;
  return d;
end $$;

create or replace function tg_draft_get(p_key text, p_tg_user bigint, p_id bigint default null, p_bot_message bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); i bigint := p_id;
begin
  if i is null then select id into i from telegram_drafts where workspace_id = w and bot_message_id = p_bot_message order by id desc limit 1; end if;
  if i is null then return null; end if;
  return _tg_draft(_tg_mine(w, p_tg_user, i));
end $$;

-- Change some fields; only the ones present in p are touched. Heads and banks of other workspaces are refused.
create or replace function tg_draft_set(p_key text, p_tg_user bigint, p_id bigint, p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); d telegram_drafts := _tg_mine(w, p_tg_user, p_id); t text; n telegram_drafts;
begin
  if d.status <> 'open' then
    if p - 'bot_message_id' = '{}'::jsonb then
      update telegram_drafts set bot_message_id = (p->>'bot_message_id')::bigint where id = d.id returning * into d;
    end if;
    return _tg_draft(d);
  end if;
  t := coalesce(p->>'type', d.type);
  n := jsonb_populate_record(d, p - array['id','workspace_id','tg_user_id','posted_by','message_id','line_no','media_group','bill_path','proof_path','status','entry_id','created_at']);
  if t <> d.type and not p ? 'category_id' then n.category_id := null; n.item_id := null; end if;
  if n.category_id is distinct from d.category_id and not p ? 'item_id' then n.item_id := null; end if;
  if n.category_id is not null and not exists (select 1 from categories where id = n.category_id and workspace_id = w and kind = t) then raise exception 'No such head'; end if;
  if n.item_id is not null and not exists (select 1 from items where id = n.item_id and category_id = n.category_id) then n.item_id := null; end if;
  if n.payment_mode is null or n.payment_mode = 'Cash' then n.bank_account_id := null; end if;
  if n.bank_account_id is not null and not exists (select 1 from bank_accounts where id = n.bank_account_id and workspace_id = w) then raise exception 'No such bank account'; end if;
  if n.entry_date > (now() at time zone 'Asia/Kolkata')::date then raise exception 'The date is in the future'; end if;
  -- A changed photo needs a new place; the old one was never uploaded or never linked.
  if n.bill_file is distinct from d.bill_file then n.bill_path := null; end if;
  if n.proof_file is distinct from d.proof_file then n.proof_path := null; end if;
  update telegram_drafts set type = t, amount = n.amount, entry_date = n.entry_date, category_id = n.category_id, item_id = n.item_id,
    payment_mode = n.payment_mode, bank_account_id = n.bank_account_id, person_name = left(n.person_name, 80), reference_no = left(n.reference_no, 60),
    note = left(n.note, 500), bill_file = n.bill_file, proof_file = n.proof_file, bill_path = n.bill_path, proof_path = n.proof_path,
    bot_message_id = n.bot_message_id
   where id = d.id returning * into d;
  return _tg_draft(d);
end $$;

create or replace function _tg_check(d telegram_drafts) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if d.amount is null then raise exception 'The amount is missing'; end if;
  if d.category_id is null then raise exception 'The head is missing'; end if;
  if d.payment_mode is null then raise exception 'How it was paid is missing'; end if;
  if d.payment_mode <> 'Cash' and d.bank_account_id is null and exists (select 1 from bank_accounts where workspace_id = d.workspace_id) then
    raise exception 'The bank account is missing';
  end if;
end $$;

-- Saving, step one: a place for each photo. The storage policy below lets the webhook put a file there and nowhere else.
create or replace function tg_draft_paths(p_key text, p_tg_user bigint, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); d telegram_drafts := _tg_mine(w, p_tg_user, p_id);
begin
  if d.status <> 'open' then return _tg_draft(d); end if;
  perform _tg_check(d);
  update telegram_drafts set
    bill_path  = case when bill_file  is null then null else coalesce(bill_path,  w || '/' || gen_random_uuid() || '.' || (bill_file->>'ext')) end,
    proof_path = case when proof_file is null then null else coalesce(proof_path, w || '/' || gen_random_uuid() || '.' || (proof_file->>'ext')) end
   where id = d.id returning * into d;
  return _tg_draft(d);
end $$;

-- Step two: the entry itself, once. It belongs to whoever posted it; the logs name whoever pressed Save.
create or replace function tg_draft_save(p_key text, p_tg_user bigint, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); d telegram_drafts := _tg_mine(w, p_tg_user, p_id); me uuid := _tg_user(w, p_tg_user); who uuid; e entries;
begin
  if d.status = 'open' then
    perform _tg_check(d);
    if not _may_record(w, d.posted_by) then raise exception '% may no longer add entries', _user_name(d.posted_by::text); end if;
    if (d.bill_file is not null and d.bill_path is null) or (d.proof_file is not null and d.proof_path is null) then raise exception 'The photo is not stored yet'; end if;
    perform set_config('request.jwt.claims', jsonb_build_object('sub', me, 'role', 'authenticated')::text, true);
    if nullif(btrim(d.person_name), '') is not null then
      select id into who from people where workspace_id = w and lower(name) = lower(btrim(d.person_name)) limit 1;
      if who is null then insert into people (workspace_id, name) values (w, btrim(d.person_name)) returning id into who; end if;
    end if;
    insert into entries (workspace_id, type, entry_date, amount, category_id, item_id, person_id, payment_mode, bank_account_id, note, reference_no,
                         receipt_available, bill_path, payment_proof_path, created_by)
    values (w, d.type, d.entry_date, d.amount, d.category_id, d.item_id, who, d.payment_mode, d.bank_account_id, d.note, d.reference_no,
            d.bill_path is not null, d.bill_path, d.proof_path, d.posted_by) returning * into e;
    update telegram_drafts set status = 'saved', entry_id = e.id where id = d.id returning * into d;
  else
    select * into e from entries where id = d.entry_id;
  end if;
  return _tg_draft(d) || jsonb_build_object('voucher', e.voucher_no);
end $$;

create or replace function tg_draft_cancel(p_key text, p_tg_user bigint, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare w uuid := _tg_ws(p_key); d telegram_drafts := _tg_mine(w, p_tg_user, p_id);
begin
  update telegram_drafts set status = 'cancelled' where id = d.id and status = 'open' returning * into d;
  if d.id is null then select * into d from telegram_drafts where id = p_id; end if;
  return _tg_draft(d);
end $$;

-- ----------------------------------------------------------------------------------------
-- 5. Photos
-- ----------------------------------------------------------------------------------------
create or replace function tg_upload_ok(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from telegram_drafts where status = 'open' and p_name in (bill_path, proof_path)) $$;
drop policy if exists "receipts insert from telegram" on storage.objects;
create policy "receipts insert from telegram" on storage.objects for insert to anon
  with check (bucket_id = 'receipts' and tg_upload_ok(name));

-- ----------------------------------------------------------------------------------------
-- 6. Who may call what
-- ----------------------------------------------------------------------------------------
do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'tg\_%' loop
    execute format('revoke all on function %s from public, authenticated', f);
    execute format('grant execute on function %s to anon', f);
  end loop;
  for f in select p.oid::regprocedure from pg_proc p where p.pronamespace = 'public'::regnamespace
              and p.proname in ('set_telegram_recording', 'telegram_recording_status', 'set_telegram_person') loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- ----------------------------------------------------------------------------------------
-- 7. Close the internal functions to the API (see 1). Everything that needs them runs as their owner.
-- ----------------------------------------------------------------------------------------
do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p where p.pronamespace = 'public'::regnamespace
              and (p.proname like '\_%' or p.proname = 'run_daily_reports') loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- ======================================================================
-- 20260101000012_report_time.sql
-- ======================================================================
-- ExpenseFlow v3.0 — each workspace chooses when its daily report goes out.
-- Run AFTER 20260101000011_telegram_recording.sql (SQL Editor -> New query -> paste -> Run). Safe to run again.
--
-- A time before noon reports on the day before (3:30 AM for Mangalarti, as until now). A time from noon on
-- reports on that same day, so 9:00 PM closes the day. Entries made after it has gone out are not sent again
-- by themselves; "Send … now" resends the day. Workspaces that change nothing stay at 3:30 AM.

-- ----------------------------------------------------------------------------------------
-- 1. The time (India), on the hour or the half hour
-- ----------------------------------------------------------------------------------------
alter table report_settings add column if not exists send_at time not null default '03:30';
alter table report_settings drop constraint if exists report_settings_send_at_check;
alter table report_settings add constraint report_settings_send_at_check
  check (extract(minute from send_at) in (0, 30) and extract(second from send_at) = 0);

-- As before, plus the time. p_token: null keeps the saved one, '' removes it. p_send_at: null keeps the saved one.
drop function if exists set_daily_report(uuid, boolean, text, text);
create or replace function set_daily_report(p_ws uuid, p_enabled boolean, p_chat_id text, p_token text default null, p_send_at time default null) returns void
language plpgsql security definer set search_path = public as $$
declare tok text := nullif(btrim(coalesce(p_token, '')), ''); chat text := nullif(btrim(coalesce(p_chat_id, '')), '');
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can change the daily report'; end if;
  if tok is not null and tok !~ '^[0-9]{5,}:[A-Za-z0-9_-]{30,}$' then
    raise exception 'That does not look like a Telegram bot token (it is the line @BotFather gives, like 123456789:AAF…)';
  end if;
  if chat is not null and chat !~ '^(-?[0-9]{5,}|@[A-Za-z][A-Za-z0-9_]{4,})$' then
    raise exception 'The group chat id is a number such as -1001234567890 (or @channelname)';
  end if;
  if p_send_at is not null and (extract(minute from p_send_at) not in (0, 30) or extract(second from p_send_at) <> 0) then
    raise exception 'Choose a time on the hour or the half hour';
  end if;
  if p_token is not null then
    if tok is null then delete from private.report_secrets where workspace_id = p_ws;
    else insert into private.report_secrets (workspace_id, telegram_token) values (p_ws, tok)
         on conflict (workspace_id) do update set telegram_token = excluded.telegram_token; end if;
  end if;
  if p_enabled and (chat is null or not exists (select 1 from private.report_secrets where workspace_id = p_ws)) then
    raise exception 'Add the bot token and the group chat id before switching the daily report on';
  end if;
  insert into report_settings (workspace_id, enabled, telegram_chat_id, send_at, updated_at, updated_by)
  values (p_ws, p_enabled, chat, coalesce(p_send_at, '03:30'), now(), auth.uid())
  on conflict (workspace_id) do update set enabled = excluded.enabled, telegram_chat_id = excluded.telegram_chat_id,
    send_at = coalesce(p_send_at, report_settings.send_at), updated_at = now(), updated_by = auth.uid();
end $$;

-- ----------------------------------------------------------------------------------------
-- 2. The job: every half hour, for the workspaces whose time has just come
-- ----------------------------------------------------------------------------------------
drop function if exists run_daily_reports();
create or replace function run_daily_reports(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare s record; total int := 0; ist timestamp := p_now at time zone 'Asia/Kolkata'; d date;
begin
  for s in select r.workspace_id, r.send_at from report_settings r
            where r.enabled and r.telegram_chat_id is not null
              and ist >= ist::date + r.send_at and ist < ist::date + r.send_at + interval '30 minutes'
              and exists (select 1 from private.report_secrets t where t.workspace_id = r.workspace_id) loop
    d := ist::date - case when s.send_at < '12:00' then 1 else 0 end;
    begin
      total := total + _send_daily_report(s.workspace_id, d, 'scheduled');
    exception when others then
      insert into report_deliveries (workspace_id, report_date, kind, message, error) values (s.workspace_id, d, 'scheduled', '(not sent)', sqlerrm);
    end;
  end loop;
  return total;
end $$;

do $$ begin
  if exists (select 1 from pg_namespace where nspname = 'cron') then
    perform cron.schedule('daily-report-mangalarti', '0,30 * * * *', 'select public.run_daily_reports()');
  end if;
end $$;

-- ----------------------------------------------------------------------------------------
-- 3. Words that named 3:30
-- ----------------------------------------------------------------------------------------
create or replace function send_daily_report_test(p_ws uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m text; s report_settings;
begin
  if not can_manage(p_ws) then raise exception 'Only owners and admins can send the daily report'; end if;
  select * into s from report_settings where workspace_id = p_ws;
  m := 'Hare Krishna 🙏' || E'\n' || (select name from workspaces where id = p_ws) || E' — the daily report is connected.\n'
    || case when s.enabled then 'It arrives here every day at ' || to_char(date '2000-01-01' + s.send_at, 'FMHH12:MI AM')
              || case when s.send_at < '12:00' then ' with the previous day''s' else ' with that day''s' end || ' income and expense.'
            else 'Sending it automatically is switched off.' end;
  insert into report_deliveries (workspace_id, kind, message, request_id) values (p_ws, 'test', m, _telegram_send(p_ws, m));
end $$;

-- The activity log says "automatically": the time is no longer the same everywhere.
do $$ begin
  execute replace(pg_get_functiondef('public.log_activity()'::regprocedure), ''' at 3:30 AM''', ''' automatically''');
end $$;

-- ----------------------------------------------------------------------------------------
-- 4. Who may call what
-- ----------------------------------------------------------------------------------------
do $$ begin
  execute 'revoke all on function run_daily_reports(timestamptz) from public, anon, authenticated';
  execute 'revoke all on function set_daily_report(uuid, boolean, text, text, time) from public, anon';
  execute 'grant execute on function set_daily_report(uuid, boolean, text, text, time) to authenticated';
end $$;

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
