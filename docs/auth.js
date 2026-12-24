// Login, authenticator codes, the session, and coach links.
// The session lives in sessionStorage only: other tabs do not get it. Closing the tab is not a
// sign-out, though: a browser may bring the session back when it reopens a closed tab.
import { request, jwtPayload, ApiError } from "./http.js";

const KEY = "rt.session";
const NEEDS_PASSWORD = "rt.needsPassword";
const REFRESH_EARLY_MS = 60000;

let session = read();
let refreshing = null; // the one refresh in flight, shared by everybody who needs it
let onEnded = () => {};

function read() {
  try { return JSON.parse(sessionStorage.getItem(KEY)); } catch { return null; }
}

function save(answer) {
  if (!answer?.access_token || !answer?.refresh_token) {
    throw new ApiError("The server sent an answer this page does not understand.");
  }
  session = {
    access_token: answer.access_token,
    refresh_token: answer.refresh_token,
    expires_at: Date.now() + (Number(answer.expires_in) || 3600) * 1000,
  };
  sessionStorage.setItem(KEY, JSON.stringify(session));
}

export const hasSession = () => Boolean(session);
export const userId = () => jwtPayload(session?.access_token ?? "").sub;
export const codeEntered = () => jwtPayload(session?.access_token ?? "").aal === "aal2";
export const needsPassword = () => sessionStorage.getItem(NEEDS_PASSWORD) === "yes";
export const whenSessionEnds = (callback) => { onEnded = callback; };

export function forgetSession() {
  session = null;
  sessionStorage.removeItem(KEY);
  sessionStorage.removeItem(NEEDS_PASSWORD);
}

/** Refresh tokens work once, so there is never more than one refresh running. */
function refresh() {
  refreshing ??= (async () => {
    const used = session;
    try {
      const answer = await request("/auth/v1/token?grant_type=refresh_token", {
        method: "POST", body: { refresh_token: used.refresh_token },
      });
      if (session === used) save(answer); // ignore if signed out meanwhile
    } catch (error) {
      if (error.temporary || session !== used) throw error;
      forgetSession();
      onEnded();
      throw new ApiError("You have been signed out.", { status: 401, sessionEnded: true });
    }
  })().finally(() => { refreshing = null; });
  return refreshing;
}

export const renewSession = () => refresh();

/** A request as the signed-in user. Renews the token when needed. */
export async function signedRequest(path, options = {}) {
  const ended = () => new ApiError("You have been signed out.", { status: 401, sessionEnded: true });
  if (!session) throw ended();
  if (refreshing || session.expires_at - Date.now() < REFRESH_EARLY_MS) await refresh();
  if (!session) throw ended();
  const token = session.access_token;
  try {
    return await request(path, { ...options, token });
  } catch (error) {
    if (error.code === "session_not_found" && session?.access_token === token) {
      forgetSession();
      onEnded();
      throw ended();
    }
    if (error.status !== 401) throw error;
    if (!session) throw ended();
    if (session.access_token === token) await refresh(); // else somebody already renewed it
    if (!session) throw ended();
    return request(path, { ...options, token: session.access_token });
  }
}

// ---------- Coach links ----------

// The token of a coach link (#coach=...). It is kept here and in the address, nowhere else.
let coachToken = null;

export const usingCoachLink = () => coachToken !== null;

