# Recruit tracker: design contract

A private recruiting tracker for a small college tennis coaching staff (2-6 people).
About 1,140 players, many of them minors. Confidentiality comes first.

## Architecture
- Static site in `docs/`, served by GitHub Pages from a PUBLIC repo (branch `main`, folder `/docs`). No build step, no CI, no third-party code.
- Data and login: Supabase (Postgres + Auth + PostgREST). The browser calls it with plain `fetch`; no SDK.
- The site and repo are public, so NO player data, emails, names of staff, or secret keys may ever be in this folder. Tests use invented players only.
- `docs/config.js` holds only the project URL and the *publishable* (anon) key, which are public by design. Database rules are the real protection; the UI is never trusted.

## Files and owners
| Path | Agent |
|---|---|
| `supabase/schema.sql`, `supabase/tests.sql` | Database |
| `docs/*` | Website |
| `tools/export_workbook.py`, `tools/check_no_private_data.py`, `tools/hooks/pre-commit`, `tests/mock_server.py`, `.gitignore`, `README.md`, `SETUP.md` | Tools |
Agents edit only their own files. Contract problem: report it, do not change the contract.

## Database
`public.players`
| column | type / rule |
|---|---|
| id | uuid pk default gen_random_uuid() |
| name | text, 1-120 chars, not null |
| name_key | text, set by trigger: lower, trimmed, single-spaced, accents folded |
| country | text, 3 uppercase letters or null |
| utr | numeric(4,2), 0-16.5, null ok |
| class_year | int 2000-2100, null = needs check |
| class_note | text <=500, null ok (why the class needs checking) |
| committed | boolean not null default false |
| college | text <=120, null ok |
| instagram | text null, handle without @, `^[A-Za-z0-9._]{1,30}$` |
| age_group | text, `U18` or `19-21`, empty = not sorted yet (tab of the spreadsheet view) |
| status | text not null default 'Not texted', one of: Not texted, Texted, Requested, Already in contact, Wrong, Wrong Instagram |
| notes | text not null default '', <=2000 |
| version | int not null default 1, +1 by trigger on update |
| created_at, updated_at | timestamptz, trigger |
| updated_by | uuid, trigger = auth.uid() (null for system) |

Unique (name_key, coalesce(country,'')).

`public.members`: user_id uuid pk -> auth.users on delete cascade, display_name (1-60), role ('owner','editor','viewer'), active boolean default false, created_at.
`public.audit_log`: id bigint identity, at, actor uuid, action ('insert','update','delete','member'), player_id uuid (no FK), before jsonb, after jsonb. Written only by triggers/functions.

Access:
- RLS enabled and forced where it does not break the definer functions. `anon` has no privilege on any table or function. Explicitly revoke Supabase's default grants, then grant the minimum.
- Every policy requires an ACTIVE member AND a session with `aal = 'aal2'` (authenticator code entered). Helper functions live in schema `private`, SECURITY DEFINER, `set search_path = ''`, fully qualified names.
- players: select = any member; insert, update = editor/owner; delete = owner. Column-level grants: clients may write only name, country, utr, class_year, class_note, committed, college, instagram, status, notes, age_group.
- members: select = any member. No direct writes.
- audit_log: select = owner. Nobody can update or delete it through the API.
- Deactivating a member takes effect on the next request, since the check reads the table live.

RPCs in `public` (each checks owner + aal2 itself, granted to `authenticated` only):
- `import_players(rows jsonb) returns jsonb {inserted, updated, unchanged}`: max 2,000 rows, keys = client-writable columns. New key => insert. Existing => update utr when given, and fill class_year/class_note/college/committed/instagram/age_group only where currently empty/false. NEVER overwrite status, notes or a filled value. Validates all rows; any bad row aborts all with its row number.
- `add_member(member_email text, member_name text, member_role text) returns void`: the auth user must already exist.
- `set_member(member_id uuid, member_role text, member_active boolean) returns void`: the last active owner cannot be demoted or deactivated.
Bootstrap: a commented statement at the end of schema.sql that the owner runs once in the SQL editor to make themselves the first owner.
`schema.sql` must run as one paste in the Supabase SQL editor and be safe to re-run.

