// Listens for fill commands from the popup and fills the active login form.

browser.runtime.onMessage.addListener((message) => {
  if (message.action !== "fill") return;
  const result = fillForm(message.username, message.password);
  // Runs in every frame (all_frames:true), so with a page like a Cloudflare Turnstile login
  // that embeds a cross-origin iframe, several frames' listeners all respond to the same
  // broadcast — Safari's tabs.sendMessage only surfaces one of those responses back to the
  // caller, and per-frame {frameId} targeting isn't reliably honored either. Report success
  // out-of-band instead so the popup can hear from whichever frame actually owns the form,
  // regardless of which frame's direct reply Safari happens to deliver.
  if (result.foundPasswordField) {
    browser.runtime.sendMessage({ type: "fillResult", ...result }).catch(() => {});
  }
  return Promise.resolve(result);
});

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

function findUsernameField() {
  const pw = findPasswordField();
  if (!pw) return null;

  const candidates = Array.from(document.querySelectorAll(
    'input[type="email"], input[type="text"], input[type="tel"], input:not([type])'
  )).filter(el => !el.disabled && !el.readOnly && isReallyVisible(el));

  // The HTML-standard signal (autocomplete="username"/"email") is more reliable than DOM
  // position guessing when present — prefer it outright.
  const byAutocomplete = candidates.find(el => {
    const ac = (el.getAttribute("autocomplete") || "").toLowerCase();
    return ac === "username" || ac === "email";
  });
  if (byAutocomplete) return byAutocomplete;

  // Otherwise fall back to the closest visible text-like input before the password field.
  const pwIndex = candidates.indexOf(pw);
  const before = pwIndex > 0 ? candidates.slice(0, pwIndex) : candidates;
  return before[before.length - 1] ?? null;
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
