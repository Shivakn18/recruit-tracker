// Small helpers for building the page. Data only ever goes in as text, never as HTML.

export const $ = (selector, root = document) => root.querySelector(selector);

/** el("button", {type: "button", onclick: fn, class: "primary"}, "Save") */
export function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (value === undefined || value === null || value === false) continue;
    if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else if (key === "value" || key === "checked") node[key] = value;
    else node.setAttribute(key, value === true ? "" : value);
  }
  node.append(...children.filter((child) => child !== null && child !== undefined));
  return node;
}

export function setText(node, text) {
  if (node.textContent !== text) node.textContent = text;
}

/** Short message at the bottom. Errors stay until closed. */
export function toast(text, isError = false) {
  const box = el("div", { class: isError ? "toast bad" : "toast" }, el("span", {}, text));
  box.append(el("button", { type: "button", "aria-label": "Close message", onclick: () => box.remove() }, "Close"));
  $("#toasts").append(box);
  if (!isError) setTimeout(() => box.remove(), 6000);
}

/** Opens a dialog and returns it. beforeClose may return false to keep it open on Escape. */
export function openDialog(title, content, { wide = false, beforeClose } = {}) {
  const heading = el("h2", {}, title);
  const dialog = el("dialog", { class: wide ? "wide" : null, "aria-label": title }, heading, content);
  dialog.addEventListener("cancel", async (event) => {
    if (event.target !== dialog) return;
    event.preventDefault();
    if (!beforeClose || (await beforeClose())) dialog.close();
  });
  dialog.addEventListener("close", () => dialog.remove());
  $("#root").append(dialog);
  dialog.showModal();
  return dialog;
}

export function closeAllDialogs() {
  for (const dialog of document.querySelectorAll("dialog")) dialog.close();
}

/** Yes/no question. Resolves to true or false. */
export function ask(title, text, yes, { danger = false } = {}) {
  return new Promise((resolve) => {
    const choose = (value) => () => { resolve(value); dialog.close(); };
    const body = el("div", {},
      el("p", {}, text),
      el("div", { class: "actions" },
        el("button", { type: "button", class: danger ? "danger" : "primary", onclick: choose(true) }, yes),
        el("button", { type: "button", autofocus: true, onclick: choose(false) }, "Cancel")));
    const dialog = openDialog(title, body);
    dialog.addEventListener("close", () => resolve(false)); // Escape; no effect after a button
  });
}

export function showError(form, text) {
  const box = $(".error", form);
  box.textContent = text;
  box.hidden = !text;
}

/** Runs an async form handler once at a time, shows its error in the form. */
export function onSubmit(form, handler) {
  let busy = false;
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    if (busy) return;
    busy = true;
    form.setAttribute("aria-busy", "true");
    showError(form, "");
    try {
      await handler(new FormData(form));
    } catch (error) {
      if (!error.sessionEnded) showError(form, error.message);
    } finally {
      busy = false;
      form.removeAttribute("aria-busy");
    }
  });
}
