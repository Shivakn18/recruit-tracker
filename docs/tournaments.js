// The Tournaments page and this and next week's tournaments on Home: the USTA and ITF lists, the Scout button, and what a scout found.
import { $, el, setText, toast } from "./dom.js";
import { inSentence, instagramUrl, plain, showValue, statusOf } from "./players.js";
import { saveFile } from "./csv.js";
import { excelFile, pdfFile } from "./export.js";
import * as api from "./api.js";
import * as store from "./store.js";
import { CELLS, Row } from "./list.js";

const SOURCES = ["USTA", "ITF"];
const OVERLAP_MS = 5000;
const tournaments = new Map(); // id -> row from the database

let source = "USTA";
let open = null; // id of the tournament whose results are on screen
let results = null; // {id, scoutedAt, rows} of that tournament
let draw18or16 = null;
const resultRows = new Map(); // player id -> Row, for the girls on screen
let canEdit = false;
let loaded = false;
let lastSeen = 0;
let generation = 0; // goes up when the data is cleared, so late answers are dropped
let actions = { open() {}, back() {} };

// ---------- Data ----------

/** All tournaments, or only what changed since the last look. Returns true when something is new. */
async function load(everything) {
  const started = generation;
  const rows = await api.tournaments(everything || !lastSeen ? null : new Date(lastSeen - OVERLAP_MS).toISOString());
  if (started !== generation) return false;
  let changed = !loaded;
  if (everything) {
    const found = new Set(rows.map((row) => row.id));
    for (const id of tournaments.keys()) if (!found.has(id)) { tournaments.delete(id); changed = true; }
  }
  for (const row of rows) {
    if (tournaments.get(row.id)?.updated_at !== row.updated_at) changed = true;
    tournaments.set(row.id, row);
    lastSeen = Math.max(lastSeen, Date.parse(row.updated_at) || 0);
  }
  loaded = true;
  return changed;
}

async function loadResults() {
  const row = tournaments.get(open);
  if (!row || (results?.id === open && results.scoutedAt === row.scouted_at)) return;
  const started = generation;
  const rows = await api.scoutedPlayers(row.id);
  if (started === generation && open === row.id) results = { id: row.id, scoutedAt: row.scouted_at, rows };
}

/** Called with every live update. Does nothing until the page was opened once. */
export async function update() {
  if (!loaded || ($("#page-tournaments").hidden && $("#page-home").hidden)) return;
  if (await load(false)) { await loadResults(); render(); }
  else if (weekShown !== today()) render(); // a page left open overnight moves on by itself
}

/** After an import. */
export async function reload() {
  await load(true);
  results = null;
  await loadResults();
  render();
}

export const find = async (from, sourceId) => {
  await load(true);
  return [...tournaments.values()].find((row) => row.source === from && row.source_id === sourceId);
};

export function clear() {
  generation++;
  tournaments.clear();
  loaded = false;
  lastSeen = 0;
  open = results = draw18or16 = null;
  $("#filter-form").reset();
  $("#tournament-list").replaceChildren();
  $("#scout-result").replaceChildren();
  delete $("#scout-result").dataset.key;
  resultRows.clear();
  $("#week").replaceChildren();
}

export function setCanEdit(value) {
  canEdit = value;
  if (loaded) render();
}

/** Opens the page: the lists, or the results of one tournament. */
export async function show(id = null) {
  if (id !== open) { results = null; draw18or16 = null; }
  open = id;
  if (id && tournaments.has(id)) source = tournaments.get(id).source;
  render();
  try {
    await load(true);
    if (open !== id) return; // moved on meanwhile
    if (id && tournaments.has(id)) source = tournaments.get(id).source;
    await loadResults();
    render();
  } catch (error) {
    if (!error.sessionEnded && !loaded) setText($("#tournament-count"), `The tournaments could not be loaded. ${error.message}`);
    else if (!error.sessionEnded) toast(error.message, true);
  }
}

// ---------- This week and next week, on Home ----------

let weekShown = ""; // the day Home was drawn for

export async function showHome() {
  open = results = draw18or16 = null; // left the results page, so the cards show See results again
  render();
  try {
    await load(true);
    render();
  } catch { /* Home works without it; the next visit tries again */ }
}

