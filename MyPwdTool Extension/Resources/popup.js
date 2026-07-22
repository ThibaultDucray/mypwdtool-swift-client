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

async function fillEntry(id, domain) {
  const cred = await sendToNative({ action: "getCredential", id });
  if (cred?.error) return;

  const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
  const message = {
    action:   "fill",
    username: cred.username ?? "",
    password: cred.password ?? "",
  };

  // The login form may live in an iframe (some sites embed auth widgets), and a plain
  // tabs.sendMessage(tabId, message) with all_frames content scripts broadcasts to every
  // frame — whichever frame's listener happens to win the race clobbers the others' results,
  // which could easily be an ad/tracking iframe with no form at all. Target each frame
  // individually instead and use the first one that actually found a password field.
  let frameIds = [0];
  try {
    const frames = await browser.webNavigation.getAllFrames({ tabId: tab.id });
    if (frames?.length) frameIds = frames.map(f => f.frameId);
  } catch (err) {
    console.error("getAllFrames failed, falling back to top frame:", err);
  }

  let result;
  for (const frameId of frameIds) {
    try {
      const r = await browser.tabs.sendMessage(tab.id, message, { frameId });
      if (r?.foundPasswordField) { result = r; break; }
    } catch (err) {
      // Frame has no content script (e.g. cross-origin restricted) — try the next one.
    }
  }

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
