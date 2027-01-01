-- KEC Makerspace Events: database schema, roles and protection
-- Run once in the Supabase SQL editor (or via the Supabase connector).
-- QR payloads: tickets "MSE1:T:<token>", coupons "MSE1:C:<token>".

create extension if not exists pgcrypto;

-- ---------- People ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  email text not null default '',
  is_admin boolean not null default false,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, full_name)
  values (new.id, left(coalesce(new.email,''), 200), left(trim(coalesce(new.raw_user_meta_data->>'full_name','')), 80))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- Events and roles ----------
create table if not exists public.events (
  id uuid primary key default gen_random_uuid(),
  slug text unique not null,
  name text not null,
  event_date date,
  time_text text default '',
  venue text default '',
  ticket_prefix text not null default 'TKT',
  date_text text default '',              -- e.g. 'Saturday, 2 January 2027'
  tagline text default '',
  zones text[] not null default '{}',     -- shown on the ticket
  evening_category text,                  -- tickets that only cover the evening, e.g. 'Jam Session'
  evening_from timestamptz,               -- these are not let in before this time
  evening_time_text text,                 -- shown on these tickets instead of time_text
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.events add column if not exists competitions text[] not null default '{}';  -- added by an admin, before anyone has registered

create table if not exists public.vendors (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  name text not null,
  share_percent numeric(5,2) not null default 20,
  created_at timestamptz not null default now(),
  unique (event_id, name)
);

-- roles: manager, desk, counter, vendor, viewer, lead, guide and tour_lead for the makerspace tours  (admins are global: profiles.is_admin)
create table if not exists public.event_roles (
  event_id uuid not null references public.events(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null check (role in ('manager','desk','counter','vendor','viewer')),
  vendor_id uuid references public.vendors(id) on delete set null,
  label text default '',            -- e.g. "Desk 2", "Counter 1"
  created_at timestamptz not null default now(),
  primary key (event_id, user_id)
);
alter table public.event_roles drop constraint if exists event_roles_role_check;
alter table public.event_roles add constraint event_roles_role_check check (role in ('manager','desk','counter','vendor','viewer','lead','guide','tour_lead'));
-- Competitions this person leads or helps with. They see the contact details of these competitors only.
alter table public.event_roles add column if not exists competitions text[] not null default '{}';

-- ---------- Tickets ----------
create table if not exists public.attendees (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  seq int not null,
  ticket_no text not null,
  full_name text not null,
  email text not null default '',
  phone text default '',
  category text default '',
  ext_key text not null,                 -- dedupe key from the source list (e.g. email or timestamp+email)
  token text not null unique default rtrim(replace(replace(encode(gen_random_bytes(16),'base64'),'/','_'),'+','-'),'='),
  status text not null default 'active' check (status in ('active','void')),
  email_status text not null default 'pending' check (email_status in ('pending','sent','failed','hold')),
  email_sent_at timestamptz,
  email_error text,
  notes text default '',
  created_by uuid,
  created_at timestamptz not null default now(),
  unique (event_id, seq),
  unique (event_id, ticket_no),
  unique (event_id, ext_key)
);
-- One ticket per person: everything else they do at the event goes here, not on a second ticket.
alter table public.attendees add column if not exists roles text[] not null default '{}';         -- e.g. Volunteer, Stall
alter table public.attendees add column if not exists competitions text[] not null default '{}';
alter table public.attendees add column if not exists edited boolean not null default false;     -- changed in the app: the sheet no longer changes it
alter table public.attendees add column if not exists gift text not null default '';             -- what the desk hands over at the first entry, e.g. NFC tag

create table if not exists public.checkins (
  attendee_id uuid primary key references public.attendees(id) on delete cascade,
  event_id uuid not null references public.events(id) on delete cascade,
  scanned_by uuid references public.profiles(id),
  device text default '',
  scanned_at timestamptz not null default now(),
  method text not null default 'qr'      -- qr | manual | offline
);

-- ---------- Coupons ----------
create table if not exists public.coupon_types (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  code text not null,                    -- VM, CM, R100
  kind text not null check (kind in ('item','value')),
  name text not null,
  price int not null,
  vendor_id uuid references public.vendors(id) on delete set null,  -- item coupons: who serves it
  color text default '#0f7f7a',
  check (kind <> 'item' or vendor_id is not null),   -- a food coupon without a stall could be used anywhere
  unique (event_id, code)
);

create table if not exists public.coupon_sales (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  sold_by uuid references public.profiles(id),
  method text not null check (method in ('cash','esewa','other')),
  total int not null,
  coupon_count int not null,
  created_at timestamptz not null default now()
);

create table if not exists public.coupons (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  type_id uuid not null references public.coupon_types(id) on delete cascade,
  serial int not null,
  label text not null,                   -- VM-0001
  token text not null unique,
  status text not null default 'printed' check (status in ('printed','sold','used','void')),
  sale_id uuid references public.coupon_sales(id),
  sold_by uuid references public.profiles(id),
  sold_at timestamptz,
  used_by uuid references public.profiles(id),
  used_vendor_id uuid references public.vendors(id),
  used_at timestamptz,
  unique (event_id, label)
);

-- ---------- Audit ----------
create table if not exists public.audit_log (
  id bigserial primary key,
  event_id uuid,
  user_id uuid,
  action text not null,
  ref text default '',
  result text default '',
  detail jsonb default '{}'::jsonb,
  at timestamptz not null default now()
);
create index if not exists audit_event_at on public.audit_log(event_id, at desc);

-- ---------- Settings (mailer secret etc.) ----------
create table if not exists public.app_settings (
  key text primary key,
  value text not null
);
insert into public.app_settings(key, value)
  values ('mailer_secret', encode(gen_random_bytes(24),'hex'))
  on conflict (key) do nothing;

-- When someone typed an email on the sign-in page. Only the time, never the email. Used to stop endless guessing.
create table if not exists public.sign_in_checks (at timestamptz not null default now());
alter table public.sign_in_checks enable row level security;

-- ---------- Helper functions ----------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from profiles where id = auth.uid() and is_admin and active)
$$;

create or replace function public.event_role(p_event uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when (select is_admin from profiles where id = auth.uid() and active) then 'admin'
              else (select r.role from event_roles r join profiles p on p.id = r.user_id
                    where r.event_id = p_event and r.user_id = auth.uid() and p.active) end
$$;

create or replace function public.has_role(p_event uuid, p_roles text[]) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.event_role(p_event) = 'admin' or public.event_role(p_event) = any(p_roles), false)
$$;

create or replace function public.log_action(p_event uuid, p_action text, p_ref text, p_result text, p_detail jsonb default '{}')
returns void language sql security definer set search_path = public as $$
  insert into audit_log(event_id, user_id, action, ref, result, detail)
  values (p_event, auth.uid(), p_action, p_ref, p_result, coalesce(p_detail,'{}'::jsonb));
$$;

-- ---------- Row level security ----------
alter table public.profiles enable row level security;
alter table public.events enable row level security;
alter table public.vendors enable row level security;
alter table public.event_roles enable row level security;
alter table public.attendees enable row level security;
alter table public.checkins enable row level security;
alter table public.coupon_types enable row level security;
alter table public.coupon_sales enable row level security;
alter table public.coupons enable row level security;
alter table public.audit_log enable row level security;
alter table public.app_settings enable row level security;

drop policy if exists p_profiles_read on public.profiles;
create policy p_profiles_read on public.profiles for select using (id = auth.uid() or public.is_admin());
drop policy if exists p_profiles_admin on public.profiles;
create policy p_profiles_admin on public.profiles for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists p_events_read on public.events;
create policy p_events_read on public.events for select using (public.is_admin() or exists(select 1 from event_roles r where r.event_id = id and r.user_id = auth.uid()));
drop policy if exists p_events_admin on public.events;
create policy p_events_admin on public.events for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists p_vendors_read on public.vendors;
create policy p_vendors_read on public.vendors for select using (public.has_role(event_id, array['manager']));  -- holds what each stall was paid
drop policy if exists p_vendors_write on public.vendors;
create policy p_vendors_write on public.vendors for all using (public.has_role(event_id, array['manager'])) with check (public.has_role(event_id, array['manager']));

drop policy if exists p_roles_read on public.event_roles;
create policy p_roles_read on public.event_roles for select using (user_id = auth.uid() or public.is_admin());
drop policy if exists p_roles_admin on public.event_roles;
create policy p_roles_admin on public.event_roles for all using (public.is_admin()) with check (public.is_admin());

-- attendees: full rows only for admin + manager. Desk uses RPCs that return limited fields.
drop policy if exists p_att_read on public.attendees;
create policy p_att_read on public.attendees for select using (public.has_role(event_id, array['manager']));
drop policy if exists p_att_write on public.attendees;
create policy p_att_write on public.attendees for all using (public.has_role(event_id, array['manager'])) with check (public.has_role(event_id, array['manager']));

drop policy if exists p_chk_read on public.checkins;
create policy p_chk_read on public.checkins for select using (public.has_role(event_id, array['manager','viewer']));

drop policy if exists p_ct_read on public.coupon_types;
create policy p_ct_read on public.coupon_types for select using (public.event_role(event_id) is not null);
drop policy if exists p_ct_write on public.coupon_types;
create policy p_ct_write on public.coupon_types for all using (public.has_role(event_id, array['manager'])) with check (public.has_role(event_id, array['manager']));

drop policy if exists p_cs_read on public.coupon_sales;
create policy p_cs_read on public.coupon_sales for select using (public.has_role(event_id, array['manager']) or sold_by = auth.uid());

drop policy if exists p_cp_read on public.coupons;
create policy p_cp_read on public.coupons for select using (public.has_role(event_id, array['manager']));

drop policy if exists p_audit_read on public.audit_log;
create policy p_audit_read on public.audit_log for select using (public.is_admin() or (event_id is not null and public.has_role(event_id, array['manager'])));

-- app_settings: admin only
drop policy if exists p_settings_admin on public.app_settings;
create policy p_settings_admin on public.app_settings for all using (public.is_admin()) with check (public.is_admin());

-- KEC Makerspace Events: app functions (all checks happen here, in the database)
-- Always run 004 and later files again after this one: the end of this file opens every function, and they close their own helpers.

-- Parse "MSE1:T:<token>" / "MSE1:C:<token>"
create or replace function public._qr_token(p_payload text, p_kind text) returns text
language sql immutable as $$
  select case when p_payload like 'MSE1:' || p_kind || ':%' then substr(p_payload, 8) else null end
$$;

-- Tidies a list from the sheet or the app: no blanks, no repeats, sensible length.
create or replace function public._tidy(p text[]) returns text[]
language sql immutable as $$
  select coalesce(array_agg(v order by n), '{}') from (
    select distinct on (lower(v)) v, n from (select left(trim(x), 40) v, n from unnest(p) with ordinality u(x, n)) t where v <> '' order by lower(v), n) d
$$;
create or replace function public._json_list(p jsonb) returns text[]
language sql immutable as $$
  select _tidy(case when jsonb_typeof(p) = 'array' then array(select jsonb_array_elements_text(p)) else '{}'::text[] end)
$$;
-- Everything the person is, in one line: "KEC Student · Volunteer · Robo Race"
create or replace function public._label(a attendees) returns text
language sql immutable as $$ select concat_ws(' · ', nullif(a.category,''), nullif(array_to_string(a.roles || a.competitions, ' · '), '')) $$;
-- People with a role or a competition go in and out all day.
create or replace function public._comes_back(a attendees) returns boolean
language sql immutable as $$ select cardinality(a.roles || a.competitions) > 0 $$;

-- Changes whenever the guest's details change, so an old form cannot write over a newer one.
create or replace function public._rev(a attendees) returns text
language sql immutable as $$ select md5(jsonb_build_array(a.full_name, a.email, a.phone, a.category, a.roles, a.competitions)::text) $$;

-- ---------- Session ----------
create or replace function public.my_access() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'user_id', p.id, 'email', p.email, 'full_name', p.full_name, 'is_admin', p.is_admin, 'active', p.active,
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id, 'name', e.name, 'slug', e.slug, 'event_date', e.event_date, 'venue', e.venue,
        'role', case when p.is_admin then 'admin' else r.role end,
        'label', coalesce(r.label,''), 'competitions', to_jsonb(coalesce(r.competitions,'{}')), 'vendor_id', r.vendor_id, 'vendor_name', v.name) order by e.event_date desc)
      from events e
      left join event_roles r on r.event_id = e.id and r.user_id = p.id
      left join vendors v on v.id = r.vendor_id
      where e.active and (p.is_admin or r.user_id is not null)), '[]'::jsonb))
  from profiles p where p.id = auth.uid() and p.active
$$;

-- Nobody renames themselves: an admin must be able to trust the name next to a job.
drop function if exists public.update_my_name(text);