/** Reads #coach=... and leaves it in the address, so bookmarks work. Returns "ok", "bad" or "". */
export function readCoachLink() {
  if (!/^#coach\b/i.test(location.hash)) return "";
  // Tolerates a stray full stop or bracket that a messaging app added at the end.
  const found = /^#coach=([0-9a-f]{64})(?![0-9a-z])/i.exec(location.hash);
  coachToken = found ? found[1].toLowerCase() : "";
  return found ? "ok" : "bad";
}

export const coachLinkAddress = (token) => `${location.origin}${location.pathname}#coach=${token}`;

/** A request for data: with the coach link when there is one, otherwise as the signed-in user. */
export function dataRequest(path, options = {}) {
  if (!usingCoachLink()) return signedRequest(path, options);
  return request(path, { ...options, headers: { ...options.headers, "x-coach-link": coachToken } });
}

// ---------- Login ----------

export async function login(email, password) {
  save(await request("/auth/v1/token?grant_type=password", { method: "POST", body: { email, password } }));
}

export async function logout() {
  const token = session?.access_token;
  forgetSession();
  if (token) {
    // Signed out here either way; the server part is best effort.
    await request("/auth/v1/logout?scope=local", { method: "POST", token, keepalive: true }).catch(() => {});
  }
}

export function sendResetMail(email) {
  const site = encodeURIComponent(location.origin + location.pathname);
  return request(`/auth/v1/recover?redirect_to=${site}`, { method: "POST", body: { email } });
}

export const getUser = () => signedRequest("/auth/v1/user");

/** current is needed when Supabase is set to "require current password"; otherwise it is ignored. */
export async function setPassword(password, current) {
  await signedRequest("/auth/v1/user", { method: "PUT", body: { password, current_password: current } });
  sessionStorage.removeItem(NEEDS_PASSWORD);
}

/** Changes the password after checking the current one. The running session stays as it is. */
export async function changePassword(current, wanted) {
  const { email } = await getUser();
  let check;
  try {
    check = await request("/auth/v1/token?grant_type=password", { method: "POST", body: { email, password: current } });
  } catch (error) {
    if (error.code === "invalid_credentials") throw new ApiError("The current password is not right.");
    throw error;
  }
  // That was only a test: end the extra session it made, and never store it.
  await request("/auth/v1/logout?scope=local", { method: "POST", token: check.access_token }).catch(() => {});
  await setPassword(wanted, current);
}

/**
 * Reads an invite or reset link and removes it from the address bar and history at once.
 * Returns "ok", "bad" (used or expired link) or "" (no link).
 */
export function takeLinkFromAddress() {
  const params = new URLSearchParams(location.hash.slice(1));
  const relevant = params.has("access_token") || params.has("error") || params.has("error_code");
  if (location.hash) history.replaceState(null, "", location.pathname);
  if (!relevant) return "";
  if (!params.get("access_token") || !params.get("refresh_token")) return "bad";
  if (!["invite", "recovery"].includes(params.get("type"))) return "bad";
  forgetSession();
  save(Object.fromEntries(params));
  sessionStorage.setItem(NEEDS_PASSWORD, "yes");
  return "ok";
}

const authenticators = (user) => (user.factors ?? []).filter((factor) => factor.factor_type === "totp");

export const verifiedFactor = (user) => authenticators(user).find((factor) => factor.status === "verified");

/** Starts authenticator setup. Returns {id, image, secret}. */
export async function startEnrolment(user) {
  for (const factor of authenticators(user)) {
    if (factor.status !== "verified") {
      await signedRequest(`/auth/v1/factors/${factor.id}`, { method: "DELETE" });
    }
  }
  const factor = await signedRequest("/auth/v1/factors", {
    method: "POST",
    body: { factor_type: "totp", friendly_name: `Phone ${new Date().toISOString().slice(0, 19)}` },
  });
  return { id: factor.id, image: qrImage(factor.totp.qr_code), secret: factor.totp.secret };
}

/** The server may send a ready image address or the bare SVG drawing. Only used in an <img>. */
function qrImage(qr) {
  if (/^data:image\/svg\+xml[;,]/.test(qr) && !qr.includes("<")) return qr;
  const start = qr.indexOf("<");
  return start < 0 ? "" : `data:image/svg+xml;charset=utf-8,${encodeURIComponent(qr.slice(start))}`;
}

export async function verifyCode(factorId, code) {
  const challenge = await signedRequest(`/auth/v1/factors/${factorId}/challenge`, { method: "POST", body: {} });
  save(await signedRequest(`/auth/v1/factors/${factorId}/verify`, {
    method: "POST", body: { challenge_id: challenge.id, code },
  }));
}
