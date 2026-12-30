-- ############################################################################
-- ##  NEVER RUN THIS ON THE REAL PROJECT.                                   ##
-- ##  It creates a fake login system, invented people and invented players.  ##
-- ##  Use an empty throwaway Postgres (15 or later) as a superuser.          ##
-- ############################################################################
--
-- Order:  1. SECTION 1 of this file (stand-ins for what Supabase provides)
--         2. schema.sql, twice (the second run proves that re-running is safe)
--         3. SECTION 2 of this file, in the same session
-- The last statement returns the counts, or fails and lists what went wrong.
-- Both sections refuse to run on a database that looks like real Supabase.

-- ============================================================ SECTION 1 ======
-- Stand-ins for Supabase

do $$
begin
  if to_regnamespace('auth') is not null
     or exists (select 1 from pg_roles where rolname in ('supabase_admin', 'anon', 'authenticated')) then
    raise exception 'STOP: this is a real Supabase project, or not an empty database.';
  end if;
end $$;

create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
-- Like Supabase's `postgres`: not a superuser, but exempt from RLS.
create role hosted_postgres nologin nosuperuser createrole bypassrls;

create schema auth;
create table auth.this_is_a_test_database (yes boolean);
-- Column names, types, enum values, RLS without policies, owner and grants as
-- in the migrations of github.com/supabase/auth (columns not used are left out).
create role supabase_auth_admin nologin;
create type auth.aal_level as enum ('aal1', 'aal2', 'aal3');
create type auth.factor_type as enum ('totp', 'webauthn', 'phone', 'recovery_code');
create type auth.factor_status as enum ('unverified', 'verified');
create table auth.users (id uuid primary key, email text);
create table auth.sessions (
  id uuid not null primary key, user_id uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz, updated_at timestamptz, factor_id uuid, aal auth.aal_level, not_after timestamptz);
create table auth.mfa_factors (
  id uuid not null primary key, user_id uuid not null references auth.users (id) on delete cascade,
  friendly_name text, factor_type auth.factor_type not null, status auth.factor_status not null,
  created_at timestamptz not null, updated_at timestamptz not null, secret text);
alter table auth.users       enable row level security;
alter table auth.sessions    enable row level security;
alter table auth.mfa_factors enable row level security;
create function auth.jwt() returns jsonb language sql stable as
  $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
create function auth.uid() returns uuid language sql stable as
  $$ select (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid $$;

grant usage on schema auth to anon, authenticated, service_role, hosted_postgres, supabase_auth_admin;
grant references on auth.users to hosted_postgres;
grant select on auth.users, auth.sessions, auth.mfa_factors to hosted_postgres with grant option;
alter table auth.users       owner to supabase_auth_admin;
alter table auth.sessions    owner to supabase_auth_admin;
alter table auth.mfa_factors owner to supabase_auth_admin;
grant usage on schema public to anon, authenticated, service_role;
grant usage, create on schema public to hosted_postgres;
-- No-op; without it the next line fails in PGlite (WebAssembly Postgres).
update pg_database set datname = datname where datname = current_database();
do $$ begin execute format('grant create on database %I to hosted_postgres', current_database()); end $$;

-- Supabase's open default privileges, which schema.sql has to undo.
alter default privileges for role hosted_postgres in schema public grant all on tables    to anon, authenticated, service_role;
alter default privileges for role hosted_postgres in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges for role hosted_postgres in schema public grant all on functions to anon, authenticated, service_role;

-- schema.sql now runs as the non-superuser.
set role hosted_postgres;

-- ======= END OF SECTION 1: run schema.sql here, twice, then section 2 ========

-- ============================================================ SECTION 2 ======
-- Tests

reset role;

do $$
begin
  if to_regclass('auth.this_is_a_test_database') is null then
    raise exception 'STOP: section 1 did not create this database. Never run this on the real project.';
  end if;
end $$;

create schema test;
grant usage on schema test to public;   -- so that a test can switch back from any role
create table test.results (n int generated always as identity, label text, ok boolean, detail text);
create table test.people (who text primary key, id uuid not null);
insert into test.people values
  ('owner',    '00000000-0000-4000-8000-000000000001'),
  ('editor',   '00000000-0000-4000-8000-000000000002'),
  ('viewer',   '00000000-0000-4000-8000-000000000003'),
  ('former',   '00000000-0000-4000-8000-000000000004'),   -- deactivated editor
  ('stranger', '00000000-0000-4000-8000-000000000005'),   -- signed in, not a member
  ('newcomer', '00000000-0000-4000-8000-000000000006');
insert into auth.users select id, who || '@example.com' from test.people;

-- Three sessions each; the first digit of the id: 1 = aal2, 2 = aal1, 3 = no level.
insert into auth.sessions (id, user_id, aal)
select overlay(id::text placing l.n from 1 for 1)::uuid, id, l.aal::auth.aal_level
from test.people, (values ('1', 'aal2'), ('2', 'aal1'), ('3', null)) as l(n, aal);
-- Let the clock move on: in PGlite it is too coarse to tell two statements apart.
create function test.tick() returns void language plpgsql as $$
declare t timestamptz := clock_timestamp();
begin
  while clock_timestamp() < t + interval '5 milliseconds' loop null; end loop;
end $$;
create function test.factor(person text, kind auth.factor_type, state auth.factor_status) returns void language sql as
  $$ select test.tick(); insert into auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
     select gen_random_uuid(), id, kind, state, clock_timestamp(), clock_timestamp() from test.people where who = person; select test.tick(); $$;

-- Act as someone: 'anon', 'service', 'system' (the SQL editor), or a person and
-- how their token looks. Nothing after the name = a normal login with code.
--   aal1        no code entered yet
--   noaal       token has no aal
--   oldclaim    token says aal1, session is aal2
--   downgraded  token says aal2, session is aal1 (authenticator was removed)
--   nullaal     token says aal2, session has no level
--   revoked     the session no longer exists
--   othersession  session of somebody else (the editor)
--   nosession / garbage / objsession   session_id missing / not a uuid / not text
--   asanon      token names a user but has the role anon (should never happen)
-- "+x" at the end: the request also has the headers called x in test.headers.
create table test.headers (name text primary key, value text, token text);
create function test.become(actor text) returns void language plpgsql as $$
declare
  person text := split_part(actor, ' ', 1);
  level  text := coalesce(nullif(split_part(split_part(actor, '+', 1), ' ', 2), ''), 'aal2');
  uid    uuid := (select id from test.people where who = person);
  sid    text := overlay(uid::text placing case when level in ('aal1', 'downgraded') then '2'
                                                when level = 'nullaal' then '3' else '1' end from 1 for 1);
  claims jsonb;
begin
  perform set_config('request.headers', coalesce(
    (select value from test.headers where name = nullif(split_part(actor, '+', 2), '')), ''), true);
  if actor like '%+%' and not exists (select 1 from test.headers where name = split_part(actor, '+', 2)) then
    raise exception 'test mistake: no headers called %', actor;
  end if;
  if uid is not null then
    claims := jsonb_build_object('sub', uid, 'role', 'authenticated',
      'aal', case when level in ('aal1', 'oldclaim') then 'aal1' else 'aal2' end,
      'session_id', case level when 'revoked' then '90000000-0000-4000-8000-000000000009'
                               when 'othersession' then '10000000-0000-4000-8000-000000000002'
                               when 'garbage' then 'not-a-uuid' else sid end);
    if level = 'noaal' then claims := claims - 'aal'; end if;
    if level = 'nosession' then claims := claims - 'session_id'; end if;
    if level = 'objsession' then claims := jsonb_set(claims, '{session_id}', jsonb_build_object('id', sid)); end if;
    perform set_config('request.jwt.claims', claims::text, true);
    perform set_config('role', case level when 'asanon' then 'anon' else 'authenticated' end, true);
  else
    perform set_config('request.jwt.claims', case person when 'anon' then '{"role": "anon"}' else '' end, true);
    perform set_config('role', case person when 'anon' then 'anon' when 'service' then 'service_role'
                                           when 'system' then 'hosted_postgres' end, true);
  end if;
end $$;

create function test.done() returns void language plpgsql as $$
begin
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.headers', '', true);
end $$;

create function test.note(label text, ok boolean, detail text) returns void language sql as
  $$ insert into test.results (label, ok, detail) values (label, coalesce(ok, false), detail) $$;

-- The statement must succeed and touch or return exactly n rows.
create function test.rows(label text, actor text, stmt text, n int) returns void language plpgsql as $$
declare got int;
begin
  begin
    perform test.become(actor);
    execute stmt;
    get diagnostics got = row_count;
    perform test.done();
    perform test.note(actor || ': ' || label, got = n, format('%s rows, expected %s', got, n));
  exception when others then
    perform test.note(actor || ': ' || label, false, sqlstate || ' ' || sqlerrm);
  end;
end $$;

-- The query must return this one value.
create function test.value(label text, actor text, stmt text, want text) returns void language plpgsql as $$
declare got text;
begin
  begin
    perform test.become(actor);
    execute stmt into got;
    perform test.done();
    perform test.note(actor || ': ' || label, got is not distinct from want, format('got %s, expected %s', got, want));
  exception when others then
    perform test.note(actor || ': ' || label, false, sqlstate || ' ' || sqlerrm);
  end;
end $$;

-- The statement must fail with this SQLSTATE and a message like this.
create function test.fails(label text, actor text, stmt text, state text, message text default '%') returns void
language plpgsql as $$
declare
  more text; hint text; context text; leaks boolean;
begin
  begin
    perform test.become(actor);
    execute stmt;
    raise exception 'was allowed' using errcode = 'TS001';
  exception when others then
    get stacked diagnostics more = pg_exception_detail, hint = pg_exception_hint, context = pg_exception_context;
    -- No error may ever contain the token of a coach link.
    leaks := exists (select 1 from test.headers h where strpos(concat_ws(' ', sqlerrm, more, hint, context), h.token) > 0);
    perform test.note(actor || ': ' || label, sqlstate = state and sqlerrm like message and not leaks,
      format('%s %s%s, expected %s %s', sqlstate, sqlerrm, case when leaks then ' LEAKS A TOKEN' end, state, message));
  end;
end $$;

-- ------------------------------------------- first owner, as in schema.sql ----
create table test.first_owner (stmt text);
insert into test.first_owner values ($q$
insert into public.members (user_id, display_name, role, active, approved_at)
select u.id, 'Olive Owner', 'owner', true, now() from auth.users u
where lower(u.email) = lower('Owner@Example.com')
  and exists (select 1 from auth.mfa_factors f
              where f.user_id = u.id and f.factor_type = 'totp' and f.status = 'verified')
on conflict (user_id) do update set role = 'owner', active = true, approved_at = now()
returning display_name, role, active $q$);
select test.rows('first-owner statement without an authenticator', 'system', stmt, 0) from test.first_owner;
select test.factor('owner', 'totp', 'unverified');
select test.rows('first-owner statement, authenticator not confirmed', 'system', stmt, 0) from test.first_owner;
update auth.mfa_factors set status = 'verified', created_at = now() - interval '1 day';
select test.rows('first-owner statement', 'system', stmt, 1) from test.first_owner;
select test.rows('first-owner statement again is harmless', 'system', stmt, 1) from test.first_owner;
delete from public.audit_log where id = (select max(id) from public.audit_log);

-- --------------------------------------------------------- add_member rules ----
select test.rows('adds an editor', 'owner', $q$ select public.add_member(' EDITOR@example.com ', 'Eddie Editor', 'editor') $q$, 1);
select test.value('a new person starts switched off', 'owner', 'select active from public.members where role = ''editor''', 'false');
select test.rows('new person has no access yet', 'editor', 'select * from public.members', 0);
select test.fails('activation without an authenticator', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', 'editor', true) $q$, '22023', 'This person has not set up their authenticator yet.');
select test.factor('editor', 'totp', 'unverified');
select test.factor('editor', 'webauthn', 'verified');
select test.factor('editor', 'phone', 'verified');
select test.fails('activation with only an unconfirmed or other kind of factor', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', 'editor', true) $q$, '22023', 'This person has not%');
select test.factor('editor', 'totp', 'verified');
select test.rows('activation with an authenticator', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', 'editor', true) $q$, 1);
select test.rows('has access after activation', 'editor', 'select * from public.members', 2);
select test.rows('adds a viewer',  'owner', $q$ select public.add_member('viewer@example.com', 'Vera Viewer', 'viewer') $q$, 1);
select test.value('setup list: viewer not ready', 'owner', $q$ select string_agg(right(user_id::text, 1) || has_authenticator || needs_approval, ' ' order by user_id) from public.list_members_setup() $q$, '1truefalse 2truefalse 3falsefalse');
select test.factor('viewer', 'totp', 'verified');
select test.rows('activates the viewer', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'viewer', true) $q$, 1);
select test.rows('adds a second editor', 'owner', $q$ select public.add_member('former@example.com', 'Fay Former', 'editor') $q$, 1);
select test.factor('former', 'totp', 'verified');
select test.rows('activates that editor', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000004', 'editor', true) $q$, 1);
select test.rows('that editor has access', 'former', 'select * from public.members', 4);
select test.rows('deactivates that editor', 'owner',
  $q$ select public.set_member('00000000-0000-4000-8000-000000000004', 'editor', false) $q$, 1);
select test.fails('add_member unknown email', 'owner', $q$ select public.add_member('nobody@example.com', 'No One', 'viewer') $q$, '22023', 'No account%');
select test.fails('add_member null email',    'owner', $q$ select public.add_member(null, 'No One', 'viewer') $q$, '22023', 'No account%');
select test.fails('add_member twice',         'owner', $q$ select public.add_member('viewer@example.com', 'Vera', 'owner') $q$, '22023', '%already%');
select test.fails('add_member bad role',      'owner', $q$ select public.add_member('newcomer@example.com', 'New', 'admin') $q$, '22023', 'The role%');
select test.fails('add_member blank name',    'owner', $q$ select public.add_member('newcomer@example.com', '  ', 'viewer') $q$, '22023', 'The name%');
select test.fails('add_member long name',     'owner', $q$ select public.add_member('newcomer@example.com', repeat('x', 61), 'viewer') $q$, '22023', 'The name%');

-- ----------------------------------------------- insert, forged columns, key ----
select test.rows('inserts a player', 'editor',
  $q$ insert into public.players (name, country, utr, class_year) values ('  Zoë   ØSTBY-Muñoz ', 'NOR', 9.87, 2027) $q$, 1);
select test.value('server-set columns after insert', 'viewer',
  $q$ select concat_ws('|', name_key, version, updated_by, status, notes = '', committed, created_at = updated_at) from public.players $q$,
  'zoe ostby-munoz|1|00000000-0000-4000-8000-000000000002|Not texted|t|f|t');
select test.rows('insert with return=representation', 'editor', $q$ insert into public.players (name) values ('Temp Person') returning * $q$, 1);
select test.fails('same name, other accents and case', 'editor',
  $q$ insert into public.players (name, country) values ('zoe ostby-munoz', 'NOR') $q$, '23505');
select test.rows('same name, other country', 'editor', $q$ insert into public.players (name, country) values ('Zoe Ostby-Munoz', 'USA') $q$, 1);
select test.fails('same name, both without country', 'editor', $q$ insert into public.players (name) values ('TEMP person') $q$, '23505');
select test.value('name keys', 'system',
  $q$ select string_agg(private.name_key(v), ',' order by n) from unnest(array[
       'ÉLODIE Çelik', 'Łucja Đorđević', E'Ana\u0301  B', E'A\u00a0B', 'Weiß Æsa', 'İpek Işık']) with ordinality as t(v, n) $q$,
  'elodie celik,lucja dordevic,ana b,a b,weiss aesa,ipek isik');

select test.fails('forged ' || c || ' on insert', 'editor',
  format('insert into public.players (name, %I) values (''Forged Person'', %s)', c, v), '42501')
from (values ('id', 'gen_random_uuid()'), ('name_key', '''x'''), ('version', '99'), ('created_at', 'now()'),
             ('updated_at', 'now()'), ('updated_by', 'gen_random_uuid()')) as f(c, v);
select test.fails('forged ' || c || ' on update', 'editor', format('update public.players set %I = %s', c, v), '42501')
from (values ('id', 'gen_random_uuid()'), ('name_key', '''x'''), ('version', '99'), ('created_at', 'now()'),
             ('updated_at', 'now()'), ('updated_by', 'gen_random_uuid()')) as f(c, v);
-- The trigger is a second barrier even where column grants do not apply.
select test.value('trigger overwrites forged values', 'system',
  $q$ with old as (select * from public.players where name = 'Temp Person')
      update public.players p set name_key = 'x', version = 99, created_at = 'epoch', updated_at = 'epoch',
        updated_by = '00000000-0000-4000-8000-000000000001', id = gen_random_uuid()
      from old where p.id = old.id
      returning concat_ws('|', p.name_key, p.version, p.created_at = old.created_at, p.updated_at > old.updated_at,
                          coalesce(p.updated_by::text, 'null'), p.id = old.id) $q$,
  'temp person|2|t|t|null|t');

-- ------------------------------------------------------------- column rules ----
select test.fails('rejects ' || c || ' = ' || left(v, 20), 'editor',
  format('update public.players set %I = %s where name = ''Temp Person''', c, v), state)
from (values ('name', '''''', '23514'), ('name', '''   ''', '23514'), ('name', 'repeat(''x'', 121)', '23514'), ('name', 'null', '23502'),
             ('country', '''usa''', '23514'), ('country', '''US''', '23514'), ('utr', '16.51', '23514'), ('utr', '-1', '23514'),
             ('utr', '''NaN''', '23514'), ('class_year', '1999', '23514'), ('class_year', '2101', '23514'),
             ('class_note', 'repeat(''x'', 501)', '23514'), ('college', 'repeat(''x'', 121)', '23514'),
             ('instagram', '''@handle''', '23514'), ('instagram', '''a/b''', '23514'), ('instagram', 'repeat(''x'', 31)', '23514'),
             ('status', '''Maybe''', '23514'), ('notes', 'repeat(''x'', 2001)', '23514'), ('notes', 'null', '23502'),
             ('age_group', '''u18''', '23514'), ('age_group', '''''', '23514')) as f(c, v, state);

-- -------------------------------------------------- update and version check ----
select test.rows('update with the right version', 'editor',
  $q$ update public.players set status = 'Texted', notes = 'Hello' where country = 'NOR' and version = 1 returning * $q$, 1);
select test.rows('update with a stale version changes nothing', 'editor',
  $q$ update public.players set status = 'Wrong' where country = 'NOR' and version = 1 $q$, 0);
select test.value('version went up by one, status kept', 'owner',
  $q$ select version || status from public.players where country = 'NOR' $q$, '2Texted');
select test.rows('renaming is allowed', 'editor', $q$ update public.players set name = 'Témp Two' where name = 'Temp Person' $q$, 1);
select test.value('name_key follows a rename', 'viewer', $q$ select name_key from public.players where name = 'Témp Two' $q$, 'temp two');

-- ------------------------------------------------------ who can do what: rows ----
-- There are now 3 players and 4 members.
select test.rows('reads players',    a, 'select * from public.players', 3) from unnest(array['viewer', 'editor', 'owner']) as a;
select test.rows('reads members',    a, 'select * from public.members', 4) from unnest(array['viewer', 'editor', 'owner']) as a;
select test.rows('sees no audit log', a, 'select * from public.audit_log', 0) from unnest(array['viewer', 'editor']) as a;
select test.value('reads the audit log', 'owner', 'select count(*) > 5 from public.audit_log', 'true');

-- Signed in, but no access: not a member, deactivated, or no authenticator code.
select test.rows('sees no ' || t, a, format('select * from public.%I', t), 0)
from unnest(array['stranger', 'former', 'viewer aal1', 'editor aal1', 'owner aal1', 'owner noaal', 'owner oldclaim', 'owner downgraded',
       'owner nullaal', 'owner revoked', 'owner othersession', 'owner nosession', 'owner garbage', 'owner objsession']) as a,
     unnest(array['players', 'members', 'audit_log']) as t;
select test.fails('cannot insert', a, $q$ insert into public.players (name) values ('Not Allowed') $q$, '42501', '%row-level security%')
from unnest(array['viewer', 'stranger', 'former', 'editor aal1', 'owner aal1', 'owner noaal', 'owner oldclaim', 'owner downgraded',
       'owner nullaal', 'owner revoked', 'owner othersession', 'owner nosession', 'owner garbage', 'owner objsession']) as a;
select test.rows('cannot update', a, $q$ update public.players set notes = 'x' $q$, 0)
from unnest(array['viewer', 'stranger', 'former', 'editor aal1', 'owner aal1', 'owner noaal', 'owner oldclaim', 'owner downgraded',
       'owner nullaal', 'owner revoked', 'owner othersession', 'owner nosession', 'owner garbage', 'owner objsession']) as a;
select test.rows('cannot delete', a, 'delete from public.players', 0)
from unnest(array['editor', 'viewer', 'stranger', 'former', 'owner aal1', 'owner noaal', 'owner oldclaim', 'owner downgraded',
       'owner nullaal', 'owner revoked', 'owner othersession', 'owner nosession', 'owner garbage', 'owner objsession']) as a;

-- Functions: only an owner with an authenticator code.
select test.fails('cannot call ' || split_part(f, '(', 1), a, 'select public.' || f, '42501', 'Only an owner%')
from unnest(array['editor', 'viewer', 'stranger', 'former', 'owner aal1', 'owner noaal', 'owner oldclaim', 'owner downgraded',
       'owner nullaal', 'owner revoked', 'owner othersession', 'owner nosession', 'owner garbage', 'owner objsession']) as a,
     unnest(array[$q$import_players('[]')$q$, $q$import_tournaments('[]')$q$, 'set_update_key(true)', 'set_alert_key(true)', 'set_utr_key(true)', 'utr_report()', $q$import_scout(gen_random_uuid(), '[]', false)$q$, 'list_members_setup()', $q$add_member('newcomer@example.com', 'New', 'owner')$q$,
                  $q$set_member('00000000-0000-4000-8000-000000000002', 'owner', true)$q$]) as f;

-- The secret key: no privilege on anything. (Without a login: see coach links.)
select test.fails(s, a, s, '42501', 'permission denied%')
from unnest(array['service']) as a,
     unnest(array['select * from public.players', 'select * from private.coach_links', 'select public.open_coach_link()',
                  'select * from public.people_names()', 'select * from public.list_coach_links()', 'select * from public.members', 'select * from public.audit_log',
                  $q$insert into public.players (name) values ('Not Allowed')$q$, $q$update public.players set notes = 'x'$q$,
                  'delete from public.players', 'delete from public.audit_log', $q$select public.import_players('[]')$q$, 'select * from public.list_members_setup()',
                  'select * from public.tournaments', 'select * from public.scouted_players', $q$select public.request_scout(gen_random_uuid(), true)$q$, $q$select public.verify_scout(gen_random_uuid(), true, now())$q$,
                  $q$select public.add_member('newcomer@example.com', 'New', 'owner')$q$,
                  $q$select public.set_member('00000000-0000-4000-8000-000000000002', 'owner', true)$q$,
                  $q$select private.has_role(array['owner'])$q$]) as s;

-- Even an owner cannot write members or the audit log directly.
select test.fails(s, 'owner', s, '42501', 'permission denied%')
from unnest(array[$q$insert into public.members (user_id, display_name, role) values ('00000000-0000-4000-8000-000000000006', 'New', 'owner')$q$,
                  $q$update public.members set role = 'owner'$q$, 'delete from public.members', 'truncate public.members',
                  $q$insert into public.audit_log (action) values ('member')$q$, $q$update public.audit_log set actor = null$q$,
                  'delete from public.audit_log', 'truncate public.audit_log', 'truncate public.players',
                  $q$select nextval('public.audit_log_id_seq')$q$, 'select private.require_owner()',
                  $q$select private.name_key('x')$q$]) as s;

-- ---------------------------------------- sign-out and removal are immediate ----
select test.rows('reads before sign-out', 'viewer', 'select * from public.players', 3);
delete from auth.sessions where id = '10000000-0000-4000-8000-000000000003';
select test.rows('same token after sign-out sees nothing', 'viewer', 'select * from public.players', 0);
insert into auth.sessions (id, user_id, aal) values ('10000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000003', 'aal1');
select test.rows('session set back to aal1 sees nothing', 'viewer', 'select * from public.players', 0);
update auth.sessions set aal = 'aal2' where id = '10000000-0000-4000-8000-000000000003';
select test.rows('sees players again after the code', 'viewer', 'select * from public.players', 3);
select test.fails('login tables stay closed: ' || t, 'owner', 'select * from auth.' || t, '42501', 'permission denied%')
from unnest(array['users', 'sessions', 'mfa_factors']) as t;

-- ------------------------------------------------- deactivation is immediate ----
delete from auth.mfa_factors where user_id = '00000000-0000-4000-8000-000000000003';
select test.rows('no authenticator any more: no access', 'viewer', 'select * from public.players', 0);
select test.rows('role of an active person can change without an authenticator', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'editor', true) $q$, 1);
select test.fails('approval without an authenticator', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'editor', true) $q$, '22023', 'This person has not%');
select test.rows('deactivates the viewer', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'viewer', false) $q$, 1);
select test.rows('same session now sees nothing', 'viewer', 'select * from public.players', 0);
select test.fails('reactivation needs an authenticator again', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'viewer', true) $q$, '22023', 'This person has not%');
select test.factor('viewer', 'totp', 'verified');
select test.rows('reactivates the viewer', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'viewer', true) $q$, 1);
select test.rows('sees players again', 'viewer', 'select * from public.players', 3);

