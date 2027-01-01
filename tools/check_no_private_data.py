#!/usr/bin/env python3
"""Stop private data from reaching the public repository.

The hooks in tools/hooks run this for you, on what git would really publish and
not on the files as they look now:

    pre-commit   everything staged, and who the commit says it is from
    commit-msg   the commit message                                (--message FILE)
    pre-push     every commit being pushed: files, message, sender (--push REMOTE)

By hand:

    python3 tools/check_no_private_data.py --folder    the files in this folder, without git
    python3 tools/check_no_private_data.py --history   every commit in this repository

Checks: only expected files; no spreadsheets or player lists; no secret keys or
coach links; no real email addresses; no real player's name or Instagram handle, compared with
the tracker workbook (and website-import.csv) on this computer. Without the
workbook it blocks, unless --without-names is given by hand. Reports name the
file and line, never the private text. Exit code 0 = clean, 1 = blocked.

Standard library only (Python 3.8 or later), so that it also runs with the Mac's
own Python when GitHub Desktop makes the commit.
"""
import argparse
import base64
import csv
import hashlib
import html
import json
import os
import re
import subprocess
import sys
import unicodedata
import zipfile
from pathlib import Path
from urllib.parse import unquote
from xml.etree import ElementTree

PROJECT = Path(__file__).resolve().parent.parent
WORKBOOK = Path.home() / "Desktop" / "j60-utr" / "Instagram tracker.xlsx"
IMPORT_CSV = WORKBOOK.with_name("website-import.csv")
MAX_BYTES = 1_000_000

# Everything that may be published. Anything else is blocked: add it here on purpose.
ALLOWED = [re.compile(p) for p in (
    r"\.gitignore", r"\.gitattributes", r"README\.md", r"SETUP\.md", r"DESIGN\.md",
    r"docs/\.nojekyll", r"docs/robots\.txt",
    r"docs/(?:[a-z0-9_-]+/)*[a-z0-9_.-]+\.(?:html|css|js|svg|webmanifest)",
    r"supabase/[a-z0-9_-]+\.sql",
    r"tests/[a-z0-9_-]+\.(?:py|js|mjs)",
    r"tools/[a-z0-9_-]+\.py", r"tools/hooks/(?:pre-commit|commit-msg|pre-push)",
)]
# Pictures cannot be read for player data, so each one is allowed by its exact content (start of its SHA-256),
# only after the owner has looked at it and said yes. Any other picture, or a changed one, stays blocked.
PICTURES = {"docs/pegasus.webp": "f8df4292584aa321d8e25cb19122ba466f448315"}
HOOKS = ("tools/hooks/pre-commit", "tools/hooks/commit-msg", "tools/hooks/pre-push")
DATA_FILE = re.compile(r"\.(?:csv|tsv|xls[xmb]?|ods|numbers|json|db|sqlite3?|zip|bak\d*)$", re.I)

