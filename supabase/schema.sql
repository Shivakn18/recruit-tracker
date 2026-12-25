-- Recruit Tracker: database schema for a hosted Supabase project.
--
-- How to use: paste this whole file into the Supabase SQL editor and run it.
-- It is safe to run again: tables and data are kept, and every function,
-- trigger, policy and grant is put back to exactly what this file says.
-- After the FIRST run, follow the "First owner" note at the very end.
--
-- Who may do what (always: active member AND authenticator code entered AND
-- the login session still exists):
--   viewer  read players and members
--   editor  + add and edit players
--   owner   + delete players, import, manage members, read the audit log
-- Coaches use a personal private link instead of a login: a "view only" link
-- reads players, a "can edit" link also adds and edits them, nothing more.

-- The access check reads Supabase's own login tables. Stop here, before
-- anything is changed, if this role cannot: every request would be refused.
-- (Those tables have row level security and no policies, so a role without
-- BYPASSRLS would silently see no rows.)
do $$
declare
  t  text;
  ok boolean;
begin
  foreach t in array array['auth.users', 'auth.sessions', 'auth.mfa_factors'] loop
    ok := to_regnamespace('auth') is not null;
    if ok then ok := has_schema_privilege('auth', 'usage'); end if;
    if ok then ok := to_regclass(t) is not null; end if;
    if ok then ok := has_table_privilege(t, 'select') and not row_security_active(t); end if;
    if not ok then
      raise exception 'STOPPED, nothing was changed: the role "%" cannot read %. Run this file in the Supabase SQL editor as "postgres".',
        current_user, t;
    end if;
  end loop;
end $$;

create schema if not exists private;

-- ---------------------------------------------------------------- tables ----

create table if not exists public.players (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 1 and 120),
  name_key    text not null check (name_key <> ''),   -- set by trigger
  country     text check (country ~ '^[A-Z]{3}$'),
  utr         numeric(4,2) check (utr >= 0 and utr <= 16.5),
  class_year  int check (class_year between 2000 and 2100),
  class_note  text check (char_length(class_note) <= 500),
  committed   boolean not null default false,
  college     text check (char_length(college) <= 120),
  instagram   text check (instagram ~ '^[A-Za-z0-9._]{1,30}$'),
  status      text not null default 'Not texted'
              check (status in ('Not texted', 'Texted', 'Requested', 'Already in contact', 'Wrong')),
  notes       text not null default '' check (char_length(notes) <= 2000),
  version     int not null default 1,                 -- set by trigger
  created_at  timestamptz not null default now(),     -- set by trigger
  updated_at  timestamptz not null default now(),     -- set by trigger
  updated_by  uuid                                    -- set by trigger
);

-- The two tabs of the spreadsheet view. Empty = not sorted into one yet.
alter table public.players add column if not exists
  age_group   text constraint players_age_group_check check (age_group in ('U18', '19-21'));

create unique index if not exists players_name_country_key
  on public.players (name_key, (coalesce(country, '')));
create index if not exists players_updated_at_idx
  on public.players (updated_at);                     -- live-update polling

create table if not exists public.members (
  user_id      uuid primary key references auth.users (id) on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 60),
  role         text not null check (role in ('owner', 'editor', 'viewer')),
  active       boolean not null default false,        -- people start switched off
  created_at   timestamptz not null default now(),
  approved_at  timestamptz                            -- when access was last turned on
);
alter table public.members alter column active set default false;  -- older installs
do $$
begin
  if not exists (select 1 from pg_catalog.pg_attribute
                 where attrelid = 'public.members'::regclass and attname = 'approved_at' and not attisdropped) then
    -- Older installs, once: the phones in use today count as approved.
    alter table public.members add column approved_at timestamptz;
    update public.members set approved_at = now() where active;
  end if;
end $$;

create table if not exists public.audit_log (
  id         bigint generated always as identity primary key,
  at         timestamptz not null default now(),
  actor      uuid,                                    -- null = system / SQL editor
  action     text not null check (action in ('insert', 'update', 'delete', 'member')),
  player_id  uuid,                                    -- no FK: outlives the player
  before     jsonb,
  after      jsonb
);
create index if not exists audit_log_actor_at_idx on public.audit_log (actor, at);  -- undo_link_changes

-- Coach links. Only the sha256 of a token is kept, so the links cannot be read
-- back from here. Deliberately not in `public`: the API cannot reach it.
create table if not exists private.coach_links (
  id             uuid primary key default gen_random_uuid(),
  display_name   text not null check (char_length(display_name) between 1 and 60),
  role           text not null check (role in ('editor', 'viewer')),
  token_hash     bytea not null unique,
  active         boolean not null default true,
  created_at     timestamptz not null default now(),
  last_opened_at timestamptz,
  open_count     int not null default 0
);

