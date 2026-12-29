// Starts the site, moves between the sign-in screens and the tracker, and keeps data fresh.
import { CONFIG } from "./config.js";
import { $, ask, closeAllDialogs, onSubmit, showError, toast } from "./dom.js";
import { configProblem } from "./http.js";
import { inSentence } from "./players.js";
import * as auth from "./auth.js";
import * as api from "./api.js";
import * as store from "./store.js";
import * as list from "./list.js";
import * as dialogs from "./dialogs.js";
import * as tournaments from "./tournaments.js";

const POLL_MS = 15000;
const FULL_LOAD_MS = 5 * 60000;
const IDLE_MS = 30 * 60000;
const IDLE_TEXT = "You were signed out after 30 minutes without activity.";
const ACTIVE_KEY = "rt.lastActive";

let me = null; // {id, display_name, role} while the tracker is open
let draftsOwner = null; // whose unsaved text is kept in memory after a forced sign-out
let retry = () => {};
const PAGES = ["home", "lists", "sheet", "tournaments"]; // the menu bar

function start() {
  document.title = CONFIG.APP_NAME;
  for (const node of document.querySelectorAll(".app-name")) node.textContent = CONFIG.APP_NAME;

  const problem = configProblem();
  if (problem) {
    if (!auth.readCoachLink()) history.replaceState(null, "", location.pathname);
    showMessage("Not set up yet", problem === "secret"
      ? "config.js holds a secret key. Remove it, replace that key in Supabase, and use the publishable key instead."
      : "The owner still has to connect this site to its database. The steps are in SETUP.md.");
    return;
  }
  const coach = auth.readCoachLink();
  const link = coach ? "" : auth.takeLinkFromAddress();
  // A link opened in a tab that already shows this site only changes the part after #.
  window.addEventListener("hashchange", () => {
    if (/^#coach\b/i.test(location.hash)) switchToCoachLink();
    else location.reload();
  });

  list.setUp({
    showPlayers: goToPage,
    edit: (id) => dialogs.openPlayer(id, { isOwner: me?.role === "owner", onSaved: () => list.drawAfterEdit(id) }),
    merged: (player) => toast(`${store.nameOf(player.updated_by) ?? "Someone else"} also changed ${inSentence(player.name)} just now. Both changes are kept.`),
  });
  tournaments.setUp({
    open: (id) => goToPage("tournaments", id),
    back: () => goToPage("tournaments"),
  });
  store.onChange(({ ids, typing }) => {
    if (!me) return;
    if (typing) list.drawTyping(ids);
    else list.draw(ids);
    tournaments.drawPlayers(ids);
  });
  store.checkAccessWith(async () => Boolean(me) && (auth.usingCoachLink() ? checkCoachLink() : checkAccess()));
  auth.whenSessionEnds(() => leave("You have been signed out. Please sign in again."));
  wireForms();
  wireMenu();
  wireClock();

  if (coach) openCoachLink();
  else if (link === "bad") showLogin("That link was already used or has run out. Ask for a new invitation, or use \"Forgot your password?\".");
  else if (!auth.hasSession()) showLogin();
  else if (link !== "ok" && isIdle()) leave(IDLE_TEXT);
  else { markActive(); nextStep(); }
}

// ---------- Sign-in screens ----------

function show(name) {
  $("#tracker").hidden = true;
  $("#auth").hidden = false;
  for (const screen of $("#auth").querySelectorAll("form, section")) screen.hidden = screen.id !== `screen-${name}`;
  const screen = $(`#screen-${name}`);
  if (screen.tagName === "FORM") {
    screen.reset();
    showError(screen, "");
    screen.querySelector("input:not(.visually-hidden)").focus();
  }
  return screen;
}

function notice(text = "") {
  $("#auth-notice").textContent = text;
  $("#auth-notice").hidden = !text;
}

function showLogin(text) {
  notice(text);
  show("login");
}

function showMessage(title, text, { tryAgain, signOut } = {}) {
  notice();
  show("message");
  $("#message-title").textContent = title;
  $("#message-text").textContent = text;
  $("#message-retry").hidden = !tryAgain;
  $("#message-signout").hidden = !signOut;
  retry = tryAgain ?? (() => {});
  $("#message-title").focus();
}

let choseOwnPassword = false; // through an invite or reset link, in this visit
let factorId = null; // the authenticator the code on screen belongs to

/** Works out what is still missing: code, password, authenticator setup, or nothing. */
async function nextStep() {
  try {
    if (auth.codeEntered() && !auth.needsPassword()) return await openTracker();
    const user = await auth.getUser();
    const verified = auth.verifiedFactor(user);
    if (verified && !auth.codeEntered()) {
      factorId = verified.id;
      show("code");
    } else if (auth.needsPassword()) {
      const screen = show("password");
      $("#password-email").textContent = user.email;
      screen.elements.email.value = user.email;
    } else {
      const factor = await auth.startEnrolment(user);
      factorId = factor.id;
      show("enrol");
      $("#enrol-qr").src = factor.image;
      $("#enrol-secret").textContent = factor.secret;
    }
  } catch (error) {
    if (!error.sessionEnded) showMessage("That did not work", error.message, { tryAgain: nextStep, signOut: true });
  }
}

function wireForms() {
  onSubmit($("#screen-login"), async (data) => {
    await auth.login(data.get("email").trim(), data.get("password"));
    $("#screen-login").reset();
    notice();
    markActive();
    await nextStep();
  });
  onSubmit($("#screen-forgot"), async (data) => {
    await auth.sendResetMail(data.get("email").trim());
    showLogin("If that email has a login here, a link is on its way. Open it on this device.");
  });
  onSubmit($("#screen-password"), async (data) => {
    if (data.get("password").length < 12) throw new Error("Use at least 12 characters.");
    await auth.setPassword(data.get("password"));
    choseOwnPassword = true;
    $("#screen-password").reset();
    await nextStep();
  });
  for (const name of ["code", "enrol"]) {
    const form = $(`#screen-${name}`);
    onSubmit(form, async (data) => {
      const code = data.get("code").replace(/\s/g, "");
      if (!/^\d{6}$/.test(code)) throw new Error("The code has 6 digits.");
      try {
        await auth.verifyCode(factorId, code);
      } catch (error) {
        form.elements.code.select();
        throw error;
      }
      form.reset();
      $("#enrol-qr").removeAttribute("src");
      $("#enrol-secret").textContent = "";
      if (name === "enrol") $("#password-tip").hidden = choseOwnPassword;
      await nextStep();
    });
    form.elements.code.addEventListener("input", (event) => {
      if (event.target.value.replace(/\s/g, "").length === 6) form.requestSubmit();
    });
  }
  const password = $("#screen-password").elements;
  password.show.addEventListener("change", () => { password.password.type = password.show.checked ? "text" : "password"; });
  $("#screen-password").addEventListener("reset", () => { password.password.type = "password"; });
  $("#go-forgot").addEventListener("click", () => {
    const typed = $("#screen-login").elements.email.value;
    notice();
    show("forgot").elements.email.value = typed;
  });
  for (const button of document.querySelectorAll(".back-to-login")) {
    button.addEventListener("click", () => { auth.logout(); showLogin(); });
  }
  $("#enrol-copy").addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText($("#enrol-secret").textContent);
      toast("Key copied. Paste it into your authenticator app.");
    } catch { toast("Copying is not allowed here. Select the key and copy it by hand.", true); }
  });
  $("#message-retry").addEventListener("click", () => retry());
  $("#message-signout").addEventListener("click", () => leave());
}

