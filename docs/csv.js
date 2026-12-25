// CSV import and export.
import { el } from "./dom.js";
import { FIELDS, foldName, identity, inSentence, instagramUrl, readPlayer } from "./players.js";

export const MAX_ROWS = 2000;

// A spreadsheet may run a cell as a formula when it starts with = + - @ (also full-width), even
// behind spaces or invisible characters. A ' in front makes it plain text. Import takes that one '
// off again, so nothing changes on the way out and back.
const RISKY = /^['\s\p{Cc}\p{Cf}\p{Default_Ignorable_Code_Point}\u2800]*[=+\-@＝＋－＠\t\r\n]/u;
const unprotect = (text) => (text.startsWith("'") && RISKY.test(text.slice(1)) ? text.slice(1) : text);

function cell(value) {
  let text = value === null || value === undefined ? "" : String(value);
  if (RISKY.test(text)) text = `'${text}`;
  return /[",;\r\n\t]|^\s|\s$/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
}

export function toCsv(players, fields = FIELDS) {
  const lines = players.map((player) => fields.map((field) => {
    if (field === "committed") return player.committed ? "yes" : "no";
    if (field === "instagram") return player.instagram ? instagramUrl(player.instagram) : "";
    return cell(player[field]);
  }).join(","));
  return asFile([fields.join(","), ...lines]);
}

// The mark at the start makes Excel read accents correctly.
const asFile = (lines) => `\uFEFF${lines.join("\r\n")}\r\n`;

/** Any table, the first row being the headings. Not meant for importing again. */
export const tableCsv = (rows) => asFile(rows.map((row) => row.map(cell).join(",")));

/** Hands a CSV file to the browser, with today's date in its name. */
export function saveFile(name, csv) {
  const today = new Date();
  const date = [today.getFullYear(), today.getMonth() + 1, today.getDate()].map((n) => String(n).padStart(2, "0")).join("-");
  saveText(`${name}-${date}.csv`, csv, "text/csv;charset=utf-8");
}

export function saveText(filename, text, type = "text/plain") {
  const url = URL.createObjectURL(new Blob([text], { type }));
  el("a", { href: url, download: filename }).click();
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}

/** Splits CSV text into rows of cells. Handles quotes, line breaks inside quotes, and , ; or tab. */
export function splitCsv(text) {
  const source = text.replace(/^\uFEFF/, "");
  const header = source.split(/\r?\n/, 1)[0];
  const separator = [",", ";", "\t"].sort((a, b) => header.split(b).length - header.split(a).length)[0];
  const rows = [];
  let row = [];
  let value = "";
  let quoted = false;
  const endCell = () => { row.push(value); value = ""; };
  const endRow = () => { endCell(); rows.push(row); row = []; };
  for (let i = 0; i < source.length; i++) {
    const c = source[i];
    if (quoted) {
      if (c !== '"') value += c;
      else if (source[i + 1] === '"') { value += '"'; i++; }
      else quoted = false;
    } else if (c === '"' && value === "") quoted = true;
    else if (c === separator) endCell();
    else if (c === "\n" || c === "\r") {
      if (c === "\r" && source[i + 1] === "\n") i++;
      endRow();
    } else value += c;
  }
  if (quoted) throw new Error("The file ends in the middle of a quoted cell. It may be cut off.");
  if (value || row.length) endRow();
  return rows;
}

/**
 * Reads a CSV file.
 * Returns {rows, numbers, errors: [text], notes: [text]}. Row numbers are those a spreadsheet
 * shows (the header is row 1); numbers[i] belongs to rows[i].
 */
export function readCsv(text) {
  const [header = [], ...lines] = splitCsv(text);
  const columns = header.map((name) => name.trim().toLowerCase().replace(/\s+/g, "_"));
  if (!columns.includes("name")) throw new Error(`The first line must hold the column names: ${FIELDS.join(", ")}.`);
  const repeated = columns.find((name, i) => FIELDS.includes(name) && columns.indexOf(name) !== i);
  if (repeated) throw new Error(`The column "${repeated}" is in the file twice.`);

  const rows = [];
  const numbers = [];
  const errors = [];
  const notes = [];
  const seen = new Map(); // same name and country -> row number
  const names = new Map(); // same name -> row number
  const unknown = columns.filter((name) => name && !FIELDS.includes(name));
  if (unknown.length) notes.push(`These columns are not used: ${unknown.join(", ")}.`);

  lines.forEach((cells, index) => {
    const number = index + 2;
    if (cells.every((c) => !c.trim())) return;
    if (cells.length > columns.length && cells.slice(columns.length).some((c) => c.trim())) {
      errors.push(`Row ${number}: more cells than the first line has.`);
      return;
    }
    const raw = {};
    columns.forEach((name, i) => {
      const value = cells[i] ?? "";
      if (FIELDS.includes(name)) raw[name] = unprotect(value);
    });
    const { values, errors: problems } = readPlayer(raw);
    for (const problem of Object.values(problems)) errors.push(`Row ${number}: ${problem}`);
    if (Object.keys(problems).length) return;
    const key = identity(values);
    if (seen.has(key)) {
      notes.push(`Row ${number} (${inSentence(values.name)}) is the same player as row ${seen.get(key)} and will be skipped.`);
      return;
    }
    const name = foldName(values.name);
    if (names.has(name)) {
      notes.push(`Row ${number} (${inSentence(values.name)}) has the same name as row ${names.get(name)} but another country. They count as two players.`);
    }
    names.set(name, number);
    seen.set(key, number);
    rows.push(values);
    numbers.push(number);
  });
  if (rows.length > MAX_ROWS) errors.push(`The file has ${rows.length} players. ${MAX_ROWS} is the most in one go.`);
  if (!rows.length && !errors.length) errors.push("The file has no players in it.");
  return { rows, numbers, errors, notes };
}

/**
 * What the import will do, worked out with the same rules as the database.
 * Returns {inserted, updated, unchanged, warnings: [text]}.
 */
export function previewImport({ rows, numbers }, players) {
  const existing = new Map(players.map((player) => [identity(player), player]));
  const byName = new Map();
  for (const player of players) {
    const name = foldName(player.name);
    byName.set(name, [...(byName.get(name) ?? []), player.country ?? "no country"]);
  }
  const counts = { inserted: 0, updated: 0, unchanged: 0, warnings: [] };
  for (const [i, row] of rows.entries()) {
    const player = existing.get(identity(row));
    if (!player) {
      counts.inserted++;
      const countries = byName.get(foldName(row.name));
      if (countries) {
        counts.warnings.push(`Row ${numbers[i]}: ${inSentence(row.name)} (${row.country ?? "no country"}) is already here with `
          + `${countries.join(", ")}. This would add a second player.`);
      }
    } else {
      const fills = ["class_year", "class_note", "college", "committed", "instagram", "age_group"]
        .some((field) => row[field] && !player[field] && !(field in (player.kept ?? {})));  // kept: corrected by hand
      const newUtr = row.utr !== null && row.utr !== undefined && Number(player.utr ?? -1) !== row.utr;
      counts[fills || newUtr ? "updated" : "unchanged"]++;
    }
  }
  return counts;
}