-- One row per player change made through a link in the last hour, for the
-- limits. Only the trigger on players writes it; a link cannot reach it.
create table if not exists private.link_changes (
  link_id uuid not null references private.coach_links (id) on delete cascade,
  at      timestamptz not null default clock_timestamp(),
  xact    xid8 not null default pg_current_xact_id()
);
create index if not exists link_changes_link_at_idx on private.link_changes (link_id, at);

-- Keep no planner statistics about players. Anyone with the site's public key
-- may ask the API for an ESTIMATED count with a filter. Such an estimate comes
-- from the statistics, not from the rows, so row level security does not cover
-- it and it could give away names or statuses. For a table this small the
-- statistics have no use. Changing a column to its own type drops the ones
-- which an older install has collected; the data is not touched.
do $$
declare
  c record;
begin
  for c in
    select a.attname, format_type(a.atttypid, a.atttypmod) as type
    from pg_catalog.pg_attribute a
    where a.attrelid = 'public.players'::regclass and a.attnum > 0 and not a.attisdropped
    order by a.attnum
  loop
    if exists (select 1 from pg_catalog.pg_stats s
               where s.schemaname = 'public' and s.tablename = 'players' and s.attname = c.attname) then
      execute format('alter table public.players alter column %I type %s', c.attname, c.type);
    end if;
    execute format('alter table public.players alter column %I set statistics 0', c.attname);
  end loop;
end $$;
alter index public.players_name_country_key alter column 2 set statistics 0;