const isoDay = (date) => [date.getFullYear(), date.getMonth() + 1, date.getDate()].map((n) => String(n).padStart(2, "0")).join("-");

/** Monday to Sunday of the week a day is in. */
function weekOf(text) {
  const date = new Date(`${text}T12:00:00`);
  const monday = date.getDate() - ((date.getDay() + 6) % 7);
  const at = (n) => isoDay(new Date(date.getFullYear(), date.getMonth(), monday + n, 12));
  return { starts: at(0), ends: at(6) };
}

function weekAfter(week) {
  const date = new Date(`${week.ends}T12:00:00`);
  return weekOf(isoDay(new Date(date.getFullYear(), date.getMonth(), date.getDate() + 1, 12)));
}

/** Tournaments with girls' 18s or 16s this week and next week. When both are empty: the next week that has any. */
function renderWeek() {
  weekShown = today();
  if (!loaded) return;
  const mine = [...tournaments.values()].filter((row) => row.draws.length).sort((a, b) => a.starts.localeCompare(b.starts)
    || levelOrder(a.level) - levelOrder(b.level) || a.level.localeCompare(b.level) || a.name.localeCompare(b.name));
  const during = (week) => mine.filter((row) => row.starts <= week.ends && row.ends >= week.starts);
  const parts = [];
  const add = (title, week, rows, none) => {
    parts.push(el("h3", {}, title), el("p", { class: "muted" }, dates(week)));
    if (!rows.length) { parts.push(el("p", {}, none())); return; }
    for (const from of SOURCES) {
      const part = rows.filter((row) => row.source === from);
      if (part.length) parts.push(el("h4", {}, `${from} (${part.length})`), el("ul", { class: "tournament-list" }, ...part.map(card)));
      else if (none) parts.push(el("p", {}, `${from}: ${none(from)}`)); // so that a missing list does not look like a mistake
    }
  };
  const now = weekOf(today());
  const next = weekAfter(now);
  const nowRows = during(now);
  const nextRows = during(next).filter((row) => !nowRows.includes(row)); // one that runs on is listed once, under this week
  add("This week's tournaments", now, nowRows, (from) => `${from ? "no" : "No"} girls' 18s or 16s this week.`);
  add("Next week's tournaments", next, nextRows, (from) => {
    const runsOn = nowRows.some((row) => row.ends >= next.starts && (!from || row.source === from));
    return `${from ? "no" : "No"} ${runsOn ? "other " : ""}girls' 18s or 16s next week.`;
  });
  if (!nowRows.length && !nextRows.length) {
    const later = mine.find((row) => row.starts > next.ends);
    if (later) add("Coming up", weekOf(later.starts), during(weekOf(later.starts)));
  }
  $("#week").replaceChildren(...parts);
}

// ---------- The lists ----------

const day = (text, options) => new Date(`${text}T12:00:00`).toLocaleDateString("en-US", options);

export function dates({ starts, ends }) {
  const full = { month: "short", day: "numeric", year: "numeric" };
  if (starts === ends) return day(starts, full);
  const sameYear = starts.slice(0, 4) === ends.slice(0, 4);
  return `${day(starts, sameYear ? { month: "short", day: "numeric" } : full)} – ${day(ends, full)}`;
}

function today() {
  return isoDay(new Date());
}

const fold = (text) => (text ?? "").toLowerCase().normalize("NFKD").replace(/[\u0300-\u036f]/g, "");
const levelOrder = (level) => (level === "JGS" ? -1000 : /^J\d/.test(level) ? -Number(level.slice(1)) : 0);
const levelName = (level) => (level === "JGS" ? "Junior Grand Slam" : level);

/** Fills a drop-down, keeping what was picked if it is still there. */
function options(select, first, items) {
  const wanted = JSON.stringify(items);
  if (select.dataset.items === wanted) return;
  const picked = select.value;
  select.replaceChildren(...first.map(([value, text]) => el("option", { value }, text)), ...items.map(([value, text]) => el("option", { value }, text)));
  select.value = picked;
  if (select.selectedIndex < 0) select.selectedIndex = 0;
  select.dataset.items = wanted;
}

