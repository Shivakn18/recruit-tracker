-- Recruit Tracker: database schema for a hosted Supabase project.
--
-- How to use: paste this whole file into the Supabase SQL editor and run it.
-- It is safe to run again: tables and data are kept, and every function,
-- trigger, policy and grant is put back to exactly what this file says.
-- After the FIRST run, follow the "First owner" note at the very end.
--
-- Who may do what (always: active member AND authenticator code entered AND
-- the login session still exists):
--   viewer  read players, members, tournaments and scout results
--   editor  + add and edit players, ask for a tournament to be scouted
--   owner   + delete players, import, manage members, read the audit log
-- Coaches use a personal private link instead of a login: a "view only" link
-- reads players, tournaments and scout results, a "can edit" link also adds and
-- edits players and asks for scouts, nothing more.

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
              check (status in ('Not texted', 'Texted', 'Requested', 'Already in contact', 'Wrong', 'Wrong Instagram')),
  notes       text not null default '' check (char_length(notes) <= 2000),
  version     int not null default 1,                 -- set by trigger
  created_at  timestamptz not null default now(),     -- set by trigger
  updated_at  timestamptz not null default now(),     -- set by trigger
  updated_by  uuid                                    -- set by trigger
);

-- The two tabs of the spreadsheet view. Empty = not sorted into one yet.
alter table public.players add column if not exists
  age_group   text constraint players_age_group_check check (age_group in ('U18', '19-21'));

-- What people corrected by hand: {"field": the value before the correction}.
-- An import leaves these fields alone. Set by trigger, see private.corrections.
-- Null only until the block "Corrections made earlier" below has run once.
alter table public.players add column if not exists kept jsonb;

create unique index if not exists players_name_country_key
  on public.players (name_key, (coalesce(country, '')));
create index if not exists players_updated_at_idx
  on public.players (updated_at);                     -- live-update polling

-- The list of statuses, also for a table made before one was added.
alter table public.players drop constraint if exists players_status_check;
alter table public.players add constraint players_status_check
  check (status in ('Not texted', 'Texted', 'Requested', 'Already in contact', 'Wrong', 'Wrong Instagram'));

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

-- Tournaments from the public USTA and ITF calendars, and how far scouting is.
create table if not exists public.tournaments (
  id            uuid primary key default gen_random_uuid(),
  source        text not null check (source in ('USTA', 'ITF')),
  source_id     text not null check (char_length(source_id) between 1 and 100),
  name          text not null check (char_length(name) between 1 and 200),
  level         text not null check (char_length(level) between 1 and 40),
  starts        date not null,
  ends          date not null check (ends >= starts),
  city          text check (char_length(city) <= 120),
  region        text check (char_length(region) <= 60),      -- US state, or country name
  country       text not null check (country ~ '^[A-Z]{3}$'),
  surface       text check (char_length(surface) <= 40),
  -- Shown as a link, so only addresses of the two calendars.
  url           text not null check (char_length(url) <= 500 and url ~ '^https://(playtennis\.usta\.com|www\.world\.tennis)/[!-~]+$'),
  draws         text[] not null default '{}' check (draws <@ array['18s', '16s']),  -- girls' draws to scout
  scout         text check (scout in ('requested', 'done', 'no list')),
  requested_at  timestamptz,
  requested_by  uuid,
  scouted_at    timestamptz,
  scouted_count int not null default 0,
  checked_at    timestamptz not null default clock_timestamp(),   -- last seen in the calendar
  updated_at    timestamptz not null default clock_timestamp(),
  unique (source, source_id)
);

-- A person looked through what the scout found. New results take this away.
alter table public.tournaments add column if not exists verified_at timestamptz;
alter table public.tournaments add column if not exists verified_by uuid;

-- The one key of the weekly update on the owner's computer. It can refresh the
-- tournament lists, which are public anyway, and nothing else.
create table if not exists private.update_key (
  only_one   boolean primary key default true check (only_one),
  token_hash bytea not null,
  created_at timestamptz not null default now()
);

-- The one key of the script that emails the owner about Scout requests. It can
-- see which tournaments were asked for, and nothing else.
create table if not exists private.alert_key (
  only_one   boolean primary key default true check (only_one),
  token_hash bytea not null,
  created_at timestamptz not null default now()
);

-- The nightly UTR update on the owner's computer. Its key sees the name, country
-- and UTR of that night's players only, and can change nothing but their UTR.
create table if not exists private.utr_key (
  only_one   boolean primary key default true check (only_one),
  token_hash bytea not null,
  created_at timestamptz not null default now()
);

-- The player list for the lookups on the owner's computer, so that nobody has to
-- export a file. Its key reads name, country and UTR, and can change nothing.
create table if not exists private.list_key (
  only_one   boolean primary key default true check (only_one),
  token_hash bytea not null,
  created_at timestamptz not null default now()
);

-- Uploads from the lookups on the owner's computer, and what each changed.
create table if not exists private.upload_key (
  only_one   boolean primary key default true check (only_one),
  token_hash bytea not null,
  created_at timestamptz not null default now()
);
create table if not exists private.uploads (
  id        bigint generated always as identity primary key,
  at        timestamptz not null default now(),
  inserted  int not null,
  updated   int not null,
  changes   jsonb not null,
  undone_at timestamptz
);

create table if not exists private.utr_checks (
  player_id  uuid primary key references public.players (id) on delete cascade,
  issued_at  timestamptz not null,       -- handed to the nightly update
  checked_at timestamptz,                -- its answer came back
  had        numeric(4,2),               -- the UTR before that answer
  found      numeric(4,2),
  result     text check (result in ('updated', 'same', 'big change', 'not matched'))
);
-- When an import or a scout last brought this player's UTR.
alter table private.utr_checks add column if not exists fresh_at timestamptz;

