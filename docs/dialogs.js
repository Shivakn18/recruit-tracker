// The windows: edit/add player, import, export, people and history.
import { $, el, ask, onSubmit, openDialog, toast } from "./dom.js";
import { FIELDS, LABELS, inSentence, STATUSES, CHOICES, COMMITTED, AGE_GROUPS, TABS, readPlayer, showValue, tabOf } from "./players.js";
import { whereIs, openAgeGroup } from "./list.js";
import * as store from "./store.js";
import * as api from "./api.js";
import * as tournaments from "./tournaments.js";
import { changePassword, coachLinkAddress } from "./auth.js";
import { alertScript } from "./alerts.js";
import { BASE_URL } from "./http.js";
import { CONFIG } from "./config.js";
import { readCsv, previewImport, saveFile, saveText, toCsv } from "./csv.js";

const errorLine = () => el("p", { class: "error", role: "alert", hidden: true });
const closeButton = () =>
  el("button", { type: "button", onclick: (event) => event.target.closest("dialog").close() }, "Close");

function report(line, text) {
  line.textContent = text;
  line.hidden = !text;
}

// ---------- Add and edit ----------

const INPUTS = {
  name: () => el("input", { maxlength: 120, required: true, autocomplete: "off" }),
  country: () => el("input", { maxlength: 3, placeholder: "USA", autocapitalize: "characters", autocomplete: "off" }),
  utr: () => el("input", { inputmode: "decimal", placeholder: "9.75", autocomplete: "off" }),
  class_year: () => el("input", { inputmode: "numeric", maxlength: 4, placeholder: "2028", autocomplete: "off" }),
  age_group: () => el("select", {}, el("option", { value: "" }, "Not set"), ...AGE_GROUPS.map((g) => el("option", { value: g }, g))),
  class_note: () => el("input", { maxlength: 500, autocomplete: "off" }),
  committed: () => el("input", { type: "checkbox" }),
  college: () => el("input", { maxlength: 120, autocomplete: "off" }),
  instagram: () => el("input", { placeholder: "@name or profile link", autocapitalize: "none", spellcheck: "false", autocomplete: "off" }),
  status: () => el("select", {}, ...CHOICES.map((s) => el("option", { value: s }, s))),
  notes: () => el("textarea", { rows: 4, maxlength: 2000 }),
};
const HINTS = { country: "3 letters", class_year: "year", class_note: "why the class needs checking", age_group: "tab in the spreadsheet view" };

