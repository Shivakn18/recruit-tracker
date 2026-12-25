// The player list: tabs, sides, search, filters and the rows.
import { $, el, setText, toast } from "./dom.js";
import { TABS, SIDES, CHOICES, COMMITTED, LABELS, AGE_GROUPS, NO_GROUP, SHEETS, statusOf, sheetOf, tabOf, sideOf, foldName, instagramUrl, showValue, plain, inSentence } from "./players.js";
import { players, nameOf, drafts, setDraft, dropDraft, keepMine, saveDrafts } from "./store.js";

const VIEW_KEY = "rt.view"; // only the tab and side, never player data
const AUTOSAVE_MS = 3000;
const CHUNK = 250;

const view = { interface: "lists", tab: "2027", side: "International", sheet: AGE_GROUPS[0], limit: CHUNK };
const isSheet = () => view.interface === "sheet";
/** The tabs a player is under in the interface on screen, and the ones chosen there. */
const placeOf = (player) => (isSheet() ? [sheetOf(player)] : [tabOf(player), sideOf(player)]);
const placeChosen = () => (isSheet() ? [view.sheet] : [view.tab, view.side]);
export const whereIs = (player) => placeOf(player).join(", ");
/** The age group for a player added from the sheet on screen. */
export const openAgeGroup = () => (isSheet() && AGE_GROUPS.includes(view.sheet) ? view.sheet : null);
const rows = new Map(); // id -> Row, for every row drawn so far
const stay = new Set(); // rows just edited here; they stay in view until the user changes the view
let canEdit = false;
let actions = {};

export function setUp(callbacks) {
  actions = callbacks;
  try {
    const saved = JSON.parse(sessionStorage.getItem(VIEW_KEY));
    if (TABS.includes(saved?.tab)) view.tab = saved.tab;
    if (SIDES.includes(saved?.side)) view.side = saved.side;
    if (SHEETS.includes(saved?.sheet)) view.sheet = saved.sheet;
  } catch { /* first visit */ }

  for (const tab of TABS) $("#tabs").append(switchButton(tab, () => choose({ tab })));
  for (const side of SIDES) $("#sides").append(switchButton(side, () => choose({ side })));
  for (const sheet of SHEETS) $("#sheet-tabs").append(switchButton(sheet, () => choose({ sheet })));
  for (const button of document.querySelectorAll(".sheet-head button")) {
    button.addEventListener("click", () => {
      const orders = button.dataset.sort.split(" ");
      $("#sort").value = orders[(orders.indexOf($("#sort").value) + 1) % orders.length];
      redraw();
    });
  }
  $("#grid").addEventListener("scroll", () => {
    const grid = $("#grid");
    if (!isSheet() || $("#more").hidden || grid.scrollHeight - grid.scrollTop - grid.clientHeight > 800) return;
    view.limit += CHUNK;
    draw([]);
  }, { passive: true });
  $("#filter-status").append(el("option", { value: "" }, "Any"), ...CHOICES.map((s) => el("option", { value: s }, s)));

  for (const id of ["search", "search-all", "filter-status", "filter-from", "filter-class", "filter-min", "filter-max", "sort"]) {
    $(`#${id}`).addEventListener("input", redraw);
  }
  $("#filters-clear").addEventListener("click", clearFilters);
  $("#more").addEventListener("click", () => {
    const next = view.limit;
    view.limit += CHUNK;
    draw();
    $("#list").children[next]?.querySelector("a, button, select")?.focus();
  });
  $("#filters").open = filtersStartOpen();
}

function switchButton(name, onclick) {
  return el("button", { type: "button", "data-name": name, onclick }, name, " ", el("span", { class: "n" }));
}

/** Goes to a tab or side. Turns "All tabs" off, as the user asked for one place. */
function choose(change) {
  Object.assign(view, change);
  $("#search-all").checked = false;
  sessionStorage.setItem(VIEW_KEY, JSON.stringify({ tab: view.tab, side: view.side, sheet: view.sheet }));
  redraw();
}

/** The spreadsheet starts with more room for its rows; its headings sort as well. */
const filtersStartOpen = () => !isSheet() && matchMedia("(min-width: 900px)").matches;

