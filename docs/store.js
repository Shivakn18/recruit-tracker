// Holds the players in memory, keeps them up to date, and saves edits safely.
//
// Edits made in the list are kept as "drafts" until the server confirms them, so a failed
// save or a live update can never lose typed text. All writes for one player run one after
// another, so quick edits do not collide with each other on the version check.
import * as api from "./api.js";

// Look back a little, in case an earlier change was confirmed late. Not needed once things have
// been quiet for a while; without that rule a big import would be downloaded again every time.
const OVERLAP_MS = 5000;
const QUIET_MS = 60000;

export const players = new Map(); // id -> row from the database
export const members = new Map(); // user_id -> member; only for people with a login
const names = new Map(); // id of a login or coach link -> name
// id -> {field: {value, known: [values we know about], state, error, theirs}}
// state: "typing", "saving", "failed" or "conflict"
export const drafts = new Map();

const queues = new Map(); // id -> promise of the last write
let lastSeen = 0; // newest updated_at we have
let lastSeenMovedAt = 0;
let generation = 0; // goes up when the data is cleared, so late answers are dropped
let listener = () => {};

/** callback({ids, typing}) after something changed. typing: only unsaved text, no player data. */
export const onChange = (callback) => { listener = callback; };
/**
 * An ended session or removed access gives empty answers, not errors. So before believing that
 * something is gone, this asks whether we may still see anything. Set by app.js.
 */
let stillHaveAccess = async () => true;
export const checkAccessWith = (callback) => { stillHaveAccess = callback; };

const changed = (...ids) => listener({ ids, typing: false });
const typed = (id) => listener({ ids: [id], typing: true });

export function clear({ keepDrafts = false } = {}) {
  generation++;
  players.clear();
  members.clear();
  names.clear();
  queues.clear();
  lastSeen = 0;
  if (!keepDrafts) drafts.clear();
}

export class ConflictError extends Error {
  constructor(player, fields) {
    super("Someone else changed this player at the same time.");
    this.player = player;
    this.fields = fields;
  }
}

export const same = (a, b) => (a ?? "") === (b ?? "");

// ---------- Loading ----------

/** Keeps the newer of the two rows. Returns true when something changed. */
function put(row) {
  const time = Date.parse(row.updated_at) || 0;
  if (time > lastSeen) { lastSeen = time; lastSeenMovedAt = Date.now(); }
  const old = players.get(row.id);
  if (old && !old.gone && old.version >= row.version) return false;
  players.set(row.id, row);
  return true;
}

function remove(id) {
  // Keep the row while it holds unsaved text, so the text can still be copied.
  if (drafts.has(id)) players.set(id, { ...players.get(id), gone: true });
  else players.delete(id);
}

/** Loads the names for "updated by". Returns false when we may not see them (any more). */
export async function loadNames() {
  const started = generation;
  const list = await api.peopleNames().catch((error) => {
    if (error.code === "42501") return []; // no access
    throw error;
  });
  if (started !== generation) return false;
  names.clear();
  for (const person of list ?? []) names.set(person.id, person.display_name);
  return names.size > 0;
}

export const nameOf = (id) => names.get(id);

export async function loadMembers() {
  const started = generation;
  const list = await api.members();
  if (started !== generation) return;
  members.clear();
  for (const member of list) members.set(member.user_id, member);
}

export async function loadAll() {
  const started = generation;
  const before = [...players.keys()];
  const rows = await api.allPlayers();
  if (started !== generation) return;
  if (!rows.length && before.length && !(await stillHaveAccess())) return;
  const found = new Set(rows.map((row) => row.id));
  const ids = rows.filter(put).map((row) => row.id);
  for (const id of before) {
    if (!found.has(id) && !players.get(id)?.gone) { remove(id); ids.push(id); }
  }
  changed(...ids);
}

export async function loadChanges() {
  if (!lastSeen) return loadAll();
  const started = generation;
  const overlap = Date.now() - lastSeenMovedAt > QUIET_MS ? 0 : OVERLAP_MS;
  const rows = await api.playersChangedSince(new Date(lastSeen - overlap).toISOString());
  if (started !== generation) return;
  const ids = rows.filter(put).map((row) => row.id);
  if (ids.length) changed(...ids);
}

// ---------- Saving ----------

/** Waits for the server, but drops an answer that arrives after sign-out. */
async function whileSignedIn(promise) {
  const started = generation;
  const answer = await promise;
  if (started !== generation) throw new Error("You have been signed out.");
  return answer;
}

function inQueue(id, job) {
  const run = (queues.get(id) ?? Promise.resolve()).then(job);
  queues.set(id, run.catch(() => {}));
  return run;
}

/**
 * Writes `changes` unless somebody else changed one of the same fields.
 * known: {field: [values the user has seen or sent]}. Anything else in the database is news to them.
 * When somebody changed OTHER fields meanwhile, both changes are kept and their row is returned.
 */