## API as used by the site
Headers: `apikey`, `Authorization: Bearer <token>`.
- Login `POST /auth/v1/token?grant_type=password`; refresh `...?grant_type=refresh_token`; logout `POST /auth/v1/logout?scope=local`; user (with `factors`) `GET /auth/v1/user`; set password `PUT /auth/v1/user {password}`; reset mail `POST /auth/v1/recover?redirect_to=<site>`.
- Authenticator: `POST /auth/v1/factors {factor_type:"totp",friendly_name}` -> `{id,totp:{qr_code,secret,uri}}`; `POST /auth/v1/factors/{id}/challenge`; `POST /auth/v1/factors/{id}/verify {challenge_id,code}` -> new session (aal2); `DELETE /auth/v1/factors/{id}` for an unverified leftover.
- Invite/reset links land on the site with `#access_token=...&refresh_token=...&type=invite|recovery`: read it, remove it from the address bar at once, ask for a new password (min 12 chars), then continue to the authenticator step. A reset for a user with a verified factor needs the code before the password change.
- Players: `GET /rest/v1/players?select=*&order=id` in pages of 1000 (server caps rows; page until short). Live updates: every 15 s while visible, `updated_at=gt.<last seen, minus 5 s>`; full reload every 5 min for deletions.
- Update: `PATCH /rest/v1/players?id=eq.<id>&version=eq.<v>` with `Prefer: return=representation`. Zero rows = someone else changed it: fetch the new row, show it, tell the user, never silently overwrite.
- RPC: `POST /rest/v1/rpc/<name>`.

