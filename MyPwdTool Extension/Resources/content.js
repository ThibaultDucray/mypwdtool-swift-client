// Listens for fill commands from the popup and fills the active login form.

// Inline-suggestions dropdown (off by default, see options.html): shows matching entries right
// under the username/password field on focus, instead of requiring a click on the toolbar icon.
// Keep this key in sync with options.js's own read/write of it.
const INLINE_SUGGESTIONS_KEY = "inlineSuggestionsEnabled";
let inlineSuggestionsEnabled = false;
browser.storage.local.get(INLINE_SUGGESTIONS_KEY).then((stored) => {
  inlineSuggestionsEnabled = !!stored[INLINE_SUGGESTIONS_KEY];
});
browser.storage.onChanged.addListener((changes, area) => {
  if (area !== "local" || !(INLINE_SUGGESTIONS_KEY in changes)) return;
  inlineSuggestionsEnabled = !!changes[INLINE_SUGGESTIONS_KEY].newValue;
  if (!inlineSuggestionsEnabled) closeSuggestionDropdown();
});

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

// --- Inline suggestions dropdown ---------------------------------------------------------

let dropdownEl = null;
let dropdownField = null;
let dropdownMatches = [];
// Bumped on every focus so a slow getMatches response from a field the user already left
// can't clobber a dropdown meant for whatever's focused now.
let dropdownRequestToken = 0;

function closeSuggestionDropdown() {
  if (dropdownEl) dropdownEl.remove();
  dropdownEl = null;
  dropdownField = null;
  dropdownMatches = [];
}

function filterDropdownMatches(query) {
  const q = query.trim().toLowerCase();
  if (!q) return dropdownMatches;
  return dropdownMatches.filter(m =>
    (m.name || "").toLowerCase().includes(q) || (m.username || "").toLowerCase().includes(q)
  );
}

async function maybeShowSuggestions(field) {
  if (!inlineSuggestionsEnabled || !isReallyVisible(field)) return;
  dropdownField = field;
  const token = ++dropdownRequestToken;

  let response;
  try {
    response = await browser.runtime.sendMessage({ action: "getMatches", domain: location.hostname });
  } catch {
    return;
  }
  // Focus moved to a different field (or away) while this was in flight — stale, drop it.
  if (token !== dropdownRequestToken || dropdownField !== field) return;

  if (response?.error) return;
  if (response?.locked) {
    renderSuggestionDropdown(field, [], true);
    return;
  }
  dropdownMatches = response?.matches ?? [];
  renderSuggestionDropdown(field, filterDropdownMatches(field.value), false);
}

function renderSuggestionDropdown(field, matches, locked) {
  if (dropdownEl) dropdownEl.remove();

  const rect = field.getBoundingClientRect();
  const box = document.createElement("div");
  box.id = "__mypwdtool_suggest_dropdown";
  box.style.cssText =
    "all:initial;position:fixed;z-index:2147483647;" +
    `top:${rect.bottom + 4}px;left:${rect.left}px;width:${Math.max(rect.width, 220)}px;` +
    "max-height:260px;overflow-y:auto;" +
    "background:#fff;border:1px solid rgba(0,0,0,.08);border-radius:10px;" +
    "box-shadow:0 8px 24px rgba(0,0,0,.18);" +
    "font:13px -apple-system,BlinkMacSystemFont,sans-serif;color:#1c1c1e;";

  function textRow(text) {
    const row = document.createElement("div");
    row.style.cssText = "padding:10px 12px;color:#8e8e93;";
    row.textContent = text;
    return row;
  }

  if (locked) {
    box.appendChild(textRow("My Pwd Tool is locked — click the toolbar icon to unlock."));
  } else if (matches.length === 0) {
    box.appendChild(textRow("No saved entries for this site."));
  } else {
    for (const m of matches) {
      const row = document.createElement("div");
      row.style.cssText = "padding:9px 12px;cursor:pointer;display:flex;flex-direction:column;gap:2px;";
      row.addEventListener("mouseenter", () => { row.style.background = "#f2f2f7"; });
      row.addEventListener("mouseleave", () => { row.style.background = "transparent"; });

      const name = document.createElement("span");
      name.style.cssText = "font-weight:500;";
      name.textContent = m.name || "";
      row.appendChild(name);

      if (m.username) {
        const user = document.createElement("span");
        user.style.cssText = "color:#8e8e93;font-size:11px;";
        user.textContent = m.username;
        row.appendChild(user);
      }

      // mousedown (not click), with preventDefault, so this fires and keeps the field focused
      // before any blur/focusout handler would otherwise tear the dropdown down first.
      row.addEventListener("mousedown", (event) => {
        event.preventDefault();
        fillFromSuggestion(m.id);
      });

      box.appendChild(row);
    }
  }

  document.documentElement.appendChild(box);
  dropdownEl = box;
}

async function fillFromSuggestion(id) {
  let cred;
  try {
    cred = await browser.runtime.sendMessage({ action: "getCredential", id });
  } catch {
    closeSuggestionDropdown();
    return;
  }
  if (!cred?.error) fillForm(cred.username ?? "", cred.password ?? "");
  closeSuggestionDropdown();
}

document.addEventListener("focusin", (event) => {
  if (!inlineSuggestionsEnabled) return;
  const target = event.target;
  if (!(target instanceof HTMLInputElement)) return;
  if (target !== findUsernameField() && target !== findPasswordField()) return;
  maybeShowSuggestions(target);
});

document.addEventListener("input", (event) => {
  if (!dropdownField || event.target !== dropdownField) return;
  renderSuggestionDropdown(dropdownField, filterDropdownMatches(dropdownField.value), false);
});

document.addEventListener("focusout", (event) => {
  if (event.target !== dropdownField) return;
  // A dropdown-row mousedown calls preventDefault(), which keeps the field focused — so if
  // focus is genuinely leaving the field (activeElement no longer matches), it's safe to close.
  setTimeout(() => {
    if (document.activeElement !== dropdownField) closeSuggestionDropdown();
  }, 0);
});

document.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && dropdownEl) closeSuggestionDropdown();
});

// A scroll/resize invalidates the dropdown's fixed position relative to the field — simplest
// correct behavior is to close it rather than track repositioning on every scroll event.
window.addEventListener("scroll", () => { if (dropdownEl) closeSuggestionDropdown(); }, true);
window.addEventListener("resize", () => { if (dropdownEl) closeSuggestionDropdown(); });
