# Recruit Tracker

A private recruiting tracker for a small college tennis coaching staff: players by class year, with UTR, commitment, Instagram and contact status, shared live between coaches.

**This repository is public and contains no player data.** Players are stored only in a private Supabase database.

| Part | What it does |
|---|---|
| `docs/` | The website, served by GitHub Pages. Plain HTML, CSS and JavaScript: no build step and no third-party code. |
| `supabase/schema.sql` | The database: tables, access rules, history and import. |
| `supabase/tests.sql` | Tests of those rules, for an empty practice database only. |
| `tools/export_workbook.py` | Turns the original workbook into a CSV to import. Refuses to write it in this folder. |
| `tools/check_no_private_data.py` | Blocks player data, secret keys, coach links and email addresses. The hooks in `tools/hooks` run it on every commit, commit message and push. |
| `tests/mock_server.py` | A local practice server with invented players. |

## How it stays private

The website is only a window. The database decides on every request.

- **Coaches** open a personal private link, with no login. Anyone who has a link can see every player, and with an edit link can change them, until an owner turns it off or replaces it. The database stores only a fingerprint of each link.
- **Owners** sign in with a password and an authenticator code. Only they can delete, import, export, manage people and links, and see the history.

The key in `docs/config.js` is public by design. By itself it shows no players.

## Setting it up

Follow [SETUP.md](SETUP.md). The design is in [DESIGN.md](DESIGN.md).

## Trying it without real data

    python3 tests/mock_server.py

Then open http://127.0.0.1:8913/. The invented logins and coach links are at the top of that file.