/** Opens the form for a player, or an empty one to add a player. */
export function openPlayer(id, { isOwner, onSaved }) {
  const player = id ? store.players.get(id) : { status: STATUSES[0], notes: "", age_group: openAgeGroup() };
  if (!player) return;
  // Values the user knows about. Text still being saved from the list counts too.
  const known = {};
  const inputs = {};
  const problems = {};
  const line = errorLine();
  const form = el("form", { class: "player-form", novalidate: true });

  for (const field of FIELDS) {
    const draft = store.drafts.get(id)?.[field];
    known[field] = draft ? [...draft.known, draft.value] : [player[field]];
    const value = draft ? draft.value : player[field];
    const input = inputs[field] = INPUTS[field]();
    if (field === "committed") input.checked = Boolean(value);
    else input.value = value ?? "";
    problems[field] = el("span", { class: "error", id: `problem-${field}`, hidden: true });
    input.setAttribute("aria-describedby", `problem-${field}`);
    const label = el("span", {}, LABELS[field], HINTS[field] ? el("small", {}, ` (${HINTS[field]})`) : null);
    form.append(el("label", { class: field === "committed" ? "check" : `field-${field}` },
      ...(field === "committed" ? [input, label] : [label, input]), problems[field]));
  }
  // The Committed box and "Committed" in the status menu are one and the same thing.
  let contact = inputs.status.value; // the contact status, kept while she is committed
  const showCommitted = () => { inputs.status.value = inputs.committed.checked ? COMMITTED : contact; };
  inputs.committed.addEventListener("change", showCommitted);
  inputs.status.addEventListener("change", () => {
    inputs.committed.checked = inputs.status.value === COMMITTED;
    if (!inputs.committed.checked) contact = inputs.status.value;
  });
  showCommitted();
  const read = () => readPlayer(Object.fromEntries(FIELDS.map((field) => [field,
    field === "committed" ? (inputs[field].checked ? "yes" : "no") : field === "status" ? contact : inputs[field].value])));
  const startValues = read().values;
  const typedText = () => FIELDS.map((field) => (field === "committed" ? inputs[field].checked : inputs[field].value)).join("\n");
  const typedAtStart = typedText();
  const mayClose = async () => typedText() === typedAtStart
    || ask("Close without saving?", "Your changes to this player will be lost.", "Close without saving", { danger: true });

  const buttons = el("div", { class: "actions" },
    el("button", { class: "primary" }, id ? "Save" : "Add player"),
    el("button", { type: "button", onclick: async () => { if (await mayClose()) dialog.close(); } }, "Cancel"));
  if (id && isOwner) buttons.append(el("button", { type: "button", class: "danger push", onclick: remove }, "Delete"));
  form.append(line, buttons);

  let busy = false;
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    if (busy) return;
    const { values, errors } = read();
    for (const field of FIELDS) {
      report(problems[field], errors[field] ?? "");
      if (errors[field]) inputs[field].setAttribute("aria-invalid", "true");
      else inputs[field].removeAttribute("aria-invalid");
    }
    report(line, "");
    const firstWrong = FIELDS.find((field) => errors[field]);
    if (firstWrong) { inputs[firstWrong].focus(); return; }
    busy = true;
    form.setAttribute("aria-busy", "true");
    try {
      if (id) await saveChanges(values);
      else {
        const added = await store.add(values);
        toast(`${inSentence(added.name)} added to ${whereIs(added)}.`);
      }
      dialog.close();
      onSaved();
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    } finally {
      busy = false;
      form.removeAttribute("aria-busy");
    }
  });

  async function saveChanges(values) {
    const changes = {};
    for (const field of FIELDS) {
      // known has more than one value after a draft or a clash; the user's version is then sent as well.
      if (!store.same(values[field], startValues[field]) || known[field].length > 1) changes[field] = values[field];
    }
    if (!Object.keys(changes).length) return;
    const before = store.players.get(id);
    try {
      await store.saveFields(id, changes, known);
    } catch (error) {
      if (!(error instanceof store.ConflictError)) throw error;
      const who = store.nameOf(error.player.updated_by) ?? "Someone else";
      const list = error.fields.map((field) => `${LABELS[field]}: ${showValue(field, error.player[field])}`).join("; ");
      for (const field of error.fields) known[field].push(error.player[field]);
      throw new Error(`Not saved. ${who} changed this player while this window was open (${list}). `
        + "Press Save again to use your version, or Cancel to keep theirs.");
    }
    const after = store.players.get(id);
    if (before && after && whereIs(before) !== whereIs(after)) {
      toast(`${inSentence(after.name)} is now in ${whereIs(after)}.`);
    }
  }

  async function remove() {
    const name = inSentence((store.players.get(id) ?? player).name);
    if (!(await ask("Delete this player?", `${name} and all notes will be removed for everyone. This cannot be undone.`, "Delete", { danger: true }))) return;
    try {
      await store.removePlayer(id);
      dialog.close();
      toast(`${name} deleted.`);
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
  }

  const dialog = openDialog(id ? "Edit player" : "Add player", form, { wide: true, beforeClose: mayClose });
  if (!id) inputs.name.focus();
}

// ---------- Password ----------

export function openPassword({ onChanged }) {
  const field = (label, name, autocomplete) => el("label", {}, `${label} `,
    el("input", { type: "password", name, autocomplete, required: true, minlength: name === "current" ? null : 12 }));
  const form = el("form", { class: "stacked" },
    field("Current password", "current", "current-password"),
    field("New password (at least 12 characters)", "wanted", "new-password"),
    field("New password again", "again", "new-password"),
    errorLine(),
    el("div", { class: "actions" }, el("button", { class: "primary" }, "Change password"), closeButton()));
  onSubmit(form, async (data) => {
    if (data.get("wanted").length < 12) throw new Error("Use at least 12 characters.");
    if (data.get("wanted") !== data.get("again")) throw new Error("The two new passwords are not the same.");
    await changePassword(data.get("current"), data.get("wanted"));
    dialog.close();
    toast("Password changed. Other devices may have to sign in again.");
    onChanged();
  });
  const dialog = openDialog("Change password", form);
}

// ---------- CSV ----------