/** Changes between the class lists and the spreadsheet. Unsaved text lives in the drafts, so it comes along. */
export function showInterface(name) {
  if (view.interface === name) return;
  view.interface = name;
  $("#filters").open = filtersStartOpen();
  rows.clear();
  $("#list").replaceChildren();
  redraw();
}

function emptyFilters() {
  for (const id of ["search", "filter-status", "filter-from", "filter-class", "filter-min", "filter-max"]) $(`#${id}`).value = "";
  $("#search-all").checked = false;
}

function clearFilters() {
  emptyFilters();
  $("#sort").value = "utr-desc";
  redraw();
}

/** After the user changed what they want to see. */
function redraw() {
  stay.clear();
  view.limit = CHUNK;
  $("#grid").scrollTop = 0;
  draw();
}

/** After the edit window: the player may now belong somewhere else. */
export function drawAfterEdit(id) {
  stay.delete(id);
  draw();
}

export function setCanEdit(value) {
  if (canEdit === value) return;
  canEdit = value;
  rows.clear();
  $("#list").replaceChildren();
}

export function reset() {
  rows.clear();
  stay.clear();
  for (const id of ["#list", "#unsaved", "#empty", "#count"]) {
    $(id).replaceChildren();
    delete $(id).dataset.key;
  }
  emptyFilters();
}

/** Shows one player wherever they are. */
function goTo(id) {
  const player = players.get(id);
  if (!player) return;
  actions.showPlayers(view.interface); // the line with unsaved names is on every page
  emptyFilters();
  choose(isSheet() ? { sheet: sheetOf(player) } : { tab: tabOf(player), side: sideOf(player) });
  while (!rows.get(id)?.node.isConnected && view.limit < players.size) { view.limit += CHUNK; draw(); }
  const row = rows.get(id);
  row?.node.scrollIntoView({ block: "center" });
  (row?.notes ?? row?.node.querySelector("a, button"))?.focus({ preventScroll: true });
}

// ---------- What to show ----------

function filters() {
  const number = (id) => ($(id).value === "" ? null : Number($(id).value));
  return {
    text: foldName($("#search").value),
    all: $("#search-all").checked,
    status: $("#filter-status").value,
    from: isSheet() ? $("#filter-from").value : "",
    year: isSheet() ? $("#filter-class").value : "",
    min: number("#filter-min"),
    max: number("#filter-max"),
  };
}

function matches(player, f) {
  if (f.text) {
    const name = player.name_key ?? foldName(player.name);
    if (!f.text.split(" ").every((word) => name.includes(word))) return false;
  }
  if (f.status && statusOf(player) !== f.status) return false;
  if (f.from && sideOf(player) !== f.from) return false;
  if (f.year && (f.year === "none" ? player.class_year : String(player.class_year) !== f.year)) return false;
  if (f.min !== null && !(player.utr !== null && player.utr >= f.min)) return false;
  if (f.max !== null && !(player.utr !== null && player.utr <= f.max)) return false;
  return true;
}

const byName = new Intl.Collator("en", { sensitivity: "base" }).compare;
const SORTS = {
  name: (a, b) => byName(a.name, b.name),
  country: (a, b) => byName(a.country ?? "~", b.country ?? "~") || byName(a.name, b.name),
  class: (a, b) => (a.class_year ?? 9999) - (b.class_year ?? 9999) || byName(a.name, b.name),
  status: (a, b) => CHOICES.indexOf(statusOf(a)) - CHOICES.indexOf(statusOf(b)) || byName(a.name, b.name),
  "utr-desc": (a, b) => (b.utr ?? -1) - (a.utr ?? -1) || byName(a.name, b.name),
  "utr-asc": (a, b) => (a.utr ?? 99) - (b.utr ?? 99) || byName(a.name, b.name),
};

const playersText = (n) => (n === 1 ? "1 player" : `${n} players`);

/**
 * Draws counts and rows.
 * changedIds: given for live updates and saves. Then a row in use stays where it is,
 * and what the user is looking at does not move on screen.
 */