-- ---------- Ticket scanning ----------
-- p_scanned_at is set only when a phone sends a scan it saved while offline.
create or replace function public.scan_ticket(p_event uuid, p_payload text, p_device text default '', p_scanned_at timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a attendees; c checkins; ev events; who text; tok text; at_time timestamptz := least(coalesce(p_scanned_at, now()), now());
begin
  if not has_role(p_event, array['manager','desk']) then raise exception 'not allowed'; end if;
  tok := _qr_token(p_payload, 'T');
  if tok is null then
    perform log_action(p_event, 'scan_ticket', left(p_payload, 40), 'not_a_ticket');
    return jsonb_build_object('result','invalid','message','This is not an event ticket QR.');
  end if;
  select * into a from attendees where token = tok;
  if a.id is null then
    perform log_action(p_event, 'scan_ticket', left(tok, 8), 'unknown');
    return jsonb_build_object('result','invalid','message','Ticket not found. It may be fake.');
  end if;
  if a.event_id <> p_event then
    perform log_action(p_event, 'scan_ticket', a.ticket_no, 'other_event');
    return jsonb_build_object('result','invalid','message','This ticket is for a different event.','ticket_no',a.ticket_no);
  end if;
  if a.status = 'void' then
    perform log_action(p_event, 'scan_ticket', a.ticket_no, 'void');
    return jsonb_build_object('result','invalid','message','This ticket was cancelled.','ticket_no',a.ticket_no,'name',a.full_name);
  end if;
  select * into ev from events where id = p_event;
  if a.category = ev.evening_category and not _comes_back(a) and at_time < ev.evening_from
     and not exists (select 1 from checkins where attendee_id = a.id) then
    perform log_action(p_event, 'scan_ticket', a.ticket_no, 'early');
    return jsonb_build_object('result','early','name',a.full_name,'category',_label(a),'ticket_no',a.ticket_no,
      'opens_at',ev.evening_from,'message','This ticket is for the evening only.');
  end if;
  insert into checkins(attendee_id, event_id, scanned_by, device, method, scanned_at)
    values (a.id, p_event, auth.uid(), coalesce(p_device,''), case when p_scanned_at is null then 'qr' else 'offline' end, at_time)
    on conflict (attendee_id) do nothing returning * into c;
  if c.attendee_id is null then
    select ch.* into c from checkins ch where ch.attendee_id = a.id;
    -- The first answer never reached this phone, so it saved the scan and is sending it again.
    -- Someone else may have signed in on it since, so the exact same saved scan counts too.
    if p_scanned_at is not null and c.device = coalesce(p_device,'') and ((c.method = 'offline' and c.scanned_at = at_time)
       or (c.scanned_by = auth.uid() and abs(extract(epoch from c.scanned_at - at_time)) < 120)) then
      return jsonb_build_object('result','ok','name',a.full_name,'category',_label(a),'ticket_no',a.ticket_no,'gift',a.gift,'message','Welcome!');
    end if;
    select coalesce(nullif(r.label,''), nullif(p.full_name,''), p.email) into who
      from profiles p left join event_roles r on r.user_id = p.id and r.event_id = p_event where p.id = c.scanned_by;
    perform log_action(p_event, 'scan_ticket', a.ticket_no, 'already');
    return jsonb_build_object('result','already','comes_back',_comes_back(a),'name',a.full_name,'category',_label(a),'ticket_no',a.ticket_no,
      'first_at',c.scanned_at,'first_by',coalesce(who,''),'gift',a.gift,'message','Already entered.');
  end if;
  perform log_action(p_event, 'scan_ticket', a.ticket_no, 'ok');
  return jsonb_build_object('result','ok','name',a.full_name,'category',_label(a),'ticket_no',a.ticket_no,'gift',a.gift,'message','Welcome!');
end $$;

create or replace function public.manual_checkin(p_event uuid, p_attendee uuid, p_device text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare a attendees; n int;
begin
  if not has_role(p_event, array['manager','desk']) then raise exception 'not allowed'; end if;
  select * into a from attendees where id = p_attendee and event_id = p_event;
  if a.id is null or a.status = 'void' then return jsonb_build_object('result','invalid','message','Ticket not valid.'); end if;
  insert into checkins(attendee_id, event_id, scanned_by, device, method)
    values (a.id, p_event, auth.uid(), coalesce(p_device,''), 'manual') on conflict do nothing;
  get diagnostics n = row_count;
  perform log_action(p_event, 'manual_checkin', a.ticket_no, case when n = 1 then 'ok' else 'already' end);
  return jsonb_build_object('result', case when n = 1 then 'ok' else 'already' end, 'name', a.full_name, 'category', _label(a), 'ticket_no', a.ticket_no, 'gift', a.gift);
end $$;

create or replace function public.undo_checkin(p_event uuid, p_attendee uuid)
returns void language plpgsql security definer set search_path = public as $$
declare t text;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  delete from checkins where attendee_id = p_attendee and event_id = p_event;
  select ticket_no into t from attendees where id = p_attendee;
  perform log_action(p_event, 'undo_checkin', coalesce(t,''), 'ok');
end $$;

-- Search: desk sees name, category, ticket no, arrival. Managers also see email/phone/email status.
create or replace function public.search_attendees(p_event uuid, p_q text, p_limit int default 50)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare is_mgr boolean;
begin
  if not has_role(p_event, array['manager','desk','viewer']) then raise exception 'not allowed'; end if;
  is_mgr := has_role(p_event, array['manager']);
  return coalesce((select jsonb_agg(x) from (
    select jsonb_build_object('id', a.id, 'ticket_no', a.ticket_no, 'name', a.full_name, 'category', _label(a),
      'status', a.status, 'arrived_at', c.scanned_at, 'gift', a.gift,
      'email', case when is_mgr then a.email end, 'phone', case when is_mgr then a.phone end,
      'email_status', case when is_mgr then a.email_status end)
      || case when is_mgr then jsonb_build_object('base_category', a.category, 'roles', to_jsonb(a.roles), 'competitions', to_jsonb(a.competitions), 'rev', _rev(a)) else '{}'::jsonb end x
    from attendees a left join checkins c on c.attendee_id = a.id
    where a.event_id = p_event and (coalesce(p_q,'') = '' or a.full_name ilike '%'||p_q||'%' or a.ticket_no ilike '%'||p_q||'%' or _label(a) ilike '%'||p_q||'%'
      or (is_mgr and (a.email ilike '%'||p_q||'%' or a.phone ilike '%'||p_q||'%')))
    order by a.seq limit p_limit) s), '[]'::jsonb);
end $$;

-- Who has arrived for each competition, with contact details. Admins and managers see all, others only the competitions given to them.
-- A team is a role that starts with "Team ", like "Team Falcon". shortcut: one team per person, add a team per competition if someone joins two.
create or replace function public.competition_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare everyone boolean := has_role(p_event, array['manager']); mine text[];
begin
  select array(select lower(x) from unnest(r.competitions) x) into mine
    from event_roles r join profiles p on p.id = r.user_id where r.event_id = p_event and r.user_id = auth.uid() and p.active;
  if not everyone and coalesce(cardinality(mine),0) = 0 then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('name', k.name, 'total', g.total, 'arrived', g.arrived, 'people', g.people) order by lower(k.name))
    from (select min(x) name from (select unnest(competitions) x from events where id = p_event
            union all select unnest(competitions) from attendees where event_id = p_event and status = 'active') u group by lower(x)) k
    cross join lateral (
      select count(*) total, count(c.attendee_id) arrived, coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'name', a.full_name,
        'ticket_no', a.ticket_no, 'phone', a.phone, 'email', a.email, 'arrived_at', c.scanned_at,
        'team', coalesce((select t from unnest(a.roles) x, regexp_replace(x, '[\s' || chr(160) || ']+', ' ', 'g') t
          where t ~* '^team .' and t !~* '^team (lead|leader|captain|member)$' limit 1), '')) order by lower(a.full_name)), '[]'::jsonb) people
      from attendees a left join checkins c on c.attendee_id = a.id
      where a.event_id = p_event and a.status = 'active' and exists (select 1 from unnest(a.competitions) y where lower(y) = lower(k.name))) g
    where everyone or lower(k.name) = any(mine)), '[]'::jsonb);
end $$;

-- Someone who helps at the event, not a guest, judge, stall or competitor.
create or replace function public._helps(p_roles text[]) returns boolean
language sql immutable as $$
  select exists (select 1 from unnest(p_roles) x where lower(trim(regexp_replace(x, '[\s' || chr(160) || ']+', ' ', 'g'))) in ('admin','lead','moderator','guide','organizer','volunteer'))
$$;

-- Phone numbers of the people helping, for the people helping. Not for food stalls. Guests, judges and competitors without a helping role are never listed.
create or replace function public.phone_directory(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager','desk','counter','viewer','lead','guide','tour_lead']) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('name', a.full_name, 'roles', to_jsonb(k.roles), 'phone', a.phone) order by lower(a.full_name))
    from attendees a cross join lateral (
      select array_agg(t order by n) filter (where t !~* '^team ') roles
      from unnest(a.roles) with ordinality u(x, n), regexp_replace(x, '[\s' || chr(160) || ']+', ' ', 'g') t) k
    where a.event_id = p_event and a.status = 'active' and _helps(a.roles)), '[]'::jsonb);
end $$;

create or replace function public.event_stats(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager','desk','viewer','counter']) then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'tickets', (select count(*) from attendees where event_id = p_event and status = 'active'),
    'arrived', (select count(*) from checkins where event_id = p_event),
    'emails_pending', (select count(*) from attendees where event_id = p_event and status='active' and email_status = 'pending' and email <> ''),
    'emails_failed', (select count(*) from attendees where event_id = p_event and status='active' and email_status = 'failed'),
    'emails_sent', (select count(*) from attendees where event_id = p_event and email_status = 'sent'),
    'by_category', coalesce((select jsonb_agg(jsonb_build_object('category', category, 'tickets', t, 'arrived', a) order by t desc) from (
        select coalesce(nullif(a.category,''),'Other') category, count(*) t, count(c.attendee_id) a
        from attendees a left join checkins c on c.attendee_id = a.id
        where a.event_id = p_event and a.status = 'active' group by 1) s), '[]'::jsonb),
    'last_hour', (select count(*) from checkins where event_id = p_event and scanned_at > now() - interval '1 hour'),
    'coupons_sold_rs', (select coalesce(sum(total),0) from coupon_sales where event_id = p_event),
    'coupons_used', (select count(*) from coupons where event_id = p_event and status = 'used'));
end $$;

-- People who help at the event come in without a ticket, so they never wait for an email, whichever way they were added or changed.
create or replace function public._hold_helpers() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.email_status = 'pending' and (_helps(new.roles) or lower(trim(regexp_replace(new.category, '[\s' || chr(160) || ']+', ' ', 'g'))) in ('event team', 'makerspace team', 'volunteer', 'volunteers')) then new.email_status := 'hold'; end if;
  return new;
end $$;
drop trigger if exists hold_helpers on public.attendees;
create trigger hold_helpers before insert or update on public.attendees for each row execute function public._hold_helpers();

create or replace function public.resend_ticket(p_event uuid, p_attendee uuid)
returns void language plpgsql security definer set search_path = public as $$
declare st text;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  update attendees set email_status = 'pending', email_error = null where id = p_attendee and event_id = p_event returning email_status into st;
  if st = 'hold' then raise exception 'Volunteers and team members do not get ticket emails.'; end if;
  perform log_action(p_event, 'resend_ticket', p_attendee::text, 'ok');
end $$;

