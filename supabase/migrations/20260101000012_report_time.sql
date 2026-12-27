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