async function write(id, changes, known) {
  let theirs = null;
  for (let attempt = 0; attempt < 4; attempt++) {
    const current = players.get(id);
    if (!current || current.gone) throw new Error("This player was deleted by someone else.");
    const fields = Object.keys(changes);
    const clashes = fields.filter((field) =>
      !same(current[field], changes[field]) && !known[field].some((value) => same(value, current[field])));
    if (clashes.length) throw new ConflictError(current, clashes);
    if (fields.every((field) => same(current[field], changes[field]))) return theirs;

    const [saved] = await whileSignedIn(api.updatePlayer(id, current.version, changes));
    if (saved) { put(saved); return theirs; }

    // Nothing written: the version moved on, the player is gone, or we lost permission.
    const fresh = await whileSignedIn(api.getPlayer(id));
    if (!fresh) {
      if (!(await stillHaveAccess())) throw new Error("Your access has ended.");
      remove(id);
      throw new Error("This player was deleted by someone else.");
    }
    if (fresh.version === current.version) {
      await stillHaveAccess(); // the role may have changed
      throw new Error("You are not allowed to change players.");
    }
    put(fresh);
    theirs = fresh;
    changed(id);
  }
  throw new Error("This player is being changed by several people. Try again in a moment.");
}

/** Remembers what the user typed or picked. `shown` is the value they started from. */
export function setDraft(id, field, value, shown) {
  const all = drafts.get(id) ?? {};
  const draft = all[field];
  if (!draft) all[field] = { value, known: [shown], state: "typing" };
  else {
    draft.value = value;
    if (draft.state === "failed") draft.state = "typing";
  }
  if (all[field].state === "typing" && all[field].known.length === 1 && same(value, all[field].known[0])) delete all[field];
  if (Object.keys(all).length) drafts.set(id, all);
  else drafts.delete(id);
  typed(id);
}

export function dropDraft(id, field) {
  const all = drafts.get(id);
  if (!all) return;
  delete all[field];
  if (!Object.keys(all).length) {
    drafts.delete(id);
    if (players.get(id)?.gone) players.delete(id);
  }
}

/** The user chose their own text over the other person's. */
export function keepMine(id, field) {
  const draft = drafts.get(id)?.[field];
  if (!draft) return;
  draft.known.push(draft.theirs);
  draft.state = "typing";
  return saveDrafts(id);
}

/**
 * Saves everything typed for one player. Problems are stored on the draft, not thrown.
 * Returns the other person's row when their change to other fields was kept too.
 */
export function saveDrafts(id) {
  const started = generation;
  return inQueue(id, async () => {
    const all = drafts.get(id);
    if (!all || started !== generation) return;
    const fields = Object.keys(all).filter((field) => ["typing", "failed"].includes(all[field].state));
    if (!fields.length) return;
    const sent = {};
    const known = {};
    for (const field of fields) {
      const draft = all[field];
      sent[field] = draft.value;
      draft.state = "saving";
      draft.known.push(draft.value); // if the answer gets lost, this value may be ours
      known[field] = draft.known.slice();
    }
    typed(id);
    let error = null;
    let merged = null;
    try { merged = await write(id, sent, known); } catch (problem) { error = problem; }
    if (started !== generation) {
      // Signed out while saving. A draft kept for later must be sendable again.
      for (const field of fields) if (all[field]?.state === "saving") all[field].state = "typing";
      return;
    }
    for (const field of fields) {
      const draft = all[field];
      if (!draft) continue;
      if (!error) {
        if (same(draft.value, sent[field])) dropDraft(id, field);
        else { draft.known = [players.get(id)[field]]; draft.state = "typing"; } // typed more meanwhile
      } else if (error instanceof ConflictError && error.fields.includes(field)) {
        draft.state = "conflict";
        draft.theirs = error.player[field];
      } else if (error instanceof ConflictError) {
        draft.state = "typing"; // this field is fine; send it without the other one
      } else {
        draft.state = "failed";
        draft.error = error.message;
        draft.retry = Boolean(error.temporary || error.sessionEnded);
      }
    }
    changed(id);
    if (error instanceof ConflictError && fields.length > error.fields.length) saveDrafts(id);
    return merged;
  });
}

/** Tries again after a lost connection. */
export function retryDrafts() {
  for (const [id, all] of drafts) {
    if (Object.values(all).some((draft) => draft.state === "failed" && draft.retry)) saveDrafts(id);
  }
}

export const saveAllDrafts = () => Promise.all([...drafts.keys()].map((id) => saveDrafts(id)));

/** Saves the edit window. Throws ConflictError or an error with a readable message. */
export function saveFields(id, changes, known) {
  return inQueue(id, async () => {
    await write(id, changes, known);
    for (const field of Object.keys(changes)) dropDraft(id, field);
    changed(id);
  });
}

export async function add(player) {
  const row = await whileSignedIn(api.addPlayer(player));
  put(row);
  changed(row.id);
  return row;
}

export function removePlayer(id) {
  return inQueue(id, async () => {
    const [deleted] = await whileSignedIn(api.deletePlayer(id));
    if (!deleted) {
      if (await whileSignedIn(api.getPlayer(id))) throw new Error("You are not allowed to delete players.");
      if (!(await stillHaveAccess())) throw new Error("Your access has ended.");
    }
    drafts.delete(id);
    players.delete(id);
    changed(id);
  });
}
