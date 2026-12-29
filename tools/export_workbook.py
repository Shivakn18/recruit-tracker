#!/usr/bin/env python3
"""Turn the Instagram tracker workbook into website-import.csv.

The workbook is opened read-only and never changed. The CSV holds real players,
many of them minors: it is written outside this project folder, readable only by
you, and should be deleted once it has been imported into the website.

    /opt/anaconda3/bin/python3 tools/export_workbook.py

Only counts are printed, never names. Any row that does not fit the rules stops
the export, naming the tab and row number.
"""
import argparse
import csv
import os
import re
import sys
import tempfile
import unicodedata
from collections import Counter
from pathlib import Path

PROJECT = Path(__file__).resolve().parent.parent
FOLDER = Path.home() / "Desktop" / "j60-utr"
SOURCE = FOLDER / "Instagram tracker.xlsx"
OUTPUT = FOLDER / "website-import.csv"

HEADERS = ("Name", "Country", "UTR Singles", "Graduating Year",
           "Commitment Status", "Instagram", "Status")
COLUMNS = ("name", "country", "utr", "class_year", "class_note", "committed",
           "college", "instagram", "status", "notes", "age_group")
STATUSES = {s.lower(): s for s in
            ("Not texted", "Texted", "Requested", "Already in contact", "Wrong", "Wrong Instagram")}
AGE_GROUPS = ("U18", "19-21")
COUNTRY = re.compile(r"[A-Z]{3}")
HANDLE = re.compile(r"[A-Za-z0-9._]{1,30}")
INSTAGRAM_URL = re.compile(
    r"(?:https?://)?(?:www\.)?instagram\.com/([A-Za-z0-9._]{1,30})/?(?:[?#].*)?", re.I)
NOT_HANDLES = {"none", "na", "no", "yes", "private", "unknown", "tbd", "wrong",
               "check", "american", "missing", "nothing"}


class RowError(ValueError):
    """A cell breaks a rule. The message never contains the cell's content."""


def text(value):
    """Cell as text: single-spaced, no control characters."""
    if value is None:
        return ""
    if isinstance(value, float) and value.is_integer():
        value = int(value)
    value = unicodedata.normalize("NFC", str(value))
    value = "".join(" " if unicodedata.category(c) == "Cc" else c for c in value)
    return " ".join(value.split())


def name_key(name):
    """Exactly private.name_key() in supabase/schema.sql."""
    folded = "".join(c for c in unicodedata.normalize("NFKD", name) if not "\u0300" <= c <= "\u036f")
    folded = folded.translate(str.maketrans("ØøŁłĐđÐðĦħŦŧı", "OoLlDdDdHhTti"))
    for old, new in (("ß", "ss"), ("ẞ", "ss"), ("Æ", "ae"), ("æ", "ae"), ("Œ", "oe"), ("œ", "oe")):
        folded = folded.replace(old, new)
    return re.sub(r"\s+", " ", folded.lower()).strip()


def handle_of(value):
    """Instagram cell -> handle without @, or '' when it is not a handle."""
    cell = text(value)
    match = INSTAGRAM_URL.fullmatch(cell)
    if match:
        return match.group(1)
    bare = cell[1:] if cell.startswith("@") else cell
    if not HANDLE.fullmatch(bare):
        return ""
    if not cell.startswith("@") and bare.lower() in NOT_HANDLES:
        return ""
    return bare


def convert(cells):
    name, country, utr, year, commitment, instagram, status = cells
    row = dict.fromkeys(COLUMNS, "")

    row["name"] = text(name)
    if not 1 <= len(row["name"]) <= 120:
        raise RowError("name is empty or longer than 120 characters")

    row["country"] = text(country)
    if row["country"] and not COUNTRY.fullmatch(row["country"]):
        raise RowError("country is not three capital letters")

    if text(utr):
        try:
            number = round(float(text(utr)), 2)
        except ValueError:
            raise RowError("UTR is not a number") from None
        if not 0 <= number <= 16.5:
            raise RowError("UTR is outside 0-16.5")
        row["utr"] = f"{number:.2f}"

    year = text(year)
    if re.fullmatch(r"[0-9]{4}", year):
        if not 2000 <= int(year) <= 2100:
            raise RowError("graduating year is outside 2000-2100")
        row["class_year"] = year
    else:
        if len(year) > 500:
            raise RowError("graduating year text is longer than 500 characters")
        row["class_note"] = year

    commitment = text(commitment)
    if commitment.lower() == "no":
        row["committed"] = "no"
    else:
        match = re.fullmatch(r"yes(?:\s*[-\u2013\u2014]\s*(.*))?", commitment, re.I)
        if not match:
            raise RowError("commitment is neither No nor Yes")
        row["committed"] = "yes"
        row["college"] = match.group(1) or ""
        if len(row["college"]) > 120:
            raise RowError("college is longer than 120 characters")

    handle = handle_of(instagram)
    row["instagram"] = f"https://www.instagram.com/{handle}/" if handle else ""

    status = text(status).lower()
    if status in ("", "american"):
        row["status"] = "Not texted"
    elif status in STATUSES:
        row["status"] = STATUSES[status]
    else:
        raise RowError("status is not one the website knows")
    return row