export function draw(changedIds = null) {
  const f = filters();
  const counts = {};
  const wanted = placeChosen();
  const years = new Set();
  const chosen = [];
  let elsewhere = 0;
  let here = 0;

  for (const player of players.values()) {
    const [tab, side] = placeOf(player);
    const inView = f.all || (tab === wanted[0] && side === wanted[1]);
    if (player.class_year) years.add(player.class_year);
    if (!player.gone) {
      counts[tab] = (counts[tab] ?? 0) + 1;
      if (side && tab === wanted[0]) counts[side] = (counts[side] ?? 0) + 1;
      if (inView) here++;
    }
    const row = rows.get(player.id);
    const held = row?.node.isConnected && (stay.has(player.id) || (changedIds && row.busy()));
    const fits = player.gone || matches(player, f); // a deleted player is only here for its unsaved text
    if (held || (inView && fits)) chosen.push(player);
    else if (!inView && f.text && fits) elsewhere++;
  }
  for (const id of rows.keys()) if (!players.has(id)) rows.delete(id);

  for (const button of document.querySelectorAll("#tabs button, #sides button, #sheet-tabs button")) {
    const { name } = button.dataset;
    setText($(".n", button), String(counts[name] ?? 0));
    button.setAttribute("aria-pressed", String(!f.all && wanted.includes(name)));
    if (name === NO_GROUP) button.hidden = !counts[name] && !wanted.includes(name);
  }

  drawYears(years);
  for (const button of document.querySelectorAll(".sheet-head button")) {
    const order = button.dataset.sort.split(" ").includes($("#sort").value) ? $("#sort").value : "";
    button.dataset.order = order && (order.endsWith("desc") ? "down" : "up");
  }

  chosen.sort(SORTS[$("#sort").value]);
  const shown = chosen.slice(0, view.limit);
  const place = f.all ? "all tabs" : wanted.join(", ");
  const filtering = Boolean(f.status || f.from || f.year) || f.min !== null || f.max !== null;

  const change = () => {
    const nodes = shown.map((player) => {
      let row = rows.get(player.id);
      if (!row) rows.set(player.id, row = new Row(player.id));
      else if (!changedIds || changedIds.includes(player.id) || !row.node.isConnected) row.update();
      return row.node;
    });
    arrange($("#list"), nodes);
    setText($("#count"), chosen.length === here
      ? `${playersText(here)} in ${place}` : `${chosen.length} of ${playersText(here)} in ${place}`);
    setText($("#filters-on"), filtering ? " (on)" : "");
    $("#more").hidden = chosen.length <= view.limit;
    setText($("#more"), `Show more (${chosen.length - shown.length} left)`);
    drawEmpty(chosen.length, elsewhere, filtering);
    drawUnsaved();
  };
  if (changedIds) keepPlace(change);
  else change();
}

/** The years to filter on: those that players really have. */
function drawYears(years) {
  const select = $("#filter-class");
  const wanted = [...years].sort().map(String);
  if (select.dataset.key === wanted.join()) return;
  select.dataset.key = wanted.join();
  const { value } = select;
  select.replaceChildren(el("option", { value: "" }, "Any"), ...wanted.map((year) => el("option", { value: year }, year)),
    el("option", { value: "none" }, "Needs check"));
  select.value = value === "none" || wanted.includes(value) ? value : "";
}

/** Only unsaved text changed: redraw just those rows. */
export function drawTyping(ids) {
  keepPlace(() => {
    for (const id of ids) rows.get(id)?.update();
    drawUnsaved();
  });
}

function drawEmpty(found, elsewhere, filtering) {
  const box = $("#empty");
  const searching = $("#search").value !== "";
  const show = !found || elsewhere > 0;
  const key = show ? [found > 0, elsewhere, filtering, searching].join() : "none";
  if (box.dataset.key === key) return;
  box.dataset.key = key;
  box.hidden = !show;
  box.replaceChildren();
  if (!show) return;
  if (!found) box.append(el("p", {}, searching || filtering ? "No player here matches." : "No players here yet."));
  if (elsewhere) {
    box.append(el("button", {
      type: "button", onclick: () => { $("#search-all").checked = true; redraw(); },
    }, `Show ${elsewhere} found in other lists`));
  }
  if (!found && (filtering || searching)) box.append(el("button", { type: "button", onclick: clearFilters }, "Clear search and filters"));
}