## Website
Menu bar: `Home` `Class lists` `Spreadsheet` `Tournaments`. A new visit starts at Home, which shows the name of the coach (login or coach link) and this week's and next week's tournaments with girls' 18s or 16s, Monday to Sunday by the date of the device (one that runs over both is listed once, under this week); when both are empty, also the next week that has any. In a week with only USTA or only ITF, a line says the other has none. A reload stays on the page; the Back button goes to the page before. Pages are kept in the browser history without changing the address, because a coach link lives there.
Tabs: `2026` `2027` `2028` `2029` `2030+` `Committed` `Older` `Needs check`, with counts. Each player is in exactly one: committed -> Committed; no class_year -> Needs check; <2026 -> Older; >2029 -> 2030+; else its year.
Inside EVERY tab: International / American buttons with counts (American = country USA). Remember tab and side for the visit.
Tools: name search (accent-insensitive), status filter, UTR min/max, sort by UTR or name. Search has an "All tabs" option.
Row: name, country, UTR, class, college (Committed), Instagram link (https://www.instagram.com/<handle>/), status select in color, notes, "updated by, when". class_note shows in Needs check. Edit dialog for all fields; add player; owner only: delete (with confirm), Import CSV (preview counts, then RPC), Export CSV, People (list/add/role/deactivate), History (audit log). Viewers see no edit controls.
Spreadsheet: a second interface for the players. Same rows, saving and filters, laid out like the Excel sheet: tabs `U18` `19-21` (players still available), `Committed`, and `No age group` when needed; whole row in the status color; headings sort; Status and Notes editable in the cells, the rest through Edit. Always light.
Status colors: Texted #C6EFCE, Requested #FFEB9C, Already in contact #BDD7EE, Wrong #FFC7CE, Wrong Instagram #F8CBAD, Not texted #D9D9D9, Committed #DCC8F2, dark text on all.
"Committed" in the status menu and filter is not a stored status: choosing it sets `committed`, which moves the player to the Committed tab. The contact status stays stored underneath; choosing another status clears `committed`.
Works well at 375 px wide (rows become cards) and on desktop; keyboard and screen-reader usable; light and dark. Calm styling, name in config: "Recruit Tracker". UCF black and gold, with a Pegasus on Home (owner's decision, 2027-01-01; replaces "no school branding").
Export columns = CSV columns below, all tabs.

Browser security: strict CSP meta (`default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src <supabase url>; form-action 'none'; base-uri 'none'`). No inline script/style, no eval, no innerHTML with data (textContent only). `referrer` no-referrer; `noindex`; robots.txt disallow. Refuse to run in a frame. Tokens in sessionStorage only; no player data in any browser storage. Auto sign-out after 30 min idle. Links use rel="noopener noreferrer". No analytics or fonts from elsewhere. CSV export neutralises formula cells.
If config.js still has placeholders show "Not set up yet".
connect-src: ships with `https://*.supabase.co`; SETUP tells the owner to narrow it to their project. For local tests the mock server rewrites config.js and the CSP while serving; files in docs/ carry no test switch.

## CSV (import and export), UTF-8 with header
`name,country,utr,class_year,age_group,class_note,committed,college,instagram,status,notes`
committed = yes/no; instagram exported as the full https URL, import accepts URL, @handle or handle.

## Workbook conversion
Source `~/Desktop/j60-utr/Instagram tracker.xlsx` (read only, never modified), both tabs, columns Name|Country|UTR Singles|Graduating Year|Commitment Status|Instagram|Status. Output `~/Desktop/j60-utr/website-import.csv`, outside this folder.
"No" -> committed no; "Yes - School" -> yes + college. Year not 4 digits -> class_year empty, text to class_note. Status blank or "American" -> Not texted; others kept. An Instagram cell that is not a handle -> empty.

## Amendments after the security review (these override the text above)
1. **People start switched off.** `add_member` inserts `active = false`. Order: owner creates the login and adds the person; the person signs in and sets up their authenticator, then sees "Almost done: ask the owner to turn on your access"; they confirm that to the owner by voice; the owner turns on access. `set_member` refuses to activate someone with no verified TOTP factor in `auth.mfa_factors` ("This person has not set up their authenticator yet."). The first-owner statement is run only after that person has enrolled on the site, and also requires a verified factor.
2. **Live session check.** `private.has_role` also requires a row in `auth.sessions` with id = the token's `session_id`, the same user and aal = 'aal2'. Sign-out and factor removal therefore end access at once; a person's own password change ends their other sessions but not the current one. A Supabase ban may not end sessions, so remove people by turning them off in People. schema.sql stops early with a clear message if its role cannot read `auth.sessions` and `auth.mfa_factors`.
3. **RPC `list_members_setup() returns table(user_id uuid, has_authenticator boolean)`**, owner only, for the People window.
4. **"Export for UTR lookup"** (owner menu): only `name,country,utr`; choice of tabs, default the class tabs 2026 to 2030+. The existing import accepts this three-column file.
5. CSV formula protection also covers leading whitespace, invisible characters and full-width `＝＋－＠`.
6. Git guard: `commit-msg` and `pre-push` hooks as well as `pre-commit`; fails closed when the workbook is missing.

## Amendment 7: coach links (owner's decision; overrides the text above where it differs)
Coaches use a personal private link with no login. Whoever holds a link has that coach's access, on any device, until the owner turns the link off or replaces it. Owners keep password + authenticator (amendments 1-3 still apply to every login).
- Link: `<site>#coach=<token>`. The token is 64 hex characters from two `gen_random_uuid()` values (244 random bits), made in the database and shown to the owner once. Only its sha256 is stored. The fragment stays in the address, so bookmarks and Add to Home Screen keep working; the token is never put in a query string, browser storage, log, message or the page text.
- `private.coach_links`: id uuid pk, display_name (1-60), role ('editor','viewer'), token_hash bytea unique, active boolean default true, created_at, last_opened_at, open_count int. No API access to the table.
- The site sends the token as the header `x-coach-link`, with the publishable key and no user token, so requests run as `anon`. `private.link_role()` / `private.link_id()` read `request.headers`, hash the token and look up an active link. A missing, malformed, unknown or inactive token means no access and never an error. A request that carries a signed-in user is judged only as that user.
- With a valid link: viewer = select players; editor = also insert and update players, same writable columns. Nothing else: no delete, import, export button, people, links or history. `anon` gets only the grants this needs; without a valid link it reads zero rows and changes nothing.
- updated_by and audit actor = the login's user id, or the link id.
- RPCs. For links: `open_coach_link() returns jsonb {id, display_name, role}` or null; also updates last_opened_at and open_count. For any member or valid link: `people_names() returns table(id uuid, display_name text)`, for "updated by". Owner only: `create_coach_link(link_name, link_role) returns jsonb {id, token}`, `replace_coach_link(link_id) returns text` (new token, old one stops at once), `set_coach_link(link_id, link_name, link_role, link_active)`, `list_coach_links()` (never token or hash). Link changes are audited without token or hash.
- Site: a `#coach=` address skips the sign-in screens and opens the tracker directly. Bad or switched-off link: "This link no longer works. Ask for a new one." If access ends while open, clear player data and show the same. No idle sign-out for links. If an owner session exists in that tab, the link still wins for that tab without destroying the session. A `#coach=` change while open is handled.
- Owner's People window: "Coach links" first (name, can edit / view only, last opened, on/off, New link, Copy link, a "Create link" form); logins for co-owners below it under "Owners with a login". Copy link is offered only right after creating or replacing. One line there: "Anyone with this link can open the list, so send it privately."

## Amendment 8: after the second security review
1. **Approval belongs to one phone.** `members.approved_at timestamptz`, set by `set_member` whenever access is turned on and by the first-owner statement. `has_role` also requires a verified TOTP factor of that user created no later than `approved_at`. `list_members_setup` adds `needs_approval boolean`: access is on, but there is no such factor while a newer verified one exists. Turning access on again (also when `active` is already true, with the role unchanged) renews `approved_at`; a role change alone never does. Upgrade: existing active members get `approved_at = now()` once, when the column is added.
2. **Limits for coach links.** One statement by a link may change at most 1 player, and a link may make at most 300 player changes (adds + edits) in any 60 minutes; above that: SQLSTATE `P0001`, message `This link has made too many changes. Try again later or tell the owner.` Logins are not limited.
3. **Undo.** Owner-only `undo_link_changes(link_id uuid, since timestamptz) returns jsonb {restored, removed, skipped}`. Atomic. Players the link added since then are removed, and players it edited go back to their values before its first edit since then. A player that someone else changed after the link's last change is left alone and counted in `skipped`. It is audited as the owner's change. The link must be switched off first.
4. Site: People > a link's row > "Undo changes" (only while it is off), asking for a start date and time and a confirm, then showing the three counts. A login that `needs_approval` shows "New phone: approve" with the same confirm as Turn on access.

## Amendment 9: Tournaments

- `tournaments` holds the USTA (junior Level 1, 2, 3 Open and Closed) and ITF junior calendars, `scouted_players` what a scout found, as it was that day. Everybody who may read players may read both; nobody writes them directly.
- `request_scout(tournament, wanted)`: owner, editor and "can edit" links. It only sets a mark (`scout`: null, `requested`, `done`, `no list`). The website itself never looks anything up; Claude does that on the owner's computer.
- `import_tournaments(rows)`: owner. Adds and refreshes. Upcoming tournaments missing from the file are removed, unless scouting has begun. Links may only point to playtennis.usta.com and www.world.tennis.
- `import_scout(tournament, rows, preview)`: owner. A preview works everything out and undoes it. Replaces UTR and class year, adds a commitment (never removes one) and its college, fills an empty class note, Instagram and age group; never touches status or notes. USTA lists have no nationality, so there a single player with the same name and no different class year (or a corrected one) counts as the same girl; the preview names those. An empty list marks "entry list not out".
- Menu > Import tournaments or scout reads the JSON files `{"kind": "tournaments" | "scout", ...}` that Claude makes. Such files hold player data: never in this project.
- `verify_scout(tournament, wanted, seen)`: owner, editor and "can edit" links mark the whole report as double-checked by a person (`verified_at`, `verified_by`) or take that back. `seen` is the `scouted_at` they looked at; older results are refused. New results remove the mark, a preview or an empty list does not. Everybody sees "✓ Double-checked by <name>, <date>" or "Not double-checked yet" in the list and on the results page.
- Corrections by hand stay. When a person (login or link) changes the class year, class note, committed mark, college, Instagram or age group, a trigger notes the earlier value in `players.kept` (`{"field": value before}`); going back to that value removes the note. `import_players` and `import_scout` leave such fields alone. Not the UTR: the newest one always counts. What a scout found but did not use is in `scouted_players.not_used` and shown under "What changed"; the counts have it as `kept`. On the first run the notes are worked out from the audit log. Nobody can write either column through the API.
- The results table uses the rows of the player list (`Row` in list.js): status, notes and Edit work there too, for the same roles. It shows and exports what the database says now; only "What changed" and deleted players are as the scout found them.
- Results can be exported to Excel and PDF by everyone who can see them, also with a view-only link (owner's decision). 18s and 16s are never mixed: a tab each in Excel, a section starting on its own page in the PDF. `docs/export.js` writes both files itself, without third-party code; text cells are stored as text, so none can run as a formula.
- Weekly update without a login: `set_update_key(wanted)` (owner) makes one key, of which only the hash is kept in `private.update_key`. `refresh_tournaments(rows)` accepts it in the `x-update-key` header and does the same as `import_tournaments`, but refuses a list that would remove more than 10 and more than a fifth of the upcoming tournaments. The key gives no access to players. The page shows when each list was last checked.
- Scout request emails (a look every 5 hours). Menu > Scout request emails makes a script with its own key (`set_alert_key(wanted)`, hash in `private.alert_key`), which the owner pastes into their own Google account (script.google.com). It calls `open_scout_requests()` with the `x-alert-key` header: name, dates, link and time of the open requests, not who asked and nothing about players. One email per request, only to that Google account's own address. The script text is in `docs/alerts.js`.
- Automatic upload (owner's decision: no approval, no sign-in). Menu > Automatic upload key (`set_upload_key`, hash in `private.upload_key`). `upload_batch(rows, expect)` is the CSV import with that key: all or nothing, at most 500 rows, no status or notes, nothing if a name is already there under another country or spelling (unless the row says `separate: true`: the owner confirmed a different person; the Mac script holds such a player back and uploads the rest), or if the counts differ from the expected ones. Each upload's changes are kept in `private.uploads`; `undo_upload(id)` takes back, for 7 days, what nobody touched since.
- Scouts run by themselves (owner's decision: a Scout press emails and the owner's Mac then runs it without asking). A scheduled task on that Mac looks every few hours with `read_scout_requests()` (player list key, read only) and returns the results with `upload_scout(tournament, rows)` (upload key): only for a tournament that is asked for, the same rules as the owner's own scout import, all or nothing; `undo_upload` takes the player changes back, the results page stays.
- Player list without an export (owner's request): Menu > Player list key (`set_list_key`, hash in `private.list_key`). `read_player_list()` with that key returns name, country and UTR of everybody and nothing else; it is `stable`, so it cannot write. A program on the owner's computer, outside this folder, turns it into the file the import step reads.
- Nightly UTR update (owner's decision: no approval, no Claude, about 9 p.m., everybody every 4 weeks). A plain program on the owner's computer, outside this folder, with its own key from Menu > Nightly UTR update (`set_utr_key`, hash in `private.utr_key`). `utr_batch()` gives it a 25th of the list, longest unchecked first; a UTR brought by an import or a scout counts as a check (`fresh_at`), so that player goes to the back; `save_utrs(rows)` takes only those, once each, and changes only the UTR. A change of more than 1.00, or a player who cannot be told apart, keeps the old UTR and is listed in that window (`utr_report()`). The email script calls `utr_late()` and warns after 3 days without answers.
