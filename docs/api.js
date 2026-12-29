// Every database call the site makes.
import { dataRequest } from "./auth.js";

const PAGE = 1000;
const RETURN_ROW = { Prefer: "return=representation" };
const rest = (path, options) => dataRequest(`/rest/v1/${path}`, options);
const enc = encodeURIComponent;
const rpc = (name, body = {}) => rest(`rpc/${name}`, { method: "POST", body });

/** All players. Each page starts after the last id, so changes meanwhile cannot shift the pages. */
export async function allPlayers() {
  const all = [];
  let previous = Infinity;
  for (;;) {
    const after = all.length ? `&id=gt.${enc(all.at(-1).id)}` : "";
    const page = await rest(`players?select=*&order=id&limit=${PAGE}${after}`);
    all.push(...page);
    // The server may cap pages below PAGE, so "short" means shorter than the page before.
    if (page.length === 0 || page.length < Math.min(previous, PAGE) && previous !== Infinity) return all;
    previous = page.length;
  }
}

export async function playersChangedSince(iso) {
  const all = [];
  for (;;) {
    const page = await rest(`players?select=*&updated_at=gt.${enc(iso)}&order=updated_at&limit=${PAGE}`);
    all.push(...page);
    if (page.length < PAGE) return all;
    iso = page.at(-1).updated_at;
  }
}

export const getPlayer = async (id) => (await rest(`players?select=*&id=eq.${enc(id)}`))[0];

/** Returns [] when the version no longer matches. Nothing is written in that case. */
export const updatePlayer = (id, version, changes) =>
  rest(`players?id=eq.${enc(id)}&version=eq.${version}`, {
    method: "PATCH", body: changes, headers: RETURN_ROW, keepalive: true,
  });

export const addPlayer = async (player) =>
  (await rest("players", { method: "POST", body: player, headers: RETURN_ROW }))[0];

export const deletePlayer = (id) =>
  rest(`players?id=eq.${enc(id)}`, { method: "DELETE", headers: RETURN_ROW });

/** All tournaments, or those changed since a moment (ISO time). */
export async function tournaments(since) {
  const all = [];
  for (;;) {
    const after = all.length ? `&id=gt.${enc(all.at(-1).id)}` : "";
    const page = await rest(`tournaments?select=*&order=id&limit=${PAGE}${after}${since ? `&updated_at=gt.${enc(since)}` : ""}`);
    all.push(...page);
    if (page.length < PAGE) return all;
  }
}

/** What a scout found, in the order of the entry list. */
export const scoutedPlayers = (id) => rest(`scouted_players?select=*&tournament_id=eq.${enc(id)}&order=draw.desc,position&limit=${PAGE}`);
export const requestScout = (id, wanted) => rpc("request_scout", { tournament: id, wanted });
/** Double-checked by a person, or not any more. seen: scouted_at of the results on screen. */
export const verifyScout = (id, wanted, seen) => rpc("verify_scout", { tournament: id, wanted, seen });
/** Returns the new key, once. With false: turns the weekly update off. */
export const setUpdateKey = (wanted) => rpc("set_update_key", { wanted });
/** The same for the script that emails the owner about Scout requests. */
export const setAlertKey = (wanted) => rpc("set_alert_key", { wanted });
/** The nightly UTR update on the owner's computer: its key, and what it wants looked at. */
/** A key that only reads name, country and UTR, for the lookups on the owner's computer. */
export const setListKey = (wanted) => rpc("set_list_key", { wanted });
/** A key that can only upload finished lookups (and take those back). */
export const setUploadKey = (wanted) => rpc("set_upload_key", { wanted });
export const setUtrKey = (wanted) => rpc("set_utr_key", { wanted });
export const utrReport = () => rpc("utr_report");
export const importTournaments = (rows) => rpc("import_tournaments", { rows });
/** preview: works out the counts and saves nothing. */
export const importScout = (id, rows, preview) => rpc("import_scout", { tournament: id, rows, preview });

export const importPlayers = (rows) => rpc("import_players", { rows });

/** Who this coach link belongs to: {id, display_name, role}, or null when it does not work. */
export const openCoachLink = () => rpc("open_coach_link");

/** [{id, display_name}] of everybody who may have changed something. Empty without access. */
export const peopleNames = () => rpc("people_names");

export const coachLinks = () => rpc("list_coach_links");
export const createCoachLink = (name, role) => rpc("create_coach_link", { link_name: name, link_role: role });
export const replaceCoachLink = (id) => rpc("replace_coach_link", { link_id: id });
export const setCoachLink = (id, name, role, active) =>
  rpc("set_coach_link", { link_id: id, link_name: name, link_role: role, link_active: active });

/** since: ISO time in UTC. Returns {restored, removed, skipped}. */
export const undoLinkChanges = (id, since) => rpc("undo_link_changes", { link_id: id, since });

export const members = () => rest("members?select=*&order=display_name");

/** Who has set up an authenticator: [{user_id, has_authenticator}]. Owner only. */
export const membersSetup = () => rpc("list_members_setup");

export const addMember = (email, name, role) =>
  rpc("add_member", { member_email: email, member_name: name, member_role: role });

export const setMember = (id, role, active) =>
  rpc("set_member", { member_id: id, member_role: role, member_active: active });

export const history = (beforeId) =>
  rest(`audit_log?select=*&order=id.desc&limit=50${beforeId ? `&id=lt.${beforeId}` : ""}`);
