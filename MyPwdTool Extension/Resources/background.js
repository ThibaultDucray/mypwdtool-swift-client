// Relays messages between popup/content and the native SafariWebExtensionHandler.

browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
  browser.runtime.sendNativeMessage("application", message)
    .then(sendResponse)
    .catch(err => sendResponse({ error: String(err) }));
  return true; // keep channel open for async response
});
