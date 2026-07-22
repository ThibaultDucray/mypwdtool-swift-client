// Relays messages between popup/content and the native SafariWebExtensionHandler.

browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
  // Only native-bound requests have an "action"; the "fillResult" broadcast content.js sends
  // (see content.js/popup.js) is consumed entirely within the extension and isn't for the
  // native app, so skip forwarding it.
  if (!message?.action) return;
  browser.runtime.sendNativeMessage("application", message)
    .then(sendResponse)
    .catch(err => sendResponse({ error: String(err) }));
  return true; // keep channel open for async response
});