create or replace function public.void_ticket(p_event uuid, p_attendee uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  update attendees set status = 'void' where id = p_attendee and event_id = p_event;
  update tour_bookings set status = 'cancelled' where attendee_id = p_attendee and event_id = p_event and status = 'booked';  -- frees the tour place (table from 005)
  perform log_action(p_event, 'void_ticket', p_attendee::text, 'ok');
end $$;

-- Brings back a ticket cancelled by mistake, with the same QR.
create or replace function public.restore_ticket(p_event uuid, p_attendee uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  update attendees set status = 'active' where id = p_attendee and event_id = p_event;
  perform log_action(p_event, 'restore_ticket', p_attendee::text, 'ok');
end $$;

-- ---------- Mailer (Google Apps Script in the KEC Makerspace Gmail, uses the mailer secret) ----------
create or replace function public._mailer_ok(p_secret text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from app_settings where key = 'mailer_secret' and value = p_secret)
$$;

create or replace function public.mailer_pending(p_secret text, p_limit int default 20)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not _mailer_ok(p_secret) then raise exception 'bad secret'; end if;
  return coalesce((select jsonb_agg(x) from (
    select jsonb_build_object('id', a.id, 'ticket_no', a.ticket_no, 'name', a.full_name, 'email', a.email,
      'category', _label(a), 'comes_back', _comes_back(a), 'token', a.token, 'event_name', e.name, 'event_date', e.event_date,
      'time_text', e.time_text, 'venue', e.venue) x
    from attendees a join events e on e.id = a.event_id
    where a.status = 'active' and a.email_status = 'pending' and a.email <> '' and e.active
    order by a.created_at limit p_limit) s), '[]'::jsonb);
end $$;

create or replace function public.mailer_mark(p_secret text, p_id uuid, p_ok boolean, p_error text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not _mailer_ok(p_secret) then raise exception 'bad secret'; end if;
  update attendees set email_status = case when p_ok then 'sent' else 'failed' end,
    email_sent_at = case when p_ok then now() else email_sent_at end, email_error = p_error where id = p_id;
  insert into audit_log(event_id, action, ref, result) select event_id, 'email_ticket', ticket_no, case when p_ok then 'sent' else 'failed' end from attendees where id = p_id;
end $$;

-- mailer can also push the paid list from the Google Sheet
-- Adds one guest with the next ticket number. Only the sheet import and the admin screen use it.
create or replace function public._new_guest(p_event uuid, p_name text, p_email text, p_phone text, p_category text, p_key text, p_roles text[], p_competitions text[])
returns attendees language plpgsql security definer set search_path = public as $$
declare a attendees; nxt int;
begin
  perform pg_advisory_xact_lock(hashtext(p_event::text));
  select coalesce(max(seq),0) + 1 into nxt from attendees where event_id = p_event;
  insert into attendees(event_id, seq, ticket_no, full_name, email, phone, category, ext_key, roles, competitions)
    select p_event, nxt, ticket_prefix || '-' || lpad(nxt::text, 4, '0'), trim(p_name), lower(trim(coalesce(p_email,''))), trim(coalesce(p_phone,'')),
      trim(coalesce(p_category,'')), lower(trim(p_key)), p_roles, p_competitions from events where id = p_event
    returning * into a;
  return a;
end $$;

create or replace function public.mailer_import(p_secret text, p_event_slug text, p_rows jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare ev uuid; r jsonb; pref text; evening text; nxt int; n int; added int := 0; skipped int := 0; updated int := 0; chk text[] := '{}';
begin
  if not _mailer_ok(p_secret) then raise exception 'bad secret'; end if;
  select id, ticket_prefix, evening_category into ev, pref, evening from events where slug = p_event_slug;
  if ev is null then raise exception 'event not found'; end if;
  perform pg_advisory_xact_lock(hashtext(ev::text));
  select coalesce(max(seq),0) into nxt from attendees where event_id = ev;
  for r in select * from jsonb_array_elements(p_rows) loop
    if coalesce(trim(r->>'full_name'),'') = '' or coalesce(trim(r->>'ext_key'),'') = '' then skipped := skipped + 1; continue; end if;
    if exists(select 1 from attendees where event_id = ev and ext_key = lower(trim(r->>'ext_key'))) then
      -- Already has a ticket: same QR, but the phone, roles and competitions follow the sheet. An evening-only guest who now has a day category gets it.
      update attendees a set roles = new.roles, competitions = new.competitions, category = new.category, phone = new.phone
      from (select o.id, case when r ? 'roles' then _json_list(r->'roles') else o.roles end roles,
              case when r ? 'competitions' then _json_list(r->'competitions') else o.competitions end competitions,
              case when o.category = evening and trim(coalesce(r->>'category','')) <> '' then trim(r->>'category') else o.category end category,
              case when r ? 'phone' then trim(coalesce(r->>'phone','')) else o.phone end phone
            from attendees o where o.event_id = ev and o.ext_key = lower(trim(r->>'ext_key'))) new
      where a.id = new.id and not a.edited and (a.roles, a.competitions, a.category, a.phone) is distinct from (new.roles, new.competitions, new.category, new.phone);
      get diagnostics n = row_count;
      updated := updated + n; skipped := skipped + 1 - n; continue;
    end if;
    nxt := nxt + 1;
    -- Same email, or same name and phone, or same name and both without email, as an earlier guest: maybe a corrected row, so staff should look.
    if exists(select 1 from attendees o where o.event_id = ev and o.status = 'active' and ((o.email <> '' and o.email = lower(trim(r->>'email')))
        or (o.phone <> '' and o.phone = trim(r->>'phone') and lower(o.full_name) = lower(trim(r->>'full_name')))
        or (o.email = '' and trim(coalesce(r->>'email','')) = '' and lower(o.full_name) = lower(trim(r->>'full_name'))))) then
      chk := chk || (pref || '-' || lpad(nxt::text, 4, '0'));
    end if;
    perform _new_guest(ev, r->>'full_name', r->>'email', r->>'phone', r->>'category', r->>'ext_key', _json_list(r->'roles'), _json_list(r->'competitions'));
    added := added + 1;
  end loop;
  insert into audit_log(event_id, action, result, detail) values (ev, 'mailer_import', 'ok', jsonb_build_object('added', added, 'updated', updated, 'skipped', skipped));
  return jsonb_build_object('added', added, 'updated', updated, 'skipped', skipped, 'check', to_jsonb(chk));
end $$;

-- ---------- Coupons ----------
-- Finds a stall by name, ignoring capitals and outer spaces, or adds it.
create or replace function public._stall(p_event uuid, p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare vid uuid; nm text := left(trim(coalesce(p_name,'')), 60);
begin
  if nm = '' then raise exception 'Enter the stall name.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_event::text));
  select id into vid from vendors where event_id = p_event and lower(name) = lower(nm);
  if vid is null then insert into vendors(event_id, name) values (p_event, nm) returning id into vid; end if;
  return vid;
end $$;

-- Print page: the coupons that exist, and adding a new one (food item for one stall, or a money amount).
create or replace function public.coupon_types_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(x order by x->>'kind', x->>'name') from (
    select jsonb_build_object('code', t.code, 'kind', t.kind, 'name', t.name, 'price', t.price, 'color', t.color, 'vendor', v.name,
      'printed', count(c.id), 'unsold', count(c.id) filter (where c.status = 'printed')) x
    from coupon_types t left join vendors v on v.id = t.vendor_id left join coupons c on c.type_id = t.id
    where t.event_id = p_event group by t.id, v.name) s), '[]'::jsonb);
end $$;

create or replace function public.add_coupon_type(p_event uuid, p_kind text, p_code text, p_name text, p_price int, p_vendor_name text default null, p_color text default '#0f7f7a')
returns void language plpgsql security definer set search_path = public as $$
declare cd text := upper(trim(coalesce(p_code,'')));
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  if p_kind is null or p_kind not in ('item','value') then raise exception 'Choose food or money coupon.'; end if;
  if cd !~ '^[A-Z0-9]{1,8}$' then raise exception 'The short code needs 1 to 8 letters or numbers.'; end if;
  if trim(coalesce(p_name,'')) = '' then raise exception 'Enter the name.'; end if;
  if coalesce(p_price,0) not between 1 and 100000 then raise exception 'Enter the price in rupees.'; end if;
  if coalesce(p_color,'') !~ '^#[0-9a-fA-F]{6}$' then raise exception 'Choose a colour.'; end if;
  if exists (select 1 from coupon_types where event_id = p_event and code = cd) then raise exception 'The code % is already used.', cd; end if;
  insert into coupon_types(event_id, code, kind, name, price, vendor_id, color)
    values (p_event, cd, p_kind, left(trim(p_name), 40), p_price, case when p_kind = 'item' then _stall(p_event, p_vendor_name) end, p_color);
  perform log_action(p_event, 'add_coupon_type', cd, 'ok', jsonb_build_object('price', p_price));
end $$;

-- Makes new unsold coupons and returns them for printing. Numbers always carry on from the last one.
create or replace function public.create_coupons(p_event uuid, p_code text, p_count int)
returns jsonb language plpgsql security definer set search_path = public, extensions as -- gen_random_bytes is in extensions on Supabase
 $$
declare t coupon_types; first int; res jsonb;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  if p_count is null or p_count not between 1 and 500 then raise exception 'Print between 1 and 500 at a time.'; end if;
  select * into t from coupon_types where event_id = p_event and code = p_code for update;
  if t.id is null then raise exception 'unknown coupon type %', p_code; end if;
  select coalesce(max(serial),0) + 1 into first from coupons where type_id = t.id;
  with made as (
    insert into coupons(event_id, type_id, serial, label, code, token)
    select p_event, t.id, n, t.code || '-' || lpad(n::text, 4, '0'), case when t.kind = 'item' then _code4() end, _token()
    from generate_series(first, first + p_count - 1) n returning serial, label, code, token)
  -- A food QR also carries its price and name, so the counter can sell without internet. The server never trusts them.
  select jsonb_agg(jsonb_build_object('label', label, 'token', token, 'number', label || coalesce('-' || code, ''),
    'qr', case when code is null then 'MSE1:C:' || token else 'MSE1:F:' || token || ':' || t.price || ':' || label || ':' || t.name end) order by serial) into res from made;
  perform log_action(p_event, 'create_coupons', t.code, 'ok', jsonb_build_object('count', p_count, 'first', first));
  return res;
end $$;

create or replace function public._coupon_info(c coupons) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', c.id, 'label', c.label, 'status', c.status, 'name', t.name, 'kind', t.kind,
    'price', t.price, 'color', t.color, 'vendor', v.name, 'sold_at', c.sold_at, 'used_at', c.used_at, 'used_vendor', uv.name,
    'by_me', coalesce(c.used_by = auth.uid(), false))
  from coupon_types t left join vendors v on v.id = t.vendor_id left join vendors uv on uv.id = c.used_vendor_id
  where t.id = c.type_id
$$;

create or replace function public.coupon_check(p_event uuid, p_payload text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c coupons; tok text;
begin
  if not has_role(p_event, array['manager','counter','vendor']) then raise exception 'not allowed'; end if;
  tok := _qr_token(p_payload, 'C');
  select * into c from coupons where token = tok and event_id = p_event and pack_id is null and (code is null or type_id in (select id from coupon_types where kind = 'item'));
  if p_payload ~ '^MSE1:[MPF]:' then return jsonb_build_object('result','invalid','message','Use the web page for this coupon, not the app.'); end if;
  if c.id is null then return jsonb_build_object('result','invalid','message','Not a valid coupon for this event.'); end if;
  return jsonb_build_object('result','ok') || _coupon_info(c);
end $$;

-- Counter: sell a batch of printed coupons in one payment
-- p_sale: an id the phone makes once per sale, so sending the same sale again never charges twice.
create or replace function public.coupon_sell(p_event uuid, p_payloads text[], p_method text, p_sale uuid default gen_random_uuid())
returns jsonb language plpgsql security definer set search_path = public as $$
declare c coupons; done coupon_sales; sale uuid; tot int := 0; n int := 0; tok text; p text; bad text[] := '{}';
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  p_payloads := array(select distinct x from unnest(p_payloads) x order by x);  -- each coupon once
  if cardinality(p_payloads) = 0 then return jsonb_build_object('result','error','message','No coupons to sell.'); end if;
  foreach p in array p_payloads loop
    tok := _qr_token(p, 'C');
    select * into c from coupons where token = tok and event_id = p_event and pack_id is null and (code is null or type_id in (select id from coupon_types where kind = 'item')) for update;
    if c.id is null then bad := bad || 'unknown'::text;
    elsif c.status <> 'printed' then bad := bad || (c.label || ' is ' || c.status);
    end if;
  end loop;
  select * into done from coupon_sales where id = p_sale and event_id = p_event and sold_by = auth.uid();
  if done.id is not null then
    return jsonb_build_object('result','ok','sale_id', done.id, 'total', done.total, 'count', done.coupon_count, 'method', done.method);  -- a finished sale never changes
  end if;
  if array_length(bad,1) > 0 then
    return jsonb_build_object('result','error','message', array_to_string(bad, ', '));
  end if;
  insert into coupon_sales(id, event_id, sold_by, method, total, coupon_count) values (coalesce(p_sale, gen_random_uuid()), p_event, auth.uid(), p_method, 0, 0) returning id into sale;
  foreach p in array p_payloads loop
    tok := _qr_token(p, 'C');
    update coupons set status = 'sold', sale_id = sale, sold_by = auth.uid(), sold_at = now()
      where token = tok and event_id = p_event returning * into c;
    select tot + t.price into tot from coupon_types t where t.id = c.type_id;
    n := n + 1;
  end loop;
  update coupon_sales set total = tot, coupon_count = n where id = sale;
  perform log_action(p_event, 'coupon_sell', sale::text, 'ok', jsonb_build_object('total', tot, 'count', n, 'method', p_method));
  return jsonb_build_object('result','ok','sale_id', sale, 'total', tot, 'count', n, 'method', p_method);
end $$;

-- Vendor: accept (use) a sold coupon
create or replace function public.coupon_redeem(p_event uuid, p_payload text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c coupons; t coupon_types; my_vendor uuid; v_role text; tok text;
begin
  v_role := event_role(p_event);
  if v_role is null or v_role not in ('admin','manager','vendor') then raise exception 'not allowed'; end if;
  select vendor_id into my_vendor from event_roles where event_id = p_event and user_id = auth.uid();
  if p_payload ~ '^MSE1:[MPF]:' then return jsonb_build_object('result','invalid','message','Use the web page for this coupon, not the app.'); end if;
  tok := _qr_token(p_payload, 'C');
  select * into c from coupons where token = tok and event_id = p_event and pack_id is null and (code is null or type_id in (select id from coupon_types where kind = 'item')) for update;
  if c.id is null then
    perform log_action(p_event, 'coupon_redeem', left(coalesce(tok,p_payload),12), 'invalid');
    return jsonb_build_object('result','invalid','message','Not a valid coupon. Do not accept.');
  end if;
  select * into t from coupon_types where id = c.type_id;
  if c.status = 'printed' then
    perform log_action(p_event, 'coupon_redeem', c.label, 'unsold');
    return jsonb_build_object('result','invalid','message','This coupon was never sold. Do not accept.') || _coupon_info(c);
  elsif c.status = 'used' then
    perform log_action(p_event, 'coupon_redeem', c.label, 'already');
    return jsonb_build_object('result','already','message','Already used. Do not accept.') || _coupon_info(c);
  elsif c.status <> 'sold' then
    return jsonb_build_object('result','invalid','message', case c.status when 'returned' then 'This coupon was already refunded. Do not accept.' else 'This coupon was cancelled.' end) || _coupon_info(c);
  end if;
  if v_role = 'vendor' and t.vendor_id is not null and t.vendor_id is distinct from my_vendor then
    return jsonb_build_object('result','wrong_vendor','message','This item is served at another stall.') || _coupon_info(c);
  end if;
  if coalesce(my_vendor, t.vendor_id) is null then
    return jsonb_build_object('result','invalid','message','Your account has no stall. Ask an admin to set it in Team.') || _coupon_info(c);
  end if;
  perform _stall_open(p_event, coalesce(my_vendor, t.vendor_id));
  update coupons set status = 'used', used_by = auth.uid(), used_at = now(),
    used_vendor_id = coalesce(my_vendor, t.vendor_id) where id = c.id returning * into c;
  perform log_action(p_event, 'coupon_redeem', c.label, 'ok');
  return jsonb_build_object('result','ok','message','Accepted.') || _coupon_info(c);
end $$;

-- Reports: coupon_report is in 004_packs.sql.

-- ---------- Admin: people and roles ----------
create or replace function public.admin_users(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', p.id, 'email', p.email, 'full_name', p.full_name,
      'is_admin', p.is_admin, 'active', p.active, 'role', r.role, 'label', r.label, 'competitions', to_jsonb(coalesce(r.competitions,'{}')), 'vendor', v.name) order by p.email)
    from profiles p left join event_roles r on r.user_id = p.id and r.event_id = p_event left join vendors v on v.id = r.vendor_id), '[]'::jsonb);
end $$;

-- The helpers on the guest list, so an admin sees who should have which job. It never gives access by itself: anyone can sign up with any email.
create or replace function public.team_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'ticket_no', a.ticket_no, 'name', a.full_name, 'email', a.email, 'phone', a.phone,
      'base_category', a.category, 'roles', to_jsonb(a.roles), 'competitions', to_jsonb(a.competitions), 'rev', _rev(a)) order by lower(a.full_name))
    from attendees a where a.event_id = p_event and a.status = 'active' and _helps(a.roles)), '[]'::jsonb);
end $$;

-- role '' removes the role for this event. vendor_name creates the vendor if needed.
-- p_competitions: null keeps what the person has.
drop function if exists public.admin_set_role(uuid, uuid, text, text, text);
create or replace function public.admin_set_role(p_event uuid, p_user uuid, p_role text, p_label text default '', p_vendor_name text default null, p_competitions text[] default null)
returns void language plpgsql security definer set search_path = public as $$
declare vid uuid;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if coalesce(p_role,'') = '' then
    delete from event_roles where event_id = p_event and user_id = p_user;
  else
    if p_role = 'vendor' then vid := _stall(p_event, p_vendor_name); end if;
    insert into event_roles(event_id, user_id, role, label, vendor_id, competitions) values (p_event, p_user, p_role, coalesce(p_label,''), vid, _tidy(p_competitions))
      on conflict (event_id, user_id) do update set role = excluded.role, label = excluded.label, vendor_id = excluded.vendor_id,
        competitions = case when p_competitions is null then event_roles.competitions else excluded.competitions end;
    if p_role = 'lead' and not exists (select 1 from event_roles where event_id = p_event and user_id = p_user and cardinality(competitions) > 0) then
      raise exception 'Choose at least one competition for an Event Lead.';
    end if;
  end if;
  perform log_action(p_event, 'set_role', p_user::text, coalesce(p_role,''));