/** Puts the rows in order without ever moving the one that has the focus. */
function arrange(list, nodes) {
  const wanted = new Set(nodes);
  const focused = [...list.children].find((node) => node.contains(document.activeElement));
  for (const node of [...list.children]) if (!wanted.has(node)) node.remove();
  const pivot = nodes.indexOf(focused);
  if (pivot < 0) {
    place(list, nodes, list.firstChild);
  } else {
    place(list, nodes.slice(0, pivot), list.firstChild, focused);
    // Leftovers before the focused row belong after it.
    place(list, nodes.slice(pivot + 1), focused.nextSibling);
  }
}

/** Walks along the list from `cursor` and inserts whatever is not already in its place. */
function place(list, nodes, cursor, end = null) {
  for (const node of nodes) {
    if (node === cursor) cursor = cursor.nextSibling;
    else list.insertBefore(node, cursor ?? end);
  }
}

/** Runs `change` and then scrolls so that the row in use, or the top one on screen, has not moved. */
function keepPlace(change) {
  const top = (node) => node.getBoundingClientRect().top;
  const grid = $("#grid"); // the spreadsheet scrolls inside its own box, the lists with the page
  const area = isSheet() ? grid.getBoundingClientRect() : { top: 0, bottom: innerHeight };
  const onScreen = (node) => {
    const box = node.getBoundingClientRect();
    return box.bottom > area.top && box.top < area.bottom;
  };
  const children = [...$("#list").children];
  const focused = children.find((node) => node.contains(document.activeElement) && onScreen(node));
  const scrolled = isSheet() ? grid.scrollTop > 0 : $("#list").getBoundingClientRect().top < 0;
  const anchors = [focused, ...(scrolled ? children.filter(onScreen) : [])].filter(Boolean)
    .map((node) => [node, top(node)]);
  change();
  const anchor = anchors.find(([node]) => node.isConnected);
  if (!anchor) return;
  const moved = top(anchor[0]) - anchor[1];
  if (Math.abs(moved) >= 1) (isSheet() ? grid : window).scrollBy({ top: moved, behavior: "instant" });
}

/** A line above the list that names players with unsaved text, wherever they are. */
function drawUnsaved() {
  const box = $("#unsaved");
  const stuck = [...drafts].filter(([, all]) => Object.values(all).some((d) => ["failed", "conflict"].includes(d.state)));
  const key = stuck.map(([id]) => id).join();
  if (box.dataset.key === key) return;
  box.dataset.key = key;
  box.hidden = !stuck.length;
  box.replaceChildren();
  if (!stuck.length) return;
  box.append(el("span", {}, stuck.length === 1 ? "Not saved yet: " : `Not saved yet (${stuck.length}): `));
  for (const [id] of stuck.slice(0, 5)) {
    box.append(el("button", { type: "button", onclick: () => goTo(id) }, plain(players.get(id)?.name ?? "a player")));
  }
}

// ---------- One row ----------

export const CELLS = ["name", "sub", "country", "utr", "class", "commit", "ig", "status", "notes", "meta", "edit", "state"];

/** One player on screen, with the status menu, the notes and the Edit button. */
export class Row {
  /** cells: given for a row in the table of a scout; otherwise the row is one of the player list. */
  constructor(id, cells = null) {
    this.id = id;
    this.inTable = Boolean(cells);
    this.shown = {}; // the values on screen that came from the database
    this.inputs = {};
    if (!cells) this.node = $("#row-template").content.firstElementChild.cloneNode(true);
    this.cells = cells ?? Object.fromEntries(CELLS.map((name) => [name, $(`.${name}`, this.node)]));
    if (canEdit) this.addControls();
    this.update();
  }

  addControls() {
    const status = el("select", { class: "status-select" }, ...CHOICES.map((s) => el("option", { value: s }, s)));
    status.addEventListener("change", () => {
      this.keepInView();
      const { value } = status; // setDraft redraws the row, so read the choice first
      if (value !== COMMITTED) setDraft(this.id, "status", value, this.shown.status);
      setDraft(this.id, "committed", value === COMMITTED, this.shown.committed);
      this.save();
    });
    const notes = el("textarea", { rows: 1, maxlength: 2000, placeholder: "Add a note" });
    notes.addEventListener("input", () => {
      this.keepInView();
      setDraft(this.id, "notes", notes.value, this.shown.notes);
      clearTimeout(this.timer);
      this.timer = setTimeout(() => this.save(), AUTOSAVE_MS);
    });
    for (const field of [status, notes]) {
      field.addEventListener("blur", () => {
        clearTimeout(this.timer);
        this.save();
        this.update();
      });
    }
    this.inputs = { status, notes };
    this.notes = notes;
    this.cells.status.append(status);
    this.cells.notes.append(notes);
    this.button = el("button", { type: "button", onclick: () => actions.edit(this.id) }, "Edit");
    this.cells.edit.append(this.button);
  }

