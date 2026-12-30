#!/usr/bin/env python3
"""Local stand-in for Supabase, for testing the website with invented players.

    /opt/anaconda3/bin/python3 tests/mock_server.py            # http://127.0.0.1:8913/
    ... --base /recruit-tracker/    serve the site under a folder, as GitHub Pages does
    ... --token-seconds 60          short access tokens, to exercise refresh

Serves docs/ and imitates the login and data addresses listed in DESIGN.md. While
serving, config.js and the connect-src rule in HTML are rewritten IN MEMORY to
point here; the files are not touched. Everything lives in memory: a restart
gives fresh data. It listens on 127.0.0.1 only and must never be put online.

TEST LOGINS (all invented; they exist nowhere else)
  email                   password                     authenticator key    what it is
  owner@example.test      mock-owner-baseline-41       JBSWY3DPEHPK3PXP     owner
  editor@example.test     mock-editor-dropshot-52      KRSXG5CTMVRXEZLU     editor
  viewer@example.test     mock-viewer-sideline-63      MFRGGZDFMZTWQ2LK     viewer
  inactive@example.test   mock-inactive-netcord-74     ONSWG4TFOQQHIZLT     deactivated editor
  newcoach@example.test   mock-newcoach-topspin-85     none: must enrol     added as editor, access not turned on
  stranger@example.test   mock-stranger-racquet-96     none: must enrol     login, not in the People list
  invited@example.test    none: use the invite link    none: must enrol     login, not in the People list

COACH LINKS (invented too; the only coach tokens the private-data guard lets through)
  can edit     http://127.0.0.1:8913/#coach=7e57ed177e57ed177e57ed177e57ed177e57ed177e57ed177e57ed177e57ed17
  view only    http://127.0.0.1:8913/#coach=7e570b5e7e570b5e7e570b5e7e570b5e7e570b5e7e570b5e7e570b5e7e570b5e
  turned off   http://127.0.0.1:8913/#coach=7e570ff07e570ff07e570ff07e570ff07e570ff07e570ff07e570ff07e570ff0

HELPERS for tests (not part of Supabase)
  GET  /__mock__/code?email=owner@example.test   current 6-digit code
  POST /__mock__/invite?email=...                makes an invite link
  GET  /__mock__/mail                            invite and reset links "sent" so far
  POST /__mock__/first-owner?email=...           the first-owner statement of schema.sql
  POST /__mock__/remove-factors?email=...        "Remove MFA factors" in the dashboard
  POST /__mock__/expire                          expires every access token now
  POST /__mock__/reset                           fresh data, everyone signed out

KNOWN DIFFERENCES from the real thing: the QR picture is a dummy (type the key
instead), there are no rate limits, and filters cover only simple column tests.
schema.sql is not run here: supabase/tests.sql is the test of the database rules.
"""
import argparse
import base64
import hashlib
import hmac
import json
import random
import re
import secrets
import struct
import sys
import threading
import time
import unicodedata
import uuid
from datetime import datetime, timedelta, timezone
from decimal import ROUND_HALF_UP, Decimal, InvalidOperation
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qsl, quote, unquote, urlencode, urlsplit

DOCS = Path(__file__).resolve().parent.parent / "docs"
KEY = "sb_publishable_mock_only_not_a_real_key"
MAX_ROWS = 1000
REUSE_SECONDS = 10          # an old refresh token still works this long after use
CHALLENGE_SECONDS = 300
LINK_CHANGES_PER_HOUR = 300
MAX_BODY = 8 * 1024 * 1024

WRITABLE = ("name", "country", "utr", "class_year", "class_note", "committed",
            "college", "instagram", "status", "notes", "age_group")
AGE_GROUPS = ("U18", "19-21")
CORRECTABLE = ("class_year", "class_note", "committed", "college", "instagram", "age_group")     # not the UTR
STATUSES = ("Not texted", "Texted", "Requested", "Already in contact", "Wrong", "Wrong Instagram")
ROLES = ("owner", "editor", "viewer")
COLUMNS = {
    "players": ("id", "name", "name_key") + WRITABLE[1:] +
               ("version", "created_at", "updated_at", "updated_by", "kept"),
    "members": ("user_id", "display_name", "role", "active", "created_at", "approved_at"),
    "audit_log": ("id", "at", "actor", "action", "player_id", "before", "after"),
    "tournaments": ("id", "source", "source_id", "name", "level", "starts", "ends", "city", "region", "country", "surface", "url", "draws",
                    "scout", "requested_at", "requested_by", "scouted_at", "scouted_count", "checked_at", "updated_at", "verified_at", "verified_by"),
    "scouted_players": ("tournament_id", "draw", "position", "player_id", "name", "country", "home", "utr", "class_year", "class_note",
                        "committed", "college", "instagram", "outcome", "changes", "not_used"),
}
LISTED = COLUMNS["tournaments"][1:13]      # what an import of tournaments brings
KINDS = {"verified_at": "time", "verified_by": "uuid", "checked_at": "time", "tournament_id": "uuid", "requested_by": "uuid", "requested_at": "time", "scouted_at": "time", "position": "number", "scouted_count": "number", "id": "uuid", "user_id": "uuid", "updated_by": "uuid", "actor": "uuid",
         "player_id": "uuid", "utr": "number", "class_year": "number",
         "version": "number", "committed": "bool", "active": "bool",
         "created_at": "time", "updated_at": "time", "at": "time", "approved_at": "time"}
TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
         ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml",
         ".txt": "text/plain; charset=utf-8", ".ico": "image/x-icon", ".png": "image/png",
         ".webmanifest": "application/manifest+json", ".json": "application/json"}

LOGINS = (  # email, password, authenticator key, name in People, role, active
    ("owner@example.test", "mock-owner-baseline-41", "JBSWY3DPEHPK3PXP", "Mock Owner", "owner", True),
    ("editor@example.test", "mock-editor-dropshot-52", "KRSXG5CTMVRXEZLU", "Mock Editor", "editor", True),
    ("viewer@example.test", "mock-viewer-sideline-63", "MFRGGZDFMZTWQ2LK", "Mock Viewer", "viewer", True),
    ("inactive@example.test", "mock-inactive-netcord-74", "ONSWG4TFOQQHIZLT", "Mock Inactive", "editor", False),
    ("newcoach@example.test", "mock-newcoach-topspin-85", None, "Mock New Coach", "editor", False),
    ("stranger@example.test", "mock-stranger-racquet-96", None, None, None, None),
    ("invited@example.test", None, None, None, None, None),
)

LINKS = (   # token, name, role, active
    ("7e57ed17" * 8, "Mock Coach Edit", "editor", True),
    ("7e570b5e" * 8, "Mock Coach View", "viewer", True),
    ("7e570ff0" * 8, "Mock Coach Off", "editor", False),
)


class ApiError(Exception):
    def __init__(self, status, body):
        super().__init__(status)
        self.status, self.body = status, body


def auth_error(status, code, message):
    return ApiError(status, {"code": status, "error_code": code, "msg": message})


def data_error(status, code, message):
    return ApiError(status, {"code": code, "details": None, "hint": None, "message": message})


def denied(message="Only an owner signed in with an authenticator code can do this."):
    return data_error(403, "42501", message)


def bad(message):
    return data_error(400, "22023", message)


def stamp(moment=None):
    return (moment or datetime.now(timezone.utc)).isoformat(timespec="microseconds")


def name_key(value):
    folded = unicodedata.normalize("NFKD", value)
    folded = "".join(c for c in folded if not "\u0300" <= c <= "\u036f")
    folded = folded.translate(str.maketrans("ØøŁłĐđÐðĦħŦŧı", "OoLlDdDdHhTti"))
    for old, new in (("ß", "ss"), ("ẞ", "ss"), ("Æ", "ae"), ("æ", "ae"), ("Œ", "oe"), ("œ", "oe")):
        folded = folded.replace(old, new)
    return re.sub(r"\s+", " ", folded.lower()).strip()


def totp(secret, step=None):
    """RFC 6238: SHA-1, 30 seconds, 6 digits."""
    step = int(time.time() // 30) if step is None else step
    key = base64.b32decode(secret + "=" * (-len(secret) % 8))
    digest = hmac.new(key, struct.pack(">Q", step), hashlib.sha1).digest()
    offset = digest[-1] & 15
    return f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7fffffff) % 1000000:06d}"


def token_hash(token):
    return hashlib.sha256(token.encode()).hexdigest()


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


# ------------------------------------------------------------- invented data --

def invented_tournaments():
    day = lambda n: (datetime.now(timezone.utc) + timedelta(days=n)).date().isoformat()
    usta = lambda n, name, level, start, length, city, state, draws: {
        "source": "USTA", "source_id": f"practice-{n}", "name": name, "level": level, "starts": day(start), "ends": day(start + length), "city": city,
        "region": state, "country": "USA", "surface": "Hard", "url": f"https://playtennis.usta.com/practice/{n}", "draws": draws}
    return [usta(1, "Practice Winter Nationals", "Level 1", 5, 6, "Testville", "FL", ["18s", "16s"]),
            usta(2, "Practice Open Girls 16s", "Level 2", 30, 2, "Mocktown", "TX", ["16s"]),
            usta(3, "Practice Closed Boys 14s", "Level 3 Closed", 40, 2, "Mocktown", "TX", []),
            usta(4, "Practice Autumn Open", "Level 3 Open", -60, 2, "Testville", "FL", ["18s"]),
            {"source": "ITF", "source_id": "J-PRACTICE-1", "name": "J60 Practice City", "level": "J60", "starts": day(12), "ends": day(17), "city": "Practice City",
             "region": "Spain", "country": "ESP", "surface": "Clay", "url": "https://www.world.tennis/en/practice/1/", "draws": ["18s"]}]