function filtered(all) {
  const words = fold($("#tournament-search").value).split(/\s+/).filter(Boolean);
  const [level, place, month, scout] = ["level", "place", "month", "scout"].map((name) => $(`#tournament-${name}`).value);
  const now = today();
  return all.filter((row) => {
    const text = fold(`${row.name} ${row.city} ${row.region}`);
    if (!words.every((word) => text.includes(word))) return false;
    if (level && row.level !== level) return false;
    if (place && row.region !== place) return false;
    if (month === "past" ? row.ends >= now : month ? !row.starts.startsWith(month) : row.ends < now && !["done", "checked", "unchecked"].includes(scout)) return false;
    if (scout === "girls") return row.draws.length > 0;
    if (scout === "done") return row.scouted_count > 0;
    if (scout === "checked") return Boolean(row.verified_at);
    if (scout === "unchecked") return row.scouted_count > 0 && !row.verified_at;
    return !scout || row.scout === scout;
  }).sort((a, b) => a.starts.localeCompare(b.starts) || levelOrder(a.level) - levelOrder(b.level) || a.name.localeCompare(b.name));
}

function render() {
  if (!$("#page-home").hidden) return renderWeek();
  $("#tournament-lists").hidden = Boolean(open);
  $("#scout-result").hidden = !open;
  if (open) return renderResults();
  const now = today();
  for (const button of document.querySelectorAll("#sources button")) {
    const count = [...tournaments.values()].filter((row) => row.source === button.dataset.source && row.ends >= now).length;
    button.setAttribute("aria-pressed", String(button.dataset.source === source));
    setText($(".n", button), loaded ? ` ${count}` : "");
  }
  const all = [...tournaments.values()].filter((row) => row.source === source);
  const levels = [...new Set(all.map((row) => row.level))].sort((a, b) => levelOrder(a) - levelOrder(b) || a.localeCompare(b));
  const places = [...new Set(all.map((row) => row.region).filter(Boolean))].sort((a, b) => a.localeCompare(b));
  const months = [...new Set(all.filter((row) => row.ends >= now).map((row) => row.starts.slice(0, 7)))].sort();
  setText($("#place-label"), source === "USTA" ? "State" : "Country");
  options($("#tournament-level"), [["", "All levels"]], levels.map((level) => [level, levelName(level)]));
  options($("#tournament-place"), [["", source === "USTA" ? "All states" : "All countries"]], places.map((place) => [place, place]));
  options($("#tournament-month"), [["", "All upcoming"]], [
    ...months.map((month) => [month, day(`${month}-01`, { month: "long", year: "numeric" })]),
    ...(all.some((row) => row.ends < now) ? [["past", "Past"]] : [])]);
  options($("#tournament-scout"), [["", "All"]], [
    ...(source === "USTA" ? [["girls", "With girls' 18s or 16s"]] : []), ["requested", "Scout requested"], ["done", "Scouted"], ["checked", "Double-checked"], ["unchecked", "Not double-checked yet"], ["no list", "Entry list not out"]]);

  if (!loaded) { setText($("#tournament-count"), "Loading tournaments…"); return; }
  const rows = filtered(all);
  setText($("#tournament-count"), !all.length ? `No ${source} tournaments have been added yet.`
    : rows.length === 1 ? "1 tournament" : `${rows.length} tournaments`);
  const checked = all.map((row) => row.checked_at).sort((a, b) => Date.parse(a) - Date.parse(b)).at(-1);
  setText($("#tournament-checked"), checked ? `List last checked on the ${source} site: ${when(checked)}` : "");
  const focused = document.activeElement?.closest?.("#tournament-list li")?.dataset.id;
  $("#tournament-list").replaceChildren(...rows.map(card));
  if (focused) $(`#tournament-list li[data-id="${focused}"] button`)?.focus({ preventScroll: true });
}

const link = (row) => el("a", { href: row.url, target: "_blank", rel: "noopener noreferrer" }, `Open on the ${row.source} site`);
const girls = (row) => (row.draws.length ? `Girls' ${row.draws.join(" and ")}` : "No girls' 18s or 16s");
const line = (row) => [levelName(row.level), dates(row), [row.city, row.region].filter(Boolean).join(", "), row.surface].filter(Boolean).map(plain).join(" · ");

function card(row) {
  return el("li", { class: "tournament", "data-id": row.id },
    el("h3", {}, plain(row.name)), el("p", {}, line(row)),
    row.source === "USTA" ? el("p", { class: "muted" }, girls(row)) : null,
    el("p", {}, link(row)), checkLabel(row), scoutPart(row));
}

