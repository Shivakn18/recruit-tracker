// The script for script.google.com that emails the owner when a coach presses Scout. It is made here with its key
// filled in, runs in the owner's own Google account, and only ever writes to that account's own address.

/** `site`, `api`, `publicKey` and `key` are the only things that differ. The key is shown once, so this is made once. */
export const alertScript = ({ site, api, publicKey, key }) => `// Recruit Tracker: an email for every Scout request.
// Choose "start" at the top and press Run, once. Keep this script to yourself: it holds a private key.
const SITE = ${JSON.stringify(site)};
const API = ${JSON.stringify(api)};
const PUBLIC_KEY = ${JSON.stringify(publicKey)};
const KEY = ${JSON.stringify(key)};
const HOURS = 5;

function start() {
  stop();
  ScriptApp.newTrigger("check").timeBased().everyHours(HOURS).create();
  check();
}

function stop() {
  ScriptApp.getProjectTriggers().forEach((trigger) => ScriptApp.deleteTrigger(trigger));
}

function check() {
  utrWarning();
  const answer = UrlFetchApp.fetch(API + "/rest/v1/rpc/open_scout_requests", {
    method: "post", contentType: "application/json", payload: "{}",
    headers: { apikey: PUBLIC_KEY, "x-alert-key": KEY },
  });
  const open = JSON.parse(answer.getContentText());
  const memory = PropertiesService.getScriptProperties();
  // One mark per request already emailed. Pressing Scout again later makes a new mark, so a new email.
  let sent = JSON.parse(memory.getProperty("sent") || "[]").filter((mark) => open.some((t) => t.requested_at === mark));
  open.forEach((t) => {
    if (sent.includes(t.requested_at)) return;
    email("Scout requested: " + t.name, [t.name, t.starts + " to " + t.ends, t.url, "",
      "Your Mac runs it by itself, usually within a few hours, if it is on and the Claude app and Chrome are open.", "Recruit Tracker: " + SITE]);
    sent = sent.concat(t.requested_at);
    memory.setProperty("sent", JSON.stringify(sent));
  });
  memory.setProperty("sent", JSON.stringify(sent));
}

// One email, and at most one every 3 days, while the nightly UTR update is on but nothing arrives from it.
function utrWarning() {
  const answer = UrlFetchApp.fetch(API + "/rest/v1/rpc/utr_late", {
    method: "post", contentType: "application/json", payload: "{}",
    headers: { apikey: PUBLIC_KEY, "x-alert-key": KEY },
  });
  if (JSON.parse(answer.getContentText()) !== true) return;
  const memory = PropertiesService.getScriptProperties();
  if (Date.now() - Number(memory.getProperty("utrWarned") || 0) < 3 * 86400000) return;
  email("The nightly UTR update has stopped", ["No new UTRs have arrived for 3 days.",
    "Check that your Mac is plugged in and open at 9 p.m., then ask Claude to look.", SITE]);
  memory.setProperty("utrWarned", String(Date.now()));
}

function testEmail() {
  email("Recruit Tracker test", ["This is what a Scout request email will look like.", SITE]);
}

function email(subject, lines) {
  MailApp.sendEmail(Session.getEffectiveUser().getEmail(), subject, lines.join("\\n"));
}
`;
