// Listens for fill commands from the popup and fills the active login form.

browser.runtime.onMessage.addListener((message) => {
  if (message.action === "showSaveBanner") {
    showSaveBanner(message.kind, message.domain, message.username);
    return;
  }
  if (message.action !== "fill") return;
  const result = fillForm(message.username, message.password);
  // Runs in every frame (all_frames:true), so with a page like a Cloudflare Turnstile login
  // that embeds a cross-origin iframe, several frames' listeners all respond to the same
  // broadcast — Safari's tabs.sendMessage only surfaces one of those responses back to the
  // caller, and per-frame {frameId} targeting isn't reliably honored either. Report success
  // out-of-band instead so the popup can hear from whichever frame actually owns the form,
  // regardless of which frame's direct reply Safari happens to deliver.
  // filledUsername alone is a real (partial) success too — an identifier-first two-step login
  // page (no password field yet, see findUsernameField) still benefits from having its email
  // filled in, even though the password step hasn't appeared.
  if (result.foundPasswordField || result.filledUsername) {
    browser.runtime.sendMessage({ type: "fillResult", ...result }).catch(() => {});
  }
  return Promise.resolve(result);
});

// Captured on the submit event's capture phase, which fires before the browser tears this
// page down for navigation — the password itself never leaves this event handler's scope
// except straight into runtime.sendMessage, which background.js holds in session storage
// (cleared on browser restart) until either the post-submit page confirms a save or nothing
// asks about it within a few navigations. See background.js for the rest of this flow: it
// decides create/update/no-op against the vault, then messages *the next page's* content
// script (a fresh instance — this one is gone once navigation completes) to show the banner.
document.addEventListener("submit", (event) => {
  const form = event.target;
  if (!(form instanceof HTMLFormElement)) return;
  const password = resolveRelevantPassword();
  if (!password) return;
  const usernameField = findUsernameField();
  browser.runtime.sendMessage({
    action: "capturePasswordSubmit",
    domain: location.hostname,
    username: usernameField ? usernameField.value : "",
    password,
  }).catch(() => {});
}, true);

// Login forms have exactly one password field, so `findPasswordField()` (used for filling) is
// fine as-is. Change-password forms vary: current + new + confirm, just new + confirm (signup),
// or current + new with NO confirm field at all — using the *first* password field there would
// capture the OLD password being replaced, not the new one.
//
// First choice: a field explicitly marked as the new one (autocomplete="new-password", or a
// name/id containing "new"/"confirm") — this identifies the right field directly and handles the
// no-confirm current+new shape that value-matching can never resolve, since current and new are
// different by definition. Falls back to requiring two *matching* values (new/confirm agreeing)
// only when no field carries such a marker. If multiple fields are marked "new" but their values
// don't agree, or marked fields disagree with the fallback pair-match, refuse rather than guess —
// silently saving the wrong one of two differing passwords is worse than not offering to save.
function resolveRelevantPassword() {
  const fields = Array.from(document.querySelectorAll(
    'input[type="password"]:not([disabled]):not([readonly])'
  )).filter(isReallyVisible).filter(el => el.value);
  if (fields.length === 0) return null;
  if (fields.length === 1) return fields[0].value;

  const isMarkedNew = (el) => {
    const autocomplete = (el.autocomplete || "").toLowerCase();
    if (autocomplete === "new-password") return true;
    const hints = `${el.name} ${el.id}`.toLowerCase();
    return /new|confirm|retype|repeat/.test(hints) && !/current|old/.test(hints);
  };
  const marked = fields.filter(isMarkedNew);
  if (marked.length > 0) {
    const markedValues = new Set(marked.map(el => el.value));
    // All marked fields agree (one new-password field, or new+confirm matching) — use it.
    if (markedValues.size === 1) return marked[0].value;
    return null;
  }

  const values = fields.map(el => el.value);
  const counts = {};
  for (const v of values) counts[v] = (counts[v] || 0) + 1;
  const repeated = Object.keys(counts).find(v => counts[v] >= 2);
  return repeated ?? null;
}

