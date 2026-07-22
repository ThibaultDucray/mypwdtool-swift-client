"use strict";

const views = {
  loading: document.getElementById("view-loading"),
  locked:  document.getElementById("view-locked"),
  matches: document.getElementById("view-matches"),
};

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

// Waits for a "fillResult" broadcast from whichever frame's content script actually filled a
// field, with a timeout in case no frame ever reports success (genuinely no form on the page).
function waitForFillResult(timeoutMs) {
  return new Promise(resolve => {
    const timer = setTimeout(() => {
      browser.runtime.onMessage.removeListener(listener);
      resolve(undefined);
    }, timeoutMs);
    function listener(msg) {
      if (msg?.type === "fillResult" && msg.foundPasswordField) {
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
  if (cred?.error) return;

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
  const resultPromise = waitForFillResult(1500);
  browser.tabs.sendMessage(tab.id, message).catch(() => {});
  const result = await resultPromise;

  if (!result?.foundPasswordField) {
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

init().catch(console.error);