-- ------------------------------------------------ approval is for one phone ----
-- Someone who knows only the viewer's password enrols a new phone, after the
-- old one was removed. They then have a genuine aal2 session.
delete from auth.mfa_factors where user_id = '00000000-0000-4000-8000-000000000003';
select test.factor('viewer', 'totp', 'verified');
-- An old factor that is unconfirmed, or of another kind, must not count.
insert into auth.mfa_factors (id, user_id, factor_type, status, created_at, updated_at)
  select gen_random_uuid(), '00000000-0000-4000-8000-000000000003', k::auth.factor_type, st::auth.factor_status, '2020-01-01', '2020-01-01'
  from (values ('totp', 'unverified'), ('webauthn', 'verified')) as f(k, st);
select test.rows('new phone: sees no ' || t, 'viewer', 'select * from public.' || t, 0) from unnest(array['players', 'members', 'people_names()']) as t;
select test.value('setup list shows who needs approval', 'owner', $q$ select string_agg(right(user_id::text, 1), '' order by user_id) from public.list_members_setup() where needs_approval $q$, '3');
select test.rows('changing only the role', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'editor', true) $q$, 1);
select test.rows('does not approve the new phone', 'viewer', 'select * from public.players', 0);
select test.rows('role back', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'viewer', true) $q$, 1);
select test.rows('turning access on again approves it', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000003', 'viewer', true) $q$, 1);
select test.rows('approved phone works', 'viewer', 'select * from public.players', 3);
select test.value('nobody needs approval now', 'owner', 'select count(*) from public.list_members_setup() where needs_approval', '0');
select test.factor('viewer', 'totp', 'verified');
select test.rows('a second phone does not disturb the approved one', 'viewer', 'select * from public.players', 3);

-- The only owner with a new phone, statement as in schema.sql.
create table test.new_phone (stmt text);
insert into test.new_phone values ($q$
update public.members m set approved_at = now()
from auth.users u
where u.id = m.user_id and lower(u.email) = lower('Owner@Example.com')
  and m.role = 'owner' and m.active
  and exists (select 1 from auth.mfa_factors f
              where f.user_id = u.id and f.factor_type = 'totp' and f.status = 'verified')
returning m.display_name, m.role, m.approved_at $q$);
delete from auth.mfa_factors where user_id = '00000000-0000-4000-8000-000000000001';
select test.rows('new-phone statement before enrolling', 'system', stmt, 0) from test.new_phone;
select test.factor('owner', 'totp', 'verified');
select test.rows('new phone: no history', 'owner', 'select * from public.audit_log', 0);
select test.fails('new phone: cannot approve itself', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000001', 'owner', true) $q$, '42501', 'Only an owner%');
-- now() is fixed while this file runs, so date the enrolment before it.
update auth.mfa_factors set created_at = now() where user_id = '00000000-0000-4000-8000-000000000001';
update public.members set approved_at = now() - interval '1 hour' where user_id = '00000000-0000-4000-8000-000000000001';
select test.rows('new phone: still nothing', 'owner', 'select * from public.audit_log', 0);
select test.rows('new-phone statement', 'system', stmt, 1) from test.new_phone;
select test.rows('new phone works', 'owner', 'select * from public.players', 3);

-- ------------------------------------------------------- last active owner ----
select test.fails('last owner cannot ' || w, 'owner', format('select public.set_member(%L, %L, %s)', '00000000-0000-4000-8000-000000000001', r, a), '22023', 'The last active owner%')
from (values ('step down', 'editor', 'true'), ('deactivate', 'owner', 'false')) as f(w, r, a);
delete from auth.mfa_factors where user_id = '00000000-0000-4000-8000-000000000004';
select test.rows('role of an inactive person changes without an authenticator', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000004', 'owner', false) $q$, 1);
select test.fails('an inactive owner does not count', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000001', 'viewer', true) $q$, '22023', 'The last active owner%');
select test.fails('has no access', 'former', $q$ select public.import_players('[]') $q$, '42501', 'Only an owner%');
select test.rows('makes the editor a second owner', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', 'owner', true) $q$, 1);
select test.rows('second owner may demote the first', 'editor', $q$ select public.set_member('00000000-0000-4000-8000-000000000001', 'viewer', true) $q$, 1);
select test.fails('demoted owner has lost the right', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000001', 'owner', true) $q$, '42501', 'Only an owner%');
select test.rows('second owner restores the first', 'editor', $q$ select public.set_member('00000000-0000-4000-8000-000000000001', 'owner', true) $q$, 1);
select test.rows('second owner is an editor again', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', 'editor', true) $q$, 1);
select test.fails('set_member unknown person', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000006', 'viewer', true) $q$, '22023', '%not in the list%');
select test.fails('set_member null role',   'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', null, true) $q$, '22023', 'The role%');
select test.fails('set_member null active', 'owner', $q$ select public.set_member('00000000-0000-4000-8000-000000000002', 'editor', null) $q$, '22023', 'Active%');

-- --------------------------------------------------------------- coach links ----
-- 3 players, 4 members. Links are made by the owner, as on the site.
create function test.make_link(header text, stmt text) returns void language plpgsql as $$
declare got jsonb;
begin
  perform test.become('owner');
  execute stmt into got;
  perform test.done();
  insert into test.headers values (header, jsonb_build_object('host', 'example.test', 'x-coach-link', got ->> 'token')::text, got ->> 'token');
  insert into test.people values ('link:' || header, coalesce((got ->> 'id')::uuid, gen_random_uuid()));
end $$;
select test.make_link('canedit',  $q$ select public.create_coach_link(' Cora Coach ', 'editor') $q$);
select test.make_link('viewonly', $q$ select public.create_coach_link('Vic Viewer', 'viewer') $q$);
select test.make_link('off',      $q$ select public.create_coach_link('Otto Off', 'editor') $q$);
select test.make_link('replaced', $q$ select public.create_coach_link('Rae Replaced', 'editor') $q$);
select test.note('token: 64 hex characters, all different', count(distinct token) = 4 and bool_and(token ~ '^[0-9a-f]{64}$'), 'token') from test.headers;
select test.rows('the link works before it is switched off or replaced', a, 'select * from public.players', 3)
from unnest(array['anon +off', 'anon +replaced']) as a;
select test.rows('switches a link off', 'owner', format('select public.set_coach_link(%L, %L, %L, false)', id, 'Otto Off', 'editor'), 1) from test.people where who = 'link:off';
select test.make_link('replacement', format($q$ select jsonb_build_object('token', public.replace_coach_link(%L)) $q$, id)) from test.people where who = 'link:replaced';
insert into test.headers (name, value) values
  ('empty', ''), ('notjson', '{"x-coach-link": '), ('array', '["x-coach-link"]'), ('other', '{"host": "example.test"}'), ('blank', '{"x-coach-link": ""}'),
  ('short', (select '{"x-coach-link": "' || left(token, 63) || '"}' from test.headers where name = 'canedit')),
  ('upper', (select '{"x-coach-link": "' || upper(token) || '"}' from test.headers where name = 'canedit')),
  ('object', (select '{"x-coach-link": {"x-coach-link": "' || token || '"}}' from test.headers where name = 'canedit')),
  ('hash', (select '{"x-coach-link": "' || encode(sha256(convert_to(token, 'UTF8')), 'hex') || '"}' from test.headers where name = 'canedit')),
  ('wrong', '{"x-coach-link": "' || repeat('0123456789abcdef', 4) || '"}');

-- No link, or one that does not work: nothing, and no hint about the data.
select test.rows('reads no players', a, 'select * from public.players', 0) from unnest(array['anon', 'anon +empty', 'anon +notjson', 'anon +array', 'anon +other', 'anon +blank', 'anon +short', 'anon +upper',
       'anon +object', 'anon +wrong', 'anon +hash', 'anon +off', 'anon +replaced']) as a;
select test.rows('updates no players', a, $q$ update public.players set notes = 'x' $q$, 0) from unnest(array['anon', 'anon +empty', 'anon +notjson', 'anon +array', 'anon +other', 'anon +blank', 'anon +short', 'anon +upper',
       'anon +object', 'anon +wrong', 'anon +hash', 'anon +off', 'anon +replaced']) as a;
select test.value('open_coach_link gives null', a, 'select public.open_coach_link()', null) from unnest(array['anon', 'anon +empty', 'anon +notjson', 'anon +array', 'anon +other', 'anon +blank', 'anon +short', 'anon +upper',
       'anon +object', 'anon +wrong', 'anon +hash', 'anon +off', 'anon +replaced']) as a;
select test.rows('gets no names', a, 'select * from public.people_names()', 0) from unnest(array['anon', 'anon +empty', 'anon +notjson', 'anon +array', 'anon +other', 'anon +blank', 'anon +short', 'anon +upper',
       'anon +object', 'anon +wrong', 'anon +hash', 'anon +off', 'anon +replaced']) as a;
-- A new player, an existing one and an invalid one all get the same refusal.
select test.fails('insert of ' || w || ' is refused alike', a, 'insert into public.players (name, country, status) values ' || v, '42501', 'new row violates row-level security policy for table "players"')
from unnest(array['anon', 'anon +empty', 'anon +notjson', 'anon +array', 'anon +other', 'anon +blank', 'anon +short', 'anon +upper',
       'anon +object', 'anon +wrong', 'anon +hash', 'anon +off', 'anon +replaced', 'anon +viewonly']) as a,
     (values ('a new player', '(''Brand New'', null, ''Texted'')'), ('an existing player', '(''Zoe Ostby-Munoz'', ''NOR'', ''Texted'')'),
             ('an existing player, ignoring duplicates', '(''Zoe Ostby-Munoz'', ''NOR'', ''Texted'') on conflict do nothing'),
             ('an invalid player', '(''Zoe Ostby-Munoz'', ''norway'', ''Maybe'')')) as f(w, v);

-- A working link.
select test.value('opens', 'anon +canedit', 'select public.open_coach_link() - ''id''', '{"role": "editor", "display_name": "Cora Coach"}');
select test.value('opens again, with its own id', 'anon +canedit', 'select public.open_coach_link() ->> ''id''', id::text) from test.people where who = 'link:canedit';
select test.value('opens', 'anon +viewonly', 'select public.open_coach_link() ->> ''role''', 'viewer');
select test.value('the replacement opens as the same person', 'anon +replacement', 'select public.open_coach_link() ->> ''id''', id::text) from test.people where who = 'link:replaced';
select test.rows('reads players', a, 'select * from public.players', 3) from unnest(array['anon +canedit', 'anon +viewonly', 'anon +replacement']) as a;
select test.rows('gets names of members and links', a, 'select * from public.people_names()', 8) from unnest(array['anon +canedit', 'anon +viewonly', 'viewer', 'owner']) as a;
select test.rows('gets no names', a, 'select * from public.people_names()', 0) from unnest(array['stranger', 'former', 'owner aal1', 'owner revoked']) as a;
select test.rows('cannot update', 'anon +viewonly', $q$ update public.players set notes = 'x' $q$, 0);
select test.rows('adds a player', 'anon +canedit', $q$ insert into public.players (name, country) values ('Lia Linked', 'USA') returning * $q$, 1);
commit;   -- each request of a link is its own transaction
select test.fails('sees a duplicate, being allowed to read it', 'anon +canedit', $q$ insert into public.players (name, country) values ('Lia Linked', 'USA') $q$, '23505');
select test.rows('edits a player', 'anon +canedit', $q$ update public.players set status = 'Texted', notes = 'Hi' where name = 'Lia Linked' and version = 1 returning * $q$, 1);
commit;
select test.rows('a stale version changes nothing', 'anon +canedit', $q$ update public.players set status = 'Wrong' where name = 'Lia Linked' and version = 1 $q$, 0);
select test.value('updated_by is the link', 'anon +viewonly', $q$ select concat_ws('|', updated_by, version, status) from public.players where name = 'Lia Linked' $q$, id || '|2|Texted') from test.people where who = 'link:canedit';
select test.value('history names the link as actor', 'owner', $q$ select string_agg(action || '|' || actor, ' ' order by id) from public.audit_log where after ->> 'name' = 'Lia Linked' $q$,
  format('insert|%s update|%s', id, id)) from test.people where who = 'link:canedit';
select test.fails('forged ' || c || ' on ' || w, 'anon +canedit', format(s, c, v), '42501', 'permission denied%')
from (values ('id', 'gen_random_uuid()'), ('name_key', '''x'''), ('version', '99'), ('created_at', 'now()'),
             ('updated_at', 'now()'), ('updated_by', 'gen_random_uuid()')) as f(c, v),
     (values ('insert', 'insert into public.players (name, %I) values (''Forged Person'', %s)'), ('update', 'update public.players set %I = %s')) as g(w, s);
select test.fails(s, a, s, '42501', 'permission denied%')
from unnest(array['anon', 'anon +canedit', 'anon +viewonly']) as a, unnest(array['delete from public.players', 'truncate public.players', 'select * from public.members', 'select * from public.audit_log',
                  $q$insert into public.members (user_id, display_name, role) values ('00000000-0000-4000-8000-000000000006', 'New', 'owner')$q$,
                  $q$update public.members set role = 'owner'$q$, 'delete from public.members',
                  $q$insert into public.audit_log (action) values ('member')$q$, $q$update public.audit_log set actor = null$q$, 'delete from public.audit_log',
                  $q$select nextval('public.audit_log_id_seq')$q$,
                  'select * from private.coach_links', $q$update private.coach_links set role = 'editor'$q$, 'delete from private.coach_links',
                  'select * from private.link_changes', 'delete from private.link_changes', 'select public.undo_link_changes(gen_random_uuid(), now())',
                  'select * from auth.users', 'select * from auth.sessions', 'select * from auth.mfa_factors',
                  $q$select public.import_players('[]')$q$, 'select * from public.list_members_setup()', 'select * from public.list_coach_links()',
                  $q$select public.import_tournaments('[]')$q$, 'select public.set_update_key(true)', 'select * from private.update_key', 'select public.set_alert_key(true)', 'select * from private.alert_key', 'select public.set_utr_key(true)', 'select public.utr_report()', 'select * from private.utr_key', 'select * from private.utr_checks', $q$select private.save_tournaments('[]')$q$, $q$select public.import_scout(gen_random_uuid(), '[]', true)$q$,
                  $q$select public.add_member('newcomer@example.com', 'New', 'owner')$q$,
                  $q$select public.set_member('00000000-0000-4000-8000-000000000002', 'owner', true)$q$,
                  $q$select public.create_coach_link('New', 'editor')$q$, 'select public.replace_coach_link(gen_random_uuid())',
                  $q$select public.set_coach_link(gen_random_uuid(), 'New', 'editor', true)$q$,
                  $q$select private.has_role(array['owner'])$q$, 'select private.link_id()', 'select private.actor()',
                  'select private.new_token()', 'select private.require_owner()', $q$select private.name_key('x')$q$]) as s;

-- A login is judged only as that login, with or without a link.
select test.rows('sees no players', a, 'select * from public.players', 0)
from unnest(array['stranger +canedit', 'former +canedit', 'owner aal1 +canedit', 'owner revoked +canedit']) as a;
select test.rows('gets no names', a, 'select * from public.people_names()', 0)
from unnest(array['stranger +canedit', 'former +canedit', 'owner aal1 +canedit', 'owner revoked +canedit']) as a;
select test.fails('cannot insert', a, $q$ insert into public.players (name) values ('Not Allowed') $q$, '42501', '%row-level security%')
from unnest(array['stranger +canedit', 'viewer +canedit', 'owner aal1 +canedit']) as a;
select test.rows('cannot update', a, $q$ update public.players set notes = 'x' $q$, 0) from unnest(array['stranger +canedit', 'viewer +canedit', 'owner aal1 +canedit']) as a;
select test.rows('a named user is never judged by the link', 'stranger asanon +canedit', 'select * from public.players', 0);
select test.fails('cannot open a link', a, 'select public.open_coach_link()', '42501', 'permission denied%') from unnest(array['stranger +canedit', 'owner +canedit']) as a;
select test.rows('owner rights stay with a view-only link in the header', 'owner +viewonly', $q$ update public.players set notes = 'By owner' where name = 'Lia Linked' $q$, 1);
select test.value('and the owner is the actor', 'owner', $q$ select updated_by from public.players where name = 'Lia Linked' $q$, '00000000-0000-4000-8000-000000000001');
select test.value('the SQL editor is nobody, whatever the header', 'system +canedit', 'select private.actor()', null);
select test.fails('secret key gains nothing', 'service +canedit', 'select * from public.players', '42501', 'permission denied%');

-- Managing links.
select test.fails(split_part(s, '(', 1), a, s, '42501', 'Only an owner%')
from unnest(array['editor', 'viewer', 'stranger', 'former', 'owner aal1', 'owner revoked', 'stranger +canedit']) as a,
     unnest(array[$q$select public.create_coach_link('New', 'editor')$q$, 'select public.replace_coach_link(gen_random_uuid())',
                  $q$select public.set_coach_link(gen_random_uuid(), 'New', 'editor', true)$q$, 'select * from public.list_coach_links()',
                  'select public.undo_link_changes(gen_random_uuid(), now())']) as s;
select test.value('list of links', 'owner',
  $q$ select string_agg(concat_ws('|', display_name, role, active, open_count, last_opened_at is not null), ' ' order by display_name) from public.list_coach_links() $q$,
  'Cora Coach|editor|t|2|t Otto Off|editor|f|0|f Rae Replaced|editor|t|1|t Vic Viewer|viewer|t|1|t');
select test.value('list has no token or hash', 'owner', 'select string_agg(k, '','' order by k) from (select distinct jsonb_object_keys(to_jsonb(l)) k from public.list_coach_links() l) x',
  'active,created_at,display_name,id,last_opened_at,open_count,role');
select test.rows('replaces a link that is off', 'owner', format('select public.replace_coach_link(%L)', id), 1) from test.people where who = 'link:off';
select test.value('and it stays off', 'owner', $q$ select active from public.list_coach_links() where display_name = 'Otto Off' $q$, 'false');
select test.rows('changes a link to view only, new name', 'owner', format('select public.set_coach_link(%L, %L, %L, true)', id, ' Cora Changed ', 'viewer'), 1) from test.people where who = 'link:canedit';
select test.rows('same link can now only read', 'anon +canedit', $q$ update public.players set notes = 'x' $q$, 0);
select test.rows('same link still reads', 'anon +canedit', 'select * from public.players', 4);
select test.fails(w, 'owner', s, '22023', m)
from (values ('link with a blank name', $q$select public.create_coach_link('  ', 'editor')$q$, 'The name%'), ('link without a name', 'select public.create_coach_link(null, ''editor'')', 'The name%'),
             ('link with a long name', $q$select public.create_coach_link(repeat('x', 61), 'editor')$q$, 'The name%'),
             ('owner link', $q$select public.create_coach_link('New', 'owner')$q$, 'The role%'), ('link without a role', $q$select public.create_coach_link('New', null)$q$, 'The role%'),
             ('turning a link into an owner', $q$select public.set_coach_link(gen_random_uuid(), 'New', 'owner', true)$q$, 'The role%'),
             ('null active', $q$select public.set_coach_link(gen_random_uuid(), 'New', 'editor', null)$q$, 'Active%'),
             ('set unknown link', $q$select public.set_coach_link(gen_random_uuid(), 'New', 'editor', true)$q$, '%not in the list%'),
             ('replace unknown link', 'select public.replace_coach_link(gen_random_uuid())', '%not in the list%')) as f(w, s, m);
select test.value('link changes are in the history', 'owner',
  $q$ select string_agg(concat_ws('/', right(actor::text, 1), after ->> 'display_name', after ->> 'role', after ->> 'active', after ->> 'link_replaced'), ' ' order by id)
      from public.audit_log where after ? 'coach_link' $q$,
  '1/Cora Coach/editor/true 1/Vic Viewer/viewer/true 1/Otto Off/editor/true 1/Rae Replaced/editor/true 1/Otto Off/editor/false 1/Rae Replaced/editor/true/true 1/Otto Off/editor/false/true 1/Cora Changed/viewer/true');
select test.note('no token or hash is stored anywhere else',
  not exists (select 1 from test.headers h,
    (select to_jsonb(a)::text t from public.audit_log a union all select to_jsonb(p)::text from public.players p
     union all select (to_jsonb(l) - 'token_hash')::text from private.coach_links l) x
    where h.token is not null and (strpos(x.t, h.token) > 0 or strpos(x.t, encode(sha256(convert_to(h.token, 'UTF8')), 'hex')) > 0))
  and not exists (select 1 from public.audit_log where before ? 'token_hash' or after ? 'token_hash'), 'found one');
select test.note('only the hash is in coach_links', bool_and(octet_length(token_hash) = 32)
  and not exists (select 1 from private.coach_links l, test.headers h where l.token_hash = convert_to(h.token, 'UTF8')), 'coach_links') from private.coach_links;

-- Reading works in the read-only transaction of a GET request.
begin;
select test.become('anon +viewonly');
set transaction read only;
do $$ begin
  if (select count(*) from public.players) <> 4 or (select count(*) from public.people_names()) <> 8 then
    raise exception 'FAILED: a link cannot read in a read-only transaction';
  end if;
end $$;
commit;
select test.rows('deletes the linked player', 'owner', $q$ delete from public.players where name = 'Lia Linked' $q$, 1);

-- ------------------------------------------------------- limits for links ----
select test.make_link('busy', $q$ select public.create_coach_link('Bea Busy', 'editor') $q$);
select test.rows('may add several at once', 'owner', $q$ insert into public.players (name) values ('Uma One'), ('Uma Two') $q$, 2);
commit;   -- each request of a link is its own transaction
select test.fails('limit: ' || w, 'anon +busy', s, 'P0001', 'This link has made too many changes. Try again later or tell the owner.')
from (values ('multi-row update', $q$update public.players set notes = 'x' where name like 'Uma %'$q$),
             ('update of everything', $q$update public.players set notes = 'x'$q$),
             ('bulk insert', $q$insert into public.players (name) values ('Bulk A'), ('Bulk B')$q$),
             ('bulk insert ignoring duplicates', $q$insert into public.players (name) values ('Uma One'), ('Bulk A'), ('Bulk B') on conflict do nothing$q$),
             ('upsert: one new, one changed', $q$insert into public.players (name) values ('Uma One'), ('Bulk A')
                on conflict (name_key, (coalesce(country, ''))) do update set notes = 'x'$q$),
             ('upsert: two changed', $q$insert into public.players (name) values ('Uma One'), ('Uma Two')
                on conflict (name_key, (coalesce(country, ''))) do update set notes = 'x'$q$)) as f(w, s);
select test.value('refused requests changed nothing', 'owner', $q$ select count(*) || max(notes) from public.players where name like 'Uma %' or name like 'Bulk %' $q$, '2');
select test.value('and do not count', 'system', 'select count(*) from private.link_changes', '2');
select test.rows('one change', 'anon +busy', $q$ update public.players set notes = '1' where name = 'Uma One' $q$, 1);
commit;
-- 298 more, as if made half an hour ago.
insert into private.link_changes (link_id, at, xact)
  select id, clock_timestamp() - interval '30 minutes', '3' from test.people, generate_series(1, 298) where who = 'link:busy';
select test.rows('change number 300', 'anon +busy', $q$ insert into public.players (name) values ('Uma Three') $q$, 1);
commit;
select test.fails('change number 301: ' || s, 'anon +busy', s, 'P0001', 'This link has made too many changes%')
from unnest(array[$q$update public.players set notes = '2' where name = 'Uma One'$q$, $q$insert into public.players (name) values ('Uma Four')$q$]) as s;
select test.rows('can still read', 'anon +busy', $q$ select * from public.players where name like 'Uma %' $q$, 3);
select test.rows('another link is not affected', 'anon +replacement', $q$ update public.players set notes = 'r' where name = 'Uma Two' $q$, 1);
commit;
select test.rows('a login is not limited', 'editor', $q$ update public.players set utr = 5 where name like 'Uma %' $q$, 3);
update private.link_changes set at = at - interval '31 minutes' where xact = '3';
select test.rows('an hour later it may again', 'anon +busy', $q$ update public.players set notes = '2' where name = 'Uma One' $q$, 1);
commit;
select test.value('old entries are cleared', 'system', format('select count(*) from private.link_changes where link_id = %L', id), '3') from test.people where who = 'link:busy';
-- Undo must work for a link which is at its limit.
insert into private.link_changes (link_id, xact) select id, '3' from test.people, generate_series(1, 400) where who = 'link:busy';
select test.rows('switches the busy link off', 'owner', format('select public.set_coach_link(%L, %L, %L, false)', id, 'Bea Busy', 'editor'), 1) from test.people where who = 'link:busy';
select test.value('undo is not limited', 'owner', format('select public.undo_link_changes(%L, now() - interval ''1 day'')', id), '{"removed": 0, "skipped": 1, "restored": 1}') from test.people where who = 'link:busy';
select test.rows('clears up', 'owner', $q$ delete from public.players where name like 'Uma %' $q$, 3);

-- ---------------------------------------------------------------------- undo ----
select test.make_link('undo', $q$ select public.create_coach_link('Una Undo', 'editor') $q$);
select test.rows('adds players', 'owner', $q$ insert into public.players (name, country, utr, class_year, class_note, committed, college, instagram, status, notes)
  values ('Pia Plain', 'USA', 9.5, 2027, 'note', true, 'Example College', 'pia.example', 'Requested', 'Long notes'), ('Pam Protected', null, 1, null, null, false, null, null, 'Texted', ''),
    ('Pat Taken', null, 1, null, null, false, null, null, 'Texted', ''), ('Pol Gone', null, 1, null, null, false, null, null, 'Texted', ''), ('Pru Prior', null, 1, null, null, false, null, null, 'Texted', ''),
    ('Cam Chain', null, 1, null, null, false, null, null, 'Texted', ''), ('Sid A', null, 1, null, null, false, null, null, 'Texted', ''), ('Sue B', null, 1, null, null, false, null, null, 'Texted', '') $q$, 8);
select test.rows('gives an age group', 'owner', $q$ update public.players set age_group = 'U18' where name = 'Pia Plain' $q$, 1);
create table test.saved as select id, name, country, utr, class_year, class_note, committed, college, instagram, status, notes, age_group, kept from public.players;
commit;   -- each request of a link is its own transaction
select test.rows('edits before the moment', 'anon +undo', $q$ update public.players set notes = 'early' where name = 'Pru Prior' $q$, 1); commit;
update test.saved set notes = 'early' where name = 'Pru Prior';
select test.tick();
create table test.moment as select clock_timestamp() as t;
select test.tick();
select test.rows('blanks a player', 'anon +undo', $q$ update public.players set country = null, utr = null, class_year = null, class_note = null, committed = false, college = null, instagram = null, status = 'Wrong', notes = '', age_group = null where name = 'Pia Plain' $q$, 1); commit;
select test.rows('and renames it', 'anon +undo', $q$ update public.players set name = 'Blanked' where name = 'Pia Plain' $q$, 1); commit;
select test.rows('edits a player', 'anon +undo', $q$ update public.players set notes = 'x' where name = 'Pam Protected' $q$, 1); commit;
select test.rows('edits it afterwards', 'owner', $q$ update public.players set utr = 7 where name = 'Pam Protected' $q$, 1);
select test.rows('renames a player', 'anon +undo', $q$ update public.players set name = 'Pat Moved' where name = 'Pat Taken' $q$, 1); commit;
select test.rows('takes the old name', 'owner', $q$ insert into public.players (name, notes) values ('Pat Taken', 'new') $q$, 1);
select test.rows('edits a player to be deleted', 'anon +undo', $q$ update public.players set notes = 'x' where name = 'Pol Gone' $q$, 1); commit;
select test.rows('deletes that player', 'owner', $q$ delete from public.players where name = 'Pol Gone' $q$, 1);
select test.rows('edits after the moment', 'anon +undo', $q$ update public.players set notes = 'late' where name = 'Pru Prior' $q$, 1); commit;
select test.rows('moves a name away', 'anon +undo', $q$ update public.players set name = 'Cam Other' where name = 'Cam Chain' $q$, 1); commit;
select test.rows('and adds a player with it', 'anon +undo', $q$ insert into public.players (name) values ('Cam Chain') $q$, 1); commit;
select test.rows('shifts names, 1', 'anon +undo', $q$ update public.players set name = 'Sid Z' where name = 'Sid A' $q$, 1); commit;
select test.rows('shifts names, 2', 'anon +undo', $q$ update public.players set name = 'Sid A' where name = 'Sue B' $q$, 1); commit;
select test.rows('adds a player', 'anon +undo', $q$ insert into public.players (name) values ('Added One') $q$, 1); commit;
select test.rows('adds another', 'anon +undo', $q$ insert into public.players (name) values ('Added Two') $q$, 1); commit;
select test.rows('edits the added player', 'owner', $q$ update public.players set utr = 7 where name = 'Added Two' $q$, 1);
create view test.undo as select format('select public.undo_link_changes(%L, %L)', id, t) as stmt, id from test.people, test.moment where who = 'link:undo';
grant select on test.moment to public;
select test.tick();
select test.fails('undo while the link is on', 'owner', stmt, '22023', 'Turn the link off first.') from test.undo;
select test.rows('switches the link off', 'owner', format('select public.set_coach_link(%L, %L, %L, false)', id, 'Una Undo', 'editor'), 1) from test.undo;
select test.fails('undo', a, stmt, '42501', 'Only an owner%') from test.undo, unnest(array['editor', 'viewer', 'stranger', 'owner aal1']) as a;
select test.fails('undo of an unknown link', 'owner', 'select public.undo_link_changes(gen_random_uuid(), now())', '22023', '%not in the list%');
select test.fails('undo without a moment', 'owner', format('select public.undo_link_changes(%L, null)', id), '22023', 'Choose%') from test.undo;
select test.value('undo from a later moment does nothing', 'owner', format('select public.undo_link_changes(%L, clock_timestamp())', id), '{"removed": 0, "skipped": 0, "restored": 0}') from test.undo;
select test.value('undo', 'owner', stmt, '{"removed": 2, "skipped": 4, "restored": 5}') from test.undo;
select test.note('restored exactly: ' || s.name, to_jsonb(s) = (select to_jsonb(p) - array['name_key', 'version', 'created_at', 'updated_at', 'updated_by'] from public.players p where p.id = s.id), 'differs')
from test.saved s where s.name in ('Pia Plain', 'Pru Prior', 'Cam Chain', 'Sid A', 'Sue B', 'Témp Two');
select test.value('left alone', 'owner', $q$ select string_agg(concat_ws('|', name, utr, notes), ' ' order by name) from public.players where name in ('Pam Protected', 'Pat Moved', 'Pat Taken', 'Pol Gone', 'Added One', 'Added Two') $q$,
  'Added Two|7.00| Pam Protected|7.00|x Pat Moved|1.00| Pat Taken|new');
select test.value('undo is in the history as the owner''s', 'owner', format($q$ select string_agg(action || right(actor::text, 1), ' ' order by action, id) from (select * from public.audit_log order by id desc limit 7) a $q$), 'delete1 delete1 update1 update1 update1 update1 update1');
select test.value('undo again changes nothing', 'owner', stmt, '{"removed": 0, "skipped": 11, "restored": 0}') from test.undo;
select test.rows('clears up', 'owner', $q$ delete from public.players where name not in ('Témp Two') and name_key not like 'zoe%' $q$, 9);

-- -------------------------------------------------------------------- import ----
select test.value('import adds, and fills only gaps', 'owner',
  $q$ select public.import_players('[
    {"name": "Zoe Ostby-Munoz", "country": "NOR", "utr": 10.25, "class_year": 2030, "class_note": "check", "committed": true,
     "college": "Example College", "instagram": "zoe.example", "status": "Wrong", "notes": "must not appear"},
    {"name": "  Ivy   Invented ", "country": "USA", "utr": "8.5", "class_year": 2028, "status": "Requested", "notes": "Note"},
    {"name": "Mia Madeup", "country": "", "utr": null}]'::jsonb) $q$, '{"updated": 1, "inserted": 2, "unchanged": 0}');
select test.value('existing player after import', 'viewer',
  $q$ select concat_ws('|', name, utr, class_year, class_note, committed, college, instagram, status, notes, version, updated_by) from public.players where country = 'NOR' $q$,
  '  Zoë   ØSTBY-Muñoz |10.25|2027|check|t|Example College|zoe.example|Texted|Hello|3|00000000-0000-4000-8000-000000000001');
select test.value('new player after import', 'viewer',
  $q$ select concat_ws('|', name, utr, class_year, committed, status, notes, version) from public.players where name_key = 'ivy invented' $q$,
  'Ivy Invented|8.50|2028|f|Requested|Note|1');
select test.value('import keeps filled values; missing utr and "committed: false" change nothing', 'owner',
  $q$ select public.import_players('[{"name": "zoe ostby-munoz", "country": "NOR", "class_year": 2031, "class_note": "other",
       "committed": false, "college": "Other College", "instagram": "other", "status": "Requested", "notes": "other"}]') $q$,
  '{"updated": 0, "inserted": 0, "unchanged": 1}');
select test.value('unchanged row was not written', 'viewer',
  $q$ select concat_ws('|', class_year, class_note, committed, college, instagram, status, notes, version) from public.players where country = 'NOR' $q$,
  '2027|check|t|Example College|zoe.example|Texted|Hello|3');
select test.value('a player listed twice in one file', 'owner',
  $q$ select public.import_players('[{"name": "Dora Double"}, {"name": "dora double", "utr": 5}]') $q$, '{"updated": 1, "inserted": 1, "unchanged": 0}');
select test.value('import fills an empty age group', 'owner',
  $q$ select public.import_players('[{"name": "Dora Double", "age_group": "U18"}, {"name": "Una Under", "age_group": "19-21"}]') $q$, '{"updated": 1, "inserted": 1, "unchanged": 0}');
select test.value('import keeps a filled age group', 'owner',
  $q$ select public.import_players('[{"name": "Dora Double", "age_group": "19-21"}]') $q$, '{"updated": 0, "inserted": 0, "unchanged": 1}');
select test.value('age groups after import', 'viewer',
  $q$ select string_agg(name || '|' || age_group, ' ' order by name) from public.players where age_group is not null $q$, 'Dora Double|U18 Una Under|19-21');
select test.rows('clears up the age group player', 'owner', $q$ delete from public.players where name = 'Una Under' $q$, 1);
select test.value('empty import', 'owner', $q$ select public.import_players('[]') $q$, '{"updated": 0, "inserted": 0, "unchanged": 0}');

select test.fails('import rejects ' || w, 'owner',
  format('select public.import_players(%L)', '[{"name": "Good Row"}, ' || r || ']'), '22023', 'Row 2: ' || m)
from (values
  ('no name', '{"country": "USA"}', 'name%'), ('blank name', '{"name": "  "}', 'name%'), ('null name', '{"name": null}', 'name%'),
  ('number as name', '{"name": 5}', 'name%'), ('long name', jsonb_build_object('name', repeat('x', 121))::text, 'name%'),
  ('low-case country', '{"name": "A", "country": "usa"}', 'country%'), ('high utr', '{"name": "A", "utr": 16.51}', 'utr%'),
  ('negative utr', '{"name": "A", "utr": -1}', 'utr%'), ('text utr', '{"name": "A", "utr": "abc"}', 'utr%'),
  ('bad year', '{"name": "A", "class_year": 1999}', 'class_year%'), ('text year', '{"name": "A", "class_year": "soon"}', 'class_year%'),
  ('long class note', jsonb_build_object('name', 'A', 'class_note', repeat('x', 501))::text, 'class_note%'),
  ('bad committed', '{"name": "A", "committed": "perhaps"}', 'committed%'),
  ('long college', jsonb_build_object('name', 'A', 'college', repeat('x', 121))::text, 'college%'),
  ('bad handle', '{"name": "A", "instagram": "a b"}', 'instagram%'), ('bad status', '{"name": "A", "status": "Maybe"}', 'status%'),
  ('bad age group', '{"name": "A", "age_group": "18"}', 'age_group%'),
  ('long notes', jsonb_build_object('name', 'A', 'notes', repeat('x', 2001))::text, 'notes%'),
  ('forged updated_by', '{"name": "A", "updated_by": "00000000-0000-4000-8000-000000000003"}', 'unknown column%'),
  ('forged version', '{"name": "A", "version": 7}', 'unknown column%'), ('a non-object', '"A"', 'not a player%')) as f(w, r, m);
select test.fails('import rejects a non-list', 'owner', $q$ select public.import_players('{}') $q$, '22023', '%list%');
select test.fails('import rejects null', 'owner', $q$ select public.import_players(null) $q$, '22023', '%list%');
select test.fails('import rejects 2,001 rows', 'owner',
  $q$ select public.import_players((select jsonb_agg(jsonb_build_object('name', 'P' || i)) from generate_series(1, 2001) i)) $q$, '22023', '%2,000%');
select test.rows('failed imports left nothing behind', 'owner', $q$ select * from public.players where name = 'Good Row' $q$, 0);
select test.value('import of 2,000 rows', 'owner',
  $q$ select public.import_players((select jsonb_agg(jsonb_build_object('name', 'Bulk ' || i, 'utr', 5)) from generate_series(1, 2000) i)) $q$,
  '{"updated": 0, "inserted": 2000, "unchanged": 0}');
-- Estimated counts (Prefer: count=planned) must not depend on the data.
analyze public.players;
select test.note('no statistics about players', not exists (select 1 from pg_stats where tablename in ('players', 'players_name_country_key')), 'pg_stats');
create function test.estimate(filter text) returns text language plpgsql as $$
declare plan json;
begin
  execute 'explain (format json) select * from public.players where ' || filter into plan;
  return plan -> 0 -> 'Plan' ->> 'Plan Rows';
end $$;
select test.value('estimated counts tell nothing: ' || a, 'anon', format('select test.estimate(%L) = test.estimate(%L)', a, b), 'true')
from (values ('name_key < ''bulk 1''', 'name_key < ''zz'''), ('status = ''Not texted''', 'status = ''Wrong'''), ('utr > 4', 'utr > 6')) as f(a, b);
select test.rows('deletes players', 'owner', $q$ delete from public.players where name like 'Bulk %' $q$, 2000);

-- --------------------------------------------------- tournaments and scouts ----
create function test.tournament(key text, more jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('source', 'USTA', 'source_id', key, 'name', 'Open ' || key, 'level', 'Level 1', 'starts', current_date + 10, 'ends', current_date + 12,
    'city', 'Testville', 'region', 'FL', 'country', 'USA', 'url', 'https://playtennis.usta.com/x/' || key, 'draws', '["18s", "16s"]'::jsonb) || more $$;
create function test.t(key text) returns uuid language sql security definer as $$ select id from public.tournaments where source_id = key $$;
grant execute on function test.t(text), test.tournament(text, jsonb) to public;

update private.coach_links set role = 'editor', active = true where id = (select id from test.people where who = 'link:canedit');
select test.value('imports tournaments', 'owner', $q$ select public.import_tournaments(jsonb_build_array(test.tournament('a'), test.tournament('b'),
  test.tournament('c', jsonb_build_object('starts', current_date + 20, 'ends', current_date + 20)), test.tournament('boys', '{"draws": []}'),
  test.tournament('i', '{"source": "ITF", "country": "ESP", "region": "Spain", "draws": ["18s"], "url": "https://www.world.tennis/en/t/i/"}'))) $q$,
  '{"removed": 0, "updated": 0, "inserted": 5, "unchanged": 0}');
select test.rows('reads tournaments', a, 'select * from public.tournaments', 5) from unnest(array['owner', 'editor', 'viewer', 'anon +viewonly', 'anon +canedit']) as a;
select test.rows('sees no ' || t, a, 'select * from public.' || t, 0)
from unnest(array['anon', 'stranger', 'owner aal1', 'editor revoked', 'stranger +canedit']) as a, unnest(array['tournaments', 'scouted_players']) as t;
select test.fails(s, a, s, '42501', 'permission denied%')
from unnest(array['owner', 'editor', 'anon +canedit']) as a, unnest(array['delete from public.tournaments', $q$update public.tournaments set scout = 'done'$q$,
  'delete from public.scouted_players', $q$update public.scouted_players set utr = 1$q$, 'insert into public.tournaments (source) values (''ITF'')']) as s;
select test.fails('rejects ' || l, 'owner', format('select public.import_tournaments(jsonb_build_array(test.tournament(''z'', %L)))', m), e)
from (values ('a script link', '{"url": "javascript:alert(1)"}', '23514'), ('another site', '{"url": "https://example.com/"}', '23514'),
  ('a lookalike site', '{"url": "https://playtennis.usta.com.example.com/x"}', '23514'), ('an unknown draw', '{"draws": ["14s"]}', '23514'),
  ('an unknown source', '{"source": "UTR"}', '23514'), ('no name', '{"name": null}', '23502'), ('an end before the start', '{"ends": "2001-01-01"}', '23514')) as x(l, m, e);
select test.fails('rejects ' || q, 'owner', format('select public.import_tournaments(%s)', q), '22023') from unnest(array['null', '''[]''', '''{}''']) as q;

select test.fails('cannot ask for a scout', a, $q$ select public.request_scout(test.t('a'), true) $q$, '42501', '%not allowed%')
from unnest(array['anon', 'anon +viewonly', 'viewer', 'stranger', 'owner aal1', 'editor revoked', 'viewer +canedit', 'stranger +canedit']) as a;
select test.rows('asks for a scout', a, format('select public.request_scout(test.t(%L), true)', k), 1) from (values ('editor', 'a'), ('anon +canedit', 'b'), ('owner', 'i')) as x(a, k);
select test.value('who asked', 'viewer', $q$ select string_agg(source_id || right(requested_by::text, 1) || scout, ' ' order by source_id) from public.tournaments where source_id in ('a', 'i') $q$, 'a2requested i1requested');
select test.value('a coach link asked', 'owner', $q$ select requested_by from public.tournaments where source_id = 'b' $q$, id::text) from test.people where who = 'link:canedit';
select test.rows('asks again: nothing changes', 'owner', $q$ select public.request_scout(test.t('a'), true) $q$, 1);
select test.value('the first one stays', 'owner', $q$ select right(requested_by::text, 1) from public.tournaments where source_id = 'a' $q$, '2');
select test.fails('no scout without girls', 'editor', $q$ select public.request_scout(test.t('boys'), true) $q$, '22023', '%no girls%');
select test.fails('no scout for an unknown tournament', 'editor', 'select public.request_scout(gen_random_uuid(), true)', '22023', '%no longer%');
select test.rows('takes it back', 'editor', $q$ select public.request_scout(test.t('b'), false) $q$, 1);
select test.value('taken back', 'owner', $q$ select scout is null and requested_by is null from public.tournaments where source_id = 'b' $q$, 'true');
select test.value('refresh: b and c called off, a is being scouted, ITF left alone', 'owner',
  $q$ select public.import_tournaments(jsonb_build_array(test.tournament('boys', '{"draws": []}'), test.tournament('d', jsonb_build_object('name', 'New', 'starts', current_date + 30, 'ends', current_date + 30)))) $q$,
  '{"removed": 2, "updated": 0, "inserted": 1, "unchanged": 1}');
select test.value('refresh keeps the request', 'owner', $q$ select public.import_tournaments(jsonb_build_array(test.tournament('a', '{"name": "Renamed"}'))) $q$, '{"removed": 1, "updated": 1, "inserted": 0, "unchanged": 0}');
select test.value('request is still there', 'owner', $q$ select name || scout from public.tournaments where source_id = 'a' $q$, 'Renamedrequested');

-- The key of the weekly update.
do $$
declare got text;
begin
  perform test.become('owner');
  got := public.set_update_key(true);
  perform test.done();
  insert into test.headers values ('weekly', jsonb_build_object('x-update-key', got)::text, got),
    ('badkey', jsonb_build_object('x-update-key', repeat('a', 64))::text, repeat('a', 64)), ('keyaslink', jsonb_build_object('x-coach-link', got)::text, got),
    ('linkaskey', (select jsonb_build_object('x-update-key', token)::text from test.headers where name = 'canedit'), repeat('b', 64));
end $$;
select test.value('weekly update refreshes', 'anon +weekly', $q$ select public.refresh_tournaments(jsonb_build_array(test.tournament('a', '{"name": "Renamed"}'), test.tournament('w'))) $q$, '{"removed": 0, "updated": 0, "inserted": 1, "unchanged": 1}');
select test.value('checked_at moves, updated_at does not', 'owner', $q$ select checked_at > updated_at from public.tournaments where source_id = 'a' $q$, 'true');
select test.fails('no weekly update', a, $q$ select public.refresh_tournaments(jsonb_build_array(test.tournament('q'))) $q$, '42501', '%')
from unnest(array['anon', 'anon +canedit', 'anon +badkey', 'anon +keyaslink', 'anon +linkaskey', 'owner', 'editor', 'service +weekly']) as a;
select test.rows('the update key sees no ' || t, 'anon +weekly', 'select * from public.' || t, 0) from unnest(array['players', 'tournaments', 'scouted_players']) as t;
select test.fails('the update key cannot ask for a scout', 'anon +weekly', $q$ select public.request_scout(test.t('a'), true) $q$, '42501');
select test.fails('the update key cannot add players', 'anon +weekly', $q$ insert into public.players (name) values ('Not Allowed') $q$, '42501');
select test.rows('many tournaments', 'owner', $q$ select public.import_tournaments((select jsonb_agg(test.tournament('m' || n)) from generate_series(1, 30) n) || test.tournament('a', '{"name": "Renamed"}')) $q$, 1);
select test.fails('a broken list is refused', 'anon +weekly', $q$ select public.refresh_tournaments(jsonb_build_array(test.tournament('m1'), test.tournament('m2'))) $q$, '22023', 'Nothing was changed%');
select test.value('and nothing is gone', 'owner', $q$ select count(*) from public.tournaments where source_id like 'm%' $q$, '30');
select test.value('turns the update off', 'owner', 'select public.set_update_key(false) is null', 'true');
select test.fails('the key is dead', 'anon +weekly', $q$ select public.refresh_tournaments(jsonb_build_array(test.tournament('a'))) $q$, '42501', '%does not work%');

-- The key of the Scout request emails. Two tournaments are asked for at this point.
do $$
declare got text;
begin
  perform test.become('owner');
  got := public.set_alert_key(true);
  perform test.done();
  insert into test.headers values ('alert', jsonb_build_object('x-alert-key', got)::text, got),
    ('alertasupdate', jsonb_build_object('x-update-key', got)::text, got), ('alertaslink', jsonb_build_object('x-coach-link', got)::text, got),
    ('badalert', jsonb_build_object('x-alert-key', repeat('a', 64))::text, repeat('a', 64));
end $$;
select test.value('the email script sees the open requests', 'anon +alert', 'select string_agg(name, $q$,$q$ order by name) from public.open_scout_requests()', 'Open i,Renamed');
select test.fails('no request list', a, 'select * from public.open_scout_requests()', '42501', '%')
from unnest(array['anon', 'anon +canedit', 'anon +badalert', 'anon +alertaslink', 'anon +alertasupdate', 'owner', 'editor', 'service +alert']) as a;
select test.rows('the alert key sees no ' || t, 'anon +alert', 'select * from public.' || t, 0) from unnest(array['players', 'tournaments', 'scouted_players']) as t;
select test.fails('the alert key cannot refresh', 'anon +alertasupdate', $q$ select public.refresh_tournaments(jsonb_build_array(test.tournament('a'))) $q$, '42501', '%');
select test.fails('the alert key cannot ask for a scout', 'anon +alert', $q$ select public.request_scout(test.t('a'), true) $q$, '42501');
select test.value('turns the emails off', 'owner', 'select public.set_alert_key(false) is null', 'true');
select test.fails('the alert key is dead', 'anon +alert', 'select * from public.open_scout_requests()', '42501', '%does not work%');

insert into public.players (name, country, utr, class_year, status, notes, committed, college) values
  ('Scout Known', 'USA', 8, 2027, 'Texted', 'my note', false, null), ('Scout Abroad', 'ESP', 9, 2028, 'Not texted', '', false, null),
  ('Scout Marked', 'USA', 9, 2028, 'Wrong', '', true, 'By Hand'), ('Scout Twin', 'ESP', 9, 2026, 'Not texted', '', false, null);
create table test.scout as select $q$[
  {"draw": "18s", "name": "Scout  Known", "country": "USA", "home": "Tampa, FL", "utr": "9.127", "class_year": 2028, "committed": true, "college": "Test State"},
  {"draw": "18s", "name": "Scout Fresh", "country": "USA", "utr": 7.5, "class_year": 2029, "instagram": "fresh.one"},
  {"draw": "18s", "name": "Scout Abroad", "country": "USA", "utr": 9, "class_year": 2028},
  {"draw": "16s", "name": "Scout Marked", "country": "USA", "utr": 9, "class_year": 2028, "committed": false},
  {"draw": "16s", "name": "Scout Twin", "country": "USA", "class_year": 2030, "class_note": "CHECK"},
  {"draw": "16s", "name": "Scout Fresh", "country": "USA"}]$q$::text as rows;
grant select on test.scout to public;
select test.value('preview', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, true) from test.scout $q$, '{"kept": 0, "players": 5, "updated": 1, "inserted": 2, "unchanged": 2, "other_country": [3]}');
select test.value('preview changed nothing', 'owner', $q$ select concat_ws('|', (select count(*) from public.players where name like 'Scout%'), (select count(*) from public.scouted_players),
  (select utr from public.players where name = 'Scout Known'), (select scout from public.tournaments where source_id = 'a')) $q$, '4|0|8.00|requested');
select test.value('no preview flag counts as preview', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, null) ->> 'players' from test.scout $q$, '5');
select test.rows('and saves nothing either', 'owner', 'select * from public.scouted_players', 0);
select test.value('scout', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, false) from test.scout $q$, '{"kept": 0, "players": 5, "updated": 1, "inserted": 2, "unchanged": 2, "other_country": [3]}');
select test.value('players after the scout: status, notes and the mark by hand stay', 'viewer',
  $q$ select string_agg(concat_ws('/', name, country, utr, class_year, status, notes, committed, college, instagram, age_group, version), ' ' order by name, country) from public.players where name like 'Scout%' $q$,
  'Scout Abroad/ESP/9.00/2028/Not texted//f/U18/2 Scout Fresh/USA/7.50/2029/Not texted//f/fresh.one/U18/1 Scout Known/USA/9.13/2028/Texted/my note/t/Test State/U18/2 Scout Marked/USA/9.00/2028/Wrong//t/By Hand/U18/2 Scout Twin/ESP/9.00/2026/Not texted//f/1 Scout Twin/USA/2030/Not texted//f/U18/1');
select test.value('results page', a, $q$ select string_agg(concat_ws('/', draw, position, name, outcome, changes), ' ' order by draw, position) from public.scouted_players $q$,
  '16s/1/Scout Marked/same/{} 16s/2/Scout Twin/new/{} 16s/3/Scout Fresh/new/{} 18s/1/Scout Known/updated/{"utr": [8.00, 9.13], "college": [null, "Test State"], "committed": [false, true], "class_year": [2027, 2028]} 18s/2/Scout Fresh/new/{} 18s/3/Scout Abroad/same/{}')
from unnest(array['viewer', 'anon +viewonly']) as a;
select test.value('tournament is done', 'viewer', $q$ select concat_ws('|', scout, scouted_count, scouted_at is not null) from public.tournaments where source_id = 'a' $q$, 'done|5|t');
select test.value('the same scout again remembers what changed', 'owner', $q$ select public.import_scout(test.t('a'), jsonb_set(rows::jsonb, '{0,utr}', '9.5'), false) from test.scout $q$, '{"kept": 0, "players": 5, "updated": 1, "inserted": 2, "unchanged": 2, "other_country": [3]}');
select test.value('from the first value to the last', 'owner', $q$ select changes ->> 'utr' from public.scouted_players where name = 'Scout Known' $q$, '[8.00, 9.50]');
-- Double-checked by a person. The id and time are read as the system, so that only the function decides.
create function test.verify(source text, wanted boolean, shift interval default '0') returns void language plpgsql as $f$
declare v record;
begin
  select id, at into v from test.scouted_at where key = source;
  perform public.verify_scout(v.id, wanted, v.at + shift);
end $f$;
create view test.scouted_at with (security_invoker = false) as select source_id as key, id, scouted_at as at from public.tournaments;
grant select on test.scouted_at to public;
select test.fails('cannot double-check: ' || a, a, $q$ select test.verify('a', true) $q$, '42501', '%not allowed%')
from unnest(array['anon', 'anon +viewonly', 'viewer', 'stranger', 'owner aal1', 'editor revoked', 'viewer +canedit', 'stranger +canedit']) as a;
select test.fails('nothing to double-check', 'editor', $q$ select test.verify('i', true) $q$, '22023', '%no results%');
select test.fails('double-check of an unknown tournament', 'editor', 'select public.verify_scout(gen_random_uuid(), true, now())', '22023', '%no longer%');
select test.fails('double-check of older results', 'editor', $q$ select test.verify('a', true, '-1 second') $q$, '22023', '%new results%');
select test.fails('double-check without saying which', 'editor', $q$ select test.verify('a', true, null) $q$, '22023', '%new results%');
select test.rows('double-checks', 'anon +canedit', $q$ select test.verify('a', true) $q$, 1);
select test.value('who and when', a, $q$ select concat(verified_by, '|', verified_at > scouted_at, '|', updated_at >= verified_at) from public.tournaments where source_id = 'a' $q$, id::text || '|t|t')
from test.people, unnest(array['viewer', 'anon +viewonly']) as a where who = 'link:canedit';
select test.rows('again', 'owner', $q$ select test.verify('a', true) $q$, 1);
select test.value('the first one stays', 'owner', $q$ select verified_by from public.tournaments where source_id = 'a' $q$, id::text) from test.people where who = 'link:canedit';
select test.rows('takes the check back', 'editor', $q$ select test.verify('a', false) $q$, 1);
select test.value('no longer double-checked', 'viewer', $q$ select concat(verified_by, verified_at) from public.tournaments where source_id = 'a' $q$, '');
select test.rows('double-checks as a person', 'editor', $q$ select test.verify('a', true) $q$, 1);
select test.fails('nobody writes the check directly', 'owner', $q$ update public.tournaments set verified_at = now() $q$, '42501');
select test.rows('a preview', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, true) from test.scout $q$, 1);
select test.rows('an empty list', 'owner', $q$ select public.import_scout(test.t('a'), '[]', false) $q$, 1);
select test.value('leave the check', 'viewer', $q$ select right(verified_by::text, 1) from public.tournaments where source_id = 'a' $q$, '2');
select test.rows('a new scout is asked for', 'editor', $q$ select public.request_scout(test.t('a'), true) $q$, 1);
select test.rows('and taken back', 'editor', $q$ select public.request_scout(test.t('a'), false) $q$, 1);
select test.value('the old results stay', 'owner', $q$ select scout from public.tournaments where source_id = 'a' $q$, 'done');
select test.rows('asked for again', 'editor', $q$ select public.request_scout(test.t('a'), true) $q$, 1);
select test.value('a new scout starts afresh', 'owner', $q$ select public.import_scout(test.t('a'), '[{"draw": "18s", "name": "Scout Known", "country": "USA", "utr": 9.6}]', false) $q$, '{"kept": 0, "players": 1, "updated": 1, "inserted": 0, "unchanged": 0, "other_country": []}');
select test.value('new results are not double-checked', 'viewer', $q$ select concat(verified_by, verified_at) from public.tournaments where source_id = 'a' $q$, '');
select test.value('only the new change', 'owner', $q$ select string_agg(changes::text, ' ') from public.scouted_players $q$, '{"utr": [9.50, 9.60]}');
select test.value('no entry list yet', 'owner', $q$ select public.import_scout(test.t('i'), '[]', false) ->> 'players' $q$, '0');
select test.value('is remembered', 'owner', $q$ select scout from public.tournaments where source_id = 'i' $q$, 'no list');
select test.value('an empty list never clears results', 'owner', $q$ select public.import_scout(test.t('a'), '[]', false) ->> 'players' $q$, '0');
select test.value('they are still there', 'owner', $q$ select concat(scout, scouted_count, (select count(*) from public.scouted_players)) from public.tournaments where source_id = 'a' $q$, 'done11');
select test.fails('scout rejects ' || m, 'owner', format('select public.import_scout(test.t(''i''), %L, false)', '[{"draw": "18s", "name": "Good Row"}, ' || j || ']'), '22023', 'Row 2: ' || m)
from (values ('%no such draw%', '{"draw": "16s", "name": "X"}'), ('%no such draw%', '{"name": "X"}'), ('%name is missing%', '{"draw": "18s"}'), ('%unknown column%', '{"draw": "18s", "name": "X", "status": "Texted"}'),
  ('%unknown column%', '{"draw": "18s", "name": "X", "notes": "x"}'), ('%utr must%', '{"draw": "18s", "name": "X", "utr": 17}'), ('%class_year must%', '{"draw": "18s", "name": "X", "class_year": 28}'),
  ('%country must%', '{"draw": "18s", "name": "X", "country": "us"}'), ('%committed must%', '{"draw": "18s", "name": "X", "committed": "maybe"}'), ('%valid handle%', '{"draw": "18s", "name": "X", "instagram": "a b"}'), ('%not a player%', '5')) as x(m, j);
select test.fails('scout of an unknown tournament', 'owner', $q$ select public.import_scout(gen_random_uuid(), '[]', false) $q$, '22023', '%not in the list%');
select test.fails('scout rejects ' || q, 'owner', format('select public.import_scout(test.t(''i''), %s, false)', q), '22023', '%list of at most%') from unnest(array['null', '''{}''']) as q;
select test.rows('a deleted player', 'owner', $q$ delete from public.players where name = 'Scout Known' $q$, 1);
select test.rows('leaves the results too', 'owner', 'select * from public.scouted_players', 0);
delete from public.players where name like 'Scout%';

-- ------------------------------------------------------ corrections by hand ----
insert into public.players (name, country, class_year, committed, college, instagram) values
  ('Fix Not', 'USA', 2027, true, 'Wrong State', null), ('Fix Year', 'USA', 2027, false, null, null), ('Fix Plain', 'USA', 2027, false, null, null),
  ('Fix College', 'USA', 2027, true, 'Wrong State', null), ('Fix Oops', 'USA', 2027, false, null, 'fix.oops'), ('Fix Abroad', 'ESP', 2027, false, null, null);
select test.value('nothing counts as corrected without a person', 'viewer', $q$ select count(*) from public.players where name like 'Fix%' and kept <> '{}' $q$, '0');
select test.rows('not committed after all', 'anon +canedit', $q$ update public.players set committed = false where name = 'Fix Not' $q$, 1);
select test.rows('another year', 'editor', $q$ update public.players set class_year = 2029 where name in ('Fix Year', 'Fix Abroad') $q$, 2);
select test.rows('another college', 'owner', $q$ update public.players set college = 'Right State' where name = 'Fix College' $q$, 1);
select test.rows('committed by mistake', 'editor', $q$ update public.players set committed = true where name = 'Fix Oops' $q$, 1);
select test.rows('and back', 'editor', $q$ update public.players set committed = false where name = 'Fix Oops' $q$, 1);
select test.rows('no Instagram', 'editor', $q$ update public.players set instagram = null where name = 'Fix Oops' $q$, 1);
select test.rows('status, notes and UTR are no corrections', 'editor', $q$ update public.players set status = 'Texted', notes = 'x', utr = 5 where name = 'Fix Plain' $q$, 1);
select test.rows('added by hand', 'editor', $q$ insert into public.players (name, country, class_year) values ('Fix Added', 'USA', 2030) $q$, 1);
select test.value('what is kept', 'viewer', $q$ select string_agg(concat_ws(' ', name, kept), ' | ' order by name) from public.players where name like 'Fix%' $q$,
  'Fix Abroad {"class_year": 2027} | Fix Added {"class_year": null} | Fix College {"college": "Wrong State"} | Fix Not {"committed": true} | Fix Oops {"instagram": "fix.oops"} | Fix Plain {} | Fix Year {"class_year": 2027}');
select test.fails('nobody writes kept: ' || a, a, $q$ update public.players set kept = '{}' where name = 'Fix Not' $q$, '42501') from unnest(array['owner', 'editor', 'anon +canedit']) as a;
create table test.fix as select $q$[
  {"draw": "18s", "name": "Fix Not", "country": "USA", "utr": 7, "class_year": 2027, "committed": true, "college": "Wrong State"},
  {"draw": "18s", "name": "Fix Year", "country": "USA", "utr": 7, "class_year": 2027, "committed": true, "college": "New State"},
  {"draw": "18s", "name": "Fix Plain", "country": "USA", "utr": 7, "class_year": 2028},
  {"draw": "18s", "name": "Fix College", "country": "USA", "class_year": 2027, "committed": true, "college": "Wrong State"},
  {"draw": "18s", "name": "Fix Oops", "country": "USA", "class_year": 2027, "committed": true, "college": "New State", "instagram": "fix.oops"},
  {"draw": "18s", "name": "Fix Abroad", "country": "USA", "class_year": 2027},
  {"draw": "18s", "name": "Fix Added", "country": "USA", "class_year": 2030}]$q$::text as rows;
grant select on test.fix to public;
create table test.fixed as select 'Fix Abroad/2029/f//U18/ Fix Added/2030/f//U18/ Fix College/2027/t/Right State/U18/ Fix Not/2027/f/Wrong State/U18/7.00 Fix Oops/2027/t/New State/U18/ Fix Plain/2028/f//U18/7.00 Fix Year/2029/t/New State/U18/7.00'::text as want;
select test.value('preview counts the corrections', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, true) from test.fix $q$, '{"kept": 4, "players": 7, "updated": 4, "inserted": 0, "unchanged": 3, "other_country": [6]}');
select test.value('scout with corrections', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, false) from test.fix $q$, '{"kept": 4, "players": 7, "updated": 4, "inserted": 0, "unchanged": 3, "other_country": [6]}');
select test.value('corrections stay, the rest is updated', 'viewer',
  $q$ select string_agg(concat(name, '/', class_year, '/', committed, '/', college, '/', age_group, '/', utr), ' ' order by name) from public.players where name like 'Fix%' $q$, want) from test.fixed;
select test.value('an emptied Instagram stays empty', 'viewer', $q$ select instagram is null from public.players where name = 'Fix Oops' $q$, 'true');
select test.value('the results say what was not used', 'anon +viewonly', $q$ select string_agg(concat_ws(' ', name, not_used), ' | ' order by name) from public.scouted_players where not_used <> '{}' $q$,
  'Fix Abroad {"class_year": 2027} | Fix College {"college": "Wrong State"} | Fix Not {"college": "Wrong State", "committed": true} | Fix Year {"class_year": 2027}');
select test.rows('corrected after the scout', 'editor', $q$ update public.players set class_year = 2027 where name = 'Fix Plain' $q$, 1);
select test.value('the same file again', 'owner', $q$ select public.import_scout(test.t('a'), rows::jsonb, false) ->> 'kept' from test.fix $q$, '5');
select test.value('does not bring it back', 'viewer', $q$ select concat_ws(' ', p.class_year, s.changes, s.not_used) from public.players p join public.scouted_players s on s.player_id = p.id where p.name = 'Fix Plain' $q$,
  '2027 {"utr": [5.00, 7.00]} {"class_year": 2028}');
select test.value('a list import keeps them too', 'owner', $q$ select public.import_players('[{"name": "Fix Not", "country": "USA", "committed": true}, {"name": "Fix Oops", "country": "USA", "instagram": "fix.oops"}]') $q$, '{"updated": 0, "inserted": 0, "unchanged": 2}');
select test.rows('agrees again', 'editor', $q$ update public.players set committed = true where name = 'Fix Not' $q$, 1);
select test.value('then nothing is kept', 'viewer', $q$ select kept from public.players where name = 'Fix Not' $q$, '{}');
begin;
select test.value('an import', 'owner', $q$ select public.import_players('[{"name": "Fix Later", "class_year": 2028}]') ->> 'inserted' $q$, '1');
select test.rows('and a person in one transaction', 'owner', $q$ update public.players set class_year = 2029 where name = 'Fix Later' $q$, 1);
commit;
select test.value('are told apart', 'viewer', $q$ select kept from public.players where name = 'Fix Later' $q$, '{"class_year": 2028}');
delete from public.players where name like 'Fix%';

-- ----------------------------------------------------------------- audit log ----
select test.value('player history: actor, action, before and after', 'owner',
  $q$ select string_agg(concat_ws('/', a.action, right(a.actor::text, 1), a.before ->> 'version', a.after ->> 'version', a.after ->> 'status'), ' ' order by a.id)
      from public.audit_log a join public.players p on p.id = a.player_id where p.country = 'NOR' $q$,
  'insert/2/1/Not texted update/2/1/2/Texted update/1/2/3/Texted');
select test.rows('deletes one player', 'owner', $q$ delete from public.players where name = 'Mia Madeup' $q$, 1);
select test.value('delete is logged with the old row', 'owner',
  $q$ select concat_ws('|', action, right(actor::text, 1), before ->> 'name', after is null) from public.audit_log order by id desc limit 1 $q$,
  'delete|1|Mia Madeup|t');
select test.value('member changes are logged', 'owner',
  $q$ select string_agg(concat_ws('/', coalesce(right(actor::text, 1), 'system'), before ->> 'role', after ->> 'role', after ->> 'active'), ' ' order by id)
      from (select * from public.audit_log where action = 'member' order by id limit 5) as a $q$,
  'system/owner/true 1/editor/false 1/editor/editor/true 1/viewer/false 1/viewer/viewer/true');
select test.rows('refused changes are not logged', 'owner', $q$ select * from public.audit_log where after ->> 'name' in ('Not Allowed', 'Good Row', 'Forged Person') $q$, 0);

-- An account deleted in Supabase takes its membership with it.
delete from auth.users where email = 'former@example.com';
select test.rows('deleted account is no longer a member', 'owner', $q$ select * from public.members where display_name = 'Fay Former' $q$, 0);
select test.value('and that is logged', 'owner', $q$ select action || (before ->> 'display_name') from public.audit_log order by id desc limit 1 $q$, 'memberFay Former');

-- The nightly UTR update.
do $$
declare got text; alert text;
begin
  perform test.become('owner');
  got := public.set_utr_key(true);
  alert := public.set_alert_key(true);
  perform test.done();
  insert into test.headers values ('utr', jsonb_build_object('x-utr-key', got)::text, got),
    ('badutr', jsonb_build_object('x-utr-key', repeat('c', 64))::text, repeat('c', 64)),
    ('utrasalert', jsonb_build_object('x-alert-key', got)::text, got),
    ('alert2', jsonb_build_object('x-alert-key', alert)::text, alert), ('alertasutr', jsonb_build_object('x-utr-key', alert)::text, alert);
end $$;
select test.fails('no utr batch', a, 'select * from public.utr_batch()', '42501', '%')
from unnest(array['anon', 'anon +badutr', 'anon +utrasalert', 'anon +alertasutr', 'owner', 'editor', 'service +utr']) as a;
select test.fails('no utr saving', a, $q$ select public.save_utrs('[]') $q$, '42501', '%')
from unnest(array['anon', 'anon +badutr', 'anon +canedit', 'owner', 'service +utr']) as a;
select test.rows('the utr key sees no ' || t, 'anon +utr', 'select * from public.' || t, 0) from unnest(array['players', 'tournaments', 'scouted_players']) as t;
select test.fails('the utr key cannot add players', 'anon +utr', $q$ insert into public.players (name) values ('Not Allowed') $q$, '42501');
select test.value('a 25th of the list', 'anon +utr',
  'select count(*) = (select count(*) from public.utr_batch()) and count(*) > 0 from public.utr_batch()', 'true');
create temp table utr_test as
  select c.player_id as id, p.utr, p.status, p.notes, p.class_year, row_number() over (order by c.player_id) as n
  from private.utr_checks c join public.players p on p.id = c.player_id
  where c.issued_at > 'epoch';
grant select on utr_test to anon, authenticated;
update public.players set utr = 5 where id in (select id from utr_test);
select test.value('a small change is saved', 'anon +utr',
  $q$ select public.save_utrs((select jsonb_agg(jsonb_build_object('id', id, 'utr', 5.4)) from utr_test where n = 1)) ->> 'updated' $q$, '1');
select test.value('only the utr moved', 'owner',
  $q$ select p.utr = 5.4 and p.status = t.status and p.notes = t.notes and p.class_year is not distinct from t.class_year
      from public.players p join utr_test t using (id) where t.n = 1 $q$, 'true');
select test.value('each player once a night', 'anon +utr',
  $q$ select public.save_utrs((select jsonb_agg(jsonb_build_object('id', id, 'utr', 5.9)) from utr_test where n = 1)) ->> 'updated' $q$, '0');
select test.value('not handed out, not touched', 'anon +utr',
  $q$ select public.save_utrs('[{"id": "00000000-0000-4000-8000-0000000000ff", "utr": 9}]') ->> 'updated' $q$, '0');
select test.fails('nonsense is refused', 'anon +utr', $q$ select public.save_utrs('[{"id": "x", "utr": 9}]') $q$, '22023', '%');
select test.value('the report starts empty', 'owner', $q$ select public.utr_report() -> 'look' $q$, '[]');
update private.utr_checks set checked_at = null, result = null where player_id = (select id from utr_test where n = 1);
select test.value('a big change is held', 'anon +utr',
  $q$ select public.save_utrs((select jsonb_agg(jsonb_build_object('id', id, 'utr', 9)) from utr_test where n = 1)) ->> 'big change' $q$, '1');
select test.value('and not saved', 'owner', $q$ select p.utr from public.players p join utr_test t using (id) where t.n = 1 $q$, '5.40');
select test.value('and reported', 'owner', $q$ select jsonb_array_length(public.utr_report() -> 'look') $q$, '1');
select test.value('not late', 'anon +alert2', 'select public.utr_late()', 'false');
update private.utr_key set created_at = now() - interval '9 days';
update private.utr_checks set checked_at = now() - interval '4 days' where checked_at is not null;
select test.value('late after 3 quiet days', 'anon +alert2', 'select public.utr_late()', 'true');
select test.fails('the utr key cannot ask that', 'anon +utr', 'select public.utr_late()', '42501', '%');
-- A UTR that an import just brought goes to the back of the line.
delete from private.utr_checks;
select test.value('imports a new player with a utr', 'owner',
  $q$ select public.import_players('[{"name": "Fiona Fresh", "country": "USA", "utr": 8, "age_group": "U18"}]') ->> 'inserted' $q$, '1');
select test.note('she is marked as fresh', fresh_at is not null and checked_at is null and issued_at = 'epoch', 'utr_checks')
from private.utr_checks c join public.players p on p.id = c.player_id where p.name = 'Fiona Fresh';
select test.value('and tonight still has its batch, without her', 'anon +utr',
  $q$ select count(*) > 0 and count(*) filter (where name = 'Fiona Fresh') = 0 from public.utr_batch() $q$, 'true');
create temp table fresh_test as
  select p.id, p.name, p.country from private.utr_checks c join public.players p on p.id = c.player_id
  where c.issued_at > now() - interval '1 hour' order by p.id limit 1;
grant select on fresh_test to anon, authenticated;
select test.value('imports a utr for one of tonight''s players', 'owner',
  $q$ select public.import_players((select jsonb_agg(jsonb_build_object('name', name, 'country', country, 'utr', 6, 'age_group', 'U18')) from fresh_test)) ->> 'inserted' $q$, '0');
select test.value('that player is no longer handed out', 'anon +utr',
  'select count(*) from public.utr_batch() where id in (select id from fresh_test)', '0');
select test.value('and a late answer is ignored', 'anon +utr',
  $q$ select public.save_utrs((select jsonb_agg(jsonb_build_object('id', id, 'utr', 6.3)) from fresh_test)) ->> 'updated' $q$, '0');
select test.value('an import is not a run of the update', 'owner', $q$ select public.utr_report() ->> 'last_run' is null $q$, 'true');
delete from private.utr_checks;
insert into private.utr_checks (player_id, issued_at, fresh_at)
  select id, 'epoch', case when name = 'Fiona Fresh' then now() - interval '25 days' else now() end from public.players;
select test.value('due again after four weeks', 'anon +utr', $q$ select string_agg(name, ',') from public.utr_batch() $q$, 'Fiona Fresh');
select test.value('turns it off', 'owner', 'select public.set_utr_key(false) is null', 'true');
select test.fails('the utr key is dead', 'anon +utr', 'select * from public.utr_batch()', '42501', '%does not work%');

-- The read-only key for the player list.
do $$
declare got text;
begin
  perform test.become('owner');
  got := public.set_list_key(true);
  perform test.done();
  insert into test.headers values ('list', jsonb_build_object('x-list-key', got)::text, got),
    ('badlist', jsonb_build_object('x-list-key', repeat('d', 64))::text, repeat('d', 64));
end $$;
select test.fails('no player list', a, 'select public.read_player_list()', '42501', '%')
from unnest(array['anon', 'anon +badlist', 'anon +alert2', 'owner', 'editor', 'service +list']) as a;
select test.fails('only the owner makes that key', a, 'select public.set_list_key(true)', '42501', '%') from unnest(array['anon', 'editor', 'viewer']) as a;
create temp table list_size as select count(*) as n from public.players;
grant select on list_size to anon;
select test.value('the whole list', 'anon +list',
  $q$ select (r ->> 'count')::int = n and jsonb_array_length(r -> 'players') = n from public.read_player_list() r, list_size $q$, 'true');
select test.value('name, country and utr only', 'anon +list',
  $q$ select string_agg(k, ',' order by k) from jsonb_object_keys(public.read_player_list() -> 'players' -> 0) k $q$, 'country,name,utr');
select test.rows('the list key sees no ' || t, 'anon +list', 'select * from public.' || t, 0) from unnest(array['players', 'tournaments', 'scouted_players']) as t;
select test.fails('the list key cannot add players', 'anon +list', $q$ insert into public.players (name) values ('Not Allowed') $q$, '42501');
select test.value('and it cannot write', 'owner', $q$ select provolatile from pg_proc where proname = 'read_player_list' $q$, 's');
select test.value('turns the list key off', 'owner', 'select public.set_list_key(false) is null', 'true');
select test.fails('the list key is dead', 'anon +list', 'select public.read_player_list()', '42501', '%does not work%');

-- Uploads from the lookups.
do $$
declare got text;
begin
  perform test.become('owner');
  got := public.set_upload_key(true);
  perform test.done();
  insert into test.headers values ('up', jsonb_build_object('x-upload-key', got)::text, got),
    ('badup', jsonb_build_object('x-upload-key', repeat('e', 64))::text, repeat('e', 64));
end $$;
select test.fails('no upload', a, $q$ select public.upload_batch('[{"name": "No One"}]', '{}') $q$, '42501', '%')
from unnest(array['anon', 'anon +badup', 'anon +alert2', 'owner', 'editor', 'service +up']) as a;
select test.fails('no undo', a, 'select public.undo_upload(1)', '42501', '%') from unnest(array['anon', 'anon +badup', 'owner', 'service +up']) as a;
select test.fails('only the owner makes that key', a, 'select public.set_upload_key(true)', '42501', '%') from unnest(array['anon', 'editor', 'viewer']) as a;
insert into public.players (name, country, utr, status, notes) values ('Upton Known', 'USA', 5, 'Texted', 'keep me');
create temp table up_size as select count(*) as n from public.players;
create temp table up_rows as select '[{"name": "Upload Newgirl", "country": "USA", "utr": 7.5, "age_group": "U18", "committed": false, "instagram": "made.up"},
  {"name": "Upton Known", "country": "USA", "utr": 6.25}]'::text as r;
grant select on up_size, up_rows to anon, authenticated;
select test.fails('no status', 'anon +up', $q$ select public.upload_batch('[{"name": "Ann Status", "status": "Texted"}]', '{}') $q$, '22023', '%status or notes%');
select test.fails('no notes', 'anon +up', $q$ select public.upload_batch('[{"name": "Ann Notes", "notes": "x"}]', '{}') $q$, '22023', '%status or notes%');
select test.fails('other country stops everything', 'anon +up',
  $q$ select public.upload_batch('[{"name": "Fine Girl", "country": "USA"}, {"name": "Upton  Known", "country": "ESP"}]', '{"new": 2, "updated": 0}') $q$, '22023', '%another country%');
select test.fails('twice in one file', 'anon +up',
  $q$ select public.upload_batch('[{"name": "Fine Girl"}, {"name": "fine girl"}]', '{"new": 2, "updated": 0}') $q$, '22023', '%twice%');
select test.fails('counts that differ stop everything', 'anon +up',
  $q$ select public.upload_batch((select r::jsonb from up_rows), '{"new": 2, "updated": 0}') $q$, '22023', '%would add 1 and update 1%');
select test.value('and nothing was added', 'owner', 'select count(*) = (select n from up_size) from public.players', 'true');
select test.value('uploads', 'anon +up',
  $q$ select concat_ws('/', r ->> 'inserted', r ->> 'updated', (r ->> 'upload') is not null)
      from public.upload_batch((select r::jsonb from up_rows), '{"new": 1, "updated": 1}') r $q$, '1/1/t');
select test.value('status and notes stay', 'owner', $q$ select concat_ws('/', utr, status, notes) from public.players where name = 'Upton Known' $q$, '6.25/Texted/keep me');
select test.value('safe to run twice', 'anon +up',
  $q$ select concat_ws('/', r ->> 'inserted', r ->> 'updated', r ->> 'upload') from public.upload_batch((select r::jsonb from up_rows), '{"new": 1, "updated": 1}') r $q$, '0/0');
select test.rows('the upload key sees no ' || t, 'anon +up', 'select * from public.' || t, 0) from unnest(array['players', 'tournaments', 'scouted_players']) as t;
create temp table up_id as select max(id) as id from private.uploads;
grant select on up_id to anon;
select test.value('undo', 'anon +up',
  $q$ select concat_ws('/', r ->> 'removed', r ->> 'put_back', r ->> 'left_alone') from up_id, public.undo_upload(up_id.id) r $q$, '1/1/0');
select test.value('back as before', 'owner',
  $q$ select (select count(*) from public.players) = (select n from up_size) and (select utr = 5 and status = 'Texted' from public.players where name = 'Upton Known') $q$, 'true');
select test.fails('only once', 'anon +up', 'select public.undo_upload((select id from up_id))', '22023', '%no such upload%');
select test.value('uploads again', 'anon +up',
  $q$ select public.upload_batch((select r::jsonb from up_rows), '{"new": 1, "updated": 1}') ->> 'inserted' $q$, '1');
update public.players set notes = 'a coach wrote' where name = 'Upload Newgirl';
select test.value('undo leaves a touched player', 'anon +up',
  $q$ select concat_ws('/', r ->> 'removed', r ->> 'put_back', r ->> 'left_alone') from public.undo_upload((select id from up_id) + 1) r $q$, '0/1/1');
select test.value('a confirmed different person is added', 'anon +up',
  $q$ select public.upload_batch('[{"name": "Upton  Known", "country": "ESP", "separate": true}]', '{"new": 1, "updated": 0}') ->> 'inserted' $q$, '1');
select test.value('turns the upload key off', 'owner', 'select public.set_upload_key(false) is null', 'true');
select test.fails('the upload key is dead', 'anon +up', $q$ select public.upload_batch('[{"name": "No One"}]', '{}') $q$, '42501', '%does not work%');

-- Scouts run by the owner's computer: the list key reads what is asked, the upload key answers it.
do $$
declare l text; u text;
begin
  perform test.become('owner');
  l := public.set_list_key(true);
  u := public.set_upload_key(true);
  perform test.done();
  insert into test.headers values ('slist', jsonb_build_object('x-list-key', l)::text, l), ('sup', jsonb_build_object('x-upload-key', u)::text, u);
end $$;
update public.tournaments set scout = null, scouted_count = 0, requested_at = null where id = test.t('i');
delete from public.scouted_players where tournament_id = test.t('i');
create temp table sc as select test.t('i') as id, (select draws[1] from public.tournaments where id = test.t('i')) as draw;
grant select on sc to anon;
select test.fails('no request list', a, 'select public.read_scout_requests()', '42501', '%')
from unnest(array['anon', 'anon +sup', 'owner', 'editor', 'service +slist']) as a;
select test.fails('no scout upload', a, $q$ select public.upload_scout(gen_random_uuid(), '[]') $q$, '42501', '%')
from unnest(array['anon', 'anon +slist', 'owner', 'editor', 'service +sup']) as a;
select test.fails('nobody asked for it', 'anon +sup', $q$ select public.upload_scout((select id from sc), '[]') $q$, '22023', '%nobody is asking%');
update public.tournaments set scout = 'requested', requested_at = now() where id = test.t('i');
select test.value('the request is listed', 'anon +slist',
  $q$ select count(*) = 1 from jsonb_array_elements(public.read_scout_requests()) r, sc where (r ->> 'id')::uuid = sc.id $q$, 'true');
select test.fails('one bad row stops everything', 'anon +sup',
  $q$ select public.upload_scout(sc.id, jsonb_build_array(jsonb_build_object('draw', sc.draw, 'name', 'Scoutup Good'), jsonb_build_object('draw', sc.draw, 'name', 'Scoutup Bad', 'status', 'Texted'))) from sc $q$,
  '22023', '%unknown column%');
select test.value('the answer is saved', 'anon +sup',
  $q$ select concat_ws('/', r ->> 'inserted', (r ->> 'upload') is not null)
      from sc, public.upload_scout(sc.id, jsonb_build_array(jsonb_build_object('draw', sc.draw, 'name', 'Scoutup Good', 'country', 'USA', 'utr', 7))) r $q$, '1/t');
select test.value('and the tournament is done', 'owner', $q$ select concat_ws('/', scout, scouted_count) from public.tournaments where id = test.t('i') $q$, 'done/1');
select test.fails('not twice', 'anon +sup', $q$ select public.upload_scout((select id from sc), '[]') $q$, '22023', '%nobody is asking%');
create temp table sc_up as select max(id) as id from private.uploads;
grant select on sc_up to anon;
select test.value('its players can be taken back', 'anon +sup',
  $q$ select public.undo_upload((select id from sc_up)) ->> 'removed' $q$, '1');

-- The status "Wrong Instagram".
insert into public.players (name, country, instagram) values ('Ivy Wronghandle', 'USA', 'made.up.wrong');
select test.rows('an editor marks a wrong instagram', 'editor', $q$ update public.players set status = 'Wrong Instagram' where name = 'Ivy Wronghandle' $q$, 1);
select test.value('an import leaves it alone', 'owner',
  $q$ select public.import_players('[{"name": "Ivy Wronghandle", "country": "USA", "utr": 4, "status": "Not texted", "instagram": "other.handle"}]') ->> 'updated' $q$, '1');
select test.value('status and handle stay', 'owner', $q$ select status || '/' || instagram from public.players where name = 'Ivy Wronghandle' $q$, 'Wrong Instagram/made.up.wrong');

-- ------------------------------------------------------- the catalog itself ----
select test.note('RLS is on: ' || relname, relrowsecurity
    and relforcerowsecurity = (select rolbypassrls from pg_roles where rolname = 'hosted_postgres'), 'enable/force')
from pg_class where oid in ('public.players'::regclass, 'public.members'::regclass, 'public.audit_log'::regclass, 'public.tournaments'::regclass, 'public.scouted_players'::regclass, 'private.update_key'::regclass, 'private.alert_key'::regclass, 'private.utr_key'::regclass, 'private.utr_checks'::regclass, 'private.list_key'::regclass, 'private.upload_key'::regclass, 'private.uploads'::regclass, 'private.coach_links'::regclass, 'private.link_changes'::regclass);
select test.note('no table or column privilege: ' || r || ' ' || c.relname || ' ' || p,
    not has_table_privilege(r, c.oid, p) and not (p <> 'DELETE' and p <> 'TRUNCATE' and p <> 'TRIGGER' and has_any_column_privilege(r, c.oid, p)), 'catalog')
from unnest(array['anon', 'service_role']) as r, pg_class c,
     unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) as p