function showSaveBanner(kind, domain, username) {
  if (document.getElementById("__mypwdtool_save_banner")) return;

  const style = document.createElement("style");
  style.textContent = `
    @keyframes __mypwdtool_pop_in {
      from { transform: translate(-50%, -50%) scale(.94); opacity: 0; }
      to   { transform: translate(-50%, -50%) scale(1);   opacity: 1; }
    }
  `;

  const banner = document.createElement("div");
  banner.id = "__mypwdtool_save_banner";
  banner.style.cssText =
    "all:initial;position:fixed;top:50%;left:50%;z-index:2147483647;" +
    "background:#fff;color:#1c1c1e;border-radius:12px;" +
    "font:13px -apple-system,BlinkMacSystemFont,sans-serif;" +
    "box-shadow:0 16px 48px rgba(0,0,0,.3);" +
    "border:1px solid rgba(0,0,0,.08);" +
    "width:300px;overflow:hidden;" +
    "transform:translate(-50%,-50%);" +
    "animation:__mypwdtool_pop_in .2s ease-out;";

  const header = document.createElement("div");
  header.style.cssText =
    "display:flex;align-items:center;gap:8px;padding:10px 12px;" +
    "border-bottom:1px solid rgba(0,0,0,.08);";

  const icon = document.createElement("img");
  icon.src = browser.runtime.getURL("icon-32.png");
  icon.style.cssText = "width:18px;height:18px;flex:none;display:block;";

  const title = document.createElement("span");
  title.textContent = "My Pwd Tool";
  title.style.cssText = "color:#1c1c1e;font-weight:600;font-size:13px;";

  header.appendChild(icon);
  header.appendChild(title);

  const body = document.createElement("div");
  body.style.cssText = "padding:12px;display:flex;flex-direction:column;gap:10px;";

  const label = document.createElement("span");
  label.textContent = kind === "locked"
    ? "Unlock My Pwd Tool (toolbar icon) to save this password."
    : kind === "update"
    ? `This looks like a new password for ${username || domain}. Update the saved entry, or save as a new one?`
    : `Save password for ${username || domain}?`;
  label.style.cssText = "color:#1c1c1e;line-height:1.4;";

  const actions = document.createElement("div");
  actions.style.cssText = "display:flex;justify-content:flex-end;gap:8px;";

  function secondaryButton(text) {
    const btn = document.createElement("button");
    btn.textContent = text;
    btn.style.cssText =
      "background:transparent;color:#8e8e93;border:none;padding:6px 8px;" +
      "cursor:pointer;font-size:13px;white-space:nowrap;";
    return btn;
  }

  function primaryButton(text) {
    const btn = document.createElement("button");
    btn.textContent = text;
    btn.style.cssText =
      "background:#007aff;color:#fff;border:none;border-radius:6px;padding:6px 12px;" +
      "cursor:pointer;font-weight:600;font-size:13px;white-space:nowrap;";
    return btn;
  }

  function confirm(sendKind) {
    browser.runtime.sendMessage({ action: "confirmSavePassword", kind: sendKind }).catch(() => {});
    banner.remove();
  }

  function dismiss() {
    browser.runtime.sendMessage({ action: "dismissSavePassword" }).catch(() => {});
    banner.remove();
  }

  if (kind === "locked") {
    const okBtn = document.createElement("button");
    okBtn.textContent = "Got it";
    okBtn.style.cssText =
      "background:#f2f2f7;color:#1c1c1e;border:none;border-radius:6px;padding:6px 12px;" +
      "cursor:pointer;font-weight:600;font-size:13px;white-space:nowrap;";
    okBtn.addEventListener("click", () => banner.remove());
    actions.appendChild(okBtn);
  } else if (kind === "update") {
    const cancelBtn = secondaryButton("Cancel");
    cancelBtn.addEventListener("click", dismiss);

    const newBtn = secondaryButton("New");
    newBtn.addEventListener("click", () => confirm("create"));

    const updateBtn = primaryButton("Update");
    updateBtn.addEventListener("click", () => confirm("update"));

    actions.appendChild(cancelBtn);
    actions.appendChild(newBtn);
    actions.appendChild(updateBtn);
  } else {
    const saveBtn = primaryButton("Save");
    saveBtn.addEventListener("click", () => confirm(kind));

    const dismissBtn = secondaryButton("Not now");
    dismissBtn.addEventListener("click", dismiss);
    actions.appendChild(dismissBtn);
    actions.appendChild(saveBtn);
  }

  body.appendChild(label);
  body.appendChild(actions);
  banner.appendChild(style);
  banner.appendChild(header);
  banner.appendChild(body);
  document.documentElement.appendChild(banner);
  setTimeout(() => banner.remove(), 20000);
}