// ---------- The tracker ----------

async function openTracker() {
  showMessage("Loading players…", "");
  if (!(await checkAccess())) return;
  await showPlayers();
}

/** Loads the players for `me` and shows them. */
async function showPlayers() {
  if (draftsOwner !== me.id) store.drafts.clear();
  draftsOwner = me.id;
  await store.loadAll();
  if (!me) return; // signed out meanwhile
  lastFull = Date.now();
  $("#auth").hidden = true;
  $("#tracker").hidden = false;
  openPage(history.state?.page, history.state?.tournament);
  list.draw();
  setLive(true);
  store.saveAllDrafts(); // text kept from before a forced sign-out
  schedulePoll();
}

/** Shows one page of the menu bar. The players stay loaded and up to date behind the other pages. */
function openPage(name, tournament) {
  const page = PAGES.includes(name) ? name : "home";
  const players = page === "lists" || page === "sheet";
  if (players) list.showInterface(page);
  $("#tracker").dataset.page = page;
  $("#tracker").classList.toggle("sheet", page === "sheet");
  $("#page-home").hidden = page !== "home";
  $("#page-tournaments").hidden = page !== "tournaments";
  $("#page-players").hidden = !players;
  for (const button of document.querySelectorAll("#pages button")) {
    if (button.dataset.page === page) button.setAttribute("aria-current", "page");
    else button.removeAttribute("aria-current");
  }
  if (page === "tournaments") tournaments.show(tournament);
  if (page === "home") tournaments.showHome();
  window.scrollTo(0, 0);
}

/**
 * Opens a page the user asked for. It goes in the history without changing the address (a coach link
 * lives there), so the Back button and a reload work, and a new visit starts at Home.
 */