where c.relnamespace in ('public'::regnamespace, 'private'::regnamespace) and c.relkind = 'r' and not (r = 'anon' and (c.relname = 'players' or (c.relname in ('tournaments', 'scouted_players') and p = 'SELECT')));
select test.note('anon on players: no ' || p, not has_table_privilege('anon', 'public.players', p), 'catalog')
from unnest(array['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) as p;   -- insert and update: by column only
select test.note('exactly the contract''s writable columns: ' || r || ' ' || p,
    (select string_agg(attname, ',' order by attnum) from pg_attribute
     where attrelid = 'public.players'::regclass and attnum > 0 and not attisdropped
       and has_column_privilege(r, attrelid, attnum, p))
    = 'name,country,utr,class_year,class_note,committed,college,instagram,status,notes,age_group', 'catalog')
from unnest(array['INSERT', 'UPDATE']) as p, unnest(array['anon', 'authenticated']) as r;
select test.note('function closed to service_role, to anon but for ten, fixed search_path: ' || p.proname,
    has_function_privilege('anon', p.oid, 'execute') = (p.proname in ('link_role', 'open_coach_link', 'people_names', 'request_scout', 'verify_scout', 'refresh_tournaments', 'open_scout_requests', 'read_player_list', 'read_scout_requests', 'upload_scout', 'upload_batch', 'undo_upload', 'utr_batch', 'save_utrs', 'utr_late')) and not has_function_privilege('service_role', p.oid, 'execute')
    and 'search_path=""' = any (p.proconfig), p.proconfig::text)
from pg_proc p where p.pronamespace in ('public'::regnamespace, 'private'::regnamespace);
select test.note('functions a signed-in user may call',
    string_agg(p.proname, ',' order by p.proname) = 'add_member,create_coach_link,has_role,import_players,import_scout,import_tournaments,list_coach_links,list_members_setup,people_names,replace_coach_link,request_scout,set_alert_key,set_coach_link,set_list_key,set_member,set_update_key,set_upload_key,set_utr_key,undo_link_changes,utr_report,verify_scout', string_agg(p.proname, ','))
from pg_proc p where p.pronamespace in ('public'::regnamespace, 'private'::regnamespace) and has_function_privilege('authenticated', p.oid, 'execute');
select test.note('index for updated_at polling', to_regclass('public.players_updated_at_idx') is not null, 'catalog');

-- Objects created later start closed.
set role hosted_postgres;
create table public.future_table (x int);
create function public.future_function() returns int language sql as 'select 1';
reset role;
select test.note('future table and function are closed to ' || r,
    not has_table_privilege(r, 'public.future_table', 'select') and not has_function_privilege(r, 'public.future_function()', 'execute'), 'catalog')
from unnest(array['anon', 'authenticated']) as r;

-- ------------------------------------------------------------------- result ----
do $$
declare
  bad text := (select string_agg(label || ' -> ' || detail, E'\n' order by n) from test.results where not ok);
begin
  if bad is not null then
    raise exception E'% of % checks FAILED:\n%', (select count(*) from test.results where not ok), (select count(*) from test.results), bad;
  end if;
end $$;
select count(*) as checks, count(*) filter (where ok) as passed from test.results;