const when = (iso) => new Date(iso).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" });

/** Everybody sees whether a person looked through what the scout found. */
function checkLabel(row) {
  if (!row.scouted_count) return null;
  if (!row.verified_at) return el("p", { class: "muted" }, "Not double-checked yet");
  return el("p", {}, el("span", { class: "badge checked" }, `✓ Double-checked by ${plain(store.nameOf(row.verified_by) ?? "someone")}, ${when(row.verified_at)}`));
}

/** On the results page also the button, for those who can edit. */
function checkPart(row) {
  return el("div", { class: "actions" }, checkLabel(row), canEdit
    ? el("button", { type: "button", id: "verify", class: row.verified_at ? "link" : "", onclick: (event) => verify(row, !row.verified_at, event.target) },
      row.verified_at ? "Remove double-check" : "Mark as double-checked") : null);
}

async function verify(row, wanted, button) {
  button.disabled = true;
  try {
    await api.verifyScout(row.id, wanted, results.scoutedAt);
    toast(wanted ? "Marked as double-checked. Everyone can see it." : "Double-check removed.");
  } catch (error) {
    if (!error.sessionEnded) toast(error.message, true);
  }
  try {
    await load(false);
    await loadResults();
  } catch { /* the next live update brings it */ }
  render();
  $("#verify")?.focus({ preventScroll: true });
}

/** What stands below the link: the Scout button, or how far the scout is. */
function scoutPart(row) {
  const ask18 = (text) => (canEdit && row.draws.length
    ? el("button", { type: "button", onclick: (event) => request(row, true, event.target) }, text) : null);
  const see = row.scouted_count > 0 && !open
    ? el("button", { type: "button", class: "primary", onclick: () => actions.open(row.id) }, `See results (${row.scouted_count} ${row.scouted_count === 1 ? "girl" : "girls"})`) : null;
  if (row.scout === "requested") {
    return el("div", { class: "actions" }, see,
      el("span", { class: "badge" }, `Scout requested by ${plain(store.nameOf(row.requested_by) ?? "someone")}, ${when(row.requested_at)}`),
      canEdit ? el("button", { type: "button", class: "link", onclick: (event) => request(row, false, event.target) }, "Cancel request") : null);
  }
  if (row.scout === "no list") {
    return el("div", { class: "actions" }, el("span", { class: "badge" }, `Entry list was not out on ${when(row.scouted_at)}`), ask18("Scout again"));
  }
  if (see || open) return el("div", { class: "actions" }, see, ask18("Scout again"));
  const button = ask18("Scout");
  button?.classList.add("primary");
  return button && el("div", { class: "actions" }, button);
}

async function request(row, wanted, button) {
  button.disabled = true;
  try {
    await api.requestScout(row.id, wanted);
    await load(false);
    toast(wanted ? `Scout requested for ${inSentence(row.name)}. The results appear here once the scout has been run.` : "Request cancelled.");
  } catch (error) {
    if (!error.sessionEnded) toast(error.message, true);
  }
  render();
}

// ---------- The results of one scout ----------

const LABELS = { utr: "UTR", class_year: "Class", college: "College", instagram: "Instagram" };

/** What the scout found but left alone, because somebody had corrected it. */
function notUsed(player) {
  const { committed, college, class_year: year } = player.not_used ?? {};
  const found = [committed ? `committed${college ? ` to ${plain(college)}` : ""}` : college && `college ${plain(college)}`, year && `class ${year}`].filter(Boolean);
  return found.length ? `Your correction kept. The scout found: ${found.join(", ")}` : "";
}

function whatChanged(player) {
  const kept = notUsed(player);
  const changed = changesOf(player);
  return kept ? [changed === "No change" ? "" : changed, kept].filter(Boolean).join(". ") : changed;
}

function changesOf(player) {
  if (player.outcome === "new") return "New player";
  const parts = Object.entries(player.changes).filter(([field]) => field in LABELS)
    .map(([field, [before, after]]) => (before === null || before === "" ? `${LABELS[field]}: ${showValue(field, after)}`
      : `${LABELS[field]}: ${showValue(field, before)} → ${showValue(field, after)}`));
  if (player.changes.committed) parts.unshift("Now committed");
  return parts.join(", ") || "No change";
}

