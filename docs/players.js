// The rules about a player: which tab, which side, what values are allowed.

export const STATUSES = ["Not texted", "Texted", "Requested", "Already in contact", "Wrong", "Wrong Instagram"];
/** "Committed" is not stored as a status: it is the committed mark. The contact status is kept underneath. */
export const COMMITTED = "Committed";
export const CHOICES = [...STATUSES, COMMITTED];
export const statusOf = (player) => (player.committed ? COMMITTED : player.status);

export const TABS = ["2026", "2027", "2028", "2029", "2030+", "Committed", "Older", "Needs check"];
export const SIDES = ["International", "American"];
export const FIELDS = ["name", "country", "utr", "class_year", "age_group", "class_note", "committed", "college", "instagram", "status", "notes"];

/** The tabs of the spreadsheet view. Like the lists, each player is in exactly one. */
export const AGE_GROUPS = ["U18", "19-21"];
export const NO_GROUP = "No age group";
export const SHEETS = [...AGE_GROUPS, COMMITTED, NO_GROUP];
export const sheetOf = (player) => (player.committed ? COMMITTED : player.age_group ?? NO_GROUP);

export function tabOf(player) {
  if (player.committed) return "Committed";
  if (!player.class_year) return "Needs check";
  if (player.class_year < 2026) return "Older";
  if (player.class_year > 2029) return "2030+";
  return String(player.class_year);
}

export const sideOf = (player) => (player.country === "USA" ? "American" : "International");

const LETTERS = { ß: "ss", ø: "o", ł: "l", đ: "d", ð: "d", ħ: "h", ŧ: "t", ı: "i", æ: "ae", œ: "oe" };

/** Must match private.name_key in the database: lower case, no accents, single spaces. "  Zoë  Šimić" -> "zoe simic" */
export function foldName(text) {
  return text.toLowerCase().normalize("NFKD").replace(/[\u0300-\u036f]/g, "")
    .replace(/[ßøłđðħŧıæœ]/g, (letter) => LETTERS[letter])
    .trim().replace(/\s+/g, " ");
}

/** Same player = same folded name and country. */
export const identity = (player) => `${foldName(player.name)}|${player.country ?? ""}`;

/** Accepts a profile address, @handle or handle. Returns null when empty, undefined when wrong. */
export function parseInstagram(text) {
  const handle = text.trim()
    .replace(/^(https?:\/\/)?(www\.|m\.)?instagram\.com\//i, "")
    .replace(/[/?#].*$/, "")
    .replace(/^@/, "");
  if (!text.trim()) return null;
  return /^[A-Za-z0-9._]{1,30}$/.test(handle) ? handle : undefined;
}

export const instagramUrl = (handle) => `https://www.instagram.com/${encodeURIComponent(handle)}/`;

/**
 * Turns typed text (from the form or a CSV) into clean values.
 * Only looks at the fields present in `text`. Returns {values, errors: {field: message}}.
 */
export function readPlayer(text) {
  const values = {};
  const errors = {};
  const readers = {
    name(v) {
      if (!v) errors.name = "A name is needed.";
      else if (v.length > 120) errors.name = "The name is too long (120 letters at most).";
      return v.replace(/\s+/g, " ");
    },
    country(v) {
      if (v && !/^[A-Za-z]{3}$/.test(v)) errors.country = "Use the 3-letter country code, like USA or ESP.";
      return v.toUpperCase() || null;
    },
    utr(v) {
      if (!v) return null;
      if (!/^\d{1,2}(\.\d{1,10})?$/.test(v) || Number(v) > 16.5) errors.utr = "UTR is a number from 0 to 16.5, like 9.75.";
      return Math.round(Number(v) * 100) / 100;
    },
    class_year(v) {
      if (!v) return null;
      if (!/^20\d\d$|^2100$/.test(v)) errors.class_year = "Use a 4-digit year, like 2028, or leave it empty.";
      return Number(v);
    },
    age_group(v) {
      const group = AGE_GROUPS.find((g) => g.toLowerCase() === v.toLowerCase());
      if (v && !group) errors.age_group = `Age group must be one of: ${AGE_GROUPS.join(", ")}.`;
      return group ?? null;
    },
    class_note: (v) => limited("class_note", v, 500) || null,
    college: (v) => limited("college", v, 120) || null,
    notes: (v) => limited("notes", v, 2000),
    committed(v) {
      const word = v.toLowerCase();
      if (!["yes", "no", "true", "false", ""].includes(word)) errors.committed = "Committed must be yes or no.";
      return word === "yes" || word === "true";
    },
    instagram(v) {
      const handle = parseInstagram(v);
      if (handle === undefined) errors.instagram = "This is not an Instagram name or profile link.";
      return handle ?? null;
    },
    status(v) {
      const status = v ? STATUSES.find((s) => s.toLowerCase() === v.toLowerCase()) : STATUSES[0];
      if (!status) errors.status = `Status must be one of: ${STATUSES.join(", ")}.`;
      return status;
    },
  };
  function limited(field, v, max) {
    if (v.length > max) errors[field] = `Too long (${max} characters at most).`;
    return v;
  }
  for (const field of FIELDS) {
    if (field in text) values[field] = readers[field](String(text[field] ?? "").replace(/\r\n?/g, "\n").trim());
  }
  return { values, errors };
}

export const LABELS = {
  name: "Name", country: "Country", utr: "UTR", class_year: "Class", age_group: "Age group", class_note: "Class note",
  committed: "Committed", college: "College", instagram: "Instagram", status: "Status", notes: "Notes",
};

/** Takes out invisible characters that change the reading direction of the text around them. */
export const plain = (text) => text.replace(/[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, "");

/** For a name inside a sentence: right-to-left letters in it cannot reorder the words beside it. */
export const inSentence = (text) => `\u2068${plain(text)}\u2069`;

export function showValue(field, value) {
  if (field === "committed") return value ? "yes" : "no";
  if (value === null || value === undefined || value === "") return "empty";
  if (field === "utr") return Number(value).toFixed(2);
  return typeof value === "string" ? inSentence(value) : String(value);
}
