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
