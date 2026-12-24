// One place for network calls and for turning error codes into plain words.
import { CONFIG } from "./config.js";

export const BASE_URL = CONFIG.SUPABASE_URL.replace(/\/+$/, "");
const TIMEOUT_MS = 20000;

export class ApiError extends Error {
  constructor(message, { status = 0, code = "", sessionEnded = false } = {}) {
    super(message);
    this.status = status; // 0 = no answer from the server
    this.code = code;
    this.sessionEnded = sessionEnded;
  }
  /** True when the same request may work later without any change. */
  get temporary() {
    return this.status === 0 || this.status === 429 || this.status >= 500;
  }
}

/** Checks config.js. Returns a problem to show, or "" when it is fine. */
export function configProblem() {
  const { SUPABASE_URL: url, SUPABASE_KEY: key } = CONFIG;
  if (!url || !key || /YOUR-/.test(url + key)) return "placeholder";
  if (!URL.canParse?.(url) && !/^https?:\/\/[^/]+/.test(url)) return "placeholder";
  if (key.startsWith("sb_secret_") || jwtPayload(key).role === "service_role") return "secret";
  return "";
}

/** Reads a token's contents. Used for display and flow only; the server does the real check. */
export function jwtPayload(token) {
  try {
    const part = token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(part), (c) => c.charCodeAt(0))));
  } catch {
    return {};
  }
}

const MESSAGES = {
  invalid_credentials: "That email or password is not right.",
  email_not_confirmed: "This login is not active yet. Open the link in your invitation email first.",
  user_banned: "This login has been turned off. Ask the owner.",
  same_password: "That is your current password. Choose a different one.",
  weak_password: "That password is too easy to guess. Try a longer one.",
  reauthentication_needed: "Sign out and sign in again, then change your password.",
  current_password_required: "Your current password is needed. Sign in with it, then use Menu, Change password.",
  current_password_invalid: "The current password is not right.",
  mfa_verification_failed: "That code is not right, or it ran out. Type the newest code from the app.",
  mfa_challenge_expired: "That code ran out. Type the newest code from the app.",
  over_request_rate_limit: "Too many tries. Wait a few minutes, then try again.",
  over_email_send_rate_limit: "Too many emails sent. Wait an hour, then try again.",
  23505: "There is already a player with this name and country.",
  23514: "One of the values is not allowed. Check the form and try again.",
  42501: "You are not allowed to do this.",
};

function friendlyMessage(status, code, serverMessage) {
  if (MESSAGES[code]) return MESSAGES[code];
  // Raised on purpose by our own database functions, so the text is meant to be read.
  if (code === "P0001" || code === "22023" || code === "P0002") return serverMessage;
  if (status === 429) return MESSAGES.over_request_rate_limit;
  if (status === 403) return MESSAGES[42501];
  if (status >= 500) return "The server has a problem. Try again in a minute.";
  return `That did not work (error ${code || status}).`;
}

export async function request(path, { method = "GET", body, token, headers = {}, keepalive = false } = {}) {
  let response;
  let data = null;
  try {
    response = await fetch(BASE_URL + path, {
      method,
      headers: {
        apikey: CONFIG.SUPABASE_KEY,
        ...(token && { Authorization: `Bearer ${token}` }),
        ...(body !== undefined && { "Content-Type": "application/json" }),
        ...headers,
      },
      body: body === undefined ? undefined : JSON.stringify(body),
      cache: "no-store",
      credentials: "omit",
      referrerPolicy: "no-referrer",
      keepalive,
      redirect: "error", // tokens must never follow a redirect to another address
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    const text = await response.text();
    try { data = text ? JSON.parse(text) : null; } catch { /* not JSON */ }
  } catch {
    throw new ApiError("No connection to the server.");
  }
  if (!response.ok) {
    const code = String(data?.error_code ?? data?.code ?? data?.error ?? "");
    const text = String(data?.message ?? data?.msg ?? data?.error_description ?? "");
    throw new ApiError(friendlyMessage(response.status, code, text), { status: response.status, code });
  }
  return data;
}
