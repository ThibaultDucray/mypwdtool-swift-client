// Relays messages between popup/content and the native SafariWebExtensionHandler, and drives
// the password-capture flow: content.js captures a submitted login/signup form's fields (see
// its own comment for why that has to happen on the submit event itself), we hold them in
// session storage keyed by tab until the submit is "settled" — either a real navigation lands
// (browser.webNavigation.onCompleted) or, since many account-settings pages handle a submit via
// AJAX/fetch and never navigate at all, a short timeout elapses with nothing else having
// consumed it — then ask the native app whether it's a genuinely new/changed password, and if so
// show the save/update banner in that tab. The user's explicit click is what actually triggers
// the native "savePassword" write — nothing is saved without that.

const CAPTURE_KEY_PREFIX = "pendingCapture_";
const SETTLE_TIMEOUT_MS = 2000;

// Toolbar-icon lock indicator: swaps in an icon variant with a small gray dot baked into the
// corner when the vault is locked, back to the plain icon when unlocked. Tried the
// action.setBadgeText/setBadgeBackgroundColor API first — Safari doesn't render it the way
// Chrome does (came out as a large red circle regardless of the requested color/glyph) — so
// this swaps the actual icon image instead, which gives full control over how it looks.
// Kept current two ways — cheaply, off of responses this background script is relaying anyway
// (getMatches/unlock already say whether the vault is locked), plus a periodic explicit check
// via the alarms API (not setInterval — MV3 service workers can be suspended and setInterval
// wouldn't survive that) to catch the app's own auto-lock timer expiring while nothing here
// happens to trigger a native round-trip.
const ICON_SIZES = [16, 32, 48, 128];
let lockIconState = null; // avoid redundant setIcon calls

function updateLockBadge(locked) {
  if (lockIconState === locked) return;
  lockIconState = locked;
  const suffix = locked ? "-locked" : "";
  const path = {};
  for (const size of ICON_SIZES) path[size] = `icon-${size}${suffix}.png`;
  browser.action.setIcon({ path });
}

async function refreshLockBadge() {
  let status;
  try {
    status = await browser.runtime.sendNativeMessage("application", { action: "getLockState" });
  } catch {
    return;
  }
  if (typeof status?.locked === "boolean") updateLockBadge(status.locked);
}

browser.alarms.create("refreshLockBadge", { periodInMinutes: 0.5 });
browser.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === "refreshLockBadge") refreshLockBadge();
});
refreshLockBadge();

browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message?.action === "capturePasswordSubmit") {
    const tabId = sender.tab?.id;
    if (tabId != null) {
      const capture = {
        domain: message.domain,
        username: message.username,
        password: message.password,
      };
      browser.storage.session.set({ [CAPTURE_KEY_PREFIX + tabId]: capture }).then(() => {
        setTimeout(() => processIfStillPending(tabId, capture, message.domain), SETTLE_TIMEOUT_MS);
      });
    }
    return;
  }

  if (message?.action === "confirmSavePassword") {
    const tabId = sender.tab?.id;
    confirmSave(tabId, message.kind).then(sendResponse);
    return true;
  }

  if (message?.action === "dismissSavePassword") {
    const tabId = sender.tab?.id;
    if (tabId != null) browser.storage.session.remove(CAPTURE_KEY_PREFIX + tabId);
    return;
  }

  // Everything else with an "action" is native-bound (getMatches/unlock/getCredential/...);
  // the "fillResult" broadcast content.js/popup.js exchange among themselves has no "action"
  // and isn't for the native app, so it falls through here untouched.
  if (!message?.action) return;
  browser.runtime.sendNativeMessage("application", message)
    .then(response => {
      // getMatches/unlock report {locked: true} when locked and {matches: [...]} when not —
      // free lock-state signal, no need to wait for the next alarm-driven refresh.
      if (response?.locked === true) updateLockBadge(true);
      else if (response?.matches) updateLockBadge(false);
      sendResponse(response);
    })
    .catch(err => sendResponse({ error: String(err) }));
  return true; // keep channel open for async response
});