const statusNow = (player) => { const now = store.players.get(player.player_id); return now ? statusOf(now) : ""; };
/** What the database says now, so a correction shows here too. A deleted player stays as the scout found her. */
const current = (player) => { const now = store.players.get(player.player_id); return now ? { ...player, ...now } : player; };

function renderResults() {
  const box = $("#scout-result");
  const row = tournaments.get(open);
  const back = el("button", { type: "button", class: "link back", onclick: () => actions.back() }, "Back to tournaments");
  if (!row) {
    delete box.dataset.key;
    box.replaceChildren(back, el("p", {}, loaded ? "This tournament is no longer in the list." : "Loading…"));
    return;
  }
  const head = [back, el("h2", {}, plain(row.name)), el("p", {}, line(row)), el("p", {}, link(row))];
  if (results?.id !== open) {
    delete box.dataset.key;
    box.replaceChildren(...head, el("p", {}, "Loading…"));
    return;
  }
  const { rows } = results;
  if (!rows.length) {
    delete box.dataset.key;
    box.replaceChildren(...head, el("p", {}, "There are no results yet."), scoutPart(row) ?? "");
    return;
  }
  const draws = ["18s", "16s"].filter((name) => rows.some((player) => player.draw === name));
  if (!draws.includes(draw18or16)) [draw18or16] = draws;
  const shown = rows.filter((player) => player.draw === draw18or16);
  const count = (outcome) => new Set(rows.filter((player) => player.outcome === outcome).map((player) => player.player_id)).size;
  // Drawn anew only when the list itself is another one, so a menu or note in use is never taken away.
  const top = () => el("div", { class: "scout-head" }, ...head,
    el("p", {}, `Scouted on ${when(row.scouted_at)}: ${row.scouted_count} ${row.scouted_count === 1 ? "girl" : "girls"}. ${count("new")} new, ${count("updated")} updated, ${count("same")} without changes.`),
    checkPart(row),
    el("div", { class: "actions" }, el("button", { type: "button", class: "primary", onclick: () => exportResults(row, rows, "xlsx") }, "Export to Excel"),
      el("button", { type: "button", class: "primary", onclick: () => exportResults(row, rows, "pdf") }, "Export to PDF")),
    scoutPart(row) ?? "");
  const key = JSON.stringify([open, results.scoutedAt, draw18or16, canEdit, shown.map((player) => (store.players.has(player.player_id) ? 1 : 0)).join("")]);
  if (box.dataset.key === key) {
    if (box.dataset.version !== row.updated_at) $(".scout-head", box).replaceWith(top());
    box.dataset.version = row.updated_at;
    for (const each of resultRows.values()) each.update();
    return;
  }
  resultRows.clear();
  const headings = ["#", "Name", "From", "UTR", "Class", "Commitment", "Instagram", "Status", "Notes", "What changed", ...(canEdit ? ["Edit"] : [])];
  const table = el("table", {},
    el("thead", {}, el("tr", {}, ...headings.map((text) => el("th", { scope: "col" }, text)))),
    el("tbody", {}, ...shown.map(resultRow)));
  const { scrollLeft = 0 } = $(".table-scroll", box) ?? {};
  box.replaceChildren(top(),
    draws.length > 1 ? el("div", { class: "sides", role: "group", "aria-label": "Age group" }, ...draws.map((name) =>
      el("button", { type: "button", "aria-pressed": String(name === draw18or16), onclick: () => { draw18or16 = name; renderResults(); } },
        `Girls' ${name} `, el("span", { class: "n" }, String(rows.filter((player) => player.draw === name).length))))) : el("h3", {}, `Girls' ${draws[0]}`),
    el("div", { class: "table-scroll", tabindex: "0", role: "region", "aria-label": `Girls' ${draw18or16}` }, table));
  $(".table-scroll", box).scrollLeft = scrollLeft;
  box.dataset.key = key;
  box.dataset.version = row.updated_at;
}

