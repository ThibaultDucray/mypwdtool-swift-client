"use strict";

// Keep this key in sync with content.js's own read of it.
const INLINE_SUGGESTIONS_KEY = "inlineSuggestionsEnabled";

const toggle = document.getElementById("inline-suggestions-toggle");

browser.storage.local.get(INLINE_SUGGESTIONS_KEY).then((stored) => {
  toggle.checked = !!stored[INLINE_SUGGESTIONS_KEY];
});

toggle.addEventListener("change", () => {
  browser.storage.local.set({ [INLINE_SUGGESTIONS_KEY]: toggle.checked });
});