  /** A row edited in the player list stays there until the user looks at something else. */
  keepInView() {
    if (!this.inTable) stay.add(this.id);
  }

  /** True while this row must not leave the screen. */
  busy() {
    return drafts.has(this.id) || this.node.contains(document.activeElement);
  }

  async save() {
    const waiting = Object.values(drafts.get(this.id) ?? {}).some((draft) => ["typing", "failed"].includes(draft.state));
    if (!waiting) return;
    const before = players.get(this.id);
    const theirs = await saveDrafts(this.id);
    if (theirs) actions.merged(theirs);
    this.moveIfNeeded(before);
  }

  /** After "Committed" was chosen or taken back: the player goes to the right tab at once. */
  moveIfNeeded(before) {
    const player = players.get(this.id);
    if (!before || !player || player.gone || before.committed === player.committed) return;
    toast(`${inSentence(player.name)} is now in ${whereIs(player)}.`);
    if (this.inTable || drafts.has(this.id) || document.activeElement === this.notes) return; // in a scout nobody moves
    stay.delete(this.id);
    if (this.node.contains(document.activeElement)) document.activeElement.blur();
    draw([this.id]);
  }

  update() {
    const player = players.get(this.id);
    if (!player) return;
    const { cells, inputs } = this;
    const name = plain(player.name);
    setText(cells.name, name);
    const sub = [];
    if (player.college) sub.push(inSentence(player.college));
    if (!player.class_year && player.class_note) sub.push(inSentence(player.class_note));
    setText(cells.sub, sub.join(" · "));
    const sheet = this.inTable || isSheet(); // there an empty cell stays empty, and the class cell also says what to check
    this.fact("country", player.country, sheet ? "" : "No country");
    this.fact("utr", player.utr === null ? null : showValue("utr", player.utr), sheet ? "" : "No UTR");
    this.fact("class", player.class_year, sheet ? plain(player.class_note ?? "") : "No class");
    setText(cells.commit, !player.committed ? "No" : player.college ? `Yes - ${plain(player.college)}` : "Yes");
    if (sheet) for (const cell of [cells.name, cells.class, cells.commit]) cell.title = cell.textContent;
    this.updateInstagram(player);
    if (canEdit) {
      this.updateStatus(player);
      this.updateField("notes", player);
      inputs.status.dataset.status = inputs.status.value;
      inputs.status.setAttribute("aria-label", `Status of ${name}`);
      inputs.notes.setAttribute("aria-label", `Notes on ${name}`);
      this.button.setAttribute("aria-label", `Edit ${name}`);
    } else {
      if (!cells.status.firstChild) cells.status.append(el("span", { class: "status-select" }));
      setText(cells.status.firstChild, statusOf(player));
      cells.status.firstChild.dataset.status = statusOf(player);
      setText(cells.notes, player.notes);
    }
    if (this.node) this.node.dataset.status = canEdit ? inputs.status.value : statusOf(player); // the colour of the row
    this.updateTime();
    this.updateState(player);
  }

  fact(name, value, missing) {
    setText(this.cells[name], value === null ? missing : String(value));
    this.cells[name].classList.toggle("none", value === null);
  }

  updateTime() {
    const player = players.get(this.id);
    if (!player) return;
    const who = player.updated_by ? nameOf(player.updated_by) ?? "a former member" : "";
    setText(this.cells.meta, [who, ago(player.updated_at)].filter(Boolean).join(", "));
    this.cells.meta.title = new Date(player.updated_at).toLocaleString();
  }

  /** The status menu shows two fields: the committed mark and the contact status. */
  updateStatus(player) {
    const input = this.inputs.status;
    const mine = drafts.get(this.id) ?? {};
    const value = statusOf({
      committed: mine.committed ? mine.committed.value : player.committed,
      status: mine.status ? mine.status.value : player.status,
    });
    if (input.value !== value) {
      if (document.activeElement === input && !mine.committed && !mine.status) return; // as in updateField
      input.value = value;
    }
    for (const field of ["committed", "status"]) if (!mine[field]) this.shown[field] = player[field];
  }