/** One girl: the same menu, notes and Edit button as in the player list. */
function resultRow(player) {
  const cells = Object.fromEntries(CELLS.map((name) => [name, el(name === "state" ? "div" : name === "name" ? "strong" : "span", { class: name })]));
  cells.state.hidden = true;
  if (store.players.has(player.player_id)) resultRows.set(player.player_id, new Row(player.player_id, cells));
  else {
    setText(cells.name, plain(player.name));
    setText(cells.country, player.country ?? "");
    setText(cells.utr, player.utr === null ? "" : showValue("utr", player.utr));
    setText(cells.class, String(player.class_year ?? plain(player.class_note ?? "")));
    setText(cells.commit, !player.committed ? "No" : player.college ? `Yes - ${plain(player.college)}` : "Yes");
    if (player.instagram) cells.ig.append(el("a", { href: instagramUrl(player.instagram), target: "_blank", rel: "noopener noreferrer" }, `@${player.instagram}`));
    setText(cells.notes, "No longer in the player list");
  }
  const td = (...items) => el("td", {}, ...items);
  return el("tr", {}, td(String(player.position)), td(cells.name), td(cells.country, player.home ? el("span", { class: "home-town" }, plain(player.home)) : ""),
    td(cells.utr), td(cells.class), td(cells.commit), td(cells.ig), td(cells.status, cells.state), td(cells.notes), td(whatChanged(player)), ...(canEdit ? [td(cells.edit)] : []));
}

/** Called after every change to players, from here, from the lists or from another coach. */
export function drawPlayers(ids) {
  if (!open || !results || $("#page-tournaments").hidden) return; // drawn when the page is opened
  if (ids.some((id) => resultRows.has(id) !== store.players.has(id))) renderResults();
  for (const id of ids) resultRows.get(id)?.update();
}

const FILLS = { "Not texted": "D9D9D9", Texted: "C6EFCE", Requested: "FFEB9C", "Already in contact": "BDD7EE", Wrong: "FFC7CE", "Wrong Instagram": "F8CBAD", Committed: "DCC8F2" };
const COLUMNS = [
  { title: "#", width: 6, points: 26 }, { title: "Name", width: 28, points: 126 }, { title: "Country", width: 10, points: 44 }, { title: "Home", width: 24, points: 96 },
  { title: "UTR", width: 8, points: 34, format: 2 }, { title: "Class", width: 16, points: 64 }, { title: "Commitment", width: 26, points: 90 },
  { title: "Instagram", width: 26, points: 96 }, { title: "Status", width: 19, points: 66 }, { title: "What changed", width: 32, points: 82 },
];

/** One tab (Excel) or section (PDF) for each age group, never mixed. */
function exportResults(row, rows, kind) {
  const name = `scout-${fold(row.name).replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60)}`;
  const tables = ["18s", "16s"].map((draw) => ({
    name: `Girls ${draw}`,
    columns: COLUMNS,
    rows: rows.filter((player) => player.draw === draw).map(current).map((player) => {
      const status = statusNow(player);
      return [player.position, { text: plain(player.name), bold: true }, player.country, plain(player.home ?? ""), player.utr === null ? null : Number(player.utr),
        player.class_year ?? plain(player.class_note ?? ""), !player.committed ? "No" : player.college ? `Yes - ${plain(player.college)}` : "Yes",
        player.instagram ? { text: `@${player.instagram}`, link: instagramUrl(player.instagram) } : null, { text: status, fill: FILLS[status] }, plain(whatChanged(player))];
    }),
  })).filter((table) => table.rows.length);
  if (kind === "pdf") saveFile(name, pdfFile(plain(row.name), `${plain(line(row))} · Scouted on ${when(row.scouted_at)}`, tables), "pdf", "application/pdf");
  else saveFile(name, excelFile(tables), "xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet");
  toast(`${kind === "pdf" ? "PDF" : "Excel file"} saved: ${tables.map((table) => `${table.name} (${table.rows.length})`).join(" and ")}.`);
}

// ---------- Start ----------

export function setUp(callbacks) {
  actions = callbacks;
  for (const button of document.querySelectorAll("#sources button")) {
    button.addEventListener("click", () => {
      if (source === button.dataset.source) return;
      source = button.dataset.source;
      $("#filter-form").reset();
      render();
    });
  }
  $("#filter-form").addEventListener("submit", (event) => event.preventDefault());
  $("#filter-form").addEventListener("input", render);
  $("#tournament-clear").addEventListener("click", () => { $("#filter-form").reset(); render(); });
}