JWT = re.compile(r"eyJ[A-Za-z0-9_-]{8,}\.([A-Za-z0-9_-]{8,})\.[A-Za-z0-9_-]*")
SECRETS = (
    (re.compile(r"sb_secret_[A-Za-z0-9_-]{8,}"), "a Supabase secret key"),
    (re.compile(r"\bsbp_[A-Za-z0-9_]{20,}"), "a Supabase access token"),
    (re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"), "a GitHub token"),
    (re.compile(r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY"), "a private key"),
    (re.compile(r"\bpostgres(?:ql)?(?:\+\w+)?://[^\s:/@]+:(?!\[YOUR-PASSWORD\]@)[^\s@]+@", re.I),
     "a database address with a password"),
    # Always blocked, to test the hooks. In two parts here so that this file passes.
    (re.compile("block" "testme", re.I), "the test word: the safety check works"),
)
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@((?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,})")
SAFE_EMAIL_DOMAIN = re.compile(
    r"(?:.+\.)?(?:example\.(?:com|org|net)|example|test|invalid|users\.noreply\.github\.com)", re.I)
SAFE_EMAILS = {"noreply@anthropic.com", "noreply@github.com"}      # machines, in credit lines
SENDER = re.compile(r"[^@\s]+@users\.noreply\.github\.com", re.I)
# A coach link opens the tracker without a login, so it is as secret as a password.
COACH_TOKEN = re.compile(r"(?<![0-9a-f])[0-9a-f]{64,}(?![0-9a-f])", re.I)
COACH_LINK = re.compile(r"#coach=([a-z0-9]{8,})", re.I)
TEST_TOKENS = {word * 8 for word in ("7e57ed17", "7e570b5e", "7e570ff0")}     # tests/mock_server.py
CSV_HEADER = re.compile(r"\s*\"?name\"?\s*[,;\t]\s*\"?country\"?\s*[,;\t]", re.I)
WORD = re.compile(r"[^\W_]+")
HANDLE = re.compile(r"[A-Za-z0-9._]+")


HIDDEN = "has private text in its own file name: rename or remove it"


class CannotCheck(Exception):
    """The check could not be done; the commit is blocked."""


def fold(value):
    value = unicodedata.normalize("NFKD", value)
    value = "".join(c for c in value if not unicodedata.combining(c)).casefold()
    return value.translate(str.maketrans("øłđðħŧı", "olddhti")).replace("æ", "ae").replace("œ", "oe")


def words(value):
    return tuple(WORD.findall(fold(value)))


def exists(path):
    try:
        os.stat(path)
        return True
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError as error:
        raise CannotCheck(f"Could not look for the player files ({type(error).__name__}).") from None


def workbook_rows(path):
    """Yield {column letters: text} for every row of every tab, and None before each tab."""
    ns = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"

    def shown(node):        # text without the pronunciation hints Excel may add
        return "".join(t.text or "" for t in node.findall(f"{ns}t") + node.findall(f"{ns}r/{ns}t"))

    with zipfile.ZipFile(path) as book:
        shared = []
        if "xl/sharedStrings.xml" in book.namelist():
            shared = [shown(si) for si in ElementTree.fromstring(book.read("xl/sharedStrings.xml")).findall(f"{ns}si")]
        for part in sorted(book.namelist()):
            if not re.fullmatch(r"xl/worksheets/[^/]+\.xml", part):
                continue
            yield None
            for row in ElementTree.fromstring(book.read(part)).iter(f"{ns}row"):
                cells = {}
                for index, cell in enumerate(row.findall(f"{ns}c")):
                    column = re.sub(r"\d", "", cell.get("r") or "") or chr(65 + index % 26)
                    value, kind = cell.findtext(f"{ns}v"), cell.get("t")
                    if kind == "s" and value is not None:
                        value = shared[int(value)]
                    elif kind == "inlineStr":
                        inline = cell.find(f"{ns}is")
                        value = shown(inline) if inline is not None else None
                    if value:
                        cells[column] = value
                yield cells


class PrivateNames:
    """Real names and handles, held in memory only."""

    def __init__(self):
        self.names, self.handles, self.sources, self.lengths = set(), set(), [], []

    def add(self, name, handle):
        parts = words(name or "")
        if parts:
            self.names.add(parts)
        for cut in range(1, len(parts)):                # "Family Given" and "Family, Given"
            self.names.add(parts[cut:] + parts[:cut])
        handle = re.sub(r"^(?:https?://)?(?:www\.)?instagram\.com/", "", (handle or "").strip(), flags=re.I)
        handle = re.split(r"[/?#]", handle.lstrip("@"))[0].lower()
        if HANDLE.fullmatch(handle) and handle.strip("."):
            self.handles.add(handle.strip("."))

    def load(self, workbook, import_csv, without_names=False):
        if not exists(workbook) and not without_names:
            raise CannotCheck("The tracker workbook is not in its usual place (Desktop/j60-utr), "
                              "so names cannot be checked. Put it back and try again.")
        if exists(workbook):
            try:
                heading = {}
                for cells in workbook_rows(workbook):
                    if cells is None:
                        heading = {}
                    elif not heading:
                        heading = {v.strip().lower(): k for k, v in cells.items()}
                        if cells and "name" not in heading:
                            raise CannotCheck("A tab in the workbook has no Name column in its first row.")
                    else:
                        self.add(cells.get(heading["name"]), cells.get(heading.get("instagram")))
            except CannotCheck:
                raise
            except Exception as error:      # damaged, locked, or macOS refused access
                raise CannotCheck(f"The workbook is here but could not be read ({type(error).__name__}). "
                                  "If macOS asked about access to the Desktop folder, allow it.") from None
            if not self.names:
                raise CannotCheck("The workbook is here but no names were found in it.")
            self.sources.append("the workbook")
        if exists(import_csv):
            try:
                with open(import_csv, encoding="utf-8-sig", newline="") as handle:
                    for row in csv.DictReader(handle):
                        self.add(row.get("name"), row.get("instagram"))
            except (OSError, ValueError, csv.Error) as error:
                raise CannotCheck(f"website-import.csv is here but could not be read ({type(error).__name__}).") from None
            self.sources.append("website-import.csv")
        self.lengths = sorted({len(n) for n in self.names})

    def has_name(self, parts):
        return any(parts[i:i + size] in self.names
                   for size in self.lengths for i in range(len(parts) - size + 1))

    def lines_with(self, content):
        """[(line, what)] for each hit. A name split over two lines is found too."""
        found, stream = set(), []
        for number, line in enumerate(content.split("\n"), 1):
            plain = decoded(line)
            for version in {line, plain}:
                if any(m.group().strip(".").lower() in self.handles for m in HANDLE.finditer(version)):
                    found.add((number, "a real player's Instagram handle"))
            if plain != line and self.has_name(words(plain)):
                found.add((number, "a real player's name"))
            stream += [(word, number) for word in words(line)]
        for size in self.lengths:
            for start in range(len(stream) - size + 1):
                if tuple(w for w, _ in stream[start:start + size]) in self.names:
                    found.add((stream[start][1], "a real player's name"))
        return sorted(found)


def decoded(line):
    """Undo the usual ways of spelling text in code: \\u00e9, &eacute;, %C3%A9."""
    line = re.sub(r"\\u\{?([0-9a-fA-F]{4,6})\}?|\\x([0-9a-fA-F]{2})",
                  lambda m: chr(min(int(m.group(1) or m.group(2), 16), 0x10FFFF)), line)
    return unquote(html.unescape(line))


def jwt_problem(payload):
    """What is wrong with a login token in a file, or None for the public anon key."""
    try:
        role = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))).get("role")
    except (ValueError, AttributeError):
        return "a login token that could not be read"
    return {"anon": None, "service_role": "the Supabase service_role key"}.get(role, "a login token")