end $$;

-- Adds a guest (p_id null) or changes one. The QR never changes. After a change here, the sheet no longer overwrites this guest.
drop function if exists public.admin_save_guest(uuid, uuid, text, text, text, text, text[], text[]);
create or replace function public.admin_save_guest(p_event uuid, p_id uuid, p_name text, p_email text, p_phone text, p_category text, p_roles text[], p_competitions text[], p_rev text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a attendees; nm text := left(trim(coalesce(p_name,'')), 80); em text := lower(trim(coalesce(p_email,''))); ph text := left(trim(coalesce(p_phone,'')), 30);
  cat text := left(trim(coalesce(p_category,'')), 30); k text;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if nm = '' then raise exception 'Enter the name.'; end if;
  if nm ~ '[\u0900-\u097F]' then raise exception 'Type the name in English letters. Nepali letters cannot be printed on the ticket.'; end if;
  if em <> '' and (length(em) > 200 or em !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$') then raise exception 'This email address does not look right.'; end if;
  if cat = '' then cat := 'Visitor'; end if;
  if p_id is null then
    -- The same key the sheet uses, so a person added here and later in the sheet still has one ticket.
    k := lower(case when em <> '' then em else 'noemail|' || ph end || '|' || nm);
    perform pg_advisory_xact_lock(hashtext(p_event::text));
    select * into a from attendees where event_id = p_event and ext_key = k;
    if a.status = 'void' then raise exception 'This person has ticket %, which was cancelled. Find it in People and tap "Bring this ticket back".', a.ticket_no; end if;
    if a.id is not null then raise exception 'This person already has ticket %.', a.ticket_no; end if;
    a := _new_guest(p_event, nm, em, ph, cat, k, _tidy(p_roles), _tidy(p_competitions));
    if a.id is null then raise exception 'event not found'; end if;
    update attendees set edited = true, created_by = auth.uid() where id = a.id;
  else
    select * into a from attendees where id = p_id and event_id = p_event for update;
    if a.id is not null and p_rev is not null and p_rev <> _rev(a)
      -- The same save sent again after a lost answer is fine.
      and (a.full_name, a.email, a.phone, a.category, a.roles, a.competitions) is distinct from (nm, em, ph, cat, _tidy(p_roles), _tidy(p_competitions)) then raise exception 'Someone else changed this guest. Close this, search again and make your change.'; end if;
    update attendees set full_name = nm, email = em, phone = ph, category = cat, roles = _tidy(p_roles), competitions = _tidy(p_competitions), edited = true
      where id = p_id and event_id = p_event returning * into a;
    if a.id is null then raise exception 'Guest not found.'; end if;
  end if;
  perform log_action(p_event, case when p_id is null then 'add_guest' else 'change_guest' end, a.ticket_no, 'ok');
  return jsonb_build_object('id', a.id, 'ticket_no', a.ticket_no);
end $$;

-- Adds a competition, or removes one that nobody is in and nobody leads.
create or replace function public.admin_competition(p_event uuid, p_name text, p_remove boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare nm text := (_tidy(array[p_name]))[1];
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if nm is null then raise exception 'Enter the competition name.'; end if;
  if nm ~ '[,;]' then raise exception 'Use a name without commas.'; end if;
  if p_remove then
    if exists (select 1 from attendees a, unnest(a.competitions) x where a.event_id = p_event and lower(x) = lower(nm))
       or exists (select 1 from event_roles r, unnest(r.competitions) x where r.event_id = p_event and lower(x) = lower(nm)) then
      raise exception 'People are still in this competition, or lead it.';
    end if;
    update events set competitions = array(select x from unnest(competitions) x where lower(x) <> lower(nm)) where id = p_event;
  else
    update events set competitions = _tidy(competitions || nm) where id = p_event;
  end if;
  perform log_action(p_event, case when p_remove then 'remove_competition' else 'add_competition' end, nm, 'ok');
end $$;

create or replace function public.admin_set_user(p_user uuid, p_active boolean, p_is_admin boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if p_user = auth.uid() and (not p_active or not p_is_admin) then raise exception 'you cannot remove your own admin access'; end if;
  update profiles set active = p_active, is_admin = p_is_admin where id = p_user;
  perform log_action(null, 'set_user', p_user::text, case when p_active then 'active' else 'disabled' end);
end $$;

create or replace function public.recent_activity(p_event uuid, p_limit int default 100)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'who', coalesce(nullif(r.label,''), nullif(p.full_name,''), p.email, 'system'),
      'action', l.action, 'ref', l.ref, 'result', l.result) order by l.at desc)
    from (select * from audit_log where event_id = p_event order by at desc limit p_limit) l
    left join profiles p on p.id = l.user_id left join event_roles r on r.user_id = l.user_id and r.event_id = p_event), '[]'::jsonb);
end $$;