export function openImport() {
  const result = el("div", { "aria-live": "polite" });
  const file = el("input", { type: "file", accept: ".csv,text/csv" });
  openDialog("Import CSV", el("div", {},
    el("p", {}, "Choose a CSV file. You will see what changes before anything is saved."),
    el("label", {}, "CSV file ", file), result, el("div", { class: "actions" }, closeButton())), { wide: true });

  file.addEventListener("change", async () => {
    result.replaceChildren();
    if (!file.files[0]) return;
    file.disabled = true;
    try {
      if (file.files[0].size > 5_000_000) throw new Error("This file is too big to be a player list.");
      const read = readCsv(decode(await file.files[0].arrayBuffer()));
      if (!read.errors.length) await store.loadAll(); // so the counts are right
      showPreview(read);
    } catch (error) {
      if (!error.sessionEnded) result.append(el("p", { class: "error", role: "alert" }, error.message));
    } finally {
      file.disabled = false;
    }
  });

  function decode(bytes) {
    try {
      return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    } catch {
      throw new Error("This file is not saved as UTF-8. In Excel, choose \"CSV UTF-8\" when saving.");
    }
  }

  const listOf = (items) => el("ul", { class: "problems" }, ...items.map((text) => el("li", {}, text)));

  function showPreview(read) {
    const { rows, numbers, errors, notes } = read;
    if (errors.length) {
      result.append(el("p", { class: "error", role: "alert" }, "Nothing was imported. Fix this, then choose the file again."), listOf(errors));
      return;
    }
    const counts = previewImport(read, [...store.players.values()].filter((player) => !player.gone));
    const label = `Import ${rows.length === 1 ? "1 player" : `${rows.length} players`}`;
    const go = el("button", { type: "button", class: "primary" }, label);
    const line = errorLine();
    const checks = [...counts.warnings, ...notes];
    result.append(
      el("dl", { class: "counts" },
        el("div", {}, el("dt", {}, "New"), el("dd", {}, String(counts.inserted))),
        el("div", {}, el("dt", {}, "Updated"), el("dd", {}, String(counts.updated))),
        el("div", {}, el("dt", {}, "No change"), el("dd", {}, String(counts.unchanged)))),
      el("p", {}, "For players already here, only the UTR is replaced and empty fields are filled. Their status and notes never change."));
    if (checks.length) result.append(el("p", {}, el("strong", {}, "Check these first:")), listOf(checks));
    result.append(line, go);

    go.addEventListener("click", async () => {
      go.disabled = true;
      file.disabled = true;
      report(line, "");
      go.textContent = "Importing…";
      try {
        const done = await api.importPlayers(rows);
        result.replaceChildren(el("p", { role: "status" },
          `Done. ${done.inserted} new, ${done.updated} updated, ${done.unchanged} without changes.`));
        store.loadAll().catch(() => {}); // the next live update tries again
      } catch (error) {
        if (error.sessionEnded) return;
        // The database counts from the first player; people see the row numbers of the file.
        report(line, error.status === 0
          ? "The connection was lost, so it is not clear if this worked. It is safe to import the same file again."
          : `Nothing was imported. ${error.message.replace(/^Row (\d+)/, (text, n) => `Row ${numbers[n - 1] ?? n}`)}`);
        go.disabled = false;
        go.textContent = label;
      } finally {
        file.disabled = false;
      }
    });
  }
}