// Most login/signup submits redirect same-site (e.g. to a dashboard), which is also the
// cheapest signal that the submit plausibly succeeded rather than failing validation and
// staying put.
browser.webNavigation.onCompleted.addListener(async (details) => {
  if (details.frameId !== 0) return; // top frame only — a sub-frame nav isn't "the page changed"
  const key = CAPTURE_KEY_PREFIX + details.tabId;
  const stored = await browser.storage.session.get(key);
  const capture = stored[key];
  if (!capture) return;

  let newDomain;
  try { newDomain = new URL(details.url).hostname; } catch { return; }
  if (!isSameSite(newDomain, capture.domain)) {
    await browser.storage.session.remove(key);
    return;
  }

  await settle(details.tabId, capture, key);
});

// Fallback for forms that never trigger a real navigation at all (AJAX/fetch-based
// account-settings pages are common for "change password" specifically). If nothing has
// consumed the capture within SETTLE_TIMEOUT_MS of the submit — i.e. onCompleted above hasn't
// already handled it — settle it right where it is. Guarded by `capture` still matching what's
// stored, so a newer submit in the same tab (or onCompleted already having processed/cleared
// this one) doesn't get double-handled.
async function processIfStillPending(tabId, capture, expectedDomain) {
  const key = CAPTURE_KEY_PREFIX + tabId;
  const stored = await browser.storage.session.get(key);
  const current = stored[key];
  if (!current || current.domain !== expectedDomain || current.password !== capture.password) return;
  await settle(tabId, current, key);
}

async function settle(tabId, capture, key) {
  let decision;
  try {
    decision = await browser.runtime.sendNativeMessage("application", {
      action: "checkSaveCandidate",
      domain: capture.domain,
      username: capture.username,
      password: capture.password,
    });
  } catch {
    await browser.storage.session.remove(key);
    return;
  }

  if (decision?.kind === "create" || decision?.kind === "update") {
    // Keep the capture around — confirmSave() below needs the password (and, for an update,
    // the entryId) again once the user actually clicks a button, since the banner itself only
    // carries kind/domain/username.
    await browser.storage.session.set({
      [key]: { ...capture, entryId: decision.entryId },
    });
    browser.tabs.sendMessage(tabId, {
      action: "showSaveBanner",
      kind: decision.kind,
      domain: capture.domain,
      username: capture.username,
    }).catch(() => {});
  } else if (decision?.kind === "locked") {
    // Still worth surfacing — silently doing nothing when locked looks like the extension
    // just didn't notice. There's no Save action here (a content script can't unlock the
    // vault or open the toolbar popup for the user), so nothing to retry with later.
    await browser.storage.session.remove(key);
    browser.tabs.sendMessage(tabId, {
      action: "showSaveBanner",
      kind: "locked",
      domain: capture.domain,
      username: capture.username,
    }).catch(() => {});
  } else {
    await browser.storage.session.remove(key);
  }
}

// `kind` here is what the user actually clicked, which can override what checkSaveCandidate
// decided — the banner offers "New" even when the decision was "update", in case the user
// genuinely wants a second entry rather than overwriting the existing one.
async function confirmSave(tabId, kind) {
  if (tabId == null) return { error: "no_tab" };
  const key = CAPTURE_KEY_PREFIX + tabId;
  const stored = await browser.storage.session.get(key);
  const capture = stored[key];
  await browser.storage.session.remove(key);
  if (!capture) return { error: "expired" };
  return browser.runtime.sendNativeMessage("application", {
    action: "savePassword",
    domain: capture.domain,
    username: capture.username,
    password: capture.password,
    kind,
    entryId: kind === "update" ? capture.entryId : undefined,
  });
}

function isSameSite(a, b) {
  const norm = (s) => s.toLowerCase().replace(/^www\./, "");
  a = norm(a); b = norm(b);
  return a === b || a.endsWith("." + b) || b.endsWith("." + a);
}
