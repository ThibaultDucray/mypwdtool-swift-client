// Listens for fill commands from the popup and fills the active login form.

browser.runtime.onMessage.addListener((message) => {
  if (message.action !== "fill") return;
  fillForm(message.username, message.password);
});

function fillForm(username, password) {
  const usernameField = findUsernameField();
  const passwordField = findPasswordField();

  if (usernameField && username) {
    setNativeValue(usernameField, username);
  }
  if (passwordField && password) {
    setNativeValue(passwordField, password);
  }
}

function findPasswordField() {
  return document.querySelector('input[type="password"]:not([disabled]):not([readonly])');
}

function findUsernameField() {
  const pw = findPasswordField();
  if (!pw) return null;

  // Walk backwards from the password field to find the closest email/text input.
  const inputs = Array.from(document.querySelectorAll(
    'input[type="email"], input[type="text"], input[type="tel"], input:not([type])'
  )).filter(el => !el.disabled && !el.readOnly);

  // Prefer inputs that appear before the password field in DOM order.
  const pwIndex = inputs.indexOf(pw);
  const candidates = pwIndex > 0 ? inputs.slice(0, pwIndex) : inputs;
  return candidates[candidates.length - 1] ?? null;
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