  /** Shows the database value, but never touches a field that is being edited. */
  updateField(field, player) {
    const input = this.inputs[field];
    const draft = drafts.get(this.id)?.[field];
    if (draft) {
      if (input.value !== draft.value) input.value = draft.value;
      return;
    }
    if (input.value !== player[field]) {
      if (document.activeElement === input) return; // shown[field] keeps what the user is looking at
      input.value = player[field];
    }
    this.shown[field] = player[field];
  }

  updateInstagram(player) {
    if (this.shown.instagram === player.instagram && this.cells.ig.firstChild) return;
    this.shown.instagram = player.instagram;
    this.cells.ig.replaceChildren(player.instagram
      ? el("a", { href: instagramUrl(player.instagram), target: "_blank", rel: "noopener noreferrer" },
        `@${player.instagram}`, el("span", { class: "visually-hidden" }, " on Instagram, opens a new tab"))
      : el("span", { class: "none" }, this.inTable || isSheet() ? "" : "No Instagram"));
  }

  /** The line under the row: saving, saved, or what went wrong. */
  updateState(player) {
    const all = Object.entries(drafts.get(this.id) ?? {});
    const key = JSON.stringify([all.map(([field, d]) => [field, d.state, d.error, d.theirs]), Boolean(player.gone)]);
    if (this.stateKey === key) return;
    const wasSaving = this.stateKey?.includes('"saving"');
    this.stateKey = key;
    const box = this.cells.state;
    const problem = all.some(([, d]) => ["failed", "conflict"].includes(d.state)) || player.gone;
    const parts = all.map(([field, draft]) => this.describe(field, draft, player)).filter(Boolean);
    clearTimeout(this.savedTimer);
    if (!all.length && wasSaving) {
      parts.push("Saved");
      this.savedTimer = setTimeout(() => { box.hidden = true; }, 2500);
    }
    box.className = problem ? "state bad" : "state";
    if (problem) box.setAttribute("role", "alert");
    else box.removeAttribute("role");
    box.replaceChildren(...parts);
    box.hidden = !parts.length;
  }

  describe(field, draft, player) {
    const label = LABELS[field];
    const input = this.inputs[field === "committed" ? "status" : field];
    const button = (text, onclick) => el("button", { type: "button", onclick: () => {
      input?.focus({ preventScroll: true }); // the button is about to disappear
      onclick();
    } }, text);
    const discard = () => {
      dropDraft(this.id, field);
      const now = players.get(this.id);
      if (input && now) input.value = field === "notes" ? now.notes : statusOf(now);
      draw([this.id]);
    };
    const typed = canEdit ? "What you entered is still here. " : `You entered: ${showValue(field, draft.value)} `;
    if (player.gone) {
      return el("p", {}, `Someone deleted this player. ${label} not saved; copy the text if you need it. `, button("Remove from list", discard));
    }
    if (draft.state === "saving") return "Saving…";
    if (draft.state === "failed") {
      return el("p", {}, `${label} not saved. ${draft.error} ${typed}`,
        button("Try again", () => this.save()), button("Undo my change", discard));
    }
    if (draft.state === "conflict") {
      const who = nameOf(player.updated_by) ?? "Someone else";
      return el("p", {}, `${label} not saved. ${who} changed it to: `,
        el("q", {}, showValue(field, draft.theirs)), " ",
        button("Keep mine", () => keepMine(this.id, field)), button("Use theirs", discard));
    }
    return null;
  }
}

export function updateTimes() {
  for (const row of rows.values()) if (row.node.isConnected) row.updateTime();
}

function ago(iso) {
  const minutes = Math.floor((Date.now() - Date.parse(iso)) / 60000);
  if (minutes < 1) return "just now";
  if (minutes < 60) return `${minutes} min ago`;
  if (minutes < 60 * 24) return `${Math.floor(minutes / 60)} h ago`;
  const days = Math.floor(minutes / 1440);
  if (days < 14) return days === 1 ? "yesterday" : `${days} days ago`;
  return new Date(iso).toLocaleDateString(undefined, { day: "numeric", month: "short", year: "numeric" });
}