def check_file(path, raw, private):
    """[(line or None, problem)] for one file."""
    if path in PICTURES and hashlib.sha256(raw).hexdigest()[:40] == PICTURES[path]:
        return []
    if not any(p.fullmatch(path) for p in ALLOWED):
        return [(None, "spreadsheets, CSVs and data files are never allowed" if DATA_FILE.search(path)
                 else "not on the list of files that may be published")]
    if len(raw) > MAX_BYTES:
        return [(None, "larger than 1 MB, so it is probably data")]
    try:
        content = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        content = "\0"
    if "\0" in content:
        return [(None, "not plain text")]
    content = content.replace("\r\n", "\n").replace("\r", "\n")
    problems = [(1, "starts like a player list")] if CSV_HEADER.match(content) else []
    return problems + check_text(content, private)


def check_text(content, private):
    """[(line, problem)] for secrets, email addresses, names and handles."""
    problems = []
    for number, line in enumerate(content.split("\n"), 1):
        problems += [(number, what) for pattern, what in SECRETS if pattern.search(line)]
        for version in {line, decoded(line)}:
            if set(COACH_TOKEN.findall(version) + COACH_LINK.findall(version)) - TEST_TOKENS:
                problems.append((number, "a coach link or its token"))
        problems += [(number, what) for what in map(jwt_problem, JWT.findall(line)) if what]
        problems += [(number, "an email address") for match in EMAIL.finditer(line)
                     if not SAFE_EMAIL_DOMAIN.fullmatch(match.group(1)) and match.group().lower() not in SAFE_EMAILS]
    return problems + private.lines_with(content)