/** The key that lets the weekly update on the owner's computer refresh the tournament lists. */
export function openWeeklyUpdate() {
  const line = errorLine();
  const news = el("p", { role: "status" });
  const run = (wanted) => async (event) => {
    event.target.disabled = true;
    report(line, "");
    try {
      const key = await api.setUpdateKey(wanted);
      if (key) saveText("recruit-tracker-update-key.txt", key);
      news.textContent = key ? "The key is in your Downloads folder. Leave it there: the weekly update takes it from there and puts it away. Never send it to anyone."
        : "The weekly update is off.";
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
    event.target.disabled = false;
  };
  openDialog("Weekly tournament update", el("div", {},
    el("p", {}, "Claude on your computer can refresh the USTA and ITF lists every week without a login. For that it needs a key. The key can only change the tournament lists. It cannot see or change players."),
    el("p", {}, "A new key replaces the one before."), line, news,
    el("div", { class: "actions" },
      el("button", { type: "button", class: "primary", onclick: run(true) }, "Create key"),
      el("button", { type: "button", onclick: run(false) }, "Turn off"), closeButton())), { wide: true });
}

/** The script that emails the owner when a coach presses Scout. It is offered only right after making it. */
export function openAlerts() {
  const line = errorLine();
  const news = el("p", { role: "status" });
  const offer = el("div", { class: "actions" });
  const run = (wanted) => async (event) => {
    event.target.disabled = true;
    report(line, "");
    try {
      const key = await api.setAlertKey(wanted);
      offer.replaceChildren();
      news.textContent = key ? "The script is ready. Copy it now: it is not shown again." : "The emails are off.";
      if (key) {
        const script = alertScript({ site: location.origin + location.pathname, api: BASE_URL, publicKey: CONFIG.SUPABASE_KEY, key });
        offer.append(el("button", { type: "button", class: "primary", onclick: async () => {
          news.textContent = await copyText(script) ? "Copied. Paste it at script.google.com. Never send it to anyone." : "Copying did not work. Try again.";
        } }, "Copy script"));
      }
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
    event.target.disabled = false;
  };
  openDialog("Scout request emails", el("div", {},
    el("p", {}, "A small script in your own Google account looks every 5 hours if a coach pressed Scout, and sends you one email for each tournament. It can only see which tournaments were asked for. It cannot see or change players."),
    el("p", {}, "A new script replaces the one before."), line, news, offer,
    el("div", { class: "actions" },
      el("button", { type: "button", onclick: run(true) }, "Create script"),
      el("button", { type: "button", onclick: run(false) }, "Turn off"), closeButton())), { wide: true });
}

/** The key that lets the lookups on the owner's computer read the player list. */
export function openListKey() {
  const line = errorLine();
  const news = el("p", { role: "status" });
  const run = (wanted) => async (event) => {
    event.target.disabled = true;
    report(line, "");
    try {
      const key = await api.setListKey(wanted);
      if (key) saveText("recruit-tracker-list-key.txt", key);
      news.textContent = key ? "The key is in your Downloads folder. Leave it there: your Mac takes it from there and puts it away. Never send it to anyone."
        : "The player list can no longer be read with a key.";
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
    event.target.disabled = false;
  };
  openDialog("Player list key", el("div", {},
    el("p", {}, "With this key your Mac can fetch the player list for a lookup, so you do not have to export a file. It reads the name, country and UTR of every player. It cannot see notes, status or Instagram, and it cannot change anything."),
    el("p", {}, "A new key replaces the one before."), line, news,
    el("div", { class: "actions" },
      el("button", { type: "button", class: "primary", onclick: run(true) }, "Create key"),
      el("button", { type: "button", onclick: run(false) }, "Turn off"), closeButton())), { wide: true });
}

/** The key that lets the lookups on the owner's computer add their results. */
export function openUploadKey() {
  const line = errorLine();
  const news = el("p", { role: "status" });
  const run = (wanted) => async (event) => {
    event.target.disabled = true;
    report(line, "");
    try {
      const key = await api.setUploadKey(wanted);
      if (key) saveText("recruit-tracker-upload-key.txt", key);
      news.textContent = key ? "The key is in your Downloads folder. Leave it there: your Mac takes it from there and puts it away. Never send it to anyone."
        : "Nothing can be uploaded with a key any more.";
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
    event.target.disabled = false;
  };
  openDialog("Automatic upload key", el("div", {},
    el("p", {}, "With this key a finished lookup is added to the website without asking you. It works like Import CSV: it adds players, replaces UTRs and fills empty fields. It never changes a status or notes, and it uploads nothing if a name is in doubt. It can take back its own uploads for 7 days."),
    el("p", {}, "A new key replaces the one before."), line, news,
    el("div", { class: "actions" },
      el("button", { type: "button", class: "primary", onclick: run(true) }, "Create key"),
      el("button", { type: "button", onclick: run(false) }, "Turn off"), closeButton())), { wide: true });
}

/** The key of the nightly UTR update, and the players it did not dare to change. */
export function openNightlyUtr() {
  const line = errorLine();
  const news = el("p", { role: "status" });
  const found = el("div", {});
  const run = (wanted) => async (event) => {
    event.target.disabled = true;
    report(line, "");
    try {
      const key = await api.setUtrKey(wanted);
      if (key) saveText("recruit-tracker-utr-key.txt", key);
      news.textContent = key ? "The key is in your Downloads folder. Leave it there: the nightly update takes it from there and puts it away. Never send it to anyone."
        : "The nightly UTR update can no longer change anything.";
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
    event.target.disabled = false;
  };
  const show = async () => {
    try {
      const { last_run: last, look } = await api.utrReport();
      found.replaceChildren(el("p", {}, last ? `Last run: ${new Date(last).toLocaleString()}.` : "It has not run yet."),
        ...(look.length ? [el("p", {}, `To look at (${look.length}). These kept their old UTR:`),
          el("ul", {}, ...look.map((p) => el("li", {}, `${inSentence(p.name)}${p.country ? ` (${p.country})` : ""}: ` +
            (p.result === "big change" ? `${p.utr} now, UTR shows ${p.found}` : "not found, or more than one with this name"))))] : []));
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
  };
  openDialog("Nightly UTR update", el("div", {},
    el("p", {}, "Your Mac can check a few UTRs every night, so that every player is checked every 4 weeks. For that it needs a key. The key can only change UTRs. It sees the name, country and UTR of that night's players, nothing else."),
    el("p", {}, "A new key replaces the one before."), line, news, found,
    el("div", { class: "actions" },
      el("button", { type: "button", class: "primary", onclick: run(true) }, "Create key"),
      el("button", { type: "button", onclick: run(false) }, "Turn off"), closeButton())), { wide: true });
  show();
}

/** The files Claude makes: the tournament calendars, or what a scout found. */
export function openTournamentImport() {
  const result = el("div", { "aria-live": "polite" });
  const file = el("input", { type: "file", accept: ".json,application/json" });
  openDialog("Import tournaments or scout", el("div", {},
    el("p", {}, "Choose the file that Claude made. You will see what it holds before anything is saved."),
    el("label", {}, "File ", file), result, el("div", { class: "actions" }, closeButton())), { wide: true });
  const counts = (items) => el("dl", { class: "counts" }, ...items.map(([name, n]) => el("div", {}, el("dt", {}, name), el("dd", {}, String(n)))));

  file.addEventListener("change", async () => {
    result.replaceChildren();
    if (!file.files[0]) return;
    file.disabled = true;
    try {
      if (file.files[0].size > 5_000_000) throw new Error("This file is too big.");
      let data = null;
      try { data = JSON.parse(await file.files[0].text()); } catch { /* said below */ }
      if (Array.isArray(data?.rows) && data.kind === "tournaments") previewTournaments(data.rows);
      else if (Array.isArray(data?.rows) && data.kind === "scout") await previewScout(data);
      else throw new Error("This is not a tournament or scout file.");
    } catch (error) {
      if (!error.sessionEnded) result.append(el("p", { class: "error", role: "alert" }, error.message));
    } finally {
      file.disabled = false;
    }
  });

  function previewTournaments(rows) {
    result.append(
      counts(["USTA", "ITF"].map((source) => [source, rows.filter((row) => row.source === source).length])),
      el("p", {}, "New tournaments are added and known ones brought up to date. Upcoming ones that are no longer in the calendar are taken out, unless they were scouted or a scout is requested."));
    addButton(`Import ${rows.length} tournaments`, async () => {
      const done = await api.importTournaments(rows);
      return `Done. ${done.inserted} new, ${done.updated} updated, ${done.unchanged} without changes, ${done.removed} taken out.`;
    });
  }

  async function previewScout({ source, source_id: sourceId, rows }) {
    const tournament = await tournaments.find(source, sourceId);
    if (!tournament) throw new Error("This tournament is not in the list. Import the tournaments first.");
    result.append(el("h3", {}, inSentence(tournament.name)));
    if (!rows.length) {
      result.append(el("p", {}, "The entry list was not out yet. This is noted at the tournament. No player changes."));
      addButton("Save", async () => { await api.importScout(tournament.id, [], false); return "Done. The entry list is marked as not out yet."; });
      return;
    }
    const found = await api.importScout(tournament.id, rows, true); // works everything out, saves nothing
    result.append(
      counts([["Girls", found.players], ["New", found.inserted], ["Updated", found.updated], ["No change", found.unchanged]]),
      el("p", {}, "For players already here, the UTR and class year are replaced, a new commitment is added and empty fields are filled. Their status, notes and everything your team corrected by hand (except the UTR) stay."));
    if (found.kept) result.append(el("p", {}, `Corrections kept: ${found.kept}. The scout found something else there; the results show what.`));
    if (found.other_country.length) {
      result.append(el("p", {}, el("strong", {}, "Same name, but listed here under another country. Is this the same girl?")),
        el("ul", { class: "problems" }, ...found.other_country.map((n) => el("li", {}, inSentence(String(rows[n - 1].name))))));
    }
    addButton(`Import ${found.players === 1 ? "1 girl" : `${found.players} girls`}`, async () => {
      const done = await api.importScout(tournament.id, rows, false);
      return `Done. ${done.inserted} new, ${done.updated} updated, ${done.unchanged} without changes.`;
    });
  }

  function addButton(label, save) {
    const go = el("button", { type: "button", class: "primary" }, label);
    const line = errorLine();
    result.append(line, go);
    go.addEventListener("click", async () => {
      go.disabled = file.disabled = true;
      report(line, "");
      go.textContent = "Importing…";
      try {
        result.replaceChildren(el("p", { role: "status" }, await save()));
        await Promise.all([store.loadAll(), tournaments.reload()]).catch(() => {}); // the next live update tries again
      } catch (error) {
        if (error.sessionEnded) return;
        report(line, error.status === 0
          ? "The connection was lost, so it is not clear if this worked. It is safe to import the same file again."
          : `Nothing was imported. ${error.message}`);
        go.disabled = false;
        go.textContent = label;
      } finally {
        file.disabled = false;
      }
    });
  }
}

/** Loads the latest players and offers the chosen ones as a file. */
async function download(name, choose, fields) {
  try {
    await store.loadAll();
    const list = [...store.players.values()].filter((p) => !p.gone && choose(p)).sort((a, b) => a.name.localeCompare(b.name));
    saveFile(name, toCsv(list, fields));
    toast(`${list.length} players exported.`);
  } catch (error) {
    if (!error.sessionEnded) toast(`Export failed. ${error.message}`, true);
  }
}

export async function exportCsv() {
  if (await ask("Export all players?", "The file holds private details of every player, many of them minors. Keep it off shared drives and delete it when you are done.", "Export")) {
    await download("recruit-tracker", () => true);
  }
}

/** A small file for looking up new UTRs: no notes, status or Instagram in it. */
export function openUtrExport() {
  const boxes = TABS.map((tab) => el("input", { type: "checkbox", value: tab, checked: /^20/.test(tab) }));
  const line = errorLine();
  const form = el("form", { class: "stacked" },
    el("p", {}, "The file holds only name, country and UTR. Fill in the new UTRs, then use Import CSV with the same file. Leave names and countries as they are."),
    el("fieldset", {}, el("legend", {}, "Which players?"),
      ...boxes.map((box) => el("label", { class: "check" }, box, box.value))),
    line,
    el("div", { class: "actions" }, el("button", { class: "primary" }, "Export"), closeButton()));
  form.addEventListener("submit", (event) => {
    event.preventDefault();
    const tabs = boxes.filter((box) => box.checked).map((box) => box.value);
    if (!tabs.length) { report(line, "Choose at least one."); return; }
    dialog.close();
    download("utr-lookup", (player) => tabs.includes(tabOf(player)), ["name", "country", "utr"]);
  });
  const dialog = openDialog("Export for UTR lookup", form);
}

// ---------- People ----------

const ROLES = { owner: "Owner: everything", editor: "Editor: change players", viewer: "Viewer: look only" };

function roleSelect(value, props) {
  const select = el("select", props, ...Object.entries(ROLES).map(([role, text]) => el("option", { value: role }, text)));
  select.value = value;
  return select;
}

export function openPeople({ onChanged }) {
  openDialog("People", el("div", {}, ...coachLinksPart(), ...loginsPart(onChanged), el("div", { class: "actions" }, closeButton())), { wide: true });
}

const LINK_ROLES = { viewer: "View only", editor: "Can edit" };

function linkRoleSelect(value, props) {
  const select = el("select", props, ...Object.entries(LINK_ROLES).map(([role, text]) => el("option", { value: role }, text)));
  select.value = value;
  return select;
}

/** Copies without ever writing the text on the page. */
async function copyText(text) {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    const copy = (event) => { event.clipboardData.setData("text/plain", text); event.preventDefault(); };
    document.addEventListener("copy", copy);
    const worked = document.execCommand("copy");
    document.removeEventListener("copy", copy);
    return worked;
  }
}

/** The part of People for coaches, who have a personal link and no login. */
function coachLinksPart() {
  const list = el("ul", { class: "people" });
  const line = errorLine();
  const news = el("p", { class: "notice", role: "status", hidden: true });
  const fresh = new Map(); // link id -> token, only until this window closes
  let links = [];
  const form = el("form", { class: "stacked" },
    el("label", {}, "Coach's name ", el("input", { name: "name", maxlength: 60, required: true, autocomplete: "off" })),
    el("label", {}, "The coach ", linkRoleSelect("viewer", { name: "role" })),
    errorLine(), el("button", { class: "primary" }, "Create link"));
  onSubmit(form, async (data) => {
    const name = data.get("name").trim();
    const made = await api.createCoachLink(name, data.get("role"));
    fresh.set(made.id, made.token);
    form.reset();
    ready(name);
    await reload();
  });

  function ready(name, off = false) {
    report(news, `The link for ${name} is ready${off ? ", but still switched off" : ""}. Press Copy link now: after you close this window it cannot be shown again, only replaced.`);
  }

  async function reload() {
    links = await api.coachLinks();
    draw();
  }

  async function run(job) {
    report(line, "");
    report(news, "");
    try {
      await job();
      await reload();
    } catch (error) {
      if (error.sessionEnded) return;
      report(line, `Not changed. ${error.message}`);
      draw();
    }
  }

  async function replace(link) {
    const sure = await ask(`Make a new link for ${link.display_name}?`,
      `The old link stops working at once, on every device. ${link.display_name} needs the new link to get back in.`, "Make a new link", { danger: true });
    if (!sure) return;
    run(async () => {
      fresh.set(link.id, await api.replaceCoachLink(link.id));
      ready(link.display_name, !link.active);
    });
  }

  async function switchLink(link) {
    const sure = !link.active || await ask(`Switch off the link for ${link.display_name}?`,
      `${link.display_name} will not see anything from now on, on any device. If you switch it on again later, the same link works again.`, "Switch off", { danger: true });
    if (sure) run(() => api.setCoachLink(link.id, link.display_name, link.role, !link.active));
  }

  async function copy(link) {
    const worked = await copyText(coachLinkAddress(fresh.get(link.id)));
    if (worked) report(news, `Copied. Send it to ${link.display_name} privately.`);
    else report(line, "This browser did not allow copying. Try once more, or use another browser and make a new link there.");
  }

  function draw() {
    if (!links.length) list.replaceChildren(el("li", { class: "muted" }, "No coach links yet."));
    else list.replaceChildren(...links.map((link) => {
      const role = linkRoleSelect(link.role, { "aria-label": `What ${link.display_name} can do` });
      role.addEventListener("change", () => run(() => api.setCoachLink(link.id, link.display_name, role.value, link.active)));
      const button = (text, onclick, props = {}) => el("button", { type: "button", onclick, ...props }, text);
      const facts = [
        link.active ? "On" : "Off",
        link.last_opened_at ? `Last opened ${new Date(link.last_opened_at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })}` : "Never opened",
      ];
      return el("li", { class: link.active ? null : "off" },
        el("div", { class: "person" }, el("strong", {}, link.display_name), el("p", { class: "muted" }, facts.join(" · "))),
        role,
        fresh.has(link.id) ? button("Copy link", () => copy(link), { class: "primary" }) : null,
        button("New link", () => replace(link)),
        link.active ? null : button("Undo changes", () => openUndo(link)),
        button(link.active ? "Switch off" : "Switch on", () => switchLink(link)));
    }));
  }

  reload().catch((error) => { if (!error.sessionEnded) report(line, error.message); });
  return [el("h3", {}, "Coach links"),
    el("p", {}, "Anyone with this link can open the list, so send it privately."),
    news, list, line, form];
}

/** Takes back what a switched-off link did since a chosen moment. */
function openUndo(link) {
  const when = el("input", { type: "datetime-local", name: "since", required: true });
  const form = el("form", { class: "stacked" },
    el("p", {}, `Everything the link of ${link.display_name} did from this moment on is taken back: edited players get their old values, added players are removed. Players that someone else changed afterwards are left alone.`),
    el("label", {}, "From (your local time) ", when),
    errorLine(),
    el("div", { class: "actions" }, el("button", { class: "danger" }, "Undo changes"), closeButton()));
  onSubmit(form, async () => {
    const since = new Date(when.value); // read as local time
    if (Number.isNaN(since.getTime())) throw new Error("Choose a date and a time.");
    if (since > new Date()) throw new Error("This moment is still to come. Choose an earlier one.");
    const shown = since.toLocaleString(undefined, { dateStyle: "full", timeStyle: "short" });
    if (!(await ask("Undo these changes?", `All changes by the link of ${link.display_name} since ${shown} will be taken back for everyone.`, "Undo changes", { danger: true }))) return;
    const done = await api.undoLinkChanges(link.id, since.toISOString());
    const count = (n) => (n === 1 ? "1 player" : `${n} players`);
    form.replaceChildren(
      el("p", { role: "status" }, el("strong", {}, "Done.")),
      el("ul", {},
        el("li", {}, `${count(done.restored)} put back to the old values`),
        el("li", {}, `${count(done.removed)} removed that the link had added`),
        el("li", {}, `${count(done.skipped)} left alone, because someone else changed them later`)),
      el("div", { class: "actions" }, closeButton()));
    store.loadAll().catch(() => {}); // the next live update tries again
  });
  openDialog("Undo changes", form);
}

/** The part of People for logins with a password and a phone code. */
function loginsPart(onChanged) {
  const list = el("ul", { class: "people" });
  const line = errorLine();
  const next = el("div", { class: "notice", role: "status", hidden: true });
  const setup = new Map(); // user_id -> {has_authenticator, needs_approval}
  const form = el("form", { class: "stacked" },
    el("strong", {}, "Add a login"),
    el("p", { class: "muted" }, "First create their login in Supabase (see the setup guide). Then add them here. They start without access."),
    el("label", {}, "Email ", el("input", { name: "email", type: "email", required: true, autocomplete: "off" })),
    el("label", {}, "Name ", el("input", { name: "name", maxlength: 60, required: true, autocomplete: "off" })),
    el("label", {}, "Role ", roleSelect("owner", { name: "role" })),
    errorLine(), el("button", { class: "primary" }, "Add login"));
  onSubmit(form, async (data) => {
    const name = data.get("name").trim();
    await api.addMember(data.get("email").trim(), name, data.get("role"));
    form.reset();
    form.elements.role.value = "owner";
    next.replaceChildren(el("strong", {}, `${name} is added, but has no access yet. What happens next:`), el("ol", {},
      el("li", {}, `${name} signs in here and sets up the phone code.`),
      el("li", {}, `${name} then sees "Almost done" and tells you, in person or by phone.`),
      el("li", {}, "You open People again and press Turn on access.")));
    next.hidden = false;
    await reload();
  });

  async function reload() {
    const [answer] = await Promise.all([api.membersSetup(), store.loadMembers()]);
    setup.clear();
    for (const person of answer) setup.set(person.user_id, person);
    draw();
    onChanged();
  }

  async function change(member, role, active) {
    report(line, "");
    try {
      await api.setMember(member.user_id, role, active);
      await reload();
    } catch (error) {
      if (error.sessionEnded) return;
      report(line, `Not changed. ${error.message}`);
      draw();
    }
  }

  /** Saving a role with access on also approves the person's phone, so first look whether a new one is waiting. */
  async function changeRole(member, role) {
    report(line, "");
    try {
      await reload();
    } catch (error) {
      if (error.sessionEnded) return;
      report(line, `Not changed. ${error.message}`);
      draw();
      return;
    }
    if (setup.get(member.user_id)?.needs_approval) {
      report(line, `Role not changed. ${member.display_name} has a new phone. Approve it first, then change the role.`);
      return;
    }
    const now = store.members.get(member.user_id);
    if (now) change(now, role, now.active);
  }

  /** Also approves a new phone: turning access on again renews the approval. */
  async function turnOn(member, title) {
    const sure = await ask(title,
      `Only do this after you have spoken with ${member.display_name}, in person or by phone, and they told you that they see "Almost done" on their screen right now. Otherwise somebody else may have used their login.`,
      "We spoke, turn on");
    if (sure) change(member, member.role, true);
  }

  async function turnOff(member) {
    const sure = await ask("Turn off access?",
      `${member.display_name} will not see anything from now on. You can turn it on again later.`, "Turn off", { danger: true });
    if (sure) change(member, member.role, false);
  }

  function draw() {
    list.replaceChildren(...[...store.members.values()].map((member) => {
      const { has_authenticator: ready, needs_approval: newPhone } = setup.get(member.user_id) ?? {};
      const approve = newPhone ? el("button", { type: "button", class: "primary",
        onclick: () => turnOn(member, `Approve the new phone of ${member.display_name}?`) }, "New phone: approve") : null;
      const role = roleSelect(member.role, { "aria-label": `Role of ${member.display_name}` });
      role.disabled = Boolean(newPhone); // see changeRole
      role.addEventListener("change", () => changeRole(member, role.value));
      let access = null;
      if (member.active) access = el("button", { type: "button", onclick: () => turnOff(member) }, "Turn off access");
      else if (ready) access = el("button", { type: "button", onclick: () => turnOn(member, `Turn on access for ${member.display_name}?`) }, "Turn on access");
      const facts = [
        newPhone ? "Access on hold until you approve the new phone" : member.active ? "Access on" : "No access",
        `Phone code set up: ${ready === undefined ? "not known" : ready ? "yes" : "no"}`,
      ];
      return el("li", { class: member.active ? null : "off" },
        el("div", { class: "person" }, el("strong", {}, member.display_name), el("p", { class: "muted" }, facts.join(" · "))),
        role, approve, access);
    }));
  }

  draw();
  reload().catch((error) => { if (!error.sessionEnded) report(line, error.message); });
  return [el("h3", {}, "Owners with a login"), list, line, next, form];
}

// ---------- History ----------

export function openHistory() {
  const list = el("ol", { class: "history" });
  const line = errorLine();
  const more = el("button", { type: "button", onclick: load }, "Show older");
  openDialog("History", el("div", {}, list, line, more, el("div", { class: "actions" }, closeButton())), { wide: true });
  let last = null;
  load();

  async function load() {
    more.disabled = true;
    report(line, "");
    try {
      const entries = await api.history(last);
      last = entries.at(-1)?.id ?? last;
      list.append(...entries.map(historyItem));
      more.hidden = entries.length < 50;
      if (!list.children.length) list.append(el("li", {}, "Nothing has been changed yet."));
    } catch (error) {
      if (!error.sessionEnded) report(line, error.message);
    }
    more.disabled = false;
  }
}

function historyItem({ at, actor, action, before, after }) {
  const { nameOf } = store;
  const who = actor ? nameOf(actor) ?? "A former member" : "Setup";
  const about = after ?? before ?? {};
  const item = el("li", {}, el("time", { datetime: at }, new Date(at).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })));
  const say = (text) => item.append(el("p", {}, el("strong", {}, who), ` ${text}`));

  if (about.coach_link || action === "link") {
    const fields = { display_name: "Name", role: "Can", active: "Link" };
    const show = (field, value) => (field === "active" ? (value ? "on" : "off") : field === "role" ? LINK_ROLES[value] : String(value));
    const changes = changeList(fields, before, after, show);
    if (!before) say(`made a coach link for ${about.display_name}`);
    else if (!changes.children.length) say(`replaced the coach link of ${about.display_name} with a new one`);
    else {
      say(`changed the coach link of ${about.display_name}`);
      item.append(changes);
    }
  } else if (action === "member") {
    const person = about.display_name ?? nameOf(about.user_id) ?? "a person";
    say(before ? `changed access for ${person}` : `added ${person} to People`);
    const show = (field, value) => (field === "active" ? (value ? "on" : "off") : String(value ?? "empty"));
    item.append(changeList({ display_name: "Name", role: "Role", active: "Access" }, before, after, show));
  } else if (action === "insert") say(`added ${inSentence(about.name)}`);
  else if (action === "delete") say(`deleted ${inSentence(about.name)}`);
  else {
    say(`changed ${inSentence(about.name)}`);
    item.append(changeList(LABELS, before, after, showValue));
  }
  return item;
}

function changeList(fields, before, after, show) {
  const changed = Object.keys(fields).filter((field) => before && after && !store.same(before[field], after[field]));
  return el("ul", {}, ...changed.map((field) => el("li", {},
    `${fields[field]}: `, el("del", {}, show(field, before[field])), " to ", el("ins", {}, show(field, after[field])))));
}