-- ------------------------------------------------ row level security: on ----
-- FORCE also applies the policies to the table owner. The SECURITY DEFINER
-- functions below run as that owner, so FORCE is only possible when the owner
-- has BYPASSRLS (Supabase's `postgres` has). Without it, plain ENABLE is used;
-- that covers every API role either way, because none of them owns a table.

alter table public.players   enable row level security;
alter table public.members   enable row level security;
alter table public.audit_log enable row level security;
alter table private.coach_links enable row level security;   -- and no policy at all
alter table private.link_changes enable row level security;  -- the same

do $$
declare
  t text;
  can_force boolean := (select rolsuper or rolbypassrls from pg_catalog.pg_roles where rolname = current_user);
begin
  foreach t in array array['public.players', 'public.members', 'public.audit_log', 'private.coach_links', 'private.link_changes'] loop
    execute format('alter table %s %s row level security',
                   t, case when can_force then 'force' else 'no force' end);
  end loop;
end $$;

-- ------------------------------------------------------ helper functions ----

-- True when the caller is an active member with one of these roles, has
-- entered an authenticator code, still has an authenticator from before an
-- owner last turned on their access, and the session of their token still
-- exists at that level. So somebody who knows only the password and enrols a
-- new phone gets nothing until an owner approves it. Everything is read live: deactivating a member, signing out
-- or removing the authenticator works from the next request, although the
-- token itself stays valid for up to an hour. SECURITY DEFINER, so the policy
-- on members does not call itself. A missing or malformed session_id gives
-- null, which matches no session; the CASE keeps the cast from failing.
create or replace function private.has_role(allowed text[])
returns boolean
language sql stable security definer set search_path = ''
as $$
  select coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
     and exists (
       select 1 from public.members m
       where m.user_id = auth.uid() and m.active and m.role = any (allowed)
         and exists (
           select 1 from auth.mfa_factors f
           where f.user_id = m.user_id and f.factor_type::text = 'totp' and f.status::text = 'verified'
             and f.created_at <= m.approved_at
         )
     )
     and exists (
       select 1 from auth.sessions s
       where s.id = case
               when auth.jwt() ->> 'session_id' ~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
               then (auth.jwt() ->> 'session_id')::uuid
             end
         and s.user_id = auth.uid()
         and s.aal::text = 'aal2'
     );
$$;

create or replace function private.require_owner()
returns void
language plpgsql stable security definer set search_path = ''
as $$
begin
  if private.has_role(array['owner']) is not true then
    raise exception 'Only an owner signed in with an authenticator code can do this.'
      using errcode = '42501';
  end if;
end $$;

-- Has this person finished setting up an authenticator app?
create or replace function private.has_authenticator(person uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from auth.mfa_factors f
    where f.user_id = person and f.factor_type::text = 'totp' and f.status::text = 'verified'
  );
$$;

-- The active coach link this request came with, or null. PostgREST puts the
-- request headers, names in lower case, as JSON into request.headers. Anything
-- missing, malformed, unknown or switched off gives null, never an error (an
-- error would also write the header, and so the token, to the server log).
-- Only for requests without a login: a header can never add to a login or
-- stand in for one.
create or replace function private.link_id()
returns uuid
language plpgsql stable security definer set search_path = ''
as $$
declare
  token text;
begin
  if current_setting('role', true) is distinct from 'anon' or auth.uid() is not null then
    return null;
  end if;
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-coach-link';
  exception when others then
    return null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' then
    return null;
  end if;
  return (select l.id from private.coach_links l
          where l.active and l.token_hash = sha256(convert_to(token, 'UTF8')));
end $$;

create or replace function private.link_role()
returns text
language sql stable security definer set search_path = ''
as $$
  select l.role from private.coach_links l where l.id = private.link_id();
$$;

-- Who is making this change: a login, a coach link, or null for the system.
create or replace function private.actor()
returns uuid
language sql stable security definer set search_path = ''
as $$
  select coalesce(auth.uid(), private.link_id());
$$;

-- Matching key for a name: accents folded, lower case, trimmed, single spaces.
-- No extension needed: NFKD splits "é" into "e" + accent and the accent is
-- dropped; letters which do not split are translated.
create or replace function private.name_key(value text)
returns text
language sql immutable set search_path = ''
as $$
  select btrim(regexp_replace(lower(
           replace(replace(replace(replace(replace(replace(
             translate(
               regexp_replace(normalize(value, NFKD), '[\u0300-\u036f]', '', 'g'),
               'ØøŁłĐđÐðĦħŦŧı', 'OoLlDdDdHhTti'),
             'ß', 'ss'), 'ẞ', 'ss'), 'Æ', 'ae'), 'æ', 'ae'), 'Œ', 'oe'), 'œ', 'oe')
         ), '\s+', ' ', 'g'));
$$;

-- --------------------------------------------------------------- triggers ----
-- They are SECURITY DEFINER and nobody may call them directly.

create or replace function private.players_before_write()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  new.name_key   := private.name_key(new.name);
  new.updated_by := private.actor();
  -- clock_timestamp, not now(): rows late in a long import must not carry the
  -- transaction's start time, or a polling browser could miss them.
  new.updated_at := clock_timestamp();
  if tg_op = 'INSERT' then
    new.version    := 1;
    new.created_at := new.updated_at;
  else
    new.id         := old.id;
    new.version    := old.version + 1;
    new.created_at := old.created_at;
  end if;
  return new;
end $$;

-- Limits for coach links: 1 player per request, 300 changes in 60 minutes.
-- PostgREST runs each request as one statement in its own transaction, so
-- counting per transaction covers bulk inserts, multi-row updates and upserts.
create or replace function private.limit_link(link uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  -- Parallel requests of one link wait here for each other, so that each sees
  -- the changes of the one before. The link may have been switched off meanwhile.
  perform 1 from private.coach_links l where l.id = link and l.active for update;
  if not found then
    raise exception 'This link no longer works.' using errcode = '42501';
  end if;

  delete from private.link_changes c where c.link_id = link and c.at <= clock_timestamp() - interval '60 minutes';
  insert into private.link_changes (link_id) values (link);
  if (select count(*) filter (where c.xact = pg_current_xact_id()) > 1 or count(*) > 300
      from private.link_changes c where c.link_id = link) then
    raise exception 'This link has made too many changes. Try again later or tell the owner.' using errcode = 'P0001';
  end if;
end $$;

create or replace function private.players_audit()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  link uuid := private.link_id();
begin
  if link is not null then
    perform private.limit_link(link);
  end if;
  insert into public.audit_log (at, actor, action, player_id, before, after)
  values (
    clock_timestamp(), private.actor(), lower(tg_op),
    case when tg_op = 'DELETE' then old.id else new.id end,
    case when tg_op <> 'INSERT' then to_jsonb(old) end,
    case when tg_op <> 'DELETE' then to_jsonb(new) end
  );
  return null;
end $$;

create or replace function private.members_audit()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.audit_log (at, actor, action, before, after)
  values (
    clock_timestamp(), auth.uid(), 'member',
    case when tg_op <> 'INSERT' then to_jsonb(old) end,
    case when tg_op <> 'DELETE' then to_jsonb(new) end
  );
  return null;
end $$;

-- Logged as action "member", marked "coach_link". Never the token or its hash.
create or replace function private.coach_links_audit()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  hidden text[] := array['token_hash', 'last_opened_at', 'open_count'];
  was    jsonb;
  now_is jsonb;
begin
  if tg_op <> 'INSERT' then was    := to_jsonb(old) - hidden || '{"coach_link": true}'; end if;
  if tg_op <> 'DELETE' then now_is := to_jsonb(new) - hidden || '{"coach_link": true}'; end if;
  if tg_op = 'UPDATE' then
    if new.token_hash <> old.token_hash then
      now_is := now_is || '{"link_replaced": true}';
    end if;
    if now_is = was then return null; end if;         -- it was only opened
  end if;
  insert into public.audit_log (at, actor, action, before, after)
  values (clock_timestamp(), auth.uid(), 'member', was, now_is);
  return null;
end $$;

create or replace trigger coach_links_audit
  after insert or update or delete on private.coach_links
  for each row execute function private.coach_links_audit();
create or replace trigger players_before_write
  before insert or update on public.players
  for each row execute function private.players_before_write();
create or replace trigger players_audit
  after insert or update or delete on public.players
  for each row execute function private.players_audit();
create or replace trigger members_audit
  after insert or update or delete on public.members
  for each row execute function private.members_audit();

-- ----------------------------------------------------------- RPC: import ----

-- One optional text value of an import row: trimmed, blank becomes null.
-- Messages name the row and column but never the value, since database errors
-- are also written to the server log.
create or replace function private.import_text(item jsonb, key text, row_no int, max_length int)
returns text
language plpgsql immutable set search_path = ''
as $$
declare
  v text;
begin
  if coalesce(jsonb_typeof(item -> key), 'null') not in ('string', 'null') then
    raise exception 'Row %: % must be text.', row_no, key using errcode = '22023';
  end if;
  v := nullif(btrim(item ->> key, E' \t\r\n'), '');
  if char_length(v) > max_length then
    raise exception 'Row %: % is longer than % characters.', row_no, key, max_length using errcode = '22023';
  end if;
  return v;
end $$;

-- Row numbers in errors count data rows from 1 (a CSV header is not counted).
-- Any error undoes the whole import. A player listed twice in one file is
-- handled in order: the second row is treated as an existing player.
create or replace function public.import_players(rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  item         jsonb;
  row_no       int := 0;
  bad_key      text;
  raw          text;
  v_name       text;
  v_key        text;
  v_country    text;
  v_utr        numeric;
  v_class_year int;
  v_class_note text;
  v_committed  boolean;
  v_college    text;
  v_instagram  text;
  v_status     text;
  v_notes      text;
  v_age_group  text;
  cur          public.players%rowtype;
  want         public.players%rowtype;
  n_inserted   int := 0;
  n_updated    int := 0;
  n_unchanged  int := 0;
begin
  perform private.require_owner();

  if rows is null or jsonb_typeof(rows) <> 'array' then
    raise exception 'The import must be a list of rows.' using errcode = '22023';
  end if;
  if jsonb_array_length(rows) > 2000 then
    raise exception 'An import can have at most 2,000 rows.' using errcode = '22023';
  end if;

  -- Hold back other writers (not readers) until the import is finished.
  lock table public.players in share row exclusive mode;

  for item in select e.value from jsonb_array_elements(rows) with ordinality as e(value, n) order by e.n loop
    row_no := row_no + 1;

    -- 1. Validate.
    if jsonb_typeof(item) <> 'object' then
      raise exception 'Row %: not a player record.', row_no using errcode = '22023';
    end if;
    select k into bad_key from jsonb_object_keys(item) as k
      where k <> all (array['name', 'country', 'utr', 'class_year', 'class_note',
                            'committed', 'college', 'instagram', 'status', 'notes', 'age_group'])
      limit 1;
    if found then
      raise exception 'Row %: unknown column.', row_no using errcode = '22023';
    end if;

    v_name := regexp_replace(private.import_text(item, 'name', row_no, 120), '\s+', ' ', 'g');
    v_key  := private.name_key(v_name);
    if coalesce(v_key, '') = '' then
      raise exception 'Row %: name is missing.', row_no using errcode = '22023';
    end if;

    v_country := private.import_text(item, 'country', row_no, 3);
    if v_country !~ '^[A-Z]{3}$' then
      raise exception 'Row %: country must be 3 capital letters.', row_no using errcode = '22023';
    end if;

    raw := nullif(btrim(item ->> 'utr'), '');
    if raw !~ '^[0-9]{1,2}(\.[0-9]{1,10})?$' or raw::numeric > 16.5 then
      raise exception 'Row %: utr must be a number from 0 to 16.5.', row_no using errcode = '22023';
    end if;
    v_utr := round(raw::numeric, 2);

    raw := nullif(btrim(item ->> 'class_year'), '');
    if raw !~ '^(20[0-9]{2}|2100)$' then
      raise exception 'Row %: class_year must be a year from 2000 to 2100.', row_no using errcode = '22023';
    end if;
    v_class_year := raw::int;

    v_class_note := private.import_text(item, 'class_note', row_no, 500);

    raw := coalesce(item ->> 'committed', 'false');
    if raw not in ('true', 'false') then
      raise exception 'Row %: committed must be true or false.', row_no using errcode = '22023';
    end if;
    v_committed := raw::boolean;

    v_college   := private.import_text(item, 'college', row_no, 120);
    v_instagram := private.import_text(item, 'instagram', row_no, 30);
    if v_instagram !~ '^[A-Za-z0-9._]{1,30}$' then
      raise exception 'Row %: instagram is not a valid handle.', row_no using errcode = '22023';
    end if;

    v_status := coalesce(private.import_text(item, 'status', row_no, 30), 'Not texted');
    if v_status not in ('Not texted', 'Texted', 'Requested', 'Already in contact', 'Wrong') then
      raise exception 'Row %: status is not one of the allowed values.', row_no using errcode = '22023';
    end if;
    v_notes := coalesce(private.import_text(item, 'notes', row_no, 2000), '');

    v_age_group := private.import_text(item, 'age_group', row_no, 30);
    if v_age_group not in ('U18', '19-21') then
      raise exception 'Row %: age_group must be U18 or 19-21.', row_no using errcode = '22023';
    end if;

    -- 2. Apply.
    select * into cur from public.players p
      where p.name_key = v_key and coalesce(p.country, '') = coalesce(v_country, '');

    if not found then
      insert into public.players
        (name, country, utr, class_year, class_note, committed, college, instagram, status, notes, age_group)
      values
        (v_name, v_country, v_utr, v_class_year, v_class_note, v_committed, v_college, v_instagram, v_status, v_notes, v_age_group);
      n_inserted := n_inserted + 1;
      continue;
    end if;

    -- Existing player: refresh utr, fill gaps, never touch status or notes.
    want := cur;
    want.utr        := coalesce(v_utr, cur.utr);
    want.class_year := coalesce(cur.class_year, v_class_year);
    if coalesce(btrim(cur.class_note), '') = '' then
      want.class_note := coalesce(v_class_note, cur.class_note);
    end if;
    want.committed  := cur.committed or v_committed;
    if coalesce(btrim(cur.college), '') = '' then
      want.college := coalesce(v_college, cur.college);
    end if;
    want.instagram  := coalesce(cur.instagram, v_instagram);
    want.age_group  := coalesce(cur.age_group, v_age_group);

    if want is not distinct from cur then
      n_unchanged := n_unchanged + 1;
    else
      update public.players p
        set utr = want.utr, class_year = want.class_year, class_note = want.class_note,
            committed = want.committed, college = want.college, instagram = want.instagram,
            age_group = want.age_group
        where p.id = cur.id;
      n_updated := n_updated + 1;
    end if;
  end loop;

  return jsonb_build_object('inserted', n_inserted, 'updated', n_updated, 'unchanged', n_unchanged);
end $$;

-- ---------------------------------------------------------- RPC: members ----

-- Adds a person switched off. They set up their authenticator on the site and
-- confirm that to the owner, who then turns them on with set_member.
create or replace function public.add_member(member_email text, member_name text, member_role text)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  ids    uuid[];
  v_name text := btrim(member_name);
begin
  perform private.require_owner();

  if v_name is null or char_length(v_name) not between 1 and 60 then
    raise exception 'The name must be 1 to 60 characters.' using errcode = '22023';
  end if;
  if member_role is null or member_role not in ('owner', 'editor', 'viewer') then
    raise exception 'The role must be owner, editor or viewer.' using errcode = '22023';
  end if;

  select array_agg(u.id) into ids from auth.users u
    where lower(u.email) = lower(btrim(member_email));
  if ids is null then
    raise exception 'No account has this email yet. Invite the person in Supabase first.' using errcode = '22023';
  end if;
  if cardinality(ids) > 1 then
    raise exception 'More than one account has this email.' using errcode = '22023';
  end if;
  if exists (select 1 from public.members m where m.user_id = ids[1]) then
    raise exception 'This person is already in the list. Change their role there.' using errcode = '22023';
  end if;

  insert into public.members (user_id, display_name, role, active) values (ids[1], v_name, member_role, false);
end $$;

-- Turning access on (also for someone who has it already, with the same role)
-- approves the phone they have now. Changing only the role does not, so that
-- it cannot approve a new phone by accident.
create or replace function public.set_member(member_id uuid, member_role text, member_active boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  was     public.members%rowtype;
  approve boolean;
begin
  perform private.require_owner();

  if member_role is null or member_role not in ('owner', 'editor', 'viewer') then
    raise exception 'The role must be owner, editor or viewer.' using errcode = '22023';
  end if;
  if member_active is null then
    raise exception 'Active must be true or false.' using errcode = '22023';
  end if;

  -- Two owners demoting each other at the same moment: the second waits here,
  -- then is checked again against what the first one saved.
  perform 1 from public.members m order by m.user_id for update;
  perform private.require_owner();

  select * into was from public.members m where m.user_id = member_id;
  if not found then
    raise exception 'This person is not in the list.' using errcode = '22023';
  end if;
  approve := member_active and (not was.active or was.role = member_role);
  if approve and not private.has_authenticator(member_id) then
    raise exception 'This person has not set up their authenticator yet.' using errcode = '22023';
  end if;
  if not (member_role = 'owner' and member_active)
     and not exists (select 1 from public.members m
                     where m.role = 'owner' and m.active and m.user_id <> member_id) then
    raise exception 'The last active owner cannot be demoted or deactivated.' using errcode = '22023';
  end if;

  update public.members m
    set role = member_role, active = member_active,
        approved_at = case when approve then clock_timestamp() else m.approved_at end
    where m.user_id = member_id
      and (approve or (m.role, m.active) is distinct from (member_role, member_active));
end $$;

-- For the People window: who has finished setting up an authenticator, and who
-- has access turned on but only a phone enrolled after that. (Dropped first
-- because an older version returned fewer columns.)
drop function if exists public.list_members_setup();
create function public.list_members_setup()
returns table (user_id uuid, has_authenticator boolean, needs_approval boolean)
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  return query
    select m.user_id, private.has_authenticator(m.user_id),
           m.active and private.has_authenticator(m.user_id) and not exists (
             select 1 from auth.mfa_factors f
             where f.user_id = m.user_id and f.factor_type::text = 'totp' and f.status::text = 'verified'
               and f.created_at <= m.approved_at)
    from public.members m order by m.user_id;
end $$;

-- ------------------------------------------------------ RPC: coach links ----

-- Called by the site when a link is opened (POST; a GET request is read-only).
-- Null when the link does not work.
create or replace function public.open_coach_link()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  opened jsonb;
begin
  update private.coach_links l
    set last_opened_at = clock_timestamp(), open_count = l.open_count + 1
    where l.id = (select private.link_id())
    returning jsonb_build_object('id', l.id, 'display_name', l.display_name, 'role', l.role) into opened;
  return opened;
end $$;

-- Names for "updated by". No rows unless the caller is a member or has a link.
create or replace function public.people_names()
returns table (id uuid, display_name text)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if private.has_role(array['owner', 'editor', 'viewer']) or private.link_id() is not null then
    return query
      select m.user_id, m.display_name from public.members m
      union all
      select l.id, l.display_name from private.coach_links l;
  end if;
end $$;

-- 244 random bits as 64 hex characters.
create or replace function private.new_token()
returns text
language sql volatile set search_path = ''
as $$
  select replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
$$;

create or replace function private.check_link_fields(link_name text, link_role text)
returns void
language plpgsql immutable set search_path = ''
as $$
begin
  if link_name is null or char_length(btrim(link_name)) not between 1 and 60 then
    raise exception 'The name must be 1 to 60 characters.' using errcode = '22023';
  end if;
  if link_role is null or link_role not in ('editor', 'viewer') then
    raise exception 'The role must be editor or viewer.' using errcode = '22023';
  end if;
end $$;

-- The token is returned here once and cannot be shown again.
create or replace function public.create_coach_link(link_name text, link_role text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  token  text := private.new_token();
  new_id uuid;
begin
  perform private.require_owner();
  perform private.check_link_fields(link_name, link_role);
  insert into private.coach_links (display_name, role, token_hash)
    values (btrim(link_name), link_role, sha256(convert_to(token, 'UTF8')))
    returning id into new_id;
  return jsonb_build_object('id', new_id, 'token', token);
end $$;

-- A new token for the same person; the old link stops working at once. A link
-- which is switched off stays off.
create or replace function public.replace_coach_link(link_id uuid)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  token text := private.new_token();
begin
  perform private.require_owner();
  update private.coach_links l set token_hash = sha256(convert_to(token, 'UTF8'))
    where l.id = replace_coach_link.link_id;
  if not found then
    raise exception 'This link is not in the list.' using errcode = '22023';
  end if;
  return token;
end $$;

create or replace function public.set_coach_link(link_id uuid, link_name text, link_role text, link_active boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  perform private.check_link_fields(link_name, link_role);
  if link_active is null then
    raise exception 'Active must be true or false.' using errcode = '22023';
  end if;
  update private.coach_links l
    set display_name = btrim(link_name), role = link_role, active = link_active
    where l.id = set_coach_link.link_id;
  if not found then
    raise exception 'This link is not in the list.' using errcode = '22023';
  end if;
end $$;

create or replace function public.list_coach_links()
returns table (id uuid, display_name text, role text, active boolean,
               created_at timestamptz, last_opened_at timestamptz, open_count int)
language plpgsql stable security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  return query
    select l.id, l.display_name, l.role, l.active, l.created_at, l.last_opened_at, l.open_count
    from private.coach_links l order by l.created_at, l.id;
end $$;

-- Takes back what a switched-off link did since a moment: players it added are
-- removed, players it edited get their values from before its first edit since
-- then. Left alone and counted as skipped: players changed by someone else
-- after the link's last change, players deleted since, and players whose old
-- name now belongs to another player.
create or replace function public.undo_link_changes(link_id uuid, since timestamptz)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  link_on    boolean;
  t          record;
  old_row    public.players%rowtype;
  todo       uuid[] := '{}';
  clashed    uuid[];
  n_restored int := 0;
  n_removed  int := 0;
  n_skipped  int := 0;
begin
  perform private.require_owner();
  if since is null then
    raise exception 'Choose the date and time to go back to.' using errcode = '22023';
  end if;

  -- Wait for running changes and hold back new ones (not readers).
  lock table public.players in share row exclusive mode;
  select l.active into link_on from private.coach_links l
    where l.id = undo_link_changes.link_id for update;
  if not found then
    raise exception 'This link is not in the list.' using errcode = '22023';
  end if;
  if link_on then
    raise exception 'Turn the link off first.' using errcode = '22023';
  end if;

  -- 1. Remove what it added. This may free names needed in step 2.
  for t in
    select a.player_id,
           bool_or(a.action = 'insert') as added,
           max((a.after ->> 'version')::int) as last_version
    from public.audit_log a
    where a.actor = undo_link_changes.link_id and a.action in ('insert', 'update') and a.at >= since
    group by a.player_id
  loop
    -- The version still being the link's own last one = nobody changed it since.
    if not exists (select 1 from public.players p where p.id = t.player_id and p.version = t.last_version) then
      n_skipped := n_skipped + 1;
    elsif t.added then
      delete from public.players p where p.id = t.player_id;
      n_removed := n_removed + 1;
    else
      todo := todo || t.player_id;
    end if;
  end loop;

  -- 2. Restore what it edited. A name can be free only after another player got
  -- its own name back, so repeat as long as that helps.
  loop
    clashed := '{}';
    for t in
      select distinct on (a.player_id) a.player_id, a.before
      from public.audit_log a
      where a.actor = undo_link_changes.link_id and a.action = 'update' and a.at >= since
        and a.player_id = any (todo)
      order by a.player_id, a.id
    loop
      old_row := jsonb_populate_record(null::public.players, t.before);
      begin
        update public.players p
          set name = old_row.name, country = old_row.country, utr = old_row.utr,
              class_year = old_row.class_year, class_note = old_row.class_note,
              committed = old_row.committed, college = old_row.college,
              instagram = old_row.instagram, status = old_row.status, notes = old_row.notes,
              age_group = old_row.age_group
          where p.id = t.player_id;
        n_restored := n_restored + 1;
      exception when unique_violation then
        clashed := clashed || t.player_id;
      end;
    end loop;
    exit when cardinality(clashed) = 0 or cardinality(clashed) = cardinality(todo);
    todo := clashed;
  end loop;

  return jsonb_build_object('restored', n_restored, 'removed', n_removed,
                            'skipped', n_skipped + cardinality(clashed));
end $$;

-- --------------------------------------------------------------- policies ----
-- Drop every policy on these tables first, so none added by hand survives.

do $$
declare
  p record;
begin
  for p in select schemaname, tablename, policyname from pg_catalog.pg_policies
           where (schemaname = 'public' and tablename in ('players', 'members', 'audit_log'))
              or (schemaname = 'private' and tablename in ('coach_links', 'link_changes')) loop
    execute format('drop policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
  end loop;
end $$;

-- "(select ...)" makes Postgres run the check once per request, not per row.
create policy players_select on public.players for select to authenticated
  using ((select private.has_role(array['owner', 'editor', 'viewer'])));
create policy players_insert on public.players for insert to authenticated
  with check ((select private.has_role(array['owner', 'editor'])));
create policy players_update on public.players for update to authenticated
  using ((select private.has_role(array['owner', 'editor'])))
  with check ((select private.has_role(array['owner', 'editor'])));
create policy players_delete on public.players for delete to authenticated
  using ((select private.has_role(array['owner'])));

-- Coach links: requests without a login (role anon) which carry a valid link.
create policy players_link_select on public.players for select to anon
  using ((select private.link_role()) in ('editor', 'viewer'));
create policy players_link_insert on public.players for insert to anon
  with check ((select private.link_role()) = 'editor');
create policy players_link_update on public.players for update to anon
  using ((select private.link_role()) = 'editor')
  with check ((select private.link_role()) = 'editor');

create policy members_select on public.members for select to authenticated
  using ((select private.has_role(array['owner', 'editor', 'viewer'])));

create policy audit_log_select on public.audit_log for select to authenticated
  using ((select private.has_role(array['owner'])));

-- ----------------------------------------------------------------- grants ----
-- Supabase grants everything in `public` to its API roles by default. Take it
-- all back, then give the minimum. service_role (the secret key) ignores row
-- level security and is not used by this site, so it gets nothing either.

revoke all on table public.players, public.members, public.audit_log
  from public, anon, authenticated, service_role;
revoke all on table private.coach_links, private.link_changes from public, anon, authenticated, service_role;
revoke all on sequence public.audit_log_id_seq
  from public, anon, authenticated, service_role;

-- `anon` gets these rights for the coach links. Without a valid link the
-- policies leave it with zero rows, and inserts are refused before any check
-- that could reveal whether a player exists.
grant select on public.players to anon, authenticated;
grant delete on public.players to authenticated;
grant insert (name, country, utr, class_year, class_note, committed, college, instagram, status, notes, age_group)
  on public.players to anon, authenticated;
grant update (name, country, utr, class_year, class_note, committed, college, instagram, status, notes, age_group)
  on public.players to anon, authenticated;
grant select on public.members, public.audit_log to authenticated;

revoke all on schema private from public, anon, authenticated, service_role;
revoke all on all functions in schema private from public, anon, authenticated, service_role;
grant usage on schema private to anon, authenticated;   -- each only for the one function below
grant execute on function private.has_role(text[]) to authenticated;   -- used by the policies
grant execute on function private.link_role() to anon;                 -- used by the policies

revoke all on function
  public.import_players(jsonb),
  public.add_member(text, text, text),
  public.set_member(uuid, text, boolean),
  public.list_members_setup(),
  public.create_coach_link(text, text),
  public.replace_coach_link(uuid),
  public.set_coach_link(uuid, text, text, boolean),
  public.list_coach_links(),
  public.undo_link_changes(uuid, timestamptz),
  public.people_names(),
  public.open_coach_link()
  from public, anon, authenticated, service_role;
grant execute on function
  public.import_players(jsonb),
  public.add_member(text, text, text),
  public.set_member(uuid, text, boolean),
  public.list_members_setup(),
  public.create_coach_link(text, text),
  public.replace_coach_link(uuid),
  public.set_coach_link(uuid, text, text, boolean),
  public.list_coach_links(),
  public.undo_link_changes(uuid, timestamptz),
  public.people_names()
  to authenticated;

grant execute on function public.people_names(), public.open_coach_link() to anon;

-- Things created later by this same role start closed as well. (The PUBLIC
-- right to run functions is a built-in default, which can only be removed for
-- all schemas, hence no "in schema" on that line.)
alter default privileges in schema public revoke all on tables    from anon, authenticated;
alter default privileges in schema public revoke all on sequences from anon, authenticated;
alter default privileges in schema public revoke all on functions from anon, authenticated;
alter default privileges revoke execute on functions from public;

notify pgrst, 'reload schema';

-- ------------------------------------------------------------ First owner ----
-- Run this ONCE, by itself, after you have signed in on the site and set up
-- your authenticator there. Put in your email and name, without the leading
-- dashes. It must return one row; no row means that no account has that email
-- or that its authenticator is not set up yet.
-- Do not save your real email in this file: the repository is public.
--
-- insert into public.members (user_id, display_name, role, active, approved_at)
-- select u.id, 'Your name', 'owner', true, now() from auth.users u
-- where lower(u.email) = lower('you@example.com')
--   and exists (select 1 from auth.mfa_factors f
--               where f.user_id = u.id and f.factor_type = 'totp' and f.status = 'verified')
-- on conflict (user_id) do update set role = 'owner', active = true, approved_at = now()
-- returning display_name, role, active;

-- ------------------------------------------- Only owner, with a new phone ----
-- Another owner approves a new phone in People. If you are the only owner, set
-- up the authenticator on the site with the new phone first, then run this by
-- itself. It must return one row. Run it only if YOU enrolled the new phone.
--
-- update public.members m set approved_at = now()
-- from auth.users u
-- where u.id = m.user_id and lower(u.email) = lower('you@example.com')
--   and m.role = 'owner' and m.active
--   and exists (select 1 from auth.mfa_factors f
--               where f.user_id = u.id and f.factor_type = 'totp' and f.status = 'verified')
-- returning m.display_name, m.role, m.approved_at;