def git(*args):
    try:
        done = subprocess.run(("git",) + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        raise CannotCheck("The git program was not found.") from None
    if done.returncode:
        raise CannotCheck(f"git {args[0]} failed. Is this folder a git repository?")
    return done.stdout


def entries(listing, blob_at):
    """{(path, mode, blob)} from `ls-files -s -z` (blob_at 1) or `ls-tree -r -z` (blob_at 2)."""
    found = set()
    for entry in filter(None, listing.split(b"\0")):
        facts, path = entry.split(b"\t", 1)
        facts = facts.decode().split()
        found.add((os.fsdecode(path), facts[0], facts[blob_at]))
    return found


def check_sender(ident, who, private):
    """Problems with one 'Name <email> time' line."""
    name, _, rest = ident.partition("<")
    problems = [(None, what) for _, what in check_text(name, private)]
    if not SENDER.fullmatch(rest.partition(">")[0].strip()):
        problems.append((None, f"the {who} email is not your private GitHub address "
                               "(...@users.noreply.github.com). See SETUP.md"))
    return problems


def staged(private):
    """Yield (label, path, problems) for the whole index and the commit about to be made."""
    for who in ("author", "committer"):
        ident = git("var", f"GIT_{who.upper()}_IDENT").decode("utf-8", "replace")
        yield "", "this commit", check_sender(ident, who, private)
    yield from check_entries(sorted(entries(git("ls-files", "-s", "-z"), 1)), "", private)


def check_entries(listed, label, private):
    for path, mode, blob in listed:
        if mode not in ("100644", "100755"):            # a link or a nested repository
            yield label, path, check_path(path, None, private)
            continue
        problems = check_path(path, git("cat-file", "blob", blob), private)
        if path in HOOKS and mode != "100755":
            problems.append((None, "is not executable, so git would skip it"))
        yield label, path, problems


def commits(revisions, private):
    """The same for each commit: its sender, its message and all its files."""
    seen = set()
    for commit in git("rev-list", "--reverse", *revisions).decode().split():
        label = f"commit {commit[:8]} "
        head, _, message = git("cat-file", "commit", commit).partition(b"\n\n")
        yield label, "message", check_message(message, private)
        head = re.sub(rb"\ngpgsig[^ ]* .*(?:\n .*)*", b"", head).decode("utf-8", "replace")
        extra = []
        for line in head.split("\n"):
            kind, _, value = line.partition(" ")
            if kind in ("author", "committer"):
                yield label, "sender", check_sender(value, kind, private)
            elif kind not in ("tree", "parent"):
                extra.append(line)
        yield label, "header", check_text("\n".join(extra), private)
        listed = entries(git("ls-tree", "-r", "-z", "--full-tree", commit), 2)
        yield from check_entries(sorted(listed - seen), label, private)
        seen |= listed


def check_message(raw, private):
    try:
        return check_text(raw.decode("utf-8"), private)
    except UnicodeDecodeError:
        return [(None, "not plain text")]


def pushed(remote, private):
    """Everything git is about to send. Git lists the branches and tags on standard input."""
    for line in sys.stdin.read().splitlines():
        local_ref, tip, remote_ref, old = line.split()
        yield "", "branch or tag name", check_text(f"{local_ref}\n{remote_ref}", private)
        if not tip.strip("0"):
            continue                                    # deleting a branch sends nothing
        thing = tip
        while git("cat-file", "-t", thing).strip() == b"tag":
            head, _, message = git("cat-file", "tag", thing).partition(b"\n\n")
            yield "", "tag message", check_message(message, private)
            tagger = re.search(rb"^tagger (.*)$", head, re.M)
            if tagger:
                yield "", "tag", check_sender(tagger.group(1).decode("utf-8", "replace"), "tag", private)
            thing = re.match(rb"object (\w+)", head).group(1).decode()
        if git("cat-file", "-t", thing).strip() != b"commit":
            yield "", "tag", [(None, "points to something other than a commit")]
            continue
        # Leave out only what the remote already has.
        revisions = [thing, "--not"]
        if remote and git("remote").decode().split().count(remote):
            revisions.append(f"--remotes={remote}")
        if old.strip("0") and git_has(old):
            revisions.append(old)
        yield from commits(revisions, private)


def git_has(commit):
    return subprocess.run(("git", "cat-file", "-e", commit + "^{commit}"), stderr=subprocess.DEVNULL).returncode == 0


def folder(private):
    for where, folders, files in os.walk(PROJECT):
        folders[:] = [d for d in folders if d not in (".git", "__pycache__")]
        for name in sorted(files):
            path = Path(where, name)
            if name != ".DS_Store":
                yield "", path.relative_to(PROJECT).as_posix(), check_path(
                    path.relative_to(PROJECT).as_posix(), None if path.is_symlink() else path.read_bytes(), private)
    yield from hooks_ready(PROJECT)


def hooks_ready(root):
    for hook in HOOKS:
        if not os.access(root / hook, os.X_OK):
            yield "", hook, [(None, "is missing or not executable, so git would skip it")]


def check_path(path, raw, private):
    """check_file, plus the file's own name. raw is None for links and nested repositories."""
    if check_text(path, private):
        return [(None, HIDDEN)]
    return [(None, "a link or nested repository")] if raw is None else check_file(path, raw, private)


def results(args, private):
    if args.folder:
        return folder(private)
    if args.message:
        return [("", "commit message", check_message(args.message.read_bytes(), private))]
    os.environ["GIT_NO_REPLACE_OBJECTS"] = "1"
    root = os.fsdecode(git("rev-parse", "--show-toplevel").rstrip(b"\n"))
    os.chdir(root)
    if args.push is not None:
        return pushed(args.push, private)
    if args.history:
        return commits(["--all"], private)
    return [*staged(private), *hooks_ready(Path(root))]


def main():
    parser = argparse.ArgumentParser(description="Block private data from the public repository")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--message", type=Path, metavar="FILE", help="check a commit message")
    mode.add_argument("--push", metavar="REMOTE", help="check what git is about to push")
    mode.add_argument("--history", action="store_true", help="check every commit")
    mode.add_argument("--folder", action="store_true", help="check the files in the folder, without git")
    parser.add_argument("--without-names", action="store_true",
                        help="go on when the workbook is missing; names are then NOT checked")
    args = parser.parse_args()

    private, blocked, count = PrivateNames(), 0, 0
    try:
        private.load(WORKBOOK, IMPORT_CSV, args.without_names)
        for label, path, problems in results(args, private):
            count += 1
            shown = path if path.isprintable() else ascii(path)
            if (None, HIDDEN) in problems:
                shown = "a file"
            for line, what in dict.fromkeys(problems):
                blocked += 1
                print(f"BLOCKED  {label}{shown}{f':{line}' if line else ''}  {what}", file=sys.stderr)
    except (CannotCheck, OSError, ValueError) as problem:
        reason = problem if isinstance(problem, CannotCheck) else type(problem).__name__
        print(f"BLOCKED  The private-data check could not be done. {reason}", file=sys.stderr)
        return 1
    if blocked:
        print(f"\n{blocked} problem(s), so nothing was {'pushed' if args.push is not None else 'committed'}. "
              "Remove the private text and try again.\n"
              "If an earlier commit is named, a new commit does not remove it: do not push, get help.\n"
              "If a secret key was ever pushed, replace it in Supabase: deleting it here is not enough.", file=sys.stderr)
        return 1
    names = f"names checked against {' and '.join(private.sources)}" if private.sources else \
        "WARNING: NAMES WERE NOT CHECKED"
    print(f"Private-data check passed: {count} items; {names}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