def age_group_of(tab):
    """The tab names end in the ages, like "10-11 UTR 19-21" or "9.5-10.5 utr u18"."""
    found = [group for group in AGE_GROUPS if tab.strip().lower().endswith(group.lower())]
    return found[0] if found else ""


def read_workbook(path):
    """Return ({tab: row count}, rows, Counter of things worth reporting)."""
    import openpyxl
    book = openpyxl.load_workbook(path, read_only=True, data_only=True)
    tabs, rows, seen, problems, notes = {}, [], set(), [], Counter()
    try:
        for sheet in book.worksheets:
            lines = sheet.iter_rows(values_only=True)
            header = tuple(text(c) for c in next(lines, ()))
            if header[:7] != HEADERS or any(header[7:]):
                problems.append(f"tab {sheet.title!r}: the column headings are not as expected")
                continue
            tabs[sheet.title] = 0
            for number, cells in enumerate(lines, 2):
                if not any(text(c) for c in cells):
                    continue
                cells = (tuple(cells) + (None,) * 7)[:7]
                where = f"tab {sheet.title!r} row {number}"
                try:
                    row = convert(cells)
                except RowError as error:
                    problems.append(f"{where}: {error}")
                    continue
                row["age_group"] = age_group_of(sheet.title)
                key = (name_key(row["name"]), row["country"])
                notes["duplicate"] += key in seen
                seen.add(key)
                notes["no country"] += not row["country"]
                notes["dropped"] += bool(text(cells[5])) and not row["instagram"]
                tabs[sheet.title] += 1
                rows.append(row)
    finally:
        book.close()
    if problems:
        raise SystemExit(f"Nothing was written: {len(problems)} problem(s). Fix these first:\n  " + "\n  ".join(problems[:40]))
    return tabs, rows, notes


def inside(path, folder):
    """True when path is folder or below it, whatever links or letter case are used."""
    path = Path(os.path.realpath(path))
    for parent in (path, *path.parents):
        try:
            if os.path.samefile(parent, folder):
                return True
        except OSError:
            continue
    return False


def write_private(path, rows):
    """Write through a temporary file that is private (0600) from the start."""
    descriptor, temporary = tempfile.mkstemp(prefix=".website-import-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="") as handle:
            os.fchmod(handle.fileno(), 0o600)
            writer = csv.DictWriter(handle, COLUMNS, lineterminator="\r\n")
            writer.writeheader()
            writer.writerows(rows)
        os.replace(temporary, path)
    except BaseException:
        os.unlink(temporary)
        raise


def main():
    parser = argparse.ArgumentParser(description="Convert the tracker workbook to website-import.csv")
    parser.add_argument("--source", type=Path, default=SOURCE)
    parser.add_argument("--output", type=Path, default=OUTPUT)
    args = parser.parse_args()
    output = Path(os.path.realpath(args.output.expanduser()))

    if inside(output, PROJECT):
        sys.exit("Refused: the output has real players and must stay outside the project folder.")
    if output.suffix.lower() != ".csv":
        sys.exit("Refused: the output file must end in .csv")
    if not output.parent.is_dir():
        sys.exit("Refused: the output folder does not exist.")
    source = args.source.expanduser()
    if not source.is_file():
        sys.exit(f"Workbook not found: {source}")

    tabs, rows, notes = read_workbook(source)
    if not rows:
        sys.exit("Nothing was written: the workbook has no players.")
    write_private(output, rows)

    print(f"Wrote {len(rows)} players to {output}")
    for tab, count in tabs.items():
        print(f"  tab {tab}: {count}")
    print("Status:")
    for status, count in Counter(r["status"] for r in rows).most_common():
        print(f"  {status}: {count}")
    print("Class year:")
    for year, count in sorted(Counter(r["class_year"] for r in rows).items()):
        print(f"  {year or 'needs check'}: {count}")
    print(f"Committed: {sum(r['committed'] == 'yes' for r in rows)}")
    print(f"With Instagram: {sum(bool(r['instagram']) for r in rows)} "
          f"(cells dropped because they are not a handle: {notes['dropped']})")
    print(f"Repeated players (same name and country): {notes['duplicate']}")
    if notes["duplicate"]:
        print("  The website keeps the first; a repeat only updates the UTR and fills gaps.")
    print(f"Countries that are not 3 capitals: 0 (blank: {notes['no country']})")
    print("This file has real players in it. Delete it once it is imported.")


if __name__ == "__main__":
    main()