def invented_players():
    """About 1,200 players, repeatable, none real, some in every tab and side."""
    rng = random.Random(8913)
    start = ("Vel", "Dras", "Quor", "Mib", "Zan", "Tolv", "Pry", "Osk", "Fenn", "Ulm", "Griv", "Hax")
    middle = ("ka", "to", "wy", "li", "ru", "ne", "bo", "ze")
    end = ("mund", "vash", "dell", "quist", "rrin", "pova", "stad", "lune", "gorn", "xby")
    word = lambda: rng.choice(start) + rng.choice(middle) + rng.choice(end)
    groups = [("2026", 150), ("2027", 150), ("2028", 150), ("2029", 120), ("2030", 60),
              ("2031", 20), ("2033", 10), ("2025", 90), ("2022", 60), (None, 100), ("committed", 280)]
    players, used = [], set()
    for group, count in groups:
        for index in range(count):
            name = f"{word()} {word()}"
            while name in used:
                name = f"{word()} {word()}"
            used.add(name)
            committed = group == "committed"
            year = rng.choice((2025, 2026, 2027, None)) if committed else group and int(group)
            players.append({
                "name": name,
                "country": "USA" if index % 3 == 0 else rng.choice(("ESP", "FRA", "JPN", "CZE", "AUS", None)),
                "utr": None if index % 40 == 7 else round(rng.uniform(8.5, 12.5), 2),
                "class_year": year,
                "class_note": None if year else rng.choice(("No profile", "CHECK: two profiles, invented")),
                "committed": committed,
                "college": f"{word()} College" if committed and index % 20 else None,
                "instagram": f"mock_{len(players)}.test" if index % 2 else None,
                "status": rng.choice(STATUSES[:5]) if index % 2 else "Not texted",
                "notes": "Invented note." if index % 9 == 0 else "",
                "age_group": None if index % 30 == 11 else AGE_GROUPS[index // 2 % 2]})
    hostile = (
        ("<img src=x onerror=alert(1)>", "<b>bold</b> <script>alert(2)</script>"),
        ("<script>document.title='broken'</script>", "</td></tr></table>"),
        ("=HYPERLINK(\"http://example.test\",\"click\")", "=1+1"),
        ("+1+1", "+cmd"), ("-2+3", "-5"), ("@SUM(A1:A9)", "@note"),
        ("Robert'); DROP TABLE players;--", "it's \"quoted\", with commas,\nand a second line"),
        ("Zoë Ñandú-Øvergård", "accents: search for zoe nandu-overgard"),
        ("\u05d0\u05d1\u05d2 \u202eDesrever", "right-to-left text"),
        ("\U0001f3be Emoji Mock", "&lt;not a tag&gt; &amp;"),
        ("W" * 120, "n" * 2000),
        ("javascript:alert(3)", "\t=2+2 after a tab"),
    )
    for index, (name, note) in enumerate(hostile):
        players.append({
            "name": name, "country": "USA" if index % 2 else "ESP", "utr": 16.5 if index % 2 else 0,
            "class_year": (2026, 2027, None)[index % 3], "class_note": None if index % 3 < 2 else note[:500],
            "committed": index % 4 == 3, "college": name if index % 4 == 3 else None,
            "instagram": None, "status": STATUSES[index % 5], "notes": note, "age_group": AGE_GROUPS[index % 2]})
    return players


class Undo(Exception):
    """Ends all_or_nothing with an answer but without any change."""


class Store:
    """All state. Every request holds `lock` for its whole duration."""

    def __init__(self, token_seconds):
        self.lock = threading.RLock()
        self.token_seconds = token_seconds
        self.reset()

    def reset(self):
        self.signing_key = secrets.token_bytes(32)
        self.epoch = 0                      # raised by /__mock__/expire
        self.users, self.sessions, self.refresh = {}, {}, {}
        self.challenges, self.links, self.mail = {}, {}, []
        self.players, self.members, self.audit = {}, {}, []
        for email, password, secret, name, role, active in LOGINS:
            uid = str(uuid.uuid5(uuid.NAMESPACE_DNS, email))
            self.users[uid] = {"id": uid, "email": email, "password": password, "factors": {}}
            if secret:
                fid = str(uuid.uuid4())
                self.users[uid]["factors"][fid] = {
                    "id": fid, "friendly_name": "Phone", "secret": secret, "status": "verified",
                    "created_at": stamp()}
            if role:
                self.members[uid] = {"user_id": uid, "display_name": name, "role": role, "active": active,
                                     "created_at": stamp(), "approved_at": stamp() if secret else None}
        self.tournaments, self.scouted, self.update_key, self.alert_key = {}, [], None, None
        self.utr_key, self.utr_made, self.utr_checks = None, 0, {}
        self.list_key, self.upload_key, self.uploads = None, None, {}
        for row in invented_tournaments():
            self.add_tournament(row)
        self.coach_links = {}
        for token, name, role, active in LINKS:
            self.add_link(name, role, token, active)
        people = [None, list(self.coach_links)[0]] + list(self.members)[:2]
        past = datetime.now(timezone.utc) - timedelta(days=30)
        for number, values in enumerate(invented_players()):
            pid = str(uuid.UUID(int=random.Random(number).getrandbits(128), version=4))
            moment = stamp(past + timedelta(minutes=number))
            self.players[pid] = {
                "id": pid, "name": values["name"], "name_key": name_key(values["name"]),
                **{c: values[c] for c in WRITABLE[1:]}, "version": 1, "kept": {},
                "created_at": moment, "updated_at": moment, "updated_by": people[number % 4]}

    # -- login ---------------------------------------------------------------
    def user_by_email(self, email):
        email = str(email or "").strip().lower()
        return next((u for u in self.users.values() if u["email"] == email), None)

    def public_user(self, user):
        return {"id": user["id"], "aud": "authenticated", "role": "authenticated", "email": user["email"],
                "app_metadata": {"provider": "email"}, "user_metadata": {},
                "factors": [{"id": f["id"], "friendly_name": f["friendly_name"], "factor_type": "totp",
                             "status": f["status"], "created_at": f["created_at"], "updated_at": f["created_at"]}
                            for f in user["factors"].values()]}

    def new_session(self, user, method):
        sid = str(uuid.uuid4())
        self.sessions[sid] = {"id": sid, "user": user["id"], "aal": "aal1", "current": None,
                              "amr": [{"method": method, "timestamp": int(time.time())}]}
        return self.issue(self.sessions[sid])

    def issue(self, session, keep_refresh=False):
        user = self.users[session["user"]]
        if not keep_refresh:
            if session["current"]:
                self.refresh[session["current"]]["used"] = time.time()
            session["current"] = secrets.token_urlsafe(16)
            self.refresh[session["current"]] = {"session": session["id"], "used": None}
        now = int(time.time())
        claims = {"sub": user["id"], "email": user["email"], "role": "authenticated", "aud": "authenticated",
                  "aal": session["aal"], "amr": session["amr"], "session_id": session["id"],
                  "iat": now, "exp": now + self.token_seconds, "mock_epoch": self.epoch}
        head = b64url(b'{"alg":"HS256","typ":"JWT"}') + "." + b64url(json.dumps(claims).encode())
        signature = hmac.new(self.signing_key, head.encode(), hashlib.sha256).digest()
        return {"access_token": f"{head}.{b64url(signature)}", "token_type": "bearer",
                "expires_in": self.token_seconds, "expires_at": now + self.token_seconds,
                "refresh_token": session["current"], "user": self.public_user(user)}

    def claims(self, token):
        """Claims of a token that is genuine and not expired, else None."""
        head, _, signature = token.rpartition(".")
        good = b64url(hmac.new(self.signing_key, head.encode(), hashlib.sha256).digest())
        if not head or not hmac.compare_digest(good.encode(), signature.encode()):
            return None
        body = head.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
        if claims["exp"] <= time.time() or claims["mock_epoch"] != self.epoch:
            return None
        return claims

    def has_authenticator(self, uid):
        return any(f["status"] == "verified" for f in self.users[uid]["factors"].values())

    def approved(self, member):
        """Approval belongs to one phone: a factor that existed when access was turned on."""
        return any(f["status"] == "verified" and f["created_at"] <= (member["approved_at"] or "")
                   for f in self.users[member["user_id"]]["factors"].values())

    def drop_factor(self, user, fid):
        """Remove one factor; losing a verified one takes every session back to aal1."""
        if user["factors"].pop(fid)["status"] == "verified":
            for session in self.sessions.values():
                if session["user"] == user["id"]:
                    session["aal"] = "aal1"

    def add_link(self, name, role, token=None, active=True):
        """Only the token's hash is kept, as in the database."""
        token = token or uuid.uuid4().hex + uuid.uuid4().hex
        link = {"id": str(uuid.uuid4()), "display_name": name, "role": role, "active": active,
                "created_at": stamp(), "last_opened_at": None, "open_count": 0, "token_hash": token_hash(token)}
        self.coach_links[link["id"]] = link
        return link, token

    def end_session(self, sid):
        self.sessions.pop(sid, None)
        self.refresh = {t: r for t, r in self.refresh.items() if r["session"] != sid}

    def refresh_session(self, token):
        entry = self.refresh.get(token)
        session = entry and self.sessions.get(entry["session"])
        if not session:
            raise auth_error(400, "refresh_token_not_found", "Invalid Refresh Token: Refresh Token Not Found")
        if entry["used"] is None:
            return self.issue(session)
        if time.time() - entry["used"] <= REUSE_SECONDS:
            return self.issue(session, keep_refresh=True)
        self.end_session(session["id"])
        raise auth_error(400, "refresh_token_already_used", "Invalid Refresh Token: Already Used")

    def send_link(self, user, kind, origin, target):
        token = secrets.token_hex(20)
        self.links[token] = (user["id"], kind)
        query = urlencode({"token": token, "type": kind, "redirect_to": target})
        self.mail.append({"to": user["email"], "type": kind, "link": f"{origin}/auth/v1/verify?{query}"})
        return self.mail[-1]

    # -- players -------------------------------------------------------------
    def log(self, actor, action, player_id=None, before=None, after=None):
        self.audit.append({"id": len(self.audit) + 1, "at": stamp(), "actor": actor, "action": action,
                           "player_id": player_id, "before": before and dict(before), "after": after and dict(after)})

    def add_tournament(self, row):
        key = str(uuid.uuid4())
        self.tournaments[key] = {**dict.fromkeys(COLUMNS["tournaments"]), "draws": [], **row, "id": key,
                                 "scouted_count": 0, "checked_at": stamp(), "updated_at": stamp()}

    def find(self, key, country):
        return next((p for p in self.players.values()
                     if p["name_key"] == key and (p["country"] or "") == (country or "")), None)

    def save(self, actor, values, old=None, by_hand=True):
        """Insert or update one row with the database's checks and triggers."""
        row = dict(old) if old else {"id": str(uuid.uuid4()), "name": None, "name_key": "", "country": None,
                                     "utr": None, "class_year": None, "class_note": None, "committed": False,
                                     "college": None, "instagram": None, "status": "Not texted", "notes": "",
                                     "age_group": None, "kept": {}}
        row.update(values)
        row["kept"] = dict(row["kept"])
        for c in CORRECTABLE if by_hand and actor else ():
            before = (old[c] if old else None) or (False if c == "committed" else None)
            if before != (row[c] or (False if c == "committed" else None)):
                before = row["kept"].pop(c, before)
                if before != row[c]:
                    row["kept"][c] = before
        check_player(row)
        row["name_key"] = name_key(row["name"])
        if not row["name_key"]:
            raise broken("name_key")
        other = self.find(row["name_key"], row["country"])
        if other and other["id"] != row["id"]:
            raise data_error(409, "23505", 'duplicate key value violates unique constraint "players_name_country_key"')
        row["updated_at"], row["updated_by"] = stamp(), actor
        row["version"] = old["version"] + 1 if old else 1
        row["created_at"] = old["created_at"] if old else row["updated_at"]
        self.players[row["id"]] = row
        self.log(actor, "update" if old else "insert", row["id"], old, row)
        return row


def broken(column):
    return data_error(400, "23514", f'new row for relation "players" violates check constraint "players_{column}_check"')


def check_player(row):
    """Types and check constraints of public.players; tidies utr and class_year."""
    for column in ("name", "committed", "status", "notes"):
        if row[column] is None:
            raise data_error(400, "23502", f'null value in column "{column}" of relation "players" violates not-null constraint')
    for column in ("name", "country", "class_note", "college", "instagram", "status", "notes", "age_group"):
        if row[column] is not None and not isinstance(row[column], str):
            row[column] = json.dumps(row[column])
        if "\x00" in (row[column] or ""):
            raise data_error(400, "22P05", "unsupported Unicode escape sequence")
    if row["committed"] not in (True, False, "true", "false"):
        raise data_error(400, "22P02", "invalid input syntax for type boolean")
    row["committed"] = row["committed"] in (True, "true")
    if row["utr"] is not None:
        try:
            utr = Decimal(str(row["utr"])).quantize(Decimal("0.01"), ROUND_HALF_UP)
        except InvalidOperation:
            raise data_error(400, "22P02", "invalid input syntax for type numeric") from None
        if not 0 <= utr <= Decimal("16.5"):
            raise broken("utr")
        row["utr"] = float(utr)
    if row["class_year"] is not None:
        if not re.fullmatch(r"-?[0-9]{1,9}", str(row["class_year"])):
            raise data_error(400, "22P02", "invalid input syntax for type integer")
        row["class_year"] = int(row["class_year"])
        if not 2000 <= row["class_year"] <= 2100:
            raise broken("class_year")
    if not 1 <= len(row["name"]) <= 120:
        raise broken("name")
    for column, limit in (("class_note", 500), ("college", 120), ("notes", 2000)):
        if len(row[column] or "") > limit:
            raise broken(column)
    if row["country"] is not None and not re.fullmatch(r"[A-Z]{3}", row["country"]):
        raise broken("country")
    if row["instagram"] is not None and not re.fullmatch(r"[A-Za-z0-9._]{1,30}", row["instagram"]):
        raise broken("instagram")
    if row["status"] not in STATUSES:
        raise broken("status")
    if row["age_group"] not in (None, *AGE_GROUPS):
        raise broken("age_group")


def import_row(item, number):
    """Validate one import row with the same rules and messages as schema.sql."""
    fail = lambda message: bad(f"Row {number}: {message}")

    def words(key, limit):
        value = item.get(key)
        if value is not None and not isinstance(value, str):
            raise fail(f"{key} must be text.")
        value = (value or "").strip(" \t\r\n") or None
        if value and len(value) > limit:
            raise fail(f"{key} is longer than {limit} characters.")
        return value

    def scalar(key):
        value = item.get(key)
        return None if value is None else (value if isinstance(value, str) else json.dumps(value)).strip(" ") or None

    if not isinstance(item, dict):
        raise fail("not a player record.")
    if set(item) - set(WRITABLE):
        raise fail("unknown column.")
    row = {"name": re.sub(r"\s+", " ", words("name", 120) or "")}
    if not name_key(row["name"]):
        raise fail("name is missing.")
    row["country"] = words("country", 3)
    if row["country"] and not re.fullmatch(r"[A-Z]{3}", row["country"]):
        raise fail("country must be 3 capital letters.")
    utr = scalar("utr")
    if utr and (not re.fullmatch(r"[0-9]{1,2}(\.[0-9]{1,10})?", utr) or Decimal(utr) > Decimal("16.5")):
        raise fail("utr must be a number from 0 to 16.5.")
    row["utr"] = float(Decimal(utr).quantize(Decimal("0.01"), ROUND_HALF_UP)) if utr else None
    year = scalar("class_year")
    if year and not re.fullmatch(r"20[0-9]{2}|2100", year):
        raise fail("class_year must be a year from 2000 to 2100.")
    row["class_year"] = int(year) if year else None
    row["class_note"] = words("class_note", 500)
    if item.get("committed") not in (None, True, False, "true", "false"):
        raise fail("committed must be true or false.")
    row["committed"] = item.get("committed") in (True, "true")
    row["college"] = words("college", 120)
    row["instagram"] = words("instagram", 30)
    if row["instagram"] and not re.fullmatch(r"[A-Za-z0-9._]{1,30}", row["instagram"]):
        raise fail("instagram is not a valid handle.")
    row["status"] = words("status", 30) or "Not texted"
    if row["status"] not in STATUSES:
        raise fail("status is not one of the allowed values.")
    row["notes"] = words("notes", 2000) or ""
    row["age_group"] = words("age_group", 30)
    if row["age_group"] not in (None, *AGE_GROUPS):
        raise fail("age_group must be U18 or 19-21.")
    return row


# ------------------------------------------------------------------- filters --

def typed(table, column, value):
    kind = "number" if (table, column) == ("audit_log", "id") else KINDS.get(column)
    try:
        if kind == "number":
            return float(value)
        if kind == "uuid":
            return str(uuid.UUID(value))
        if kind == "bool":
            return {"true": True, "false": False}[value]
        if kind == "time":
            # A "+00:00" that was not encoded arrives as " 00:00" and is refused, as in Postgres.
            moment = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)
    except (ValueError, KeyError):
        raise data_error(400, "22007" if kind == "time" else "22P02", f'invalid input syntax for "{column}"') from None
    return value


def cell(row, column):
    value = row[column]
    return datetime.fromisoformat(value) if value is not None and KINDS.get(column) == "time" else value


def matches(row, column, operator, wanted):
    value = cell(row, column)
    if operator == "is":
        return value is wanted
    if value is None:
        return False
    if operator == "in":
        return value in wanted
    return {"eq": value == wanted, "neq": value != wanted}[operator] if operator in ("eq", "neq") else \
        {"gt": value > wanted, "gte": value >= wanted, "lt": value < wanted, "lte": value <= wanted}[operator]


def parse_filters(table, query):
    filters = []
    for column, expression in query:
        if column in ("select", "order", "limit", "offset", "columns"):
            continue
        if column not in COLUMNS[table]:
            raise data_error(400, "42703", f"column {table}.{column} does not exist")
        negate = expression.startswith("not.")
        operator, dot, value = expression[4 if negate else 0:].partition(".")
        if not dot or operator not in ("eq", "neq", "gt", "gte", "lt", "lte", "is", "in"):
            raise data_error(400, "PGRST100", "failed to parse filter")
        if operator == "is":
            if value not in ("null", "true", "false"):
                raise data_error(400, "PGRST100", "failed to parse filter")
            value = {"null": None, "true": True, "false": False}[value]
        elif operator == "in":
            value = [typed(table, column, v.strip('"')) for v in value.strip("()").split(",") if v]
        else:
            value = typed(table, column, value)
        filters.append((column, operator, value, negate))
    return filters


def apply_filters(rows, filters):
    return [r for r in rows if all(matches(r, c, o, v) != n for c, o, v, n in filters)]


def apply_order(table, rows, order):
    for part in reversed([p for p in order.split(",") if p]):
        column, *words = part.split(".")
        if column not in COLUMNS[table]:
            raise data_error(400, "42703", f"column {table}.{column} does not exist")
        down = "desc" in words
        nulls_first = "nullsfirst" in words or (down and "nullslast" not in words)
        empty = [r for r in rows if r[column] is None]
        full = sorted((r for r in rows if r[column] is not None), key=lambda r: cell(r, column), reverse=down)
        rows = empty + full if nulls_first else full + empty
    return rows


# -------------------------------------------------------------------- server --

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "MockSupabase"

    def log_message(self, form, *values):
        if self.server.verbose:             # no query strings: links carry tokens
            sys.stderr.write(f"{self.command} {urlsplit(self.path).path} {values[1] if len(values) > 1 else ''}\n")

    def reply(self, status, body=None, headers=(), kind="application/json; charset=utf-8"):
        raw = b"" if body is None else body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        if status != 204:
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Expose-Headers", "Content-Range")
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        if self.command != "HEAD" and status != 204:
            self.wfile.write(raw)

    def handle_any(self):
        store = self.server.store
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if not 0 <= length <= MAX_BODY:
                self.close_connection = True
                raise ApiError(413, {"message": "Body too large"})
            self.raw = self.rfile.read(length)
            host = self.headers.get("Host", "")
            port = self.server.server_address[1]
            if host not in (f"127.0.0.1:{port}", f"localhost:{port}"):
                raise ApiError(403, {"message": "Unknown host"})
            self.origin = f"http://{host}"
            parts = urlsplit(self.path)
            self.route = unquote(parts.path)
            self.query = parse_qsl(parts.query, keep_blank_values=True)
            self.args = dict(self.query)
            with store.lock:
                if self.route.startswith("/auth/v1/"):
                    self.auth(store, self.route[9:])
                elif self.route.startswith("/rest/v1/"):
                    self.rest(store, self.route[9:])
                elif self.route.startswith("/__mock__/"):
                    self.helper(store, self.route[10:])
                else:
                    self.static()
        except ApiError as error:
            self.reply(error.status, error.body)
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def do_OPTIONS(self):
        """The browser's question before a request with extra headers such as x-coach-link."""
        self.reply(204, headers=[
            ("Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"),
            ("Access-Control-Allow-Headers", self.headers.get("Access-Control-Request-Headers", "")),
            ("Access-Control-Max-Age", "600")])

    do_GET = do_HEAD = do_POST = do_PATCH = do_PUT = do_DELETE = handle_any

    def body(self, kind=dict):
        try:
            value = json.loads(self.raw or b"{}")
        except ValueError:
            raise ApiError(400, {"code": "PGRST102", "message": "Empty or invalid json"}) from None
        if not isinstance(value, kind):
            raise ApiError(400, {"code": "PGRST102", "message": "Unexpected json"})
        return value

    # -- the website itself --------------------------------------------------
    def static(self):
        if self.command not in ("GET", "HEAD"):
            raise ApiError(405, {"message": "Method not allowed"})
        base = self.server.base
        if self.route == base.rstrip("/") and base != "/":
            return self.reply(301, b"", [("Location", base)])
        status, path = 404, None
        if self.route.startswith(base):
            path = (DOCS / self.route[len(base):]).resolve()
            if path.is_dir():
                path = path / "index.html"
            if path.is_file() and path.is_relative_to(DOCS.resolve()):
                status = 200
        if status == 404:
            path = DOCS / "404.html"
            if not path.is_file():
                return self.reply(404, b"Not found", kind="text/plain")
        raw = path.read_bytes()
        if path.name == "config.js":
            raw = self.rewrite_config(raw.decode())
        elif path.suffix == ".html":
            raw = re.sub(r"connect-src\s[^;\"]*", f"connect-src {self.origin}", raw.decode()).encode()
        self.reply(status, raw, kind=TYPES.get(path.suffix, "application/octet-stream"))

    def rewrite_config(self, source):
        """Swap the values of the settings whose names contain 'url' and 'key'."""
        for word, value in (("url", self.origin), ("key", KEY)):
            pattern = rf"(\b\w*{word}\w*[\"']?\s*[:=]\s*)([\"'`])[^\"'`\n]*\2"
            source, count = re.subn(pattern, lambda m: m.group(1) + json.dumps(value), source, flags=re.I)
            if count != 1:
                message = f"mock server: expected one '{word}' setting in config.js, found {count}"
                print(message, file=sys.stderr)
                raise ApiError(500, {"message": message})
        return source.encode()

    # -- login ---------------------------------------------------------------
    def bearer(self):
        kind, _, token = self.headers.get("Authorization", "").partition(" ")
        return token.strip() if kind.lower() == "bearer" else ""

    def need_key(self):
        if (self.headers.get("apikey") or self.args.get("apikey")) != KEY:
            raise ApiError(401, {"message": "Invalid API key", "hint": "Double check your API key."})

    def signed_in(self, store):
        claims = store.claims(self.bearer())
        if not claims:
            raise auth_error(403, "bad_jwt", "invalid JWT: unable to parse or verify signature, or token is expired")
        session = store.sessions.get(claims["session_id"])
        if not session or claims["sub"] not in store.users:
            raise auth_error(403, "session_not_found", "Session from session_id claim in JWT does not exist")
        return store.users[claims["sub"]], session, claims

    def auth(self, store, route):
        method = self.command
        if route == "verify" and method == "GET":       # the link in an email; no key needed
            return self.follow_link(store)
        self.need_key()
        if route == "token" and method == "POST":
            return self.token(store)
        if route == "recover" and method == "POST":
            user = store.user_by_email(self.body().get("email"))
            if user:                                    # same answer either way
                store.send_link(user, "recovery", self.origin, self.args.get("redirect_to", ""))
            return self.reply(200, {})
        if route == "settings" and method == "GET":
            return self.reply(200, {"external": {"email": True}, "disable_signup": True, "mailer_autoconfirm": False})
        if route == "signup":
            raise auth_error(422, "signup_disabled", "Signups not allowed for this instance")

        user, session, claims = self.signed_in(store)
        verified = [f for f in user["factors"].values() if f["status"] == "verified"]
        if route == "user" and method == "GET":
            return self.reply(200, store.public_user(user))
        if route == "user" and method == "PUT":
            password = self.body().get("password")
            if verified and claims["aal"] != "aal2":
                raise auth_error(401, "insufficient_aal",
                                 "AAL2 session is required to update email or password when MFA is enabled.")
            if not isinstance(password, str) or len(password) < 12:
                raise ApiError(422, {"code": 422, "error_code": "weak_password",
                                     "msg": "Password should be at least 12 characters.",
                                     "weak_password": {"reasons": ["length"]}})
            if password == user["password"]:
                raise auth_error(422, "same_password", "New password should be different from the old password.")
            user["password"] = password
            for sid, other in list(store.sessions.items()):     # signs out every other device
                if other["user"] == user["id"] and sid != session["id"]:
                    store.end_session(sid)
            return self.reply(200, store.public_user(user))
        if route == "logout" and method == "POST":
            scope = self.args.get("scope", "global")
            for sid, other in list(store.sessions.items()):
                mine = sid == session["id"]
                if other["user"] == user["id"] and {"local": mine, "others": not mine}.get(scope, True):
                    store.end_session(sid)
            return self.reply(204)
        if route == "factors" and method == "POST":
            return self.enrol(store, user, claims, verified)
        match = re.fullmatch(r"factors/([^/]+)(?:/(challenge|verify))?", route)
        factor = match and user["factors"].get(match.group(1))
        if match and not factor:
            raise auth_error(404, "mfa_factor_not_found", "Factor not found")
        if match and method == "POST" and match.group(2) == "challenge":
            cid = str(uuid.uuid4())
            expires = time.time() + CHALLENGE_SECONDS
            store.challenges[cid] = (factor["id"], expires)
            return self.reply(200, {"id": cid, "type": "totp", "expires_at": int(expires)})
        if match and method == "POST" and match.group(2) == "verify":
            return self.verify_code(store, user, session, factor)
        if match and method == "DELETE" and not match.group(2):
            if factor["status"] == "verified" and claims["aal"] != "aal2":
                raise auth_error(422, "insufficient_aal", "AAL2 required to unenroll verified factor")
            store.drop_factor(user, factor["id"])
            return self.reply(200, {"id": factor["id"]})
        raise ApiError(404, {"code": 404, "msg": "404 page not found"})

    def token(self, store):
        grant, body = self.args.get("grant_type"), self.body()
        if grant == "password":
            user = store.user_by_email(body.get("email"))
            given = str(body.get("password") or "")
            if not user or not user["password"] or not hmac.compare_digest(user["password"].encode(), given.encode()):
                raise auth_error(400, "invalid_credentials", "Invalid login credentials")
            return self.reply(200, store.new_session(user, "password"))
        if grant == "refresh_token":
            return self.reply(200, store.refresh_session(body.get("refresh_token")))
        raise auth_error(400, "validation_failed", "unsupported_grant_type")

    def enrol(self, store, user, claims, verified):
        body = self.body()
        if body.get("factor_type") != "totp":
            raise auth_error(400, "validation_failed", "factor_type needs to be totp, phone, or webauthn")
        if verified and claims["aal"] != "aal2":
            raise auth_error(403, "insufficient_aal", "AAL2 required to enroll a new factor")
        name = body.get("friendly_name") or ""
        if name and any(f["friendly_name"] == name for f in user["factors"].values()):
            raise auth_error(422, "mfa_factor_name_conflict",
                             f'A factor with the friendly name "{name}" for this user already exists')
        fid, secret = str(uuid.uuid4()), base64.b32encode(secrets.token_bytes(20)).decode()
        user["factors"][fid] = {"id": fid, "friendly_name": name, "secret": secret, "status": "unverified",
                                "created_at": stamp()}
        label = quote(f"127.0.0.1:{user['email']}")
        # Like the real service: qr_code is bare <svg> text, with no "data:" in front.
        picture = ('<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200">'
                   '<rect width="200" height="200" fill="#ffffff"/><rect x="20" y="20" width="160" height="160" '
                   'fill="#000000"/><text x="100" y="105" fill="#ffffff" text-anchor="middle">Mock QR</text></svg>')
        self.reply(200, {"id": fid, "type": "totp", "friendly_name": name, "totp": {
            "qr_code": picture, "secret": secret,
            "uri": f"otpauth://totp/{label}?" + urlencode({"secret": secret, "issuer": "127.0.0.1"})}})

    def verify_code(self, store, user, session, factor):
        body = self.body()
        challenge = store.challenges.get(body.get("challenge_id"))
        if not challenge or challenge[0] != factor["id"]:
            raise auth_error(422, "mfa_challenge_not_found", "MFA factor with the provided challenge ID not found")
        if challenge[1] < time.time():
            del store.challenges[body["challenge_id"]]
            raise auth_error(422, "mfa_challenge_expired",
                             "MFA challenge has expired, verify against another challenge or create a new challenge.")
        now, code = int(time.time() // 30), str(body.get("code") or "")
        if not any(hmac.compare_digest(totp(factor["secret"], now + n).encode(), code.encode()) for n in (-1, 0, 1)):
            raise auth_error(422, "mfa_verification_failed", "Invalid TOTP code entered")
        del store.challenges[body["challenge_id"]]
        factor["status"] = "verified"
        session["aal"] = "aal2"
        session["amr"].append({"method": "totp", "timestamp": int(time.time())})
        self.reply(200, store.issue(session))

    def follow_link(self, store):
        target = self.args.get("redirect_to") or f"{self.origin}{self.server.base}"
        if not target.startswith(self.origin + "/"):    # like Supabase's redirect allow-list
            target = f"{self.origin}{self.server.base}"
        found = store.links.pop(self.args.get("token"), None)
        if not found or found[1] != self.args.get("type"):
            fragment = {"error": "access_denied", "error_code": "otp_expired",
                        "error_description": "Email link is invalid or has expired"}
        else:
            session = store.new_session(store.users[found[0]], "otp")
            fragment = {k: session[k] for k in ("access_token", "expires_at", "expires_in", "refresh_token", "token_type")}
            fragment["type"] = found[1]
        self.reply(303, b"", [("Location", f"{target}#{urlencode(fragment)}")])

    # -- data ----------------------------------------------------------------
    def caller(self, store):
        """(id, role) with the database's tests; role is None without access.

        A login needs an active member, an aal2 token and a live aal2 session. Without a
        login the caller is "anon", with the role of a valid coach link, if one was sent.
        """
        self.need_key()
        token = self.bearer()
        self.anon = not token or token == KEY
        if self.anon:
            sent = self.headers.get("x-coach-link", "")
            wanted = token_hash(sent) if re.fullmatch(r"[0-9a-f]{64}", sent) else None
            link = next((k for k in store.coach_links.values() if k["active"] and k["token_hash"] == wanted), None)
            return (link["id"], link["role"]) if link else (None, None)
        claims = store.claims(token)
        if not claims:
            raise data_error(401, "PGRST303", "JWT expired")
        member = store.members.get(claims["sub"])
        session = store.sessions.get(claims["session_id"])
        live = session and session["user"] == claims["sub"] and session["aal"] == "aal2"
        active = claims["aal"] == "aal2" and live and member and member["active"] and store.approved(member)
        return claims["sub"], member["role"] if active else None

    def rest(self, store, route):
        uid, role = self.caller(store)
        if route.startswith("rpc/"):
            return self.rpc(store, route[4:], uid, role)
        if route not in COLUMNS:
            raise data_error(404, "PGRST205", f"Could not find the table 'public.{route}' in the schema cache")
        if self.anon and (route not in ("players", "tournaments", "scouted_players") or self.command == "DELETE"):
            raise self.refused(f"permission denied for table {route}")
        if self.command in ("GET", "HEAD"):
            rows = {"players": store.players.values(), "members": store.members.values(), "audit_log": store.audit,
                    "tournaments": store.tournaments.values(), "scouted_players": store.scouted}[route]
            allowed = role == "owner" if route == "audit_log" else role in ROLES
            return self.select(route, list(rows) if allowed else [])
        if route != "players":
            raise self.refused(f"permission denied for table {route}")
        wants_rows = "return=representation" in self.headers.get("Prefer", "")
        can_edit = role in ("owner", "editor")
        if self.command == "POST":
            items = self.body((dict, list))
            items = items if isinstance(items, list) else [items]
            for item in items:
                self.check_columns(item)
            if not can_edit:
                raise self.refused('new row violates row-level security policy for table "players"')
            self.limit_link(store, uid, len(items))
            saved = self.all_or_nothing(store, lambda: [store.save(uid, item) for item in items])
            return self.reply(201, saved if wants_rows else None)
        filters = parse_filters("players", self.query)
        if not filters:
            raise data_error(400, "21000", f"{'UPDATE' if self.command == 'PATCH' else 'DELETE'} requires a WHERE clause")
        if self.command == "PATCH":
            values = self.body()
            self.check_columns(values)
            rows = apply_filters(store.players.values(), filters) if can_edit else []
            self.limit_link(store, uid, len(rows))
            changed = self.all_or_nothing(store, lambda: [store.save(uid, values, row) for row in rows])
        elif self.command == "DELETE":
            changed = apply_filters(store.players.values(), filters) if role == "owner" else []
            for row in changed:
                del store.players[row["id"]]
                store.scouted = [s for s in store.scouted if s["player_id"] != row["id"]]
                store.log(uid, "delete", row["id"], row)
        else:
            raise ApiError(405, {"message": "Method not allowed"})
        self.reply(200, changed) if wants_rows else self.reply(204)

    def limit_link(self, store, uid, count):
        """A coach link may change one player per request, and 300 in any 60 minutes."""
        if not self.anon or not count:
            return
        hour_ago = stamp(datetime.now(timezone.utc) - timedelta(hours=1))
        recent = sum(e["actor"] == uid and e["at"] > hour_ago for e in store.audit)
        if count > 1 or recent >= LINK_CHANGES_PER_HOUR:
            raise data_error(400, "P0001", "This link has made too many changes. Try again later or tell the owner.")

    def refused(self, message):
        """PostgREST answers "not allowed" with 401 to anon and with 403 to a login."""
        return data_error(401 if self.anon else 403, "42501", message)

    def check_columns(self, item):
        for column in item if isinstance(item, dict) else ["?"]:
            if column not in COLUMNS["players"]:
                raise data_error(400, "PGRST204", f"Could not find the '{column}' column of 'players' in the schema cache")
            if column not in WRITABLE:
                raise self.refused("permission denied for table players")

    def all_or_nothing(self, store, work):
        players, audit = dict(store.players), list(store.audit)
        tournaments, scouted = {k: dict(t) for k, t in store.tournaments.items()}, list(store.scouted)
        checks = {k: dict(c) for k, c in store.utr_checks.items()}
        try:
            return work()
        except (ApiError, Undo) as stop:
            store.players, store.audit, store.tournaments, store.scouted = players, audit, tournaments, scouted
            store.utr_checks = checks
            if isinstance(stop, Undo):
                return stop.args[0]
            raise

    def select(self, table, rows):
        rows = apply_filters(rows, parse_filters(table, self.query))
        rows = apply_order(table, rows, self.args.get("order", ""))
        total = len(rows)
        try:
            offset, limit = int(self.args.get("offset", 0)), int(self.args.get("limit", MAX_ROWS))
            window = re.fullmatch(r"(\d+)-(\d*)", self.headers.get("Range", ""))
            if window:
                offset = int(window.group(1))
                limit = int(window.group(2)) - offset + 1 if window.group(2) else limit
            if offset < 0 or limit < 0:
                raise ValueError
        except ValueError:
            raise data_error(416, "PGRST103", "Requested range not satisfiable") from None
        rows = rows[offset:offset + min(limit, MAX_ROWS)]
        wanted = self.args.get("select", "*")
        columns = COLUMNS[table] if wanted in ("*", "") else wanted.split(",")
        for column in columns:
            if column not in COLUMNS[table]:
                raise data_error(400, "42703", f"column {table}.{column} does not exist")
        counted = "count=exact" in self.headers.get("Prefer", "")
        span = f"{offset}-{offset + len(rows) - 1}" if rows else "*"
        self.reply(206 if counted and len(rows) < total else 200, [{c: r[c] for c in columns} for r in rows],
                   [("Content-Range", f"{span}/{total if counted else '*'}")])

    def rpc(self, store, name, uid, role):
        signatures = {"import_players": {"rows"}, "import_tournaments": {"rows"}, "refresh_tournaments": {"rows"}, "set_update_key": {"wanted"}, "set_alert_key": {"wanted"}, "open_scout_requests": set(), "set_utr_key": {"wanted"}, "set_list_key": {"wanted"}, "read_player_list": set(), "read_scout_requests": set(), "upload_scout": {"tournament", "rows"}, "set_upload_key": {"wanted"}, "upload_batch": {"rows", "expect"}, "undo_upload": {"upload"}, "utr_batch": set(), "save_utrs": {"rows"}, "utr_report": set(), "utr_late": set(), "request_scout": {"tournament", "wanted"}, "verify_scout": {"tournament", "wanted", "seen"},
                      "import_scout": {"tournament", "rows", "preview"}, "add_member": {"member_email", "member_name", "member_role"},
                      "set_member": {"member_id", "member_role", "member_active"}, "list_members_setup": set(),
                      "open_coach_link": set(), "people_names": set(), "list_coach_links": set(),
                      "create_coach_link": {"link_name", "link_role"}, "replace_coach_link": {"link_id"},
                      "set_coach_link": {"link_id", "link_name", "link_role", "link_active"},
                      "undo_link_changes": {"link_id", "since"}}
        body = self.body()
        if self.command != "POST" or signatures.get(name) != set(body):
            raise data_error(404, "PGRST202", f"Could not find the function public.{name} with these parameters in the schema cache")
        if name == "open_coach_link":
            if not self.anon:
                raise self.refused("permission denied for function open_coach_link")
            link = store.coach_links.get(uid)
            if link:
                link["last_opened_at"], link["open_count"] = stamp(), link["open_count"] + 1
            return self.reply(200, {c: link[c] for c in ("id", "display_name", "role")} if link else b"null")
        if name == "people_names":
            everyone = [(m["user_id"], m["display_name"]) for m in store.members.values()] + \
                       [(k["id"], k["display_name"]) for k in store.coach_links.values()]
            return self.reply(200, [{"id": i, "display_name": n} for i, n in everyone] if role else [])
        if name == "refresh_tournaments":
            sent = self.headers.get("x-update-key", "")
            if not self.anon or not store.update_key or token_hash(sent) != store.update_key:
                raise self.refused("This update key does not work.")
            before = sum(t["starts"] > stamp()[:10] for t in store.tournaments.values())

            def refresh():
                counts = self.import_tournaments(store, body["rows"])
                if counts["removed"] > max(10, before // 5):
                    raise bad(f"Nothing was changed: this list would take out {counts['removed']} of {before} upcoming tournaments.")
                return counts
            return self.reply(200, self.all_or_nothing(store, refresh))
        if name == "open_scout_requests":
            if not self.anon or not store.alert_key or token_hash(self.headers.get("x-alert-key", "")) != store.alert_key:
                raise self.refused("This key does not work.")
            wanted = sorted((t for t in store.tournaments.values() if t["scout"] == "requested"), key=lambda t: t["requested_at"])
            return self.reply(200, [{c: t[c] for c in ("name", "starts", "ends", "url", "requested_at")} for t in wanted])
        if name == "read_player_list":
            if not self.anon or not store.list_key or token_hash(self.headers.get("x-list-key", "")) != store.list_key:
                raise self.refused("This key does not work.")
            players = sorted(store.players.values(), key=lambda p: (p["name"], p["id"]))
            return self.reply(200, {"count": len(players), "players": [{c: p[c] for c in ("name", "country", "utr")} for p in players]})
        if name == "read_scout_requests":
            if not self.anon or not store.list_key or token_hash(self.headers.get("x-list-key", "")) != store.list_key:
                raise self.refused("This key does not work.")
            return self.reply(200, self.read_scout_requests(store))
        if name == "upload_scout":
            if not self.anon or not store.upload_key or token_hash(self.headers.get("x-upload-key", "")) != store.upload_key:
                raise self.refused("This key does not work.")
            return self.reply(200, self.all_or_nothing(store, lambda: self.upload_scout(store, body)))
        if name in ("upload_batch", "undo_upload"):
            if not self.anon or not store.upload_key or token_hash(self.headers.get("x-upload-key", "")) != store.upload_key:
                raise self.refused("This key does not work.")
            work = (lambda: self.upload_batch(store, body["rows"], body["expect"])) if name == "upload_batch" else (lambda: self.undo_upload(store, body["upload"]))
            return self.reply(200, self.all_or_nothing(store, work))
        if name in ("utr_batch", "save_utrs"):
            if not self.anon or not store.utr_key or token_hash(self.headers.get("x-utr-key", "")) != store.utr_key:
                raise self.refused("This key does not work.")
            return self.reply(200, self.utr_batch(store) if name == "utr_batch" else self.save_utrs(store, body["rows"]))
        if name == "utr_late":
            if not self.anon or not store.alert_key or token_hash(self.headers.get("x-alert-key", "")) != store.alert_key:
                raise self.refused("This key does not work.")
            last = max([store.utr_made] + [c["checked"] for c in store.utr_checks.values() if c["checked"]])
            return self.reply(200, bool(store.utr_key) and time.time() - last > 3 * 86400)
        if name == "request_scout":
            return self.request_scout(store, uid, role, body)
        if name == "verify_scout":
            return self.verify_scout(store, uid, role, body)
        if self.anon:
            raise self.refused(f"permission denied for function {name}")
        if role != "owner":
            raise denied()
        if name == "undo_link_changes":
            return self.reply(200, self.all_or_nothing(store, lambda: self.undo_link(store, uid, body)))
        if "coach_link" in name:
            return self.coach_link_rpc(store, name, uid, body)
        if name == "import_players":
            return self.reply(200, self.import_players(store, uid, body["rows"]))
        if name == "set_update_key":
            token = secrets.token_hex(32) if body["wanted"] else None
            store.update_key = token and token_hash(token)
            return self.reply(200, token)
        if name == "set_list_key":
            token = secrets.token_hex(32) if body["wanted"] else None
            store.list_key = token and token_hash(token)
            return self.reply(200, token)
        if name == "set_upload_key":
            token = secrets.token_hex(32) if body["wanted"] else None
            store.upload_key = token and token_hash(token)
            return self.reply(200, token)
        if name == "set_utr_key":
            token = secrets.token_hex(32) if body["wanted"] else None
            store.utr_key, store.utr_made = token and token_hash(token), time.time()
            return self.reply(200, token)
        if name == "utr_report":
            checks = [(store.players.get(i), c) for i, c in store.utr_checks.items()]
            look = [{"name": p["name"], "country": p["country"], "utr": p["utr"], "found": c["found"], "result": c["result"]}
                    for p, c in checks if p and c["result"] in ("big change", "not matched") and p["utr"] == c["had"] and c.get("fresh", 0) < c["checked"]]
            last = max((c["checked"] for _, c in checks if c["checked"]), default=None)
            return self.reply(200, {"last_run": last and stamp(datetime.fromtimestamp(last, timezone.utc)),
                                    "look": sorted(look, key=lambda p: p["name"])})
        if name == "set_alert_key":
            token = secrets.token_hex(32) if body["wanted"] else None
            store.alert_key = token and token_hash(token)
            return self.reply(200, token)
        if name == "import_tournaments":
            return self.reply(200, self.all_or_nothing(store, lambda: self.import_tournaments(store, body["rows"])))
        if name == "import_scout":
            return self.reply(200, self.all_or_nothing(store, lambda: self.import_scout(store, uid, body)))
        if name == "list_members_setup":
            return self.reply(200, [{"user_id": uid, "has_authenticator": store.has_authenticator(uid),
                                     "needs_approval": m["active"] and store.has_authenticator(uid)
                                     and not store.approved(m)} for uid, m in sorted(store.members.items())])
        if body["member_role"] not in ROLES:
            raise bad("The role must be owner, editor or viewer.")
        if name == "add_member":
            label = str(body["member_name"] or "").strip()
            if not 1 <= len(label) <= 60:
                raise bad("The name must be 1 to 60 characters.")
            user = store.user_by_email(body["member_email"])
            if not user:
                raise bad("No account has this email yet. Invite the person in Supabase first.")
            if user["id"] in store.members:
                raise bad("This person is already in the list. Change their role there.")
            before, after = None, {"user_id": user["id"], "display_name": label, "role": body["member_role"],
                                   "active": False, "created_at": stamp(), "approved_at": None}
        else:
            if not isinstance(body["member_active"], bool):
                raise bad("Active must be true or false.")
            before = store.members.get(body["member_id"])
            if not before:
                raise bad("This person is not in the list.")
            # Turning access on approves the phone; changing only the role does not.
            approve = body["member_active"] and (not before["active"] or before["role"] == body["member_role"])
            if approve and not store.has_authenticator(before["user_id"]):
                raise bad("This person has not set up their authenticator yet.")
            approved = stamp() if approve else before["approved_at"]
            after = {"approved_at": approved, **{c: v for c, v in before.items() if c != "approved_at"}, "role": body["member_role"], "active": body["member_active"]}
            others = any(m["role"] == "owner" and m["active"] and m is not before for m in store.members.values())
            if not (after["role"] == "owner" and after["active"]) and not others:
                raise bad("The last active owner cannot be demoted or deactivated.")
        if after != before:
            store.members[after["user_id"]] = after
            store.log(uid, "member", None, before, after)
        self.reply(204)

    def coach_link_rpc(self, store, name, uid, body):
        shown = lambda link: {c: v for c, v in link.items() if c != "token_hash"}
        audited = lambda link: {**{c: link[c] for c in ("id", "display_name", "role", "active", "created_at")},
                                "coach_link": True}
        if name == "list_coach_links":
            return self.reply(200, [shown(k) for k in store.coach_links.values()])
        if "link_name" in body:
            label = str(body["link_name"] or "").strip()
            if not 1 <= len(label) <= 60:
                raise bad("The name must be 1 to 60 characters.")
            if body["link_role"] not in ("editor", "viewer"):
                raise bad("The role must be editor or viewer.")
        if name == "create_coach_link":
            link, token = store.add_link(label, body["link_role"])
            store.log(uid, "member", None, None, audited(link))
            return self.reply(200, {"id": link["id"], "token": token})
        link = store.coach_links.get(body["link_id"])
        if not link:
            raise bad("This link is not in the list.")
        before = audited(link)
        if name == "replace_coach_link":
            token = uuid.uuid4().hex + uuid.uuid4().hex
            link["token_hash"] = token_hash(token)
            store.log(uid, "member", None, before, {**before, "link_replaced": True})
            return self.reply(200, token)
        if not isinstance(body["link_active"], bool):
            raise bad("Active must be true or false.")
        link.update(display_name=label, role=body["link_role"], active=body["link_active"])
        if audited(link) != before:
            store.log(uid, "member", None, before, audited(link))
        self.reply(204)

    def undo_link(self, store, uid, body):
        link = store.coach_links.get(body["link_id"])
        if not link:
            raise bad("This link is not in the list.")
        if link["active"]:
            raise bad("Turn the link off first.")
        if body["since"] is None:
            raise bad("Choose the date and time to go back to.")
        since = typed("audit_log", "at", str(body["since"]))
        counts, first, last = {"restored": 0, "removed": 0, "skipped": 0}, {}, {}
        for entry in store.audit:
            if entry["player_id"]:
                last[entry["player_id"]] = entry
                if entry["actor"] == link["id"] and cell(entry, "at") >= since:
                    first.setdefault(entry["player_id"], entry)
        edited = []
        for pid, entry in first.items():
            row = store.players.get(pid)
            if not row or last[pid]["actor"] != link["id"]:
                counts["skipped"] += 1
            elif entry["action"] == "insert":
                del store.players[pid]
                store.log(uid, "delete", pid, row)
                counts["removed"] += 1
            else:
                edited.append((pid, {c: entry["before"][c] for c in WRITABLE}))
        while edited:       # a name may be free only after another player got its own back
            clashed = []
            for pid, values in edited:
                try:
                    store.save(uid, values, store.players[pid])
                    counts["restored"] += 1
                except ApiError:
                    clashed.append((pid, values))
            if len(clashed) == len(edited):
                counts["skipped"] += len(clashed)
                break
            edited = clashed
        return counts

    def request_scout(self, store, uid, role, body):
        if role not in ("owner", "editor"):
            raise data_error(401 if self.anon else 403, "42501", "You are not allowed to ask for a scout.")
        t = store.tournaments.get(body["tournament"])
        if not t:
            raise bad("This tournament is no longer in the list.")
        if body["wanted"] and not t["draws"]:
            raise bad("This tournament has no girls' 18s or 16s.")
        if body["wanted"] and t["scout"] != "requested":
            t.update(scout="requested", requested_at=stamp(), requested_by=uid, updated_at=stamp())
        elif body["wanted"] is False and t["scout"] == "requested":
            t.update(scout="done" if t["scouted_count"] else None, requested_at=None, requested_by=None, updated_at=stamp())
        self.reply(204)

    def verify_scout(self, store, uid, role, body):
        if role not in ("owner", "editor"):
            raise data_error(401 if self.anon else 403, "42501", "You are not allowed to mark this as double-checked.")
        t = store.tournaments.get(body["tournament"])
        if not t:
            raise bad("This tournament is no longer in the list.")
        if not t["scouted_count"]:
            raise bad("There are no results to check yet.")
        if body["seen"] != t["scouted_at"]:
            raise bad("There are new results. Look at them first.")
        if body["wanted"] and not t["verified_at"]:
            t.update(verified_at=stamp(), verified_by=uid, updated_at=stamp())
        elif body["wanted"] is False and t["verified_at"]:
            t.update(verified_at=None, verified_by=None, updated_at=stamp())
        self.reply(204)

    def import_tournaments(self, store, rows):
        if not isinstance(rows, list) or not 1 <= len(rows) <= 2000:
            raise bad("The import must be a list of 1 to 2,000 tournaments.")
        counts = {"inserted": 0, "updated": 0, "removed": 0, "unchanged": 0}
        known = {(t["source"], t["source_id"]): t for t in store.tournaments.values()}
        for row in rows:
            if not re.fullmatch(r"https://(playtennis\.usta\.com|www\.world\.tennis)/[!-~]+", str(row.get("url"))) or not row.get("name"):
                raise data_error(400, "23514", 'new row for relation "tournaments" violates check constraint')
            row = {c: row.get(c) for c in LISTED}
            old = known.get((row["source"], row["source_id"]))
            if not old:
                store.add_tournament(row)
                counts["inserted"] += 1
            elif any(old[c] != v for c, v in row.items()):
                old.update(row, updated_at=stamp())
                counts["updated"] += 1
            else:
                counts["unchanged"] += 1
            (old or list(store.tournaments.values())[-1])["checked_at"] = stamp()
        listed = {(r["source"], r["source_id"]) for r in rows}
        for key, t in list(store.tournaments.items()):
            starts = [r["starts"] for r in rows if r["source"] == t["source"]]
            if starts and min(starts) <= t["starts"] <= max(starts) and t["starts"] > stamp()[:10] and not t["scout"] \
                    and not t["scouted_count"] and (t["source"], t["source_id"]) not in listed:
                del store.tournaments[key]
                counts["removed"] += 1
        return counts

    def import_scout(self, store, uid, body):
        t, items = store.tournaments.get(body["tournament"]), body["rows"]
        if not isinstance(items, list) or len(items) > 1000:
            raise bad("The scout must be a list of at most 1,000 players.")
        if not t:
            raise bad("This tournament is not in the list.")
        earlier = {s["player_id"]: s for s in store.scouted if s["tournament_id"] == t["id"]} if t["scout"] == "done" else {}
        seen, listed, elsewhere, place = {k: (s["outcome"], s["changes"]) for k, s in earlier.items()}, set(), [], {"18s": 0, "16s": 0}
        if items:
            store.scouted = [s for s in store.scouted if s["tournament_id"] != t["id"]]
        for number, item in enumerate(items, 1):
            draw, home = item.get("draw"), item.get("home")
            if draw not in t["draws"]:
                raise bad(f"Row {number}: this tournament has no such draw.")
            if set(item) & {"status", "notes", "age_group"}:
                raise bad(f"Row {number}: unknown column.")
            row = import_row({k: v for k, v in item.items() if k not in ("draw", "home")}, number)
            key = name_key(row["name"])
            old = store.find(key, row["country"])
            if not old and (t["source"] == "USTA" or not row["country"]):
                named = [p for p in store.players.values() if p["name_key"] == key]
                if len(named) == 1 and (not named[0]["class_year"] or not row["class_year"] or named[0]["class_year"] == row["class_year"] or "class_year" in named[0]["kept"]):
                    old = named[0]
                    elsewhere.append(number)
            changes, not_used = {}, {}
            if not old:
                new = store.save(uid, {**row, "age_group": "U18"}, by_hand=False)
                outcome = "new"
            else:
                want = {"committed": old["committed"] or row["committed"], "age_group": old["age_group"] or "U18"}
                want.update({c: row[c] for c in ("utr", "class_year") if row[c] is not None})
                want.update({c: row[c] for c in ("class_note", "instagram") if not old[c] and row[c]})
                if row["committed"] and row["college"]:
                    want["college"] = row["college"]
                kept = old["kept"]
                if row["committed"] and "committed" in kept and not old["committed"]:
                    not_used = {"committed": True, "college": row["college"]}
                    want.pop("college", None)
                elif "college" in kept and want.get("college", old["college"] or "").lower() != (old["college"] or "").lower():
                    not_used["college"] = want["college"]
                if "class_year" in kept and want.get("class_year", old["class_year"]) != old["class_year"]:
                    not_used["class_year"] = want["class_year"]
                want = {c: v for c, v in want.items() if old[c] != v and c not in kept}
                new = store.save(uid, want, old, by_hand=False) if want else old
                changes = {c: [old[c], v] for c, v in want.items() if c not in ("age_group", "class_note")}
                outcome = "updated" if changes else "same"
            if row["utr"] is not None:
                self.utr_fresh(store, new["id"])
            if new["id"] in seen:
                was, before = seen[new["id"]]
                changes = {c: [(before.get(c) or changes.get(c))[0], (changes.get(c) or before.get(c))[1]] for c in {*before, *changes} - {*not_used}}
                outcome = "new" if was == "new" else "updated" if changes else "same"
            seen[new["id"]] = (outcome, changes)
            listed.add(new["id"])
            place[draw] += 1
            store.scouted.append({"tournament_id": t["id"], "draw": draw, "position": place[draw], "player_id": new["id"], "home": home,
                                  "outcome": outcome, "changes": changes, "not_used": not_used, "class_note": row["class_note"] or new["class_note"],
                                  **{c: new[c] for c in ("name", "country", "utr", "class_year", "committed", "college", "instagram")}})
        count = lambda wanted: sum(seen[k][0] == wanted for k in listed)
        counts = {"players": len(listed), "inserted": count("new"), "updated": count("updated"), "unchanged": count("same"),
                  "kept": len({s["player_id"] for s in store.scouted if s["tournament_id"] == t["id"] and s["not_used"]}), "other_country": elsewhere}
        t.update(scouted_count=len(listed) if items else t["scouted_count"], scout="done" if items or t["scouted_count"] else "no list",
                 scouted_at=stamp(), updated_at=stamp(), **({"verified_at": None, "verified_by": None} if items else {}))
        if body["preview"] is not False:
            raise Undo(counts)
        return counts

    def import_players(self, store, uid, items):
        if not isinstance(items, list):
            raise bad("The import must be a list of rows.")
        if len(items) > 2000:
            raise bad("An import can have at most 2,000 rows.")
        counts = {"inserted": 0, "updated": 0, "unchanged": 0}

        def work():
            index = {(p["name_key"], p["country"] or ""): p["id"] for p in store.players.values()}
            for number, item in enumerate(items, 1):
                row = import_row(item, number)
                key = (name_key(row["name"]), row["country"] or "")
                old = store.players.get(index.get(key))
                if not old:
                    index[key] = store.save(uid, row, by_hand=False)["id"]
                    if row["utr"] is not None:
                        self.utr_fresh(store, index[key])
                    counts["inserted"] += 1
                    continue
                want = {}
                if row["utr"] is not None:
                    want["utr"] = row["utr"]
                    self.utr_fresh(store, old["id"])
                for column in ("class_year", "class_note", "college", "committed", "instagram", "age_group"):
                    if not old[column] and row[column] and column not in old["kept"]:
                        want[column] = row[column]
                if any(old[c] != v for c, v in want.items()):
                    store.save(uid, want, old, by_hand=False)
                    counts["updated"] += 1
                else:
                    counts["unchanged"] += 1
            return counts
        return self.all_or_nothing(store, work)

    def read_scout_requests(self, store):
        wanted = sorted((t for t in store.tournaments.values() if t["scout"] == "requested"), key=lambda t: (t["requested_at"], t["name"]))
        return [{c: t[c] for c in ("id", "name", "source", "source_id", "starts", "ends", "url", "draws")} for t in wanted]

    def upload_scout(self, store, body):
        t = store.tournaments.get(body["tournament"])
        if not t or t["scout"] != "requested":
            raise bad("Nothing uploaded: nobody is asking for this tournament.")
        before = {i: dict(p) for i, p in store.players.items()}
        got = self.import_scout(store, None, {**body, "preview": False})
        changes = [(i, before.get(i), dict(p)) for i, p in store.players.items() if before.get(i) != p]
        number = len(store.uploads) + 1 if changes else None
        if changes:
            store.uploads[number] = changes
        return {**got, "upload": number}

    def upload_batch(self, store, rows, expect):
        if not isinstance(rows, list) or not 1 <= len(rows) <= 500:
            raise bad("An upload has 1 to 500 players.")
        if any(r.get("notes") or str(r.get("status") or "").lower() not in ("", "not texted") for r in rows):
            raise bad("An upload cannot set a status or notes.")
        loose = lambda name: "".join(c for c in name_key(name) if c.isalnum())
        keys = [(loose(r["name"]), r.get("country") or "") for r in rows]
        if len(set(keys)) < len(keys):
            raise bad("Nothing uploaded: the same player is in the file twice.")
        here = {(p["name_key"], p["country"] or "") for p in store.players.values()}
        names = {loose(p["name"]) for p in store.players.values()}
        doubt = sum(r.get("separate") is not True and (name_key(r["name"]), r.get("country") or "") not in here and loose(r["name"]) in names for r in rows)
        if doubt:
            raise bad(f"Nothing uploaded: {doubt} already on the website under another country or spelling.")
        before = {i: dict(p) for i, p in store.players.items()}
        got = self.import_players(store, None, [{k: v for k, v in r.items() if k != "separate"} for r in rows])
        if not got["inserted"] and not got["updated"]:
            return {**got, "upload": None, "players": len(store.players)}
        if (got["inserted"], got["updated"]) != (expect.get("new"), expect.get("updated")):
            raise bad(f"Nothing uploaded: the website would add {got['inserted']} and update {got['updated']}, "
                      f"but {expect.get('new')} and {expect.get('updated')} were expected.")
        number = len(store.uploads) + 1
        store.uploads[number] = [(i, before.get(i), dict(p)) for i, p in store.players.items() if before.get(i) != p]
        return {**got, "upload": number, "players": len(store.players)}

    def undo_upload(self, store, number):
        changes = store.uploads.pop(number, None)
        if changes is None:
            raise bad("There is no such upload to undo.")
        done = {"removed": 0, "put_back": 0, "left_alone": 0}
        for i, was, after in changes:
            now = store.players.get(i)
            if not now or now["version"] != after["version"]:
                done["left_alone"] += 1
            elif was is None:
                del store.players[i]
                done["removed"] += 1
            else:
                store.players[i] = {**was, "version": now["version"] + 1, "updated_at": stamp()}
                done["put_back"] += 1
        return {**done, "players": len(store.players)}

    def utr_batch(self, store):
        now = time.time()
        if not any(c["issued"] > now - 72000 for c in store.utr_checks.values()):
            last = lambda i: max(store.utr_checks.get(i, {}).get(k) or 0 for k in ("checked", "fresh"))
            due = sorted((last(i), i) for i in store.players if last(i) < now - 24 * 86400)
            for _, i in due[:-(-len(store.players) // 25)]:
                store.utr_checks.setdefault(i, {"checked": None, "had": None, "found": None, "result": None})["issued"] = now
        return [{c: store.players[i][c] for c in ("id", "name", "country", "utr")} for i, c in sorted(store.utr_checks.items())
                if i in store.players and c["issued"] > now - 72000 and (not c["checked"] or c["checked"] < c["issued"])
                and c.get("fresh", 0) < c["issued"]]

    def utr_fresh(self, store, i):
        c = store.utr_checks.setdefault(i, {"issued": 0, "checked": None, "had": None, "found": None, "result": None})
        c["fresh"] = time.time()

    def save_utrs(self, store, rows):
        if not isinstance(rows, list) or len(rows) > 100:
            raise bad("Send a list of at most 100 rows.")
        done, now = {"updated": 0, "same": 0, "big change": 0, "not matched": 0}, time.time()
        for row in rows:
            c = store.utr_checks.get(row.get("id"))
            if not c or c["issued"] <= now - 72000 or (c["checked"] and c["checked"] >= c["issued"]) or c.get("fresh", 0) >= c["issued"]:
                continue
            player, utr = store.players[row["id"]], row.get("utr")
            if utr is not None and not 1 <= utr <= 16.5:
                raise bad("A UTR is out of range.")
            old = player["utr"]
            result = ("not matched" if utr is None else "same" if old is not None and float(old) == utr
                      else "big change" if old is not None and abs(float(old) - utr) > 1 else "updated")
            if result == "updated":
                store.save(None, {"utr": utr}, player, by_hand=False)
            c.update(checked=now, had=old, found=utr, result=result)
            done[result] += 1
        return done

    # -- helpers for tests ---------------------------------------------------
    def helper(self, store, route):
        user = store.user_by_email(self.args.get("email"))
        if route == "mail" and self.command == "GET":
            return self.reply(200, store.mail)
        if route == "code" and self.command == "GET" and user and user["factors"]:
            return self.reply(200, {"code": totp(list(user["factors"].values())[-1]["secret"])})
        if route == "invite" and self.command == "POST" and user:
            return self.reply(200, store.send_link(user, "invite", self.origin, f"{self.origin}{self.server.base}"))
        if route == "first-owner" and self.command == "POST" and user:
            if not store.has_authenticator(user["id"]):
                return self.reply(200, [])              # no row, as in the SQL editor
            old = store.members.get(user["id"])
            new = {"display_name": "First Owner", "created_at": stamp(), **(old or {}),
                   "user_id": user["id"], "role": "owner", "active": True, "approved_at": stamp()}
            store.members[user["id"]] = new
            store.log(None, "member", None, old, new)
            return self.reply(200, [{c: new[c] for c in ("display_name", "role", "active")}])
        if route == "remove-factors" and self.command == "POST" and user:
            for fid in list(user["factors"]):
                store.drop_factor(user, fid)
            return self.reply(204)
        if route == "expire" and self.command == "POST":
            store.epoch += 1
            return self.reply(204)
        if route == "reset" and self.command == "POST":
            store.reset()
            return self.reply(204)
        raise ApiError(404, {"message": "No such helper, or no such user"})


class Server(ThreadingHTTPServer):
    daemon_threads = True


def make_server(port=8913, base="/", token_seconds=3600, verbose=False):
    server = Server(("127.0.0.1", port), Handler)
    server.store, server.verbose = Store(token_seconds), verbose
    server.base = "/" + base.strip("/") + "/" if base.strip("/") else "/"
    return server


def main():
    parser = argparse.ArgumentParser(description="Local mock of Supabase with invented players")
    parser.add_argument("--port", type=int, default=8913)
    parser.add_argument("--base", default="/", help="folder to serve the site under")
    parser.add_argument("--token-seconds", type=int, default=3600)
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args()
    server = make_server(args.port, args.base, args.token_seconds, args.verbose)
    print(f"Mock with {len(server.store.players)} invented players: "
          f"http://127.0.0.1:{args.port}{server.base}  (Ctrl-C stops it; logins are in this file's header)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