-- The sign-in page asks this before anyone is signed in: true = no account yet, so create a password. false = ask for the password.
-- It says nothing else: no name, no job, not whether someone is on the volunteer list. Null = too many questions this minute, so the page asks the person.
create or replace function public.first_time(p_email text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
begin
  delete from sign_in_checks where at < now() - interval '1 minute';
  if (select count(*) from sign_in_checks) >= 60 then return null; end if;
  insert into sign_in_checks default values;
  return not exists (select 1 from auth.users where lower(email) = lower(trim(coalesce(p_email, ''))));
end $$;

-- Only signed-in users may call the app functions; mailer functions are protected by the secret. first_time is for the sign-in page.
revoke execute on all functions in schema public from public, anon;
grant execute on all functions in schema public to authenticated;
grant execute on function public.mailer_pending(text,int), public.mailer_mark(text,uuid,boolean,text),
  public.mailer_import(text,text,jsonb), public.first_time(text) to anon;
revoke execute on function public.mailer_pending(text,int), public.mailer_mark(text,uuid,boolean,text),
  public.mailer_import(text,text,jsonb), public.first_time(text) from authenticated;
-- Internal helpers: only the functions above may use them.
revoke execute on function public.log_action(uuid,text,text,text,jsonb), public._mailer_ok(text),
  public._coupon_info(coupons), public._stall(uuid,text), public._hold_helpers(),
  public._new_guest(uuid,text,text,text,text,text,text[],text[]) from authenticated;

-- The ticket image service reads these two tables. New Supabase projects give no access by default.
grant select on public.attendees, public.events to service_role;

-- Makers Mela event (run after 001 and 002)
insert into public.events (slug, name, event_date, date_text, time_text, venue, ticket_prefix, tagline, zones,
  evening_category, evening_from, evening_time_text)
values ('makers-mela-2027', 'KEC Makers Mela', '2027-01-02', 'Saturday, 2 January 2027', '10 AM Onwards',
        'KEC Makerspace, Kathmandu Engineering College, Kalimati', 'KMM', 'For Makers, Thinkers and Doers',
        array['Skill Up Lane','Make It, Take It','Prototype Parade','Pitch Please','Bites and Bytes','Merch Market','Jam Session'],
        'Jam Session', '2027-01-02 15:30+05:45', '4 PM to 7 PM')
on conflict (slug) do nothing;

-- After you create your own account in the app, make yourself admin (change the email):
-- update public.profiles set is_admin = true where email = 'your-email@example.com';

-- The secret for the Gmail script:
-- select value from public.app_settings where key = 'mailer_secret';

-- Coupons: sell, exchange, refund, count and pay. Run after 001 and 002. Safe to run again.
-- Three kinds: a coupon for one food, loose money coupons sold by serial number (what the event uses), and packs of money coupons (the older way, and change for stalls).
-- QR payloads: food coupons "MSE1:F:<token>:<price>:<label>:<name>", pack coupons "MSE1:M:<token>", loose money coupons "MSE1:M:<token>:<price>:<label>", pack covers "MSE1:P:<token>:<amount>:<label>". They are not "MSE1:C:", so the
-- older coupon screens can never sell or use them by mistake.

create table if not exists public.coupon_packs (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  kind text not null check (kind in ('P2000','P1000','P500','P200','X100','C300')),
  serial int not null,
  label text not null,                   -- P200-0012
  code text not null,                    -- the 4 random letters after the label
  token text not null unique,
  amount int not null,
  status text not null default 'printed' check (status in ('printed','active')),
  reason text check (reason in ('sale','exchange','change')),
  sale_id uuid references public.coupon_sales(id),
  return_id uuid,
  vendor_id uuid references public.vendors(id),  -- change packs: the stall that got it
  active_by uuid references public.profiles(id),
  active_at timestamptz,
  unique (event_id, label)
);
alter table public.coupon_packs drop constraint if exists coupon_packs_kind_check;  -- the Rs 2,000 pack came later
alter table public.coupon_packs add constraint coupon_packs_kind_check check (kind in ('P2000','P1000','P500','P200','X100','C300'));
-- Coupons that came back to the counter: one row for each refund or exchange.
create table if not exists public.coupon_returns (
  id uuid primary key,
  event_id uuid not null references public.events(id) on delete cascade,
  kind text not null check (kind in ('refund','exchange')),
  total int not null,
  coupon_count int not null,
  done_by uuid references public.profiles(id),
  created_at timestamptz not null default now()
);
alter table public.coupons add column if not exists pack_id uuid references public.coupon_packs(id) on delete cascade;
alter table public.coupons add column if not exists code text;
alter table public.coupons add column if not exists return_id uuid references public.coupon_returns(id);
alter table public.coupons add column if not exists count_id uuid;   -- the counting scan that used it
alter table public.coupons drop constraint if exists coupons_status_check;
alter table public.coupons add constraint coupons_status_check check (status in ('printed','sold','used','void','returned'));
create index if not exists coupons_pack on public.coupons(pack_id);
create index if not exists coupons_used_vendor on public.coupons(used_vendor_id);
create index if not exists packs_typed on public.coupon_packs(event_id, (replace(label,'-','') || code));

-- The Rs 10 and Rs 20 in the open tray, counted by hand. One row for each box, so counting again replaces it.
create table if not exists public.stall_trays (
  vendor_id uuid not null references public.vendors(id) on delete cascade,
  box text not null,
  n10 int not null check (n10 between 0 and 5000),
  n20 int not null check (n20 between 0 and 5000),
  counted_by uuid references public.profiles(id),
  counted_at timestamptz not null default now(),
  primary key (vendor_id, box)
);
-- Copies a manager decided to pay anyway.
create table if not exists public.stall_copies (
  id uuid primary key,
  vendor_id uuid not null references public.vendors(id) on delete cascade,
  amount int not null check (amount between 0 and 10000),
  note text not null,
  approved_by uuid references public.profiles(id),
  approved_at timestamptz not null default now()
);
alter table public.stall_copies drop constraint if exists stall_copies_amount_check;  -- it once allowed only steps of Rs 10
alter table public.stall_copies add constraint stall_copies_amount_check check (amount between 0 and 10000);
alter table public.vendors add column if not exists paid_amount int;
alter table public.vendors add column if not exists paid_at timestamptz;
alter table public.vendors add column if not exists paid_by uuid references public.profiles(id);

-- Only the functions below touch these tables.
alter table public.coupon_packs enable row level security;
alter table public.coupon_returns enable row level security;
alter table public.stall_trays enable row level security;
alter table public.stall_copies enable row level security;

-- ---------- Finding a coupon or pack by QR or typed number ----------
-- 4 random letters and digits. No 0, O, 1, I or L, which look alike.
create or replace function public._code4() returns text
language sql volatile set search_path = public, extensions as $$
  select string_agg(substr('23456789ABCDEFGHJKMNPQRSTUVWXYZ', get_byte(b, i) % 31 + 1, 1), '') from (select gen_random_bytes(4) b) r, generate_series(0, 3) i
$$;
create or replace function public._token() returns text
language sql volatile set search_path = public, extensions as $$ select rtrim(translate(encode(gen_random_bytes(16),'base64'), '/+', '_-'), '=') $$;
-- "r50 0123 k7qp" and "R50-0123-K7QP" are the same number.
create or replace function public._typed(p text) returns text
language sql immutable as $$ select translate(regexp_replace(upper(coalesce(p,'')), '[^A-Z0-9]', '', 'g'), 'OIL', '011') $$;
-- A food code may have O, I or L in it, so the saved number is tidied the same way.
drop index if exists public.coupons_typed;
create index if not exists coupons_number on public.coupons(event_id, public._typed(label || code)) where code is not null;

create or replace function public._pack_coupon(p_event uuid, p text) returns coupons
language sql stable security definer set search_path = public as $$
  select c from coupons c where c.event_id = p_event and c.code is not null
    and case when p like 'MSE1:%' then c.token = split_part(coalesce(_qr_token(p, 'M'), _qr_token(p, 'F')), ':', 1) else _typed(c.label || c.code) = _typed(p) end
$$;
create or replace function public._pack(p_event uuid, p text) returns coupon_packs
language sql stable security definer set search_path = public as $$
  select k from coupon_packs k where k.event_id = p_event
    and case when p like 'MSE1:%' then k.token = split_part(_qr_token(p, 'P'), ':', 1) else replace(k.label,'-','') || k.code = _typed(p) end
$$;
-- Someone guessing numbers has to wait after 20 wrong ones.
create or replace function public._guess_guard(p_event uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  -- A read-only call could not write down a wrong number, so it would never be counted.
  if current_setting('transaction_read_only') = 'on' then raise exception 'not allowed'; end if;
  perform pg_advisory_xact_lock(hashtext('guess' || auth.uid()::text));  -- many guesses at the same moment are counted one by one
  if (select count(*) from audit_log where event_id = p_event and user_id = auth.uid() and action = 'wrong_number' and at > now() - interval '10 minutes') >= 20 then
    raise exception 'Too many wrong numbers. Wait 10 minutes, or ask a manager.';
  end if;
end $$;
create or replace function public._wrong(p_event uuid, p text) returns void
language sql security definer set search_path = public as $$
  select log_action(p_event, 'wrong_number', left(_typed(p), 14), 'unknown') where p not like 'MSE1:%'
$$;

-- ---------- Printing ----------
create or replace function public.create_packs(p_event uuid, p_kind text, p_count int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare amt int := nullif(regexp_replace(coalesce(p_kind,''), '\D', '', 'g'), '')::int; first int; made uuid[]; v int; n int; tid uuid; start int;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  if p_kind is null or p_kind not in ('P2000','P1000','P500','P200','X100','C300') then raise exception 'Unknown pack.'; end if;
  if p_count is null or p_count not between 1 and 200 then raise exception 'Print between 1 and 200 packs at a time.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_event::text));
  select coalesce(max(serial),0) + 1 into first from coupon_packs where event_id = p_event and kind = p_kind;
  with x as (insert into coupon_packs(event_id, kind, serial, label, code, token, amount)
    select p_event, p_kind, g, p_kind || '-' || lpad(g::text, 4, '0'), _code4(), _token(), amt from generate_series(first, first + p_count - 1) g returning id, serial)
  select array_agg(id order by serial) into made from x;
  for v, n in select * from (values (500, case p_kind when 'P2000' then 2 else 0 end),
      (100, case p_kind when 'P2000' then 7 when 'P1000' then 6 when 'P500' then 2 else 0 end),
      (50, case p_kind when 'P2000' then 4 when 'P1000' then 6 when 'P500' then 5 when 'P200' then 2 when 'X100' then 1 else 0 end),
      (20, case p_kind when 'P2000' then 4 when 'P1000' then 4 when 'P500' then 2 when 'P200' then 4 when 'X100' then 2 else 11 end),
      (10, case p_kind when 'P2000' then 2 when 'P1000' then 2 when 'P500' then 1 when 'P200' then 2 when 'X100' then 1 else 8 end)) t(v, n) loop
    continue when n = 0;
    insert into coupon_types(event_id, code, kind, name, price) values (p_event, 'R' || v, 'value', 'Money coupon', v) on conflict (event_id, code) do nothing;
    select id into tid from coupon_types where event_id = p_event and code = 'R' || v and kind = 'value' and price = v;
    if tid is null then raise exception 'The coupon type R% has another price. Ask an admin to fix it first.', v; end if;
    select coalesce(max(serial),0) into start from coupons where type_id = tid;
    insert into coupons(event_id, type_id, pack_id, serial, label, code, token)
      select p_event, tid, made[(g - 1) / n + 1], start + g, 'R' || v || '-' || lpad((start + g)::text, 4, '0'), _code4(), _token()
      from generate_series(1, n * p_count) g;
  end loop;
  perform log_action(p_event, 'create_packs', p_kind, 'ok', jsonb_build_object('count', p_count, 'first', first));
  return (select jsonb_agg(jsonb_build_object('label', k.label, 'number', k.label || '-' || k.code, 'kind', k.kind, 'amount', k.amount, 'qr', 'MSE1:P:' || k.token || ':' || k.amount || ':' || k.label,
      'coupons', (select jsonb_agg(jsonb_build_object('number', c.label || '-' || c.code, 'price', t.price, 'qr', 'MSE1:M:' || c.token) order by t.price desc, c.serial)
        from coupons c join coupon_types t on t.id = c.type_id where c.pack_id = k.id)) order by k.serial) from coupon_packs k where k.id = any(made));
end $$;

-- Loose money coupons in number order: M100-0001, M100-0002 and so on. The M keeps them apart from the pack coupons, which are R100-....
create or replace function public.create_money(p_event uuid, p_price int, p_count int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare tid uuid; start int; res jsonb;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  if p_price is null or p_price not in (500,100,50,20,10) then raise exception 'Choose Rs 10, 20, 50, 100 or 500.'; end if;
  if p_count is null or p_count not between 1 and 1000 then raise exception 'Print between 1 and 1000 at a time.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_event::text));
  insert into coupon_types(event_id, code, kind, name, price) values (p_event, 'M' || p_price, 'value', 'Money coupon', p_price) on conflict (event_id, code) do nothing;
  select id into tid from coupon_types where event_id = p_event and code = 'M' || p_price and kind = 'value' and price = p_price;
  if tid is null then raise exception 'The short code M% is used by something else. Ask an admin to fix it first.', p_price; end if;
  select coalesce(max(serial),0) into start from coupons where type_id = tid;
  if start + p_count > 9999 then raise exception 'The numbers stop at 9999. Print fewer.'; end if;
  with made as (insert into coupons(event_id, type_id, serial, label, code, token)
    select p_event, tid, n, 'M' || p_price || '-' || lpad(n::text, 4, '0'), _code4(), _token() from generate_series(start + 1, start + p_count) n returning serial, label, code, token)
  select jsonb_agg(jsonb_build_object('label', label, 'number', label || '-' || code, 'price', p_price, 'qr', 'MSE1:M:' || token || ':' || p_price || ':' || label) order by serial) into res from made;
  perform log_action(p_event, 'create_money', 'M' || p_price, 'ok', jsonb_build_object('count', p_count, 'first', start + 1));
  return res;
end $$;

create or replace function public.packs_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(x order by (x->>'amount')::int desc, x->>'kind') from (
    select jsonb_build_object('kind', kind, 'amount', amount, 'printed', count(*), 'left', count(*) filter (where status = 'printed'),
      'sold', count(*) filter (where reason = 'sale'), 'exchanged', count(*) filter (where reason = 'exchange'), 'change', count(*) filter (where reason = 'change')) x
    from coupon_packs where event_id = p_event group by kind, amount) s), '[]'::jsonb);
end $$;

-- ---------- Counter ----------
-- Before a phone starts on a pile of loose coupons: how many of these numbers exist, and how many are not sold yet.
create or replace function public.pile_check(p_event uuid, p_price int, p_from int, p_to int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  return (select jsonb_build_object('total', count(*), 'ready', count(*) filter (where c.status = 'printed')) from coupons c join coupon_types t on t.id = c.type_id
    where c.event_id = p_event and t.code = 'M' || p_price and t.kind = 'value' and c.serial between p_from and p_to);
end $$;
-- Finds the packs, locks them in a fixed order and says what is wrong with them, if anything.
create or replace function public._packs_ready(p_event uuid, p_codes text[], p_kinds text[], out ids uuid[], out total int, out problem text)
language plpgsql security definer set search_path = public as $$
declare p text; k coupon_packs; bad text[] := '{}';
begin
  ids := '{}'; total := 0;
  foreach p in array coalesce(p_codes, '{}') loop
    exit when cardinality(bad) >= 5;  -- so one call cannot try thousands of guesses
    k := _pack(p_event, p);
    if k.id is null then perform _wrong(p_event, p); bad := bad || 'One number is unknown. It may be fake.'::text;
    elsif not k.id = any(ids) then ids := ids || k.id; end if;
  end loop;
  for k in select * from coupon_packs where id = any(ids) order by id for update loop
    if k.status <> 'printed' then bad := bad || (k.label || ' was already given out at ' || to_char(k.active_at at time zone 'Asia/Kathmandu', 'FMHH12:MI AM') || '.');
    elsif not k.kind = any(p_kinds) then bad := bad || (k.label || case k.kind when 'C300' then ' is change for a stall.' else ' cannot be used here.' end); end if;
    total := total + k.amount;
  end loop;
  problem := nullif(array_to_string(bad, ' '), '');
end $$;

-- Picks the single coupons (food, and loose money) out of a sale and locks them. Loose money may come as its serial number only, like M100-0001. What is left are packs, or unknown numbers.
create or replace function public._foods_ready(p_event uuid, p_codes text[], out ids uuid[], out total int, out problem text, out rest text[])
language plpgsql security definer set search_path = public as $$
declare p text; c coupons; bad text[] := '{}'; missed int := 0;
begin
  ids := '{}'; total := 0; rest := '{}';
  foreach p in array coalesce(p_codes, '{}') loop
    exit when missed >= 5;  -- so one call cannot try thousands of guesses
    if p ~ '^M(500|100|50|20|10)-[0-9]{4}$' then
      select x.* into c from coupons x join coupon_types t on t.id = x.type_id where x.event_id = p_event and x.label = p and t.kind = 'value' and x.pack_id is null;
      if c.id is null then bad := bad || (p || ' does not exist.'); missed := missed + 1; end if;
    else c := _pack_coupon(p_event, p); end if;
    continue when c.id is null and p ~ '^M(500|100|50|20|10)-[0-9]{4}$';
    if c.id is null or c.pack_id is not null then
      rest := rest || p;
      if (_pack(p_event, p)).id is null then missed := missed + 1; end if;
    elsif not c.id = any(ids) then ids := ids || c.id; end if;
  end loop;
  for c in select * from coupons where id = any(ids) order by id for update loop
    if c.status <> 'printed' then bad := bad || (c.label || case c.status when 'returned' then ' was already returned.' when 'void' then ' was cancelled.'
      else ' was already sold at ' || to_char(c.sold_at at time zone 'Asia/Kathmandu', 'FMHH12:MI AM') || '.' end); end if;
  end loop;
  select coalesce(array_agg(x.id), '{}'), coalesce(sum(t.price), 0) into ids, total from coupons x join coupon_types t on t.id = x.type_id where x.id = any(ids) and x.status = 'printed';
  select nullif(string_agg(x, ' ' order by x), '') into problem from unnest(bad) x;
end $$;

-- Sells food coupons, loose money coupons and packs. p_sale: made once on the device for each sale, so sending it again never charges twice. p_at: when a sale saved without internet was made.
-- In such a late sale the coupons are already with the visitors: the good ones count, and the rest come back as a warning.
create or replace function public.pack_sell(p_event uuid, p_codes text[], p_method text, p_sale uuid, p_at timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare done coupon_sales; r record; f record; trouble text; n int; at_time timestamptz := least(coalesce(p_at, now()), now());
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  if p_sale is null then raise exception 'The sale has no number.'; end if;
  if p_method is null or p_method not in ('cash','esewa') then raise exception 'Choose cash or eSewa.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_sale::text));
  select * into done from coupon_sales where id = p_sale and event_id = p_event and sold_by = auth.uid();
  if done.id is not null then return jsonb_build_object('result','ok','total', done.total, 'count', done.coupon_count, 'method', done.method); end if;
  perform _guess_guard(p_event);
  select * into f from _foods_ready(p_event, p_codes);
  select * into r from _packs_ready(p_event, f.rest, array['P2000','P1000','P500','P200','X100']);
  trouble := nullif(concat_ws(' ', f.problem, r.problem), '');
  if p_at is not null and r.problem is not null then
    select coalesce(array_agg(id), '{}'), coalesce(sum(amount), 0) into r.ids, r.total from coupon_packs where id = any(r.ids) and status = 'printed' and kind in ('P2000','P1000','P500','P200','X100');
  end if;
  if trouble is not null and (p_at is null or cardinality(r.ids || f.ids) = 0) then
    n := cardinality(string_to_array(trouble, '. '));  -- a long list is cut on the screen only: a late sale names them all
    return jsonb_build_object('result','error','message', case when n > 5 then array_to_string((string_to_array(trouble, '. '))[1:5], '. ') || format('. And %s more.', n - 5) else trouble end);
  end if;
  if cardinality(r.ids || f.ids) = 0 then return jsonb_build_object('result','error','message','No coupons to sell.'); end if;
  r.total := r.total + f.total;
  insert into coupon_sales(id, event_id, sold_by, method, total, coupon_count, created_at) values (p_sale, p_event, auth.uid(), p_method, r.total, 0, at_time);
  update coupon_packs set status = 'active', reason = 'sale', sale_id = p_sale, active_by = auth.uid(), active_at = at_time where id = any(r.ids);
  update coupons set status = 'sold', sale_id = p_sale, sold_by = auth.uid(), sold_at = at_time where pack_id = any(r.ids) or id = any(f.ids);
  get diagnostics n = row_count;
  update coupon_sales set coupon_count = n where id = p_sale;
  perform log_action(p_event, 'pack_sell', (select string_agg(label, ' ' order by label) from (select label from coupon_packs where id = any(r.ids) union all select label from coupons where id = any(f.ids)) x), 'ok', jsonb_build_object('total', r.total, 'method', p_method, 'sale', p_sale, 'problem', trouble));
  return jsonb_strip_nulls(jsonb_build_object('result','ok','total', r.total, 'count', n, 'method', p_method, 'warning', trouble));
end $$;

-- What a coupon or pack is, without changing it.
create or replace function public.pack_look(p_event uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c coupons; k coupon_packs; t coupon_types;
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  if p_code not like 'MSE1:%' then perform _guess_guard(p_event); end if;
  c := _pack_coupon(p_event, p_code);
  if c.id is not null then
    select * into t from coupon_types where id = c.type_id;
    return jsonb_build_object('result','ok','type','coupon','label', c.label, 'price', t.price, 'name', case when t.kind = 'item' then t.name end, 'vendor', (select name from vendors where id = t.vendor_id), 'status', c.status, 'sold_at', c.sold_at, 'used_at', c.used_at,
      'used_vendor', (select name from vendors where id = c.used_vendor_id), 'returned_at', (select created_at from coupon_returns where id = c.return_id));
  end if;
  k := _pack(p_event, p_code);
  if k.id is not null then return jsonb_build_object('result','ok','type','pack','label', k.label, 'price', k.amount, 'status', k.status); end if;
  perform _wrong(p_event, p_code);
  return jsonb_build_object('result','unknown','message','Unknown number. It may be fake.');
end $$;

-- Takes coupons back. With packs or loose money coupons in p_packs it is an exchange of the same value, without packs it is a cash refund of at most Rs 500.
create or replace function public.coupon_return(p_event uuid, p_coupons text[], p_packs text[], p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare done coupon_returns; p text; c coupons; ids uuid[] := '{}'; bad text[] := '{}'; tot int := 0; n int; swap boolean := cardinality(coalesce(p_packs,'{}')) > 0; r record; f record; gave text;
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  if p_id is null then raise exception 'The refund has no number.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_id::text));
  select * into done from coupon_returns where id = p_id and event_id = p_event and done_by = auth.uid();
  if done.id is not null then return jsonb_build_object('result','ok','kind', done.kind, 'total', done.total, 'count', done.coupon_count); end if;
  perform _guess_guard(p_event);
  foreach p in array coalesce(p_coupons,'{}') loop
    exit when cardinality(bad) >= 5;  -- so one call cannot try thousands of guesses
    c := _pack_coupon(p_event, p);
    if c.id is null then perform _wrong(p_event, p); bad := bad || 'One coupon is unknown. It may be fake.'::text;
    elsif not c.id = any(ids) then ids := ids || c.id; end if;
  end loop;
  for c in select * from coupons where id = any(ids) order by id for update loop
    if c.status <> 'sold' then bad := bad || (c.label || case c.status when 'printed' then ' is not sold yet.' when 'used' then ' was already used at a stall.' when 'returned' then ' was already returned.' else ' was cancelled.' end); end if;
  end loop;
  if cardinality(bad) > 0 then return jsonb_build_object('result','error','message', array_to_string(bad, ' ')); end if;
  n := cardinality(ids);
  if n = 0 then return jsonb_build_object('result','error','message','No coupons to take back.'); end if;
  select sum(t.price) into tot from coupons x join coupon_types t on t.id = x.type_id where x.id = any(ids);
  if swap then
    select * into f from _foods_ready(p_event, p_packs);
    select * into r from _packs_ready(p_event, f.rest, array['P2000','P1000','P500','P200','X100']);
    if coalesce(f.problem, r.problem) is not null then return jsonb_build_object('result','error','message', concat_ws(' ', f.problem, r.problem)); end if;
    if exists (select 1 from coupons x join coupon_types t on t.id = x.type_id where x.id = any(f.ids) and t.kind = 'item') then return jsonb_build_object('result','error','message','A food coupon cannot be given in an exchange. Refund, then sell it.'); end if;
    if r.total + f.total <> tot then return jsonb_build_object('result','error','message', format('The returned coupons are Rs %s, but the new ones are Rs %s. They must be the same.', tot, r.total + f.total)); end if;
  elsif tot > 500 then return jsonb_build_object('result','error','message','A refund can be at most Rs 500 for each person.');
  end if;
  insert into coupon_returns(id, event_id, kind, total, coupon_count, done_by) values (p_id, p_event, case when swap then 'exchange' else 'refund' end, tot, n, auth.uid());
  update coupons set status = 'returned', return_id = p_id where id = any(ids);
  if swap then
    update coupon_packs set status = 'active', reason = 'exchange', return_id = p_id, active_by = auth.uid(), active_at = now() where id = any(r.ids);
    update coupons set status = 'sold', sold_by = auth.uid(), sold_at = now() where pack_id = any(r.ids) or id = any(f.ids);
    select string_agg(label, ' ' order by label) into gave from coupons where id = any(f.ids);
  else
    -- Money going out: a sale below zero, so every total already counts it.
    insert into coupon_sales(id, event_id, sold_by, method, total, coupon_count) values (p_id, p_event, auth.uid(), 'cash', -tot, 0);
  end if;
  perform log_action(p_event, case when swap then 'coupon_exchange' else 'coupon_refund' end, p_id::text, 'ok', jsonb_strip_nulls(jsonb_build_object('total', tot, 'count', n, 'gave', gave)));
  return jsonb_build_object('result','ok','kind', case when swap then 'exchange' else 'refund' end, 'total', tot, 'count', n);
end $$;

-- ---------- Stalls ----------
-- Were any money coupons given out? Trays matter only then.
create or replace function public._money_out(p_event uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from coupon_packs where event_id = p_event and status = 'active')
    or exists (select 1 from coupons c join coupon_types t on t.id = c.type_id where c.event_id = p_event and t.kind = 'value' and c.pack_id is null and c.status in ('sold','used','returned'))
$$;
create or replace function public._stall_open(p_event uuid, p_vendor uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v vendors;
begin
  select * into v from vendors where id = p_vendor and event_id = p_event for share;
  if v.id is null then raise exception 'Choose the stall.'; end if;
  if v.paid_at is not null then raise exception '% is already paid. A manager must open it again first.', v.name; end if;
end $$;

-- One coupon that a stall took. p_scan: made once for each counting scan, so a repeat gets the first answer.
create or replace function public._use_coupon(p_event uuid, p_vendor uuid, p_code text, p_scan uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c coupons; t coupon_types; info jsonb;
begin
  if p_code not like 'MSE1:%' then perform _guess_guard(p_event); end if;
  c := _pack_coupon(p_event, p_code);
  if c.id is null then
    if (_pack(p_event, p_code)).id is not null then return jsonb_build_object('result','cover','message','This is the cover of a pack, not a coupon.'); end if;
    perform _wrong(p_event, p_code);
    perform log_action(p_event, 'coupon_use', '', 'unknown', jsonb_build_object('vendor', p_vendor));
    return jsonb_build_object('result','unknown','message','Not a real coupon.');
  end if;
  select * into c from coupons where id = c.id for update;
  select * into t from coupon_types where id = c.type_id;
  info := jsonb_build_object('label', c.label, 'price', t.price, 'name', case when t.kind = 'item' then t.name end, 'vendor', (select name from vendors where id = t.vendor_id), 'used_at', c.used_at, 'used_vendor', (select name from vendors where id = c.used_vendor_id),
    'by_me', coalesce(c.used_by = auth.uid(), false), 'same_stall', coalesce(c.used_vendor_id = p_vendor, false));
  if c.status = 'used' and p_scan is not null and c.count_id = p_scan then return info || jsonb_build_object('result','ok'); end if;
  if c.status <> 'sold' then
    perform log_action(p_event, 'coupon_use', c.label, c.status, jsonb_build_object('vendor', p_vendor));
    return info || jsonb_build_object('result', case c.status when 'printed' then 'unsold' when 'used' then 'already' else c.status end);
  end if;
  if t.vendor_id is distinct from p_vendor and t.kind = 'item' then
    perform log_action(p_event, 'coupon_use', c.label, 'wrong_stall', jsonb_build_object('vendor', p_vendor));
    return info || jsonb_build_object('result','wrong_stall');
  end if;
  -- Rs 10 and Rs 20 go round as change, so scanning them only checks that they are real.
  if t.kind = 'value' and t.price < 50 then return info || jsonb_build_object('result','tray'); end if;
  update coupons set status = 'used', used_by = auth.uid(), used_at = now(), used_vendor_id = p_vendor, count_id = p_scan where id = c.id;
  perform log_action(p_event, 'coupon_use', c.label, 'ok', jsonb_build_object('vendor', p_vendor));
  return info || jsonb_build_object('result','ok');
end $$;

-- A stall takes a coupon with its own phone.
create or replace function public.stall_accept(p_event uuid, p_code text, p_scan uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if not coalesce(event_role(p_event) = 'vendor', false) then raise exception 'not allowed'; end if;
  select vendor_id into v from event_roles where event_id = p_event and user_id = auth.uid();
  if v is null then raise exception 'Your account has no stall. Ask an admin to set it in Team.'; end if;
  perform _stall_open(p_event, v);
  return _use_coupon(p_event, v, p_code, p_scan);
end $$;

-- The Makerspace counts the coupons a stall did not scan.
create or replace function public.stall_count(p_event uuid, p_vendor uuid, p_code text, p_scan uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  perform _stall_open(p_event, p_vendor);
  return _use_coupon(p_event, p_vendor, p_code, p_scan);
end $$;

create or replace function public.stall_tray(p_event uuid, p_vendor uuid, p_box text, p_n10 int, p_n20 int, p_replace boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare b text := upper(left(trim(coalesce(p_box,'')), 20));
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  perform _stall_open(p_event, p_vendor);
  perform pg_advisory_xact_lock(hashtext('tray' || p_vendor::text || b));
  if b = '' then raise exception 'Enter the tray number, like 1.'; end if;
  if p_n10 is null or p_n20 is null or p_n10 not between 0 and 5000 or p_n20 not between 0 and 5000 then raise exception 'Enter how many Rs 10 and Rs 20 coupons there are. Use 0 for none.'; end if;
  if p_n10 + p_n20 > 0 and not _money_out(p_event) then raise exception 'No money coupons were given out, so there is nothing to count in a tray.'; end if;
  -- Two people may count at once: a tray number that exists is only changed on purpose. The same save sent twice is fine.
  if not coalesce(p_replace, false) and exists (select 1 from stall_trays where vendor_id = p_vendor and box = b and (n10, n20, counted_by) is distinct from (p_n10, p_n20, auth.uid())) then
    raise exception 'Tray % is already counted. Use Change next to it, or another tray number.', b;
  end if;
  insert into stall_trays(vendor_id, box, n10, n20, counted_by) values (p_vendor, b, p_n10, p_n20, auth.uid())
    on conflict (vendor_id, box) do update set n10 = excluded.n10, n20 = excluded.n20, counted_by = excluded.counted_by, counted_at = now();
  perform log_action(p_event, 'stall_tray', b, 'ok', jsonb_build_object('vendor', p_vendor, 'n10', p_n10, 'n20', p_n20));
end $$;

-- A change pack for a stall. It makes the coupons work, and is subtracted when the stall is paid.
create or replace function public.stall_change(p_event uuid, p_vendor uuid, p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; k coupon_packs;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  perform _stall_open(p_event, p_vendor);
  perform _guess_guard(p_event);
  k := _pack(p_event, p_code);
  if k.reason = 'change' and k.vendor_id = p_vendor and k.active_by = auth.uid() then return jsonb_build_object('result','ok','label', k.label, 'total', k.amount, 'again', true); end if;
  if k.kind in ('P2000','P1000','P500','P200','X100') then return jsonb_build_object('result','error','message', k.label || ' is not a change pack.'); end if;
  select * into r from _packs_ready(p_event, array[p_code], array['C300']);
  if r.problem is not null then return jsonb_build_object('result','error','message', r.problem); end if;
  update coupon_packs set status = 'active', reason = 'change', vendor_id = p_vendor, active_by = auth.uid(), active_at = now() where id = any(r.ids);
  update coupons set status = 'sold', sold_by = auth.uid(), sold_at = now() where pack_id = any(r.ids);
  perform log_action(p_event, 'stall_change', k.label, 'ok', jsonb_build_object('vendor', p_vendor));
  return jsonb_build_object('result','ok','label', k.label, 'total', r.total);
end $$;

-- A copy the manager decides to pay anyway. Amount 0 takes the decision back.
create or replace function public.stall_copy(p_event uuid, p_vendor uuid, p_id uuid, p_amount int, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  perform _stall_open(p_event, p_vendor);
  if p_amount is null or p_amount not between 0 and 10000 then raise exception 'Enter the amount in whole rupees, at most 10,000.'; end if;
  if trim(coalesce(p_note,'')) = '' then raise exception 'Write why, for example the coupon number.'; end if;
  insert into stall_copies(id, vendor_id, amount, note, approved_by) values (p_id, p_vendor, p_amount, left(trim(p_note), 100), auth.uid())
    on conflict (id) do update set amount = excluded.amount, note = excluded.note, approved_by = excluded.approved_by, approved_at = now() where stall_copies.vendor_id = p_vendor;
  perform log_action(p_event, 'stall_copy', p_amount::text, 'ok', jsonb_build_object('vendor', p_vendor));
end $$;

-- The one calculation of what a stall sold and gets. Every screen uses this.
create or replace function public._stall_money(p_vendor uuid, out coupons int, out scanned int, out tray int, out trays int, out copies int, out change int, out gross int, out makerspace_share int, out payout int)
language sql stable security definer set search_path = public as $$
  select n, sc, tr, trn, cp, ch, g, sh, g - sh from (
    select *, round(g * pct / 100)::int sh from (
      select *, sc + tr + cp - ch g from (
        select v.share_percent pct,
          (select count(*)::int from coupons c where c.used_vendor_id = v.id and c.status = 'used') n,
          (select coalesce(sum(t.price),0)::int from coupons c join coupon_types t on t.id = c.type_id where c.used_vendor_id = v.id and c.status = 'used') sc,
          (select coalesce(sum(n10 * 10 + n20 * 20),0)::int from stall_trays where vendor_id = v.id) tr,
          (select count(*)::int from stall_trays where vendor_id = v.id) trn,
          (select coalesce(sum(amount),0)::int from stall_copies where vendor_id = v.id) cp,
          (select coalesce(sum(amount),0)::int from coupon_packs where vendor_id = v.id and reason = 'change') ch
        from vendors v where v.id = p_vendor) a) b) c
$$;

-- Marks a stall as paid, or opens it again. p_expected: the amount on the screen, so a late count cannot slip past.
create or replace function public.stall_pay(p_event uuid, p_vendor uuid, p_expected int, p_undo boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare v vendors; m record;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  select * into v from vendors where id = p_vendor and event_id = p_event for update;
  if v.id is null then raise exception 'Choose the stall.'; end if;
  if p_undo then
    update vendors set paid_at = null, paid_by = null where id = v.id;  -- paid_amount stays, so the screen can say what was already paid
    perform log_action(p_event, 'stall_pay', v.name, 'opened again', jsonb_build_object('was', v.paid_amount));
    return;
  end if;
  if v.paid_at is not null then
    if v.paid_amount = p_expected and v.paid_by = auth.uid() then return; end if;  -- the same tap sent twice
    raise exception '% is already paid.', v.name;
  end if;
  select * into m from _stall_money(v.id);
  if m.change > 0 and m.trays = 0 then raise exception 'Count the tray first. This stall was given change.'; end if;
  if m.payout is distinct from p_expected then raise exception 'The amount changed to Rs %. Check it and try again.', m.payout; end if;
  if m.payout < 0 then raise exception 'The amount is below zero. Check the tray and the change packs.'; end if;
  update vendors set paid_at = now(), paid_by = auth.uid(), paid_amount = m.payout where id = v.id;
  perform log_action(p_event, 'stall_pay', v.name, 'paid', jsonb_build_object('amount', m.payout));
end $$;

-- The stalls to count. Only managers see the money.
create or replace function public.stall_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare mgr boolean := has_role(p_event, array['manager']); money_out boolean := _money_out(p_event);
begin
  if not has_role(p_event, array['manager','counter']) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name, 'paid', v.paid_at is not null, 'coupons', m.coupons,
      'foods', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'n', n) order by lower(name)) from (select t.name, count(*) n from coupons c join coupon_types t on t.id = c.type_id where c.used_vendor_id = v.id and c.status = 'used' and t.kind = 'item' group by t.id) f), '[]'::jsonb),
      'money', money_out,  -- trays matter only when money coupons were given out
      'trays', coalesce((select jsonb_agg(jsonb_build_object('box', box, 'n10', n10, 'n20', n20) order by box) from stall_trays where vendor_id = v.id), '[]'::jsonb))
    || case when mgr then to_jsonb(m) - 'trays' || jsonb_build_object('share_percent', v.share_percent, 'paid_amount', v.paid_amount, 'tray_missing', m.change > 0 and m.trays = 0,
      'copy_list', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'amount', amount, 'note', note) order by approved_at) from stall_copies where vendor_id = v.id and amount > 0), '[]'::jsonb)) else '{}'::jsonb end
    order by lower(v.name)) from vendors v cross join lateral _stall_money(v.id) m where v.event_id = p_event), '[]'::jsonb);
end $$;

-- ---------- Report ----------
create or replace function public.coupon_report(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_role text; my_vendor uuid; everyone boolean;
begin
  v_role := event_role(p_event);
  if v_role is null or v_role not in ('admin','manager','counter','vendor','viewer') then raise exception 'not allowed'; end if;
  everyone := v_role in ('admin','manager','viewer');
  select vendor_id into my_vendor from event_roles where event_id = p_event and user_id = auth.uid();
  return jsonb_build_object(
    'types', case when everyone then coalesce((select jsonb_agg(x order by x->>'code') from (
        select jsonb_build_object('code', t.code, 'name', t.name, 'price', t.price, 'kind', t.kind, 'vendor', (select name from vendors where id = t.vendor_id),
          'printed', count(c.id), 'left', count(c.id) filter (where c.status = 'printed'), 'sold', count(c.id) filter (where c.status in ('sold','used')),
          'used', count(c.id) filter (where c.status = 'used'), 'returned', count(c.id) filter (where c.status = 'returned')) x
        from coupon_types t left join coupons c on c.type_id = t.id where t.event_id = p_event group by t.id) s), '[]'::jsonb) end,
    'vendors', coalesce((select jsonb_agg(jsonb_build_object('vendor', v.name, 'share_percent', v.share_percent, 'coupons', m.coupons, 'scanned', m.scanned, 'gross', m.gross,
        'makerspace_share', m.makerspace_share, 'payout', m.payout, 'paid', v.paid_at is not null, 'tray_missing', m.change > 0 and m.trays = 0) order by lower(v.name))
      from vendors v cross join lateral _stall_money(v.id) m
      where v.event_id = p_event and (everyone or v.id = my_vendor)), '[]'::jsonb),
    'counters', coalesce((select jsonb_agg(jsonb_build_object('counter', coalesce(nullif(r.label,''), nullif(p.full_name,''), p.email),
        'cash', s.cash, 'esewa', s.esewa, 'other', s.other, 'total', s.cash + s.esewa + s.other, 'sales', s.n, 'refunds', s.refunds,
        'packs', (select count(*) from coupon_packs k where k.event_id = p_event and k.active_by = s.who and k.reason = 'sale'),
        'foods', (select count(*) from coupons c join coupon_types t on t.id = c.type_id where c.event_id = p_event and c.sold_by = s.who and c.sale_id is not null and c.pack_id is null and t.kind = 'item'),
        'money', (select count(*) from coupons c join coupon_types t on t.id = c.type_id where c.event_id = p_event and c.sold_by = s.who and c.sale_id is not null and c.pack_id is null and t.kind = 'value'),
        'returned', (select coalesce(sum(coupon_count),0) from coupon_returns x where x.event_id = p_event and x.done_by = s.who)))
      from (select who, count(*) filter (where total > 0) n, coalesce(sum(total) filter (where method='cash'),0) cash, coalesce(-sum(total) filter (where total < 0),0) refunds,
              coalesce(sum(total) filter (where method='esewa'),0) esewa, coalesce(sum(total) filter (where method='other'),0) other
            from (select sold_by who, total, method from coupon_sales where event_id = p_event
                  union all select done_by, 0, 'cash' from coupon_returns where event_id = p_event) q group by who) s  -- someone who only exchanged is listed too
      join profiles p on p.id = s.who left join event_roles r on r.user_id = p.id and r.event_id = p_event
      where everyone or s.who = auth.uid()), '[]'::jsonb));
end $$;

-- Only signed-in users may call the app functions, and nobody the helpers.
revoke execute on function public.create_packs(uuid,text,int), public.create_money(uuid,int,int), public.pile_check(uuid,int,int,int), public.packs_list(uuid), public.pack_sell(uuid,text[],text,uuid,timestamptz), public.pack_look(uuid,text),
  public.coupon_return(uuid,text[],text[],uuid), public.stall_accept(uuid,text,uuid), public.stall_count(uuid,uuid,text,uuid), public.stall_tray(uuid,uuid,text,int,int,boolean),
  public.stall_change(uuid,uuid,text), public.stall_copy(uuid,uuid,uuid,int,text), public.stall_pay(uuid,uuid,int,boolean), public.stall_list(uuid), public.coupon_report(uuid) from public, anon;
grant execute on function public.create_packs(uuid,text,int), public.create_money(uuid,int,int), public.pile_check(uuid,int,int,int), public.packs_list(uuid), public.pack_sell(uuid,text[],text,uuid,timestamptz), public.pack_look(uuid,text),
  public.coupon_return(uuid,text[],text[],uuid), public.stall_accept(uuid,text,uuid), public.stall_count(uuid,uuid,text,uuid), public.stall_tray(uuid,uuid,text,int,int,boolean),
  public.stall_change(uuid,uuid,text), public.stall_copy(uuid,uuid,uuid,int,text), public.stall_pay(uuid,uuid,int,boolean), public.stall_list(uuid), public.coupon_report(uuid) to authenticated;
revoke execute on function public._code4(), public._token(), public._typed(text), public._pack_coupon(uuid,text), public._pack(uuid,text), public._guess_guard(uuid), public._wrong(uuid,text),
  public._packs_ready(uuid,text[],text[]), public._foods_ready(uuid,text[]), public._money_out(uuid), public._stall_open(uuid,uuid), public._use_coupon(uuid,uuid,text,uuid), public._stall_money(uuid) from public, anon, authenticated;

-- Makerspace tours: booking at the registration desk, two guides taking turns, a lead who watches over them. Run after 001, 002 and 004. Safe to run again.

create table if not exists public.tours (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  starts_at timestamptz not null,
  minutes int not null default 15 check (minutes between 5 and 120),
  capacity int not null check (capacity between 1 and 100),
  walk_ups int not null default 0 check (walk_ups >= 0),     -- places only a guide or the lead can fill
  guide_id uuid references public.profiles(id) on delete set null,
  closed boolean not null default false,
  unique (event_id, starts_at),
  check (walk_ups < capacity)
);
create table if not exists public.tour_bookings (
  id uuid primary key,                                       -- made once on the device, so sending a booking again changes nothing
  event_id uuid not null references public.events(id) on delete cascade,
  tour_id uuid not null references public.tours(id) on delete cascade,
  attendee_id uuid not null references public.attendees(id) on delete cascade,
  status text not null default 'booked' check (status in ('booked','arrived','released','cancelled')),
  booked_by uuid references public.profiles(id) on delete set null,
  booked_at timestamptz not null default now()
);
create unique index if not exists one_tour_each on public.tour_bookings(attendee_id) where status in ('booked','arrived');
create index if not exists tour_bookings_tour on public.tour_bookings(tour_id);
alter table public.tours enable row level security;          -- only the functions below touch these tables
alter table public.tour_bookings enable row level security;

create or replace function public._tour_time(p timestamptz) returns text
language sql stable set search_path = public as $$ select to_char(p at time zone 'Asia/Kathmandu', 'FMHH12:MI AM') $$;
create or replace function public._tour_taken(p_tour uuid) returns int
language sql stable security definer set search_path = public as $$ select count(*)::int from tour_bookings where tour_id = p_tour and status in ('booked','arrived') $$;

-- Makes or changes the timetable. Tours with bookings are never removed, and tours that have started are left alone.
-- Two rows of tours run side by side, the second starts 15 minutes after the first. After each tour that guide rests 15 minutes.
-- With 30 minute tours: 11:00 and 11:15, then 11:45 and 12:00. The long break of the second row is also 15 minutes later.
-- Guides take turns in the order given. One guide alone gets only the first row, because the rows overlap.
-- p_turns false: tours keep the guide they have, for example after the lead swapped one.
create or replace function public.tour_make(p_event uuid, p_first time, p_last time, p_break_from time, p_break_to time, p_minutes int, p_capacity int, p_walk_ups int, p_guides uuid[], p_turns boolean default true)
returns int language plpgsql security definer set search_path = public as $$
declare d date; n int := 0; m int; upto int := extract(epoch from p_last)::int / 60; off int; rest_from int; rest_to int; one boolean := coalesce(cardinality(p_guides), 0) = 1; keep timestamptz[] := '{}'; at_ timestamptz; bad text;
begin
  if not has_role(p_event, array['manager']) then raise exception 'not allowed'; end if;
  if p_first is null or p_last is null or p_last < p_first then raise exception 'Enter the first and the last tour time.'; end if;
  if (p_break_from is null) <> (p_break_to is null) or p_break_to <= p_break_from then raise exception 'Enter both break times, or leave both empty.'; end if;
  if p_minutes is null or p_minutes not between 5 and 120 then raise exception 'A tour takes 5 to 120 minutes.'; end if;
  if p_capacity is null or p_capacity not between 1 and 100 then raise exception 'Enter how many people fit, 1 to 100.'; end if;
  if p_walk_ups is null or p_walk_ups < 0 or p_walk_ups >= p_capacity then raise exception 'The places kept for walk ups must be fewer than all places.'; end if;
  if exists (select 1 from unnest(p_guides) g where not exists (select 1 from event_roles r join profiles p on p.id = r.user_id where r.event_id = p_event and r.user_id = g and r.role = 'guide' and p.active)) then raise exception 'Choose people whose job is Tour Guide.'; end if;
  perform pg_advisory_xact_lock(hashtext('tours' || p_event::text));
  select event_date into d from events where id = p_event;
  if d is null then raise exception 'The event has no date.'; end if;
  foreach off in array array[0, 15] loop
    m := extract(epoch from p_first)::int / 60 + off; rest_from := extract(epoch from p_break_from)::int / 60 + off; rest_to := extract(epoch from p_break_to)::int / 60 + off;
    while m <= upto loop
      if m < rest_to and m + p_minutes > rest_from then m := rest_to; continue; end if;
      keep := keep || ((d + make_interval(mins => m)) at time zone 'Asia/Kathmandu');
      m := m + p_minutes + 15;
    end loop;
  end loop;
  keep := array(select x from unnest(keep) x order by x);
  perform 1 from tours where event_id = p_event order by id for update;
  select string_agg(_tour_time(starts_at), ', ' order by starts_at) into bad from tours x where event_id = p_event and starts_at > now()
    and case when starts_at = any(keep) then _tour_taken(id) > p_capacity else _tour_taken(id) > 0 end;
  if bad is not null then raise exception 'People are booked on: %. Move them first.', bad; end if;
  delete from tours where event_id = p_event and starts_at > now() and not starts_at = any(keep);
  foreach at_ in array keep loop
    insert into tours(event_id, starts_at, minutes, capacity, walk_ups, guide_id) values (p_event, at_, p_minutes, p_capacity, p_walk_ups, case when one and n % 2 = 1 then null else p_guides[n % greatest(cardinality(p_guides), 1) + 1] end)
      on conflict (event_id, starts_at) do update set minutes = excluded.minutes, capacity = excluded.capacity, walk_ups = excluded.walk_ups,
        guide_id = case when p_turns is false and not one and tours.guide_id = any(p_guides) then tours.guide_id else excluded.guide_id end
      where tours.starts_at > now();
    n := n + 1;
  end loop;
  perform log_action(p_event, 'tour_make', '', 'ok', jsonb_build_object('tours', n, 'places', p_capacity));
  return n;
end $$;

-- Names and ticket numbers only. No phones or emails.
create or replace function public.tour_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not has_role(p_event, array['manager','desk','guide','tour_lead']) then raise exception 'not allowed'; end if;
  return jsonb_build_object('now', now(),
    'guides', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', coalesce(nullif(p.full_name,''), nullif(r.label,''), 'Guide')) order by r.created_at)
      from event_roles r join profiles p on p.id = r.user_id where r.event_id = p_event and r.role = 'guide' and p.active), '[]'::jsonb),
    'tours', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'starts_at', t.starts_at, 'ends_at', t.starts_at + make_interval(mins => t.minutes), 'time', _tour_time(t.starts_at), 'capacity', t.capacity, 'walk_ups', t.walk_ups,
        'closed', t.closed, 'guide_id', t.guide_id, 'guide', (select coalesce(nullif(full_name,''), 'Guide') from profiles where id = t.guide_id), 'mine', coalesce(t.guide_id = auth.uid(), false),
        'taken', _tour_taken(t.id), 'desk_left', case when t.closed or t.starts_at <= now() then 0 else greatest(0, t.capacity - t.walk_ups - _tour_taken(t.id)) end,
        'people', coalesce((select jsonb_agg(jsonb_build_object('id', b.id, 'name', a.full_name, 'ticket_no', a.ticket_no, 'status', b.status) order by lower(a.full_name))
          from tour_bookings b join attendees a on a.id = b.attendee_id where b.tour_id = t.id and b.status in ('booked','arrived')), '[]'::jsonb)) order by t.starts_at)
      from tours t where t.event_id = p_event), '[]'::jsonb));