-- What a scout found, as it was that day. A deleted player leaves here as well.
create table if not exists public.scouted_players (
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  draw          text not null check (draw in ('18s', '16s')),
  position      int not null,
  player_id     uuid not null references public.players (id) on delete cascade,
  name          text not null,
  country       text,
  home          text check (char_length(home) <= 120),
  utr           numeric(4,2),
  class_year    int,
  class_note    text,
  committed     boolean not null,
  college       text,
  instagram     text,
  outcome       text not null check (outcome in ('new', 'updated', 'same')),
  changes       jsonb not null default '{}',                 -- {"utr": [before, after], ...}
  primary key (tournament_id, draw, position)
);
-- What the scout found but did not use, because somebody had corrected it.
alter table public.scouted_players add column if not exists not_used jsonb not null default '{}';
create index if not exists scouted_players_player_idx on public.scouted_players (player_id);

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
do $$
declare
  c record;
begin
  for c in select attname from pg_catalog.pg_attribute
           where attrelid = 'public.scouted_players'::regclass and attnum > 0 and not attisdropped loop
    execute format('alter table public.scouted_players alter column %I set statistics 0', c.attname);
  end loop;
end $$;

-- ------------------------------------------------ row level security: on ----
-- FORCE also applies the policies to the table owner. The SECURITY DEFINER
-- functions below run as that owner, so FORCE is only possible when the owner
-- has BYPASSRLS (Supabase's `postgres` has). Without it, plain ENABLE is used;
-- that covers every API role either way, because none of them owns a table.

alter table public.players   enable row level security;
alter table public.members   enable row level security;
alter table public.audit_log enable row level security;
alter table public.tournaments enable row level security;
alter table public.scouted_players enable row level security;
alter table private.update_key enable row level security;
alter table private.alert_key enable row level security;
alter table private.utr_key enable row level security;
alter table private.list_key enable row level security;
alter table private.upload_key enable row level security;
alter table private.uploads enable row level security;
alter table private.utr_checks enable row level security;
alter table private.coach_links enable row level security;   -- and no policy at all
alter table private.link_changes enable row level security;  -- the same

do $$
declare
  t text;
  can_force boolean := (select rolsuper or rolbypassrls from pg_catalog.pg_roles where rolname = current_user);
begin
  foreach t in array array['public.players', 'public.members', 'public.audit_log', 'public.tournaments', 'public.scouted_players', 'private.update_key', 'private.alert_key', 'private.utr_key', 'private.utr_checks', 'private.list_key', 'private.upload_key', 'private.uploads', 'private.coach_links', 'private.link_changes'] loop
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

-- The corrections of a player after somebody changed the row "was" into "now_is".
-- Not the UTR: it changes all the time, so the newest one always counts. Going
-- back to the value from before the correction takes the correction away.
create or replace function private.corrections(kept jsonb, was jsonb, now_is jsonb)
returns jsonb
language plpgsql immutable set search_path = ''
as $$
declare
  f        text;
  v_before jsonb;
  v_after  jsonb;
begin
  foreach f in array array['class_year', 'class_note', 'committed', 'college', 'instagram', 'age_group'] loop
    v_before := coalesce(nullif(was -> f, '""'), case when f = 'committed' then 'false' else 'null' end::jsonb);
    v_after  := coalesce(nullif(now_is -> f, '""'), 'null');
    if v_before <> v_after then
      v_before := coalesce(kept -> f, v_before);
      kept := kept - f;
      if v_before <> v_after then
        kept := kept || jsonb_build_object(f, v_before);
      end if;
    end if;
  end loop;
  return kept;
end $$;

create or replace function private.players_before_write()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  -- A person, and not one of the import functions, which say so themselves.
  by_hand boolean := private.actor() is not null
                     and coalesce(current_setting('recruit_tracker.import', true), '') <> 'on';
begin
  new.name_key   := private.name_key(new.name);
  new.updated_by := private.actor();
  -- clock_timestamp, not now(): rows late in a long import must not carry the
  -- transaction's start time, or a polling browser could miss them.
  new.updated_at := clock_timestamp();
  if tg_op = 'INSERT' then
    new.version    := 1;
    new.created_at := new.updated_at;
    new.kept       := case when by_hand then private.corrections('{}', '{}', to_jsonb(new)) else '{}' end;
  else
    new.id         := old.id;
    new.version    := old.version + 1;
    new.created_at := old.created_at;
    new.kept       := coalesce(old.kept, '{}');
    if by_hand then
      new.kept     := private.corrections(new.kept, to_jsonb(old), to_jsonb(new));
    end if;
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

-- Corrections made earlier: once, when the column is new, work them out from the
-- history. An import wrote all its rows in one transaction, a person one row at
-- a time; that tells them apart. The triggers are off meanwhile, so this does
-- not count as a change of the players.
do $$
declare
  a      record;
  so_far jsonb := '{}';
  id_now uuid;
begin
  if (select attnotnull from pg_catalog.pg_attribute
      where attrelid = 'public.players'::regclass and attname = 'kept') then
    return;
  end if;
  lock table public.players in access exclusive mode;
  alter table public.players disable trigger user;
  update public.players set kept = '{}' where kept is null;
  for a in
    select l.player_id, l.before, l.after, l.actor is not null and count(*) over (partition by l.xmin::text) = 1 as by_hand
    from public.audit_log l
    where l.action in ('insert', 'update') and l.player_id is not null
    order by l.player_id, l.id
  loop
    if a.player_id is distinct from id_now then
      update public.players p set kept = so_far where p.id = id_now and so_far <> '{}';
      id_now := a.player_id;
      so_far := '{}';
    end if;
    if a.by_hand then
      so_far := private.corrections(so_far, coalesce(a.before, '{}'), a.after);
    else   -- what an import changed is no longer the corrected value
      select coalesce(jsonb_object_agg(k.key, k.value), '{}') into so_far
        from jsonb_each(so_far) as k where a.before -> k.key is not distinct from a.after -> k.key;
    end if;
  end loop;
  update public.players p set kept = so_far where p.id = id_now and so_far <> '{}';
  alter table public.players enable trigger user;
  alter table public.players alter column kept set default '{}', alter column kept set not null;
end $$;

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
-- An import or a scout just brought this UTR: the nightly update takes the
-- player last. 'epoch' so that tonight's batch is still handed out.
create or replace function private.utr_fresh(player uuid)
returns void language sql security definer set search_path = ''
as $$
  insert into private.utr_checks as c (player_id, issued_at, fresh_at)
  values (player, 'epoch', clock_timestamp())
  on conflict (player_id) do update set fresh_at = excluded.fresh_at;
$$;

create or replace function private.import_rows(rows jsonb)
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
  if rows is null or jsonb_typeof(rows) <> 'array' then
    raise exception 'The import must be a list of rows.' using errcode = '22023';
  end if;
  if jsonb_array_length(rows) > 2000 then
    raise exception 'An import can have at most 2,000 rows.' using errcode = '22023';
  end if;

  perform set_config('recruit_tracker.import', 'on', true);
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
    if v_status not in ('Not texted', 'Texted', 'Requested', 'Already in contact', 'Wrong', 'Wrong Instagram') then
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
        (v_name, v_country, v_utr, v_class_year, v_class_note, v_committed, v_college, v_instagram, v_status, v_notes, v_age_group)
      returning * into cur;
      if v_utr is not null then perform private.utr_fresh(cur.id); end if;
      n_inserted := n_inserted + 1;
      continue;
    end if;

    -- Existing player: refresh utr, fill gaps, never touch status or notes, nor
    -- anything corrected by hand (also when it was emptied).
    want := cur;
    want.utr        := coalesce(v_utr, cur.utr);
    if not cur.kept ? 'class_year' then want.class_year := coalesce(cur.class_year, v_class_year); end if;
    if coalesce(btrim(cur.class_note), '') = '' and not cur.kept ? 'class_note' then
      want.class_note := coalesce(v_class_note, cur.class_note);
    end if;
    if not cur.kept ? 'committed' then want.committed := cur.committed or v_committed; end if;
    if coalesce(btrim(cur.college), '') = '' and not cur.kept ? 'college' then
      want.college := coalesce(v_college, cur.college);
    end if;
    if not cur.kept ? 'instagram' then want.instagram := coalesce(cur.instagram, v_instagram); end if;
    if not cur.kept ? 'age_group' then want.age_group := coalesce(cur.age_group, v_age_group); end if;
    if v_utr is not null then perform private.utr_fresh(cur.id); end if;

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

  perform set_config('recruit_tracker.import', '', true);
  return jsonb_build_object('inserted', n_inserted, 'updated', n_updated, 'unchanged', n_unchanged);
end $$;

create or replace function public.import_players(rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  return private.import_rows(rows);
end $$;

-- ------------------------------------------- uploads from the lookups ----
create or replace function public.set_upload_key(wanted boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  perform private.require_owner();
  delete from private.upload_key where only_one;
  if wanted then
    token := private.new_token();
    insert into private.upload_key (token_hash) values (sha256(convert_to(token, 'UTF8')));
  end if;
  return token;
end $$;

create or replace function private.require_upload_key()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-upload-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.upload_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This key does not work.' using errcode = '42501';
  end if;
end $$;

-- Name without accents, case, spaces or punctuation: to spot "the same girl?".
create or replace function private.loose_name(value text)
returns text language sql immutable set search_path = ''
as $$ select regexp_replace(private.name_key(value), '[^[:alnum:]]', '', 'g') $$;

-- The import of the website, for a finished lookup. Everything or nothing:
-- `expect` is {"new": n, "updated": m}, as the computer worked it out.
create or replace function public.upload_batch(rows jsonb, expect jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  doubt  int;
  mark   bigint;
  got    jsonb;
  done   jsonb;
  number bigint;
begin
  perform private.require_upload_key();
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) not between 1 and 500 then
    raise exception 'An upload has 1 to 500 players.' using errcode = '22023';
  end if;
  if exists (select 1 from jsonb_array_elements(rows) e(v) where jsonb_typeof(v) <> 'object'
             or coalesce(v ->> 'notes', '') <> '' or lower(coalesce(v ->> 'status', '')) not in ('', 'not texted')) then
    raise exception 'An upload cannot set a status or notes.' using errcode = '22023';
  end if;
  lock table public.players in share row exclusive mode;
  if exists (select 1 from jsonb_array_elements(rows) e(v)
             group by private.loose_name(v ->> 'name'), coalesce(v ->> 'country', '') having count(*) > 1) then
    raise exception 'Nothing uploaded: the same player is in the file twice.' using errcode = '22023';
  end if;
  -- A row that would add somebody whose name is already there.
  select count(*) into doubt from jsonb_array_elements(rows) e(v)
  where coalesce(v ->> 'separate', '') <> 'true'   -- the owner said: a different person
    and not exists (select 1 from public.players p where p.name_key = private.name_key(v ->> 'name')
                    and coalesce(p.country, '') = coalesce(v ->> 'country', ''))
    and exists (select 1 from public.players p where private.loose_name(p.name) = private.loose_name(v ->> 'name'));
  if doubt > 0 then
    raise exception 'Nothing uploaded: % already on the website under another country or spelling.', doubt using errcode = '22023';
  end if;

  select coalesce(max(a.id), 0) into mark from public.audit_log a;
  got := private.import_rows((select jsonb_agg(e.v - 'separate' order by e.n) from jsonb_array_elements(rows) with ordinality e(v, n)));
  if (got ->> 'inserted')::int = 0 and (got ->> 'updated')::int = 0 then
    return got || jsonb_build_object('upload', null, 'players', (select count(*) from public.players));
  end if;
  if (got ->> 'inserted') is distinct from (expect ->> 'new') or (got ->> 'updated') is distinct from (expect ->> 'updated') then
    raise exception 'Nothing uploaded: the website would add % and update %, but % and % were expected.',
      got ->> 'inserted', got ->> 'updated', coalesce(expect ->> 'new', '?'), coalesce(expect ->> 'updated', '?') using errcode = '22023';
  end if;
  select jsonb_agg(jsonb_build_object('player', a.player_id, 'action', a.action, 'before', a.before, 'after', a.after) order by a.id)
    into done from public.audit_log a where a.id > mark and a.actor is null and a.action in ('insert', 'update');
  insert into private.uploads (inserted, updated, changes)
    values ((got ->> 'inserted')::int, (got ->> 'updated')::int, done) returning id into number;
  return got || jsonb_build_object('upload', number, 'players', (select count(*) from public.players));
end $$;

-- Takes one upload back, for 7 days: only players nobody has touched since.
create or replace function public.undo_upload(upload bigint)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  u         private.uploads%rowtype;
  item      jsonb;
  was       jsonb;
  who       uuid;
  n_removed int := 0;
  n_put     int := 0;
  n_left    int := 0;
begin
  perform private.require_upload_key();
  lock table public.players in share row exclusive mode;
  select * into u from private.uploads x where x.id = undo_upload.upload and x.undone_at is null
    and x.at > now() - interval '7 days' for update;
  if not found then
    raise exception 'There is no such upload to undo.' using errcode = '22023';
  end if;
  perform set_config('recruit_tracker.import', 'on', true);
  for item in select value from jsonb_array_elements(u.changes) loop
    who := (item ->> 'player')::uuid;
    was := item -> 'before';
    perform 1 from public.players p where p.id = who and p.version = (item -> 'after' ->> 'version')::int;
    if not found then
      n_left := n_left + 1;
    elsif item ->> 'action' = 'insert' then
      delete from public.players p where p.id = who;
      n_removed := n_removed + 1;
    else
      update public.players p set utr = (was ->> 'utr')::numeric, class_year = (was ->> 'class_year')::int,
        class_note = was ->> 'class_note', committed = (was ->> 'committed')::boolean, college = was ->> 'college',
        instagram = was ->> 'instagram', age_group = was ->> 'age_group'
      where p.id = who;
      n_put := n_put + 1;
    end if;
  end loop;
  perform set_config('recruit_tracker.import', '', true);
  update private.uploads x set undone_at = now() where x.id = u.id;
  return jsonb_build_object('removed', n_removed, 'put_back', n_put, 'left_alone', n_left,
                            'players', (select count(*) from public.players));
end $$;

-- ------------------------------------------------------ RPC: tournaments ----

-- Adds new tournaments and refreshes known ones; what was scouted stays. The
-- file holds the whole calendar of its sources, so an upcoming tournament that
-- is missing from it was called off: it is removed, unless scouting has begun.
create or replace function private.save_tournaments(rows jsonb)
returns jsonb
language plpgsql set search_path = ''
as $$
declare
  n_inserted int;
  n_updated  int;
  n_removed  int;
begin
  if rows is null or jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) not between 1 and 2000 then
    raise exception 'The import must be a list of 1 to 2,000 tournaments.' using errcode = '22023';
  end if;

  with saved as (
    insert into public.tournaments as t (source, source_id, name, level, starts, ends, city, region, country, surface, url, draws)
    select r.source, r.source_id, r.name, r.level, r.starts, r.ends, r.city, r.region, r.country, r.surface, r.url, coalesce(r.draws, '{}')
    from jsonb_to_recordset(rows) as r (source text, source_id text, name text, level text, starts date, ends date,
                                        city text, region text, country text, surface text, url text, draws text[])
    on conflict (source, source_id) do update
      set name = excluded.name, level = excluded.level, starts = excluded.starts, ends = excluded.ends,
          city = excluded.city, region = excluded.region, country = excluded.country, surface = excluded.surface,
          url = excluded.url, draws = excluded.draws, updated_at = clock_timestamp()
      where (t.name, t.level, t.starts, t.ends, t.city, t.region, t.country, t.surface, t.url, t.draws) is distinct from
            (excluded.name, excluded.level, excluded.starts, excluded.ends, excluded.city, excluded.region,
             excluded.country, excluded.surface, excluded.url, excluded.draws)
    returning xmax = 0 as is_new
  )
  select count(*) filter (where is_new), count(*) filter (where not is_new) into n_inserted, n_updated from saved;

  with listed as (
    select r.source, r.source_id, r.starts
    from jsonb_to_recordset(rows) as r (source text, source_id text, starts date)
  ), spans as (
    select l.source, min(l.starts) as first, max(l.starts) as last from listed l group by l.source
  )
  delete from public.tournaments t using spans s
    where t.source = s.source and t.starts between s.first and s.last and t.starts > current_date
      and t.scout is null and t.scouted_count = 0
      and not exists (select 1 from listed l where l.source = t.source and l.source_id = t.source_id);
  get diagnostics n_removed = row_count;
  update public.tournaments t set checked_at = clock_timestamp()
    from jsonb_to_recordset(rows) as r (source text, source_id text)
    where t.source = r.source and t.source_id = r.source_id;

  return jsonb_build_object('inserted', n_inserted, 'updated', n_updated, 'removed', n_removed,
                            'unchanged', jsonb_array_length(rows) - n_inserted - n_updated);
end $$;

create or replace function public.import_tournaments(rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  return private.save_tournaments(rows);
end $$;

-- The same for the weekly update, which has no login but the update key in the
-- x-update-key header. Nobody looks at a preview there, so a list that would
-- take out many tournaments at once is refused: more likely a broken download.
create or replace function public.refresh_tournaments(rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  token  text;
  before int;
  counts jsonb;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-update-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.update_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This update key does not work.' using errcode = '42501';
  end if;
  select count(*) into before from public.tournaments t where t.starts > current_date;
  counts := private.save_tournaments(rows);
  if (counts ->> 'removed')::int > greatest(10, before / 5) then
    raise exception 'Nothing was changed: this list would take out % of % upcoming tournaments.', counts ->> 'removed', before
      using errcode = '22023';
  end if;
  return counts;
end $$;

-- Makes a new update key (the old one stops working) or, with false, turns the
-- weekly update off. The key is shown once; only its hash is kept.
create or replace function public.set_update_key(wanted boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  perform private.require_owner();
  delete from private.update_key where only_one;
  if wanted then
    token := private.new_token();
    insert into private.update_key (token_hash) values (sha256(convert_to(token, 'UTF8')));
  end if;
  return token;
end $$;

-- The same for the key of the Scout request emails.
create or replace function public.set_alert_key(wanted boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  perform private.require_owner();
  delete from private.alert_key where only_one;
  if wanted then
    token := private.new_token();
    insert into private.alert_key (token_hash) values (sha256(convert_to(token, 'UTF8')));
  end if;
  return token;
end $$;

-- What the email script reads, with its key in the x-alert-key header: the open
-- requests. Not who asked, and nothing about players.
create or replace function public.open_scout_requests()
returns table (name text, starts date, ends date, url text, requested_at timestamptz)
language plpgsql stable security definer set search_path = ''
as $$
declare
  token text;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-alert-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.alert_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This key does not work.' using errcode = '42501';
  end if;
  return query
    select t.name, t.starts, t.ends, t.url, t.requested_at from public.tournaments t
    where t.scout = 'requested' order by t.requested_at, t.name;
end $$;

-- A new key for the nightly UTR update or, with false, none.
create or replace function public.set_list_key(wanted boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  perform private.require_owner();
  delete from private.list_key where only_one;
  if wanted then
    token := private.new_token();
    insert into private.list_key (token_hash) values (sha256(convert_to(token, 'UTF8')));
  end if;
  return token;
end $$;

-- One value, not rows, so the API's row limit cannot cut the list short.
-- `stable`: it cannot write.
create or replace function public.read_player_list()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  token text;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-list-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.list_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This key does not work.' using errcode = '42501';
  end if;
  return (select jsonb_build_object('count', count(*), 'players',
            coalesce(jsonb_agg(jsonb_build_object('name', p.name, 'country', p.country, 'utr', p.utr) order by p.name, p.id), '[]'))
          from public.players p);
end $$;

create or replace function public.set_utr_key(wanted boolean)
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  perform private.require_owner();
  delete from private.utr_key where only_one;
  if wanted then
    token := private.new_token();
    insert into private.utr_key (token_hash) values (sha256(convert_to(token, 'UTF8')));
  end if;
  return token;
end $$;

create or replace function private.require_utr_key()
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  token text;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-utr-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.utr_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This key does not work.' using errcode = '42501';
  end if;
end $$;

-- Tonight's players: a 25th of the list, those checked longest ago first, so
-- everybody comes round within 4 weeks and missed nights are caught up. Asking
-- again within 20 hours gives only what is still unanswered of the same ones.
create or replace function public.utr_batch()
returns table (id uuid, name text, country text, utr numeric)
language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
begin
  perform private.require_utr_key();
  perform pg_advisory_xact_lock(hashtext('recruit_tracker.utr'));
  if not exists (select 1 from private.utr_checks c where c.issued_at > clock_timestamp() - interval '20 hours') then
    insert into private.utr_checks as n (player_id, issued_at)
    select p.id, clock_timestamp()
    from public.players p left join private.utr_checks c on c.player_id = p.id
    where coalesce(greatest(c.checked_at, c.fresh_at), 'epoch') < clock_timestamp() - interval '24 days'
    order by greatest(c.checked_at, c.fresh_at) nulls first, p.id
    limit (select ceil(count(*) / 25.0) from public.players)
    on conflict (player_id) do update set issued_at = excluded.issued_at;
  end if;
  return query
    select p.id, p.name, p.country, p.utr
    from private.utr_checks c join public.players p on p.id = c.player_id
    where c.issued_at > clock_timestamp() - interval '20 hours' and (c.checked_at is null or c.checked_at < c.issued_at)
      and (c.fresh_at is null or c.fresh_at < c.issued_at)
    order by p.id;
end $$;

-- The answers, [{"id": ..., "utr": 9.5}], with "utr": null when the player
-- could not be told apart. Only players handed out tonight, each once. A change
-- of more than 1.00 is not saved but kept for the owner to look at.
create or replace function public.save_utrs(rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  item jsonb;
  who uuid;
  rating numeric;
  p public.players%rowtype;
  outcome text;
  done jsonb := '{"updated": 0, "same": 0, "big change": 0, "not matched": 0}';
begin
  perform private.require_utr_key();
  perform pg_advisory_xact_lock(hashtext('recruit_tracker.utr'));
  if jsonb_typeof(rows) is distinct from 'array' or jsonb_array_length(rows) > 100 then
    raise exception 'Send a list of at most 100 rows.' using errcode = '22023';
  end if;
  perform set_config('recruit_tracker.import', 'on', true);
  for item in select value from jsonb_array_elements(rows) loop
    begin
      who := (item ->> 'id')::uuid;
      rating := round((item ->> 'utr')::numeric, 2);
    exception when others then
      raise exception 'A row is not readable.' using errcode = '22023';
    end;
    if rating is not null and (rating >= 1 and rating <= 16.5) is not true then
      raise exception 'A UTR is out of range.' using errcode = '22023';
    end if;
    perform 1 from private.utr_checks c where c.player_id = who
      and c.issued_at > clock_timestamp() - interval '20 hours' and (c.checked_at is null or c.checked_at < c.issued_at)
      and (c.fresh_at is null or c.fresh_at < c.issued_at);
    continue when not found;
    select * into p from public.players x where x.id = who for update;
    outcome := case
      when rating is null then 'not matched'
      when p.utr is not distinct from rating then 'same'
      when p.utr is not null and abs(p.utr - rating) > 1 then 'big change'
      else 'updated' end;
    if outcome = 'updated' then
      update public.players x set utr = rating where x.id = who;
    end if;
    update private.utr_checks c set checked_at = clock_timestamp(), had = p.utr, found = rating, result = outcome
      where c.player_id = who;
    done := jsonb_set(done, array[outcome], to_jsonb((done ->> outcome)::int + 1));
  end loop;
  perform set_config('recruit_tracker.import', '', true);
  return done;
end $$;

-- For the owner: when it last ran, and who to look at (until the UTR is changed).
create or replace function public.utr_report()
returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  return jsonb_build_object(
    'last_run', (select max(c.checked_at) from private.utr_checks c),
    'look', (select coalesce(jsonb_agg(jsonb_build_object('name', p.name, 'country', p.country, 'utr', p.utr,
                                                          'found', c.found, 'result', c.result) order by p.name), '[]')
             from private.utr_checks c join public.players p on p.id = c.player_id
             where c.result in ('big change', 'not matched') and p.utr is not distinct from c.had
               and (c.fresh_at is null or c.fresh_at < c.checked_at)));
end $$;

-- For the email script: true when the update is on but nothing arrived for 3 days.
create or replace function public.utr_late()
returns boolean
language plpgsql stable security definer set search_path = ''
as $$
declare
  token text;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-alert-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.alert_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This key does not work.' using errcode = '42501';
  end if;
  return exists (select 1 from private.utr_key k
                 where greatest(k.created_at, (select max(c.checked_at) from private.utr_checks c)) < now() - interval '3 days');
end $$;

-- The Scout button (wanted = true) and taking it back (false). Editors, owners
-- and "can edit" links. It only sets a mark; the lookups happen elsewhere.
create or replace function public.request_scout(tournament uuid, wanted boolean)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  t public.tournaments%rowtype;
begin
  if private.has_role(array['owner', 'editor']) is not true and private.link_role() is distinct from 'editor' then
    raise exception 'You are not allowed to ask for a scout.' using errcode = '42501';
  end if;
  select * into t from public.tournaments x where x.id = request_scout.tournament for update;
  if not found then
    raise exception 'This tournament is no longer in the list.' using errcode = '22023';
  end if;
  if wanted and cardinality(t.draws) = 0 then
    raise exception 'This tournament has no girls'' 18s or 16s.' using errcode = '22023';
  end if;
  if wanted and t.scout is distinct from 'requested' then
    update public.tournaments x
      set scout = 'requested', requested_at = clock_timestamp(), requested_by = private.actor(), updated_at = clock_timestamp()
      where x.id = t.id;
  elsif wanted is false and t.scout = 'requested' then
    update public.tournaments x
      set scout = case when t.scouted_count > 0 then 'done' end, requested_at = null, requested_by = null, updated_at = clock_timestamp()
      where x.id = t.id;
  end if;
end $$;

-- "Double-checked by a person" (wanted = true) and taking it back (false), for the
-- same people. seen = scouted_at of the results they looked at: if a new scout
-- came in meanwhile, those are not the ones on their screen.
create or replace function public.verify_scout(tournament uuid, wanted boolean, seen timestamptz)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  t public.tournaments%rowtype;
begin
  if private.has_role(array['owner', 'editor']) is not true and private.link_role() is distinct from 'editor' then
    raise exception 'You are not allowed to mark this as double-checked.' using errcode = '42501';
  end if;
  select * into t from public.tournaments x where x.id = verify_scout.tournament for update;
  if not found then
    raise exception 'This tournament is no longer in the list.' using errcode = '22023';
  end if;
  if t.scouted_count = 0 then
    raise exception 'There are no results to check yet.' using errcode = '22023';
  end if;
  if seen is distinct from t.scouted_at then
    raise exception 'There are new results. Look at them first.' using errcode = '22023';
  end if;
  if wanted and t.verified_at is null then
    update public.tournaments x
      set verified_at = clock_timestamp(), verified_by = private.actor(), updated_at = clock_timestamp()
      where x.id = t.id;
  elsif wanted is false and t.verified_at is not null then
    update public.tournaments x
      set verified_at = null, verified_by = null, updated_at = clock_timestamp()
      where x.id = t.id;
  end if;
end $$;

-- Saves what a scout found and brings the players up to date. Unlike
-- import_players it also replaces the class year, and the college of a
-- committed player. It never touches status or notes, never takes away a
-- committed mark and never changes what somebody corrected by hand; where it
-- found something else, scouted_players.not_used says so. With preview = true everything is worked out and undone again.
-- An empty list means: the entry list is not out yet.
create or replace function private.import_scout_rows(tournament uuid, rows jsonb, preview boolean)
returns jsonb
language plpgsql set search_path = ''
as $$
declare
  t           public.tournaments%rowtype;
  item        jsonb;
  row_no      int := 0;
  place       jsonb := '{"18s": 0, "16s": 0}';
  raw         text;
  v_draw      text;
  v_name      text;
  v_key       text;
  v_country   text;
  v_home      text;
  v_utr       numeric;
  v_year      int;
  v_note      text;
  v_committed boolean;
  v_college   text;
  v_instagram text;
  ids         uuid[];
  cur         public.players%rowtype;
  want        public.players%rowtype;
  v_changes   jsonb;
  v_not_used  jsonb;
  v_outcome   text;
  seen        jsonb := '{}';      -- player id -> what this scout did to her so far
  elsewhere   jsonb := '[]';
  counts      jsonb;
begin
  if rows is null or jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 1000 then
    raise exception 'The scout must be a list of at most 1,000 players.' using errcode = '22023';
  end if;
  perform set_config('recruit_tracker.import', 'on', true);
  lock table public.players in share row exclusive mode;
  select * into t from public.tournaments x where x.id = import_scout_rows.tournament for update;
  if not found then
    raise exception 'This tournament is not in the list.' using errcode = '22023';
  end if;

  begin
    if jsonb_array_length(rows) > 0 then
      -- The same scout again (nobody asked for a new one): keep what it changed the first time.
      if t.scout = 'done' then
        select coalesce(jsonb_object_agg(s.player_id, jsonb_build_object('outcome', s.outcome, 'changes', s.changes)), '{}') into seen
          from public.scouted_players s where s.tournament_id = t.id;
      end if;
      delete from public.scouted_players s where s.tournament_id = t.id;
    end if;

    for item in select e.value from jsonb_array_elements(rows) with ordinality as e(value, n) order by e.n loop
      row_no := row_no + 1;

      -- 1. Validate.
      if jsonb_typeof(item) <> 'object' then
        raise exception 'Row %: not a player record.', row_no using errcode = '22023';
      end if;
      perform 1 from jsonb_object_keys(item) as k
        where k <> all (array['draw', 'name', 'country', 'home', 'utr', 'class_year', 'class_note', 'committed', 'college', 'instagram']);
      if found then
        raise exception 'Row %: unknown column.', row_no using errcode = '22023';
      end if;
      v_draw := item ->> 'draw';
      if v_draw is null or v_draw <> all (t.draws) then
        raise exception 'Row %: this tournament has no such draw.', row_no using errcode = '22023';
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
      v_home := private.import_text(item, 'home', row_no, 120);
      raw := nullif(btrim(item ->> 'utr'), '');
      if raw !~ '^[0-9]{1,2}(\.[0-9]{1,10})?$' or raw::numeric > 16.5 then
        raise exception 'Row %: utr must be a number from 0 to 16.5.', row_no using errcode = '22023';
      end if;
      v_utr := round(raw::numeric, 2);
      raw := nullif(btrim(item ->> 'class_year'), '');
      if raw !~ '^(20[0-9]{2}|2100)$' then
        raise exception 'Row %: class_year must be a year from 2000 to 2100.', row_no using errcode = '22023';
      end if;
      v_year := raw::int;
      v_note := private.import_text(item, 'class_note', row_no, 500);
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

      -- 2. Find her. USTA lists give a home state, not a nationality, so there a
      -- single player with that name counts, if her class year does not differ.
      select * into cur from public.players p
        where p.name_key = v_key and coalesce(p.country, '') = coalesce(v_country, '');
      if not found and (t.source = 'USTA' or v_country is null) then
        select array_agg(p.id) into ids from public.players p where p.name_key = v_key;
        select * into cur from public.players p
          where cardinality(ids) = 1 and p.id = ids[1]
            and (p.class_year is null or v_year is null or p.class_year = v_year or p.kept ? 'class_year');
        if found then elsewhere := elsewhere || to_jsonb(row_no); end if;
      end if;

      -- 3. Add or update her.
      v_changes  := '{}';
      v_not_used := '{}';
      if cur.id is null then
        insert into public.players (name, country, utr, class_year, class_note, committed, college, instagram, age_group)
          values (v_name, v_country, v_utr, v_year, v_note, v_committed, v_college, v_instagram, 'U18')
          returning * into want;
        v_outcome := 'new';
      else
        want := cur;
        want.utr        := coalesce(v_utr, cur.utr);
        if not cur.kept ? 'class_year' then
          want.class_year := coalesce(v_year, cur.class_year);
        elsif v_year is distinct from cur.class_year and v_year is not null then
          v_not_used := v_not_used || jsonb_build_object('class_year', v_year);
        end if;
        if coalesce(btrim(cur.class_note), '') = '' and not cur.kept ? 'class_note' then want.class_note := coalesce(v_note, cur.class_note); end if;
        if not cur.kept ? 'committed' then want.committed := cur.committed or v_committed; end if;
        if v_committed and not want.committed then
          v_not_used := v_not_used || jsonb_build_object('committed', true, 'college', v_college);
        elsif v_committed and not cur.kept ? 'college' then
          want.college := coalesce(v_college, cur.college);
        elsif v_committed and lower(v_college) is distinct from lower(cur.college) and v_college is not null then
          v_not_used := v_not_used || jsonb_build_object('college', v_college);
        end if;
        if not cur.kept ? 'instagram' then want.instagram := coalesce(cur.instagram, v_instagram); end if;
        if not cur.kept ? 'age_group' then want.age_group := coalesce(cur.age_group, 'U18'); end if;
        select coalesce(jsonb_object_agg(f.k, jsonb_build_array(to_jsonb(cur) -> f.k, to_jsonb(want) -> f.k)), '{}') into v_changes
          from unnest(array['utr', 'class_year', 'committed', 'college', 'instagram']) as f(k)
          where to_jsonb(cur) -> f.k is distinct from to_jsonb(want) -> f.k;
        if want is distinct from cur then
          update public.players p
            set utr = want.utr, class_year = want.class_year, class_note = want.class_note, committed = want.committed,
                college = want.college, instagram = want.instagram, age_group = want.age_group
            where p.id = cur.id;
        end if;
        v_outcome := case when v_changes <> '{}' then 'updated' else 'same' end;
      end if;
      if v_utr is not null then perform private.utr_fresh(want.id); end if;
      if seen ? want.id::text then
        -- Before = the value before the first of the changes.
        select coalesce(jsonb_object_agg(k, jsonb_build_array(coalesce(was -> k, v_changes -> k) -> 0, coalesce(v_changes -> k, was -> k) -> 1)), '{}')
          into v_changes
          from (select seen -> want.id::text -> 'changes' as was) as w,
               lateral (select jsonb_object_keys(was || v_changes) as k) as keys
          where not v_not_used ? k;     -- changed by the first scout, corrected since
        v_outcome := case when seen -> want.id::text ->> 'outcome' = 'new' then 'new'
                          when v_changes <> '{}' then 'updated' else 'same' end;
      end if;
      seen  := jsonb_set(seen, array[want.id::text], jsonb_build_object('outcome', v_outcome, 'changes', v_changes, 'listed', true, 'kept', v_not_used <> '{}'));
      place := jsonb_set(place, array[v_draw], to_jsonb((place ->> v_draw)::int + 1));
      insert into public.scouted_players
        (tournament_id, draw, position, player_id, name, country, home, utr, class_year, class_note, committed, college, instagram, outcome, changes, not_used)
      values
        (t.id, v_draw, (place ->> v_draw)::int, want.id, want.name, want.country, v_home, want.utr, want.class_year,
         coalesce(v_note, want.class_note), want.committed, want.college, want.instagram, v_outcome, v_changes, v_not_used);
    end loop;

    select jsonb_build_object('players', count(*), 'inserted', count(*) filter (where s.value ->> 'outcome' = 'new'),
                              'updated', count(*) filter (where s.value ->> 'outcome' = 'updated'),
                              'unchanged', count(*) filter (where s.value ->> 'outcome' = 'same'),
                              'kept', count(*) filter (where (s.value ->> 'kept')::boolean), 'other_country', elsewhere)
      into counts from jsonb_each(seen) as s where s.value ? 'listed';
    update public.tournaments x
      set scouted_count = case when row_no > 0 then (counts ->> 'players')::int else t.scouted_count end,
          scout = case when row_no > 0 or t.scouted_count > 0 then 'done' else 'no list' end,
          verified_at = case when row_no = 0 then t.verified_at end, verified_by = case when row_no = 0 then t.verified_by end,
          scouted_at = clock_timestamp(), updated_at = clock_timestamp()
      where x.id = t.id;
    if preview is not false then
      raise exception 'preview' using errcode = 'RTPRE';
    end if;
  exception when sqlstate 'RTPRE' then
    null;   -- everything in this block is undone
  end;
  perform set_config('recruit_tracker.import', '', true);
  return counts;
end $$;

create or replace function public.import_scout(tournament uuid, rows jsonb, preview boolean)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  perform private.require_owner();
  return private.import_scout_rows(tournament, rows, preview);
end $$;

-- --------------------------------- scouts run by the owner's computer ----
-- What is waiting to be scouted. Read only, with the player list key.
create or replace function public.read_scout_requests()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare
  token text;
begin
  begin
    token := nullif(current_setting('request.headers', true), '')::jsonb ->> 'x-list-key';
  exception when others then
    token := null;
  end;
  if token is null or token !~ '^[0-9a-f]{64}$' or not exists (
      select 1 from private.list_key k where k.token_hash = sha256(convert_to(token, 'UTF8'))) then
    raise exception 'This key does not work.' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'source', t.source, 'source_id', t.source_id,
            'starts', t.starts, 'ends', t.ends, 'url', t.url, 'draws', t.draws) order by t.requested_at, t.name), '[]')
          from public.tournaments t where t.scout = 'requested');
end $$;

-- The results of one of those, with the upload key. Only for a tournament somebody
-- asked for; the same rules as the owner's own import, all or nothing.
create or replace function public.upload_scout(tournament uuid, rows jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  mark   bigint;
  got    jsonb;
  done   jsonb;
  number bigint;
begin
  perform private.require_upload_key();
  lock table public.players in share row exclusive mode;
  perform 1 from public.tournaments x where x.id = upload_scout.tournament and x.scout = 'requested' for update;
  if not found then
    raise exception 'Nothing uploaded: nobody is asking for this tournament.' using errcode = '22023';
  end if;
  select coalesce(max(a.id), 0) into mark from public.audit_log a;
  got := private.import_scout_rows(tournament, rows, false);
  select jsonb_agg(jsonb_build_object('player', a.player_id, 'action', a.action, 'before', a.before, 'after', a.after) order by a.id)
    into done from public.audit_log a where a.id > mark and a.actor is null and a.action in ('insert', 'update');
  if done is not null then
    insert into private.uploads (inserted, updated, changes)
      values ((got ->> 'inserted')::int, (got ->> 'updated')::int, done) returning id into number;
  end if;
  return got || jsonb_build_object('upload', number);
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
           where (schemaname = 'public' and tablename in ('players', 'members', 'audit_log', 'tournaments', 'scouted_players'))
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

-- Everybody who may read players may read the tournaments. Writing: functions only.
create policy tournaments_select on public.tournaments for select to authenticated
  using ((select private.has_role(array['owner', 'editor', 'viewer'])));
create policy tournaments_link_select on public.tournaments for select to anon
  using ((select private.link_role()) in ('editor', 'viewer'));
create policy scouted_players_select on public.scouted_players for select to authenticated
  using ((select private.has_role(array['owner', 'editor', 'viewer'])));
create policy scouted_players_link_select on public.scouted_players for select to anon
  using ((select private.link_role()) in ('editor', 'viewer'));

create policy members_select on public.members for select to authenticated
  using ((select private.has_role(array['owner', 'editor', 'viewer'])));

create policy audit_log_select on public.audit_log for select to authenticated
  using ((select private.has_role(array['owner'])));

-- ----------------------------------------------------------------- grants ----
-- Supabase grants everything in `public` to its API roles by default. Take it
-- all back, then give the minimum. service_role (the secret key) ignores row
-- level security and is not used by this site, so it gets nothing either.

revoke all on table public.players, public.members, public.audit_log, public.tournaments, public.scouted_players
  from public, anon, authenticated, service_role;
revoke all on table private.coach_links, private.link_changes, private.update_key, private.alert_key, private.utr_key, private.utr_checks, private.list_key, private.upload_key, private.uploads from public, anon, authenticated, service_role;
revoke all on sequence public.audit_log_id_seq
  from public, anon, authenticated, service_role;

-- `anon` gets these rights for the coach links. Without a valid link the
-- policies leave it with zero rows, and inserts are refused before any check
-- that could reveal whether a player exists.
grant select on public.players, public.tournaments, public.scouted_players to anon, authenticated;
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
  public.import_tournaments(jsonb),
  public.set_update_key(boolean),
  public.set_alert_key(boolean),
  public.open_scout_requests(),
  public.set_utr_key(boolean),
  public.set_list_key(boolean),
  public.read_player_list(),
  public.set_upload_key(boolean),
  public.upload_batch(jsonb, jsonb),
  public.undo_upload(bigint),
  public.utr_batch(),
  public.save_utrs(jsonb),
  public.utr_report(),
  public.utr_late(),
  public.refresh_tournaments(jsonb),
  public.import_scout(uuid, jsonb, boolean),
  public.read_scout_requests(),
  public.upload_scout(uuid, jsonb),
  public.request_scout(uuid, boolean),
  public.verify_scout(uuid, boolean, timestamptz),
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
  public.import_tournaments(jsonb),
  public.set_update_key(boolean),
  public.set_alert_key(boolean),
  public.set_utr_key(boolean),
  public.set_list_key(boolean),
  public.set_upload_key(boolean),
  public.utr_report(),
  public.import_scout(uuid, jsonb, boolean),
  public.request_scout(uuid, boolean),
  public.verify_scout(uuid, boolean, timestamptz),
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

grant execute on function public.people_names(), public.open_coach_link(), public.request_scout(uuid, boolean),
  public.verify_scout(uuid, boolean, timestamptz),
  public.refresh_tournaments(jsonb), public.open_scout_requests(),
  public.utr_batch(), public.save_utrs(jsonb), public.utr_late(), public.read_player_list(),
  public.upload_batch(jsonb, jsonb), public.undo_upload(bigint),
  public.read_scout_requests(), public.upload_scout(uuid, jsonb) to anon;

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