function goToPage(name, tournament = null) {
  if ($("#tracker").dataset.page === name && (history.state?.tournament ?? null) === tournament) return;
  history.pushState({ page: name, tournament }, "");
  openPage(name, tournament);
}

/** Asks the server whether I still have access. If not, closes the tracker and returns false. */
async function checkAccess() {
  if (auth.usingCoachLink()) {
    if (await store.loadNames()) return Boolean(me);
    if (me) closeCoachLink();
    return false;
  }
  await Promise.all([store.loadMembers(), store.loadNames()]);
  return checkMember();
}

/** The same for a person with a login, from the list of members. */
function checkMember() {
  const member = store.members.get(auth.userId());
  if (!member?.active) {
    // New, switched off, or this session was ended elsewhere: the answers look the same from here.
    closeTracker({ keepDrafts: true });
    showMessage("Almost done", "Ask the owner to turn on your access. Tell them in person or by phone that you see this screen.",
      { tryAgain: retryAccess, signOut: true });
    return false;
  }
  setMe({ id: member.user_id, display_name: member.display_name, role: member.role });
  return true;
}

/** Shows my name and the buttons that fit my role. */
function setMe(person) {
  const newRole = me?.role !== person.role;
  me = person;
  $("#who").textContent = `${me.display_name}, ${me.role}`;
  // A coach link has nothing in the menu: no sign-out, no password, no owner tools.
  $(".menu").hidden = auth.usingCoachLink();
  $("#link-name").hidden = !auth.usingCoachLink();
  $("#link-name").textContent = me.display_name;
  $("#home-name").textContent = me.display_name;
  if (!newRole) return;
  const canEdit = me.role !== "viewer";
  list.setCanEdit(canEdit);
  tournaments.setCanEdit(canEdit);
  $("#add-player").hidden = !canEdit;
  for (const item of document.querySelectorAll("#menu-items .owner")) item.hidden = me.role !== "owner";
  if (!$("#tracker").hidden) list.draw();
}

// ---------- Coach links: no sign-in ----------

/** Opens the tracker with the link in the address. */
async function openCoachLink() {
  showMessage("Loading players…", "");
  try {
    if (!(await checkCoachLink())) return;
    await store.loadNames();
    if (me) await showPlayers();
  } catch (error) {
    showMessage("That did not work", error.message, { tryAgain: openCoachLink });
  }
}

/** Reads whose link this is and what it allows. Returns false when it does not work. */
async function checkCoachLink() {
  const person = auth.readCoachLink() === "ok" ? await api.openCoachLink() : null;
  if (!person) {
    closeCoachLink();
    return false;
  }
  setMe(person);
  return true;
}

/** The link stopped working. Unsaved text stays in memory, for the same coach only. */
function closeCoachLink() {
  closeTracker({ keepDrafts: true });
  showMessage("This link no longer works", `Ask for a new one.${store.drafts.size
    ? " You had text that was not saved. It comes back if you open your new link in this same tab." : ""}`,
  { tryAgain: openCoachLink });
}

/** Another coach link was opened in this tab. A signed-in owner's session is left alone. */
async function switchToCoachLink() {
  $("#password-tip").hidden = true;
  await store.saveAllDrafts(); // still with the old access
  closeTracker({ keepDrafts: true });
  await openCoachLink();
}

/**
 * Asks for a fresh token first, because the old one may be out of date: if the session was ended
 * this leads to the sign-in screen, and if the authenticator was removed, to setting it up again.
 */
async function retryAccess() {
  try {
    await auth.renewSession();
    await nextStep();
  } catch (error) {
    if (!error.sessionEnded) showMessage("That did not work", error.message, { tryAgain: retryAccess, signOut: true });
  }
}

function closeTracker({ keepDrafts = false } = {}) {
  me = null;
  clearTimeout(pollTimer);
  closeAllDialogs();
  closeMenu();
  $("#toasts").replaceChildren();
  store.clear({ keepDrafts });
  list.reset();
  tournaments.clear();
}

/**
 * Back to the sign-in screen, with nothing about players left on the page.
 * With a reason (a forced sign-out) unsaved text stays in memory, for the same person only.
 */
function leave(reason) {
  $("#password-tip").hidden = true;
  closeTracker({ keepDrafts: Boolean(reason) });
  auth.logout();
  history.replaceState(null, ""); // the next sign-in starts at Home
  showLogin(reason);
}

async function signOut() {
  await store.saveAllDrafts();
  if (store.drafts.size && !(await ask("Sign out?", "Some changes are not saved and will be lost.", "Sign out anyway", { danger: true }))) return;
  leave();
}

const changePassword = () => dialogs.openPassword({ onChanged: () => { $("#password-tip").hidden = true; } });