function fillForm(username, password) {
  const usernameField = findUsernameField();
  const passwordField = findPasswordField();

  let filledUsername = false;
  let filledPassword = false;

  if (usernameField && username) {
    setNativeValue(usernameField, username);
    filledUsername = true;
  }
  if (passwordField && password) {
    setNativeValue(passwordField, password);
    filledPassword = true;
  }
  return { filledUsername, filledPassword, foundPasswordField: !!passwordField };
}

function findPasswordField() {
  return document.querySelector('input[type="password"]:not([disabled]):not([readonly])');
}

// A field is "really" visible if it has on-screen layout box — catches the common
// CSS-hidden (display:none / visibility:hidden / 0-size) honeypot inputs some sites place
// between the real username and password fields specifically to trip up naive autofill
// (bots and password managers alike tend to just grab "the nearest preceding text input,"
// which is exactly what a honeypot is built to exploit). display:none elements report
// offsetParent === null; visibility:hidden ones don't, so both checks are needed.
function isReallyVisible(el) {
  if (el.offsetParent === null && getComputedStyle(el).position !== "fixed") return false;
  const style = getComputedStyle(el);
  if (style.visibility === "hidden" || style.display === "none") return false;
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}

const TEXT_LIKE_INPUT_TYPES = new Set(["email", "text", "tel"]);

function findUsernameField() {
  const pw = findPasswordField();

  // Filter by the DOM's normalized `.type` *property*, not a `[type="..."]` attribute
  // selector — a selector only matches the literal attribute string, so a site with an
  // invalid/typo'd type (observed live on FNAC: `type="mail"` instead of `"email"`) would be
  // silently excluded from every candidate list entirely, never even reaching the
  // autocomplete-based match below despite carrying `autocomplete="email"`. The `.type`
  // property is always one of the browser's normalized keywords — any unrecognized value
  // (like "mail") or a missing attribute both normalize to "text" — so this is robust to that
  // whole class of typo, not just this one site.
  const candidates = Array.from(document.querySelectorAll("input"))
    .filter(el => TEXT_LIKE_INPUT_TYPES.has(el.type))
    .filter(el => !el.disabled && !el.readOnly && isReallyVisible(el));

  // The HTML-standard signal (autocomplete="username"/"email") is more reliable than DOM
  // position guessing when present — prefer it outright.
  const byAutocomplete = candidates.find(el => {
    const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    return ac === "username" || ac === "email";
  });
  if (byAutocomplete) return byAutocomplete;

  if (pw) {
    // Otherwise fall back to the closest visible text-like input before the password field.
    const pwIndex = candidates.indexOf(pw);
    const before = pwIndex > 0 ? candidates.slice(0, pwIndex) : candidates;
    return before[before.length - 1] ?? null;
  }

  // No password field on the page at all — a common identifier-first two-step login flow
  // (Amazon, Google, and observed live on FNAC: an email-only step whose password field is
  // injected only after that email is submitted). Still worth filling the email so the user
  // doesn't have to type it by hand, but only trust a strongly-typed field (type="email") or
  // the sole visible candidate — without a password field nearby to anchor against, a page
  // that merely has *some* text input (e.g. a search box) isn't necessarily a login form.
  const emailTyped = candidates.find(el => el.type === "email");
  if (emailTyped) return emailTyped;
  return candidates.length === 1 ? candidates[0] : null;
}

// Dispatch native input events so React/Vue/Angular pick up the change.
function setNativeValue(el, value) {
  const nativeInputValueSetter = Object.getOwnPropertyDescriptor(
    Object.getPrototypeOf(el), "value"
  )?.set;
  if (nativeInputValueSetter) {
    nativeInputValueSetter.call(el, value);
  } else {
    el.value = value;
  }
  el.dispatchEvent(new Event("input",  { bubbles: true }));
  el.dispatchEvent(new Event("change", { bubbles: true }));
}