end $$;

-- Books by ticket QR, ticket number or guest. The desk fills its places before the start. A guide or the lead can also fill the walk up places, until the tour ends.
-- p_move: the person already has another tour and wants this one instead.
create or replace function public.tour_book(p_event uuid, p_tour uuid, p_code text, p_attendee uuid, p_id uuid, p_move boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t tours; a attendees; b tour_bookings; o record; ev events; crew boolean := has_role(p_event, array['manager','guide','tour_lead']); taken int;
begin
  if not has_role(p_event, array['manager','desk','guide','tour_lead']) then raise exception 'not allowed'; end if;
  if p_id is null then raise exception 'The booking has no number.'; end if;
  if p_attendee is not null then
    if not has_role(p_event, array['manager','desk']) then raise exception 'not allowed'; end if;
    select * into a from attendees where id = p_attendee and event_id = p_event;
  elsif p_code like 'MSE1:%' then select * into a from attendees where token = _qr_token(p_code, 'T') and event_id = p_event;
  else
    perform _guess_guard(p_event);
    select * into a from attendees where event_id = p_event and ticket_no = upper(trim(coalesce(p_code,'')));
    if a.id is null then perform _wrong(p_event, coalesce(p_code,'')); end if;
  end if;
  if a.id is null then return jsonb_build_object('result','error','message','Ticket not found.'); end if;
  if a.status = 'void' then return jsonb_build_object('result','error','message','This ticket was cancelled.'); end if;
  perform pg_advisory_xact_lock(hashtext(a.id::text));   -- one booking at a time for each person
  select * into t from tours where id = p_tour and event_id = p_event for update;   -- and for each tour, so two desks cannot take the same last place
  if t.id is null then return jsonb_build_object('result','error','message','This tour is not on the timetable any more.'); end if;
  if exists (select 1 from tour_bookings where id = p_id and attendee_id = a.id and tour_id = t.id and status in ('booked','arrived')) then
    return jsonb_build_object('result','ok','name', a.full_name, 'ticket_no', a.ticket_no, 'time', _tour_time(t.starts_at));
  end if;
  select x.*, y.starts_at into o from tour_bookings x join tours y on y.id = x.tour_id where x.attendee_id = a.id and x.status in ('booked','arrived');
  if o.id is not null then
    if o.tour_id = t.id then return jsonb_build_object('result','already','name', a.full_name, 'ticket_no', a.ticket_no, 'time', _tour_time(t.starts_at), 'message', 'Already booked on this tour.'); end if;
    if o.status = 'arrived' then return jsonb_build_object('result','error','name', a.full_name, 'message', 'This person already took the ' || _tour_time(o.starts_at) || ' tour.'); end if;
    if not p_move then return jsonb_build_object('result','has','name', a.full_name, 'ticket_no', a.ticket_no, 'time', _tour_time(o.starts_at), 'message', 'Already booked at ' || _tour_time(o.starts_at) || '.'); end if;
  end if;
  if t.closed then return jsonb_build_object('result','error','message','This tour is closed.'); end if;
  if now() >= (case when crew then t.starts_at + make_interval(mins => t.minutes) else t.starts_at end) then return jsonb_build_object('result','error','message', case when crew then 'This tour is over.' else 'This tour has started.' end); end if;
  select * into ev from events where id = p_event;
  if a.category = ev.evening_category and not _comes_back(a) and t.starts_at < ev.evening_from then
    return jsonb_build_object('result','error','name', a.full_name, 'message', a.category || ' tickets can only book tours from ' || _tour_time(ev.evening_from) || '.');
  end if;
  taken := _tour_taken(t.id);
  if taken >= t.capacity then return jsonb_build_object('result','full','message','This tour is full.'); end if;
  if not crew and taken >= t.capacity - t.walk_ups then return jsonb_build_object('result','full','message','This tour is full. The last places are kept for people who walk up to the makerspace.'); end if;
  if o.id is not null then update tour_bookings set status = 'cancelled' where id = o.id; end if;
  insert into tour_bookings(id, event_id, tour_id, attendee_id, booked_by) values (p_id, p_event, t.id, a.id, auth.uid());
  perform log_action(p_event, 'tour_book', a.ticket_no, _tour_time(t.starts_at));
  return jsonb_build_object('result','ok','name', a.full_name, 'ticket_no', a.ticket_no, 'time', _tour_time(t.starts_at), 'moved', o.id is not null);
end $$;

-- arrived and booked: tick or untick. released: did not come, the place is free. cancelled: does not want it any more.
create or replace function public.tour_mark(p_event uuid, p_booking uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
declare b tour_bookings; t tours;
begin
  if p_status is null or p_status not in ('arrived','booked','released','cancelled') then raise exception 'unknown status'; end if;
  if not has_role(p_event, case p_status when 'cancelled' then array['manager','desk','tour_lead'] else array['manager','guide','tour_lead'] end) then raise exception 'not allowed'; end if;
  select x.* into t from tours x join tour_bookings y on y.tour_id = x.id where y.id = p_booking and x.event_id = p_event for update of x;
  select * into b from tour_bookings where id = p_booking and event_id = p_event for update;
  if b.id is null then raise exception 'Booking not found.'; end if;
  if b.status = p_status then return; end if;
  if b.status in ('released','cancelled') then raise exception 'This place was given away. Book the person again.'; end if;
  if p_status = 'cancelled' and b.status = 'arrived' then raise exception 'This person is already on the tour.'; end if;
  if p_status = 'released' and (b.status = 'arrived' or now() < t.starts_at) then raise exception 'A place can be given away only after the tour starts, if the person has not come.'; end if;
  update tour_bookings set status = p_status where id = b.id;
  perform log_action(p_event, 'tour_mark', (select ticket_no from attendees where id = b.attendee_id), p_status);
end $$;

-- The lead closes or opens a time, or swaps the guide.
create or replace function public.tour_set(p_event uuid, p_tour uuid, p_closed boolean, p_guide uuid)
returns void language plpgsql security definer set search_path = public as $$
declare t tours;
begin
  if not has_role(p_event, array['manager','tour_lead']) then raise exception 'not allowed'; end if;
  if p_guide is not null and not exists (select 1 from event_roles r join profiles p on p.id = r.user_id where r.event_id = p_event and r.user_id = p_guide and r.role = 'guide' and p.active) then raise exception 'Choose someone whose job is Tour Guide.'; end if;
  update tours set closed = coalesce(p_closed, closed), guide_id = p_guide where id = p_tour and event_id = p_event returning * into t;
  if t.id is null then raise exception 'This tour is not on the timetable any more.'; end if;
  perform log_action(p_event, 'tour_set', _tour_time(t.starts_at), case when t.closed then 'closed' else 'open' end);
end $$;

revoke execute on function public.tour_make(uuid,time,time,time,time,int,int,int,uuid[],boolean), public.tour_list(uuid), public.tour_book(uuid,uuid,text,uuid,uuid,boolean), public.tour_mark(uuid,uuid,text), public.tour_set(uuid,uuid,boolean,uuid) from public, anon;
grant execute on function public.tour_make(uuid,time,time,time,time,int,int,int,uuid[],boolean), public.tour_list(uuid), public.tour_book(uuid,uuid,text,uuid,uuid,boolean), public.tour_mark(uuid,uuid,text), public.tour_set(uuid,uuid,boolean,uuid) to authenticated;
revoke execute on function public._tour_time(timestamptz), public._tour_taken(uuid) from public, anon, authenticated;

-- Walk-in tickets: the registration desk sells a ticket on the spot. No email is asked. The visitor takes a photo of the QR.
-- The price comes from here, so the desk cannot type another one, and every ticket keeps the name of the person who sold it.
create table if not exists public.walk_in_prices (
  event_id uuid not null references public.events(id) on delete cascade,
  category text not null,
  price int not null check (price between 1 and 10000),
  primary key (event_id, category)
);
create table if not exists public.walk_ins (
  id uuid primary key,                   -- made by the phone, so tapping twice or a lost answer makes one ticket only
  event_id uuid not null references public.events(id) on delete cascade,
  attendee_id uuid unique references public.attendees(id) on delete set null,
  sold_by uuid references public.profiles(id),
  method text not null check (method in ('cash','qr')),
  amount int not null,
  created_at timestamptz not null default now()
);
alter table public.walk_in_prices enable row level security;
alter table public.walk_ins enable row level security;
revoke all on public.walk_in_prices, public.walk_ins from public, anon, authenticated;

-- Everything the desk needs to show one sold ticket, with its QR.
create or replace function public._walk_in(p_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', a.id, 'name', a.full_name, 'ticket_no', a.ticket_no, 'category', a.category, 'method', w.method, 'amount', w.amount,
    'qr', 'MSE1:T:' || a.token, 'arrived_at', c.scanned_at, 'opens_at', case when a.category = e.evening_category and now() < e.evening_from then e.evening_from end)
  from walk_ins w join attendees a on a.id = w.attendee_id join events e on e.id = w.event_id left join checkins c on c.attendee_id = a.id where w.id = p_id
$$;

-- An admin sets the prices: {"KEC Student": 200, ...}. A category that is not in the list is not sold at the desk.
create or replace function public.walk_in_prices_set(p_event uuid, p_prices jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare k text; v text;
begin
  if not is_admin() then raise exception 'not allowed'; end if;
  if jsonb_typeof(p_prices) is distinct from 'object' then raise exception 'Enter the prices.'; end if;
  for k, v in select * from jsonb_each_text(p_prices) loop
    if k not in ('KEC Student','University Student','Plus Two Student','School Student','Teacher','Professional','KEC Alumni','Jam Session') then raise exception 'This category is not sold at the desk.'; end if;
    if coalesce(v,'') !~ '^[1-9][0-9]{0,4}$' or v::int > 10000 then raise exception 'Enter whole rupees from 1 to 10,000 for %.', k; end if;
  end loop;
  perform pg_advisory_xact_lock(hashtext(p_event::text));
  delete from walk_in_prices where event_id = p_event;
  insert into walk_in_prices(event_id, category, price) select p_event, key, value::int from jsonb_each_text(p_prices);
  perform log_action(p_event, 'walk_in_prices', '', 'ok', p_prices);
end $$;

-- The prices, my last tickets, and the money. The desk sees its own money only, managers see everyone's. A cancelled ticket is not in the money.
create or replace function public.walk_in_list(p_event uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare boss boolean := has_role(p_event, array['manager']);
begin
  if not has_role(p_event, array['manager','desk']) then raise exception 'not allowed'; end if;
  return jsonb_build_object(
    'prices', coalesce((select jsonb_agg(jsonb_build_object('category', category, 'price', price) order by price desc, category) from walk_in_prices where event_id = p_event), '[]'::jsonb),
    'mine', coalesce((select jsonb_agg(_walk_in(x.id) order by x.created_at desc) from (select w.id, w.created_at from walk_ins w join attendees a on a.id = w.attendee_id
      where w.event_id = p_event and w.sold_by = auth.uid() and a.status = 'active' order by w.created_at desc limit 5) x), '[]'::jsonb),
    'sellers', coalesce((select jsonb_agg(to_jsonb(s) - 'uid' order by s.mine desc, s.seller) from (
      select w.sold_by uid, w.sold_by = auth.uid() mine, coalesce(nullif(max(r.label),''), nullif(max(p.full_name),''), max(p.email), '') seller,
        count(*) filter (where a.status is distinct from 'void') tickets, count(*) filter (where a.status = 'void') cancelled,
        coalesce(sum(w.amount) filter (where w.method = 'cash' and a.status is distinct from 'void'), 0) cash, coalesce(sum(w.amount) filter (where w.method = 'qr' and a.status is distinct from 'void'), 0) qr
      from walk_ins w left join attendees a on a.id = w.attendee_id left join profiles p on p.id = w.sold_by left join event_roles r on r.user_id = w.sold_by and r.event_id = p_event
      where w.event_id = p_event and (boss or w.sold_by = auth.uid()) group by w.sold_by) s), '[]'::jsonb));
end $$;

-- Sells one ticket. p_price is what the desk saw on the screen, so nobody takes an old price.
create or replace function public.walk_in_sell(p_event uuid, p_id uuid, p_name text, p_phone text, p_category text, p_method text, p_price int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare nm text := left(regexp_replace(trim(coalesce(p_name,'')), '\s+', ' ', 'g'), 80); ph text := left(trim(coalesce(p_phone,'')), 30); digits text := regexp_replace(ph, '\D', '', 'g');
  w walk_ins; a attendees; cost int;
begin
  if not has_role(p_event, array['manager','desk']) then raise exception 'not allowed'; end if;
  if p_id is null then raise exception 'Reload the page and try again.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_event::text));
  select * into w from walk_ins where id = p_id;
  if w.id is not null then -- the same tap sent again after a lost answer
    if w.event_id <> p_event or w.sold_by is distinct from auth.uid() then raise exception 'not allowed'; end if;
    return _walk_in(w.id);
  end if;
  if nm = '' then raise exception 'Enter the name.'; end if;
  if nm ~ '[\u0900-\u097F]' then raise exception 'Type the name in English letters. Nepali letters cannot be printed on the ticket.'; end if;
  if ph !~ '^[+]?[0-9 ()-]+$' or length(digits) not between 7 and 15 then raise exception 'Enter the phone number.'; end if;
  if p_method is null or p_method not in ('cash','qr') then raise exception 'Choose Cash or QR payment.'; end if;
  select price into cost from walk_in_prices where event_id = p_event and category = p_category;
  if cost is null then raise exception 'Choose a category that has a price.'; end if;
  if p_price is distinct from cost then raise exception 'The price changed to Rs %. Close this window and open it again.', cost; end if;
  select * into a from attendees where event_id = p_event and status = 'active' and lower(full_name) = lower(nm) and right(regexp_replace(coalesce(phone,''), '\D', '', 'g'), 10) = right(digits, 10) limit 1;
  if a.id is not null then raise exception '% already has ticket %. Find it in People.', a.full_name, a.ticket_no; end if;
  a := _new_guest(p_event, nm, '', ph, p_category, 'walkin|' || p_id, '{}', '{}');
  update attendees set email_status = 'hold', edited = true, created_by = auth.uid() where id = a.id;
  insert into walk_ins(id, event_id, attendee_id, sold_by, method, amount) values (p_id, p_event, a.id, auth.uid(), p_method, cost);
  perform log_action(p_event, 'walk_in', a.ticket_no, 'ok', jsonb_build_object('amount', cost, 'method', p_method));
  return _walk_in(p_id);
end $$;

revoke execute on function public._walk_in(uuid), public.walk_in_prices_set(uuid,jsonb), public.walk_in_list(uuid), public.walk_in_sell(uuid,uuid,text,text,text,text,int) from public, anon, authenticated;
grant execute on function public.walk_in_prices_set(uuid,jsonb), public.walk_in_list(uuid), public.walk_in_sell(uuid,uuid,text,text,text,text,int) to authenticated;

-- The second lock. The apps only call the checked functions, so nobody needs to reach a table directly.
-- Row rules still stand behind this. The ticket service uses service_role and is not changed. Safe to run again.
-- To undo: grant select, insert, update, delete on all tables in schema public to anon, authenticated;   (the row rules then decide again)
revoke all on all tables in schema public from public, anon, authenticated;
revoke all on all sequences in schema public from public, anon, authenticated;
-- Tables added later start closed too.
alter default privileges in schema public revoke all on tables from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