const menuActions = {
  import: () => dialogs.openImport(),
  export: () => dialogs.exportCsv(),
  utr: () => dialogs.openUtrExport(),
  tournaments: () => dialogs.openTournamentImport(),
  weekly: () => dialogs.openWeeklyUpdate(),
  alerts: () => dialogs.openAlerts(),
  nightly: () => dialogs.openNightlyUtr(),
  listkey: () => dialogs.openListKey(),
  uploadkey: () => dialogs.openUploadKey(),
  people: () => dialogs.openPeople({ onChanged: () => { if (me) checkMember(); } }),
  history: () => dialogs.openHistory(),
  password: changePassword,
  signout: signOut,
};

function closeMenu() {
  $("#menu-items").hidden = true;
  $("#menu-button").setAttribute("aria-expanded", "false");
}

function wireMenu() {
  for (const button of document.querySelectorAll("#pages button")) {
    button.addEventListener("click", () => goToPage(button.dataset.page));
  }
  window.addEventListener("popstate", () => { if (me && !$("#tracker").hidden) openPage(history.state?.page, history.state?.tournament); });
  $("#tip-change").addEventListener("click", changePassword);
  $("#tip-close").addEventListener("click", () => { $("#password-tip").hidden = true; });
  $("#add-player").addEventListener("click", () =>
    dialogs.openPlayer(null, { isOwner: false, onSaved: () => list.draw() }));
  $("#menu-button").addEventListener("click", () => {
    const open = $("#menu-items").hidden;
    $("#menu-items").hidden = !open;
    $("#menu-button").setAttribute("aria-expanded", String(open));
  });
  $("#menu-items").addEventListener("click", (event) => {
    const action = event.target.dataset.action;
    if (!action) return;
    closeMenu();
    $("#menu-button").focus();
    menuActions[action]();
  });
  document.addEventListener("click", (event) => { if (!event.target.closest(".menu")) closeMenu(); });
  $(".menu").addEventListener("keydown", (event) => {
    if (event.key === "Escape" && !$("#menu-items").hidden) { closeMenu(); $("#menu-button").focus(); }
  });
}

// ---------- Staying up to date ----------

let pollTimer = 0;
let polling = false;
let lastFull = 0;

function schedulePoll(delay = POLL_MS) {
  clearTimeout(pollTimer);
  if (me && !document.hidden) pollTimer = setTimeout(poll, delay);
}

async function poll() {
  if (polling || !me) return;
  polling = true;
  try {
    if (!(await checkAccess())) return;
    if (Date.now() - lastFull > FULL_LOAD_MS) {
      await store.loadAll();
      lastFull = Date.now();
    } else await store.loadChanges();
    await tournaments.update();
    if (!me) return;
    setLive(true);
    list.updateTimes();
    store.retryDrafts();
  } catch {
    if (me) setLive(false);
  } finally {
    polling = false;
    schedulePoll();
  }
}

function setLive(ok) {
  $("#live").textContent = ok ? "Up to date" : "No connection, trying again";
  $("#live").classList.toggle("bad", !ok);
}

// ---------- Idle sign-out and leaving the page ----------

let lastActive = 0;

function markActive() {
  if (auth.usingCoachLink()) return; // must not keep an owner session in this tab alive
  const now = Date.now();
  if (now - lastActive < 5000) return;
  lastActive = now;
  sessionStorage.setItem(ACTIVE_KEY, String(now));
}

const isIdle = () => Date.now() - Number(sessionStorage.getItem(ACTIVE_KEY) ?? 0) > IDLE_MS;

/** Signs out after 30 minutes without activity. Returns true when it did. */
function checkIdle() {
  if (auth.usingCoachLink() || !auth.hasSession() || !isIdle()) return false;
  leave(IDLE_TEXT);
  return true;
}

function wireClock() {
  // A phone may freeze the page for hours, so check before counting a touch as activity.
  // Not "scroll": the page itself scrolls a little to keep its place during live updates.
  for (const type of ["pointerdown", "keydown", "wheel", "touchmove"]) {
    document.addEventListener(type, () => { if (!checkIdle()) markActive(); }, { capture: true, passive: true });
  }
  setInterval(checkIdle, 30000);
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) {
      clearTimeout(pollTimer);
      if (me) store.saveAllDrafts(); // e.g. switching to the Instagram app in the middle of a note
    } else if (!checkIdle()) schedulePoll(0);
  });
  window.addEventListener("pageshow", (event) => { if (event.persisted) checkIdle(); });
  window.addEventListener("beforeunload", (event) => { if (store.drafts.size) event.preventDefault(); });
}

// ---------- Start ----------

// The page is hidden in the HTML. Inside somebody else's frame it stays hidden and nothing runs.
if (window.top === window.self) {
  $("#root").hidden = false;
  start();
}
