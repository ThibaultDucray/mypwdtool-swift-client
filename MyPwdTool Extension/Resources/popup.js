"use strict";

const views = {
  loading:    document.getElementById("view-loading"),
  nativeError: document.getElementById("view-native-error"),
  locked:     document.getElementById("view-locked"),
  matches:    document.getElementById("view-matches"),
};

// A native-messaging connect/send failure (background.js's sendNativeMessage().catch()) comes
// back as {error: "..."} — previously unchecked here, so it silently fell through to
// `matches: []`/`renderMatches`, rendering as "No entries for this site." indistinguishable from
// a genuinely empty vault. That misled troubleshooting straight past the real cause (host not
// registered, app not running, wrong extension ID in the manifest's allowed_origins, ...) —
// found live 2026-09-04 testing both Chrome and Edge. Every native-bound call below now checks
// this first.
function showNativeError(detail) {
  show("nativeError");
  document.getElementById("native-error-detail").textContent = detail ?? "";
}

function show(name) {
  Object.values(views).forEach(v => v.classList.add("hidden"));
  views[name].classList.remove("hidden");
}

async function currentDomain() {
  const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
  try { return new URL(tab.url).hostname; } catch { return ""; }
}

async function sendToNative(message) {
  return browser.runtime.sendMessage(message);
}

function showVaultName(name) {
  const el = document.getElementById("vault-name");
  if (name) {
    el.textContent = name;
    el.classList.remove("hidden");
  } else {
    el.classList.add("hidden");
  }
}

async function init() {
  show("loading");
  const domain = await currentDomain();
  const response = await sendToNative({ action: "getMatches", domain });
  if (response?.error) { showNativeError(response.error); return; }
  showVaultName(response?.vaultName);

  if (response?.locked) {
    show("locked");
    return;
  }
  renderMatches(response?.matches ?? [], domain);
}

function renderMatches(matches, domain) {
  show("matches");
  const list = document.getElementById("match-list");
  const empty = document.getElementById("no-matches");
  list.innerHTML = "";

  if (matches.length === 0) {
    empty.classList.remove("hidden");
    return;
  }

  for (const m of matches) {
    const li = document.createElement("li");
    const btn = document.createElement("button");
    btn.className = "entry-btn";
    btn.innerHTML = `
      <span class="entry-name">${esc(m.name)}</span>
      ${m.username ? `<span class="entry-user">${esc(m.username)}</span>` : ""}
    `;
    btn.addEventListener("click", () => fillEntry(m.id, domain));
    li.appendChild(btn);
    list.appendChild(li);
  }
}

function sleep(ms) {
  return new Promise(resolve => setTimeout(resolve, ms));
}

// Waits for a "fillResult" broadcast from whichever frame's content script actually filled a
// field, with a timeout in case no frame ever reports success (genuinely no form on the page).
function waitForFillResult(timeoutMs) {
  return new Promise(resolve => {
    const timer = setTimeout(() => {
      browser.runtime.onMessage.removeListener(listener);
      resolve(undefined);
    }, timeoutMs);
    function listener(msg) {
      if (msg?.type === "fillResult" && (msg.foundPasswordField || msg.filledUsername)) {
        clearTimeout(timer);
        browser.runtime.onMessage.removeListener(listener);
        resolve(msg);
      }
    }
    browser.runtime.onMessage.addListener(listener);
  });
}

async function fillEntry(id, domain) {
  const cred = await sendToNative({ action: "getCredential", id });
  if (cred?.error) { showNativeError(cred.error); return; }

  const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
  const message = {
    action:   "fill",
    username: cred.username ?? "",
    password: cred.password ?? "",
  };

  // Broadcast to every frame (all_frames:true in the manifest) rather than targeting one —
  // on pages with cross-origin embeds (e.g. a Cloudflare Turnstile widget) Safari's per-frame
  // {frameId} targeting isn't reliably honored, and tabs.sendMessage only ever surfaces one
  // frame's direct reply anyway. Each content script instead reports success out-of-band (see
  // content.js), and we just wait to hear from whichever one actually owned the form.
  //
  // Right after Safari (re)starts, the popup can open and the user can click fill before the
  // page's content script has finished registering its listener — observed as an intermittent
  // "couldn't find a login form" on the first attempt after a restart, gone after a page
  // reload. A few short retries absorb that race without masking a genuine no-form page (which
  // will still fail after all of them).
  let result;
  for (let attempt = 0; !result && attempt < 3; attempt++) {
    if (attempt > 0) await sleep(200);
    const resultPromise = waitForFillResult(1200);
    browser.tabs.sendMessage(tab.id, message).catch(() => {});
    result = await resultPromise;
  }

  if (!result?.foundPasswordField && !result?.filledUsername) {
    document.getElementById("fill-error")?.classList.remove("hidden");
    return;
  }
  window.close();
}

// Unlock form
document.getElementById("unlock-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const password = document.getElementById("password-input").value;
  const domain   = await currentDomain();
  const response = await sendToNative({ action: "unlock", password, domain });
  if (response?.error && response.error !== "wrong_password") { showNativeError(response.error); return; }
  showVaultName(response?.vaultName);

  if (response?.error === "wrong_password") {
    document.getElementById("unlock-error").classList.remove("hidden");
    return;
  }
  renderMatches(response?.matches ?? [], domain);
});

function esc(str) {
  return String(str)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

document.getElementById("open-settings")?.addEventListener("click", () => {
  browser.runtime.openOptionsPage();
});

init().catch(console.error);
