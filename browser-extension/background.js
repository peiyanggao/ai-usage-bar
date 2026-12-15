importScripts("quota.js");

// Retain the native host registered by AI Usage Bar 0.2.
const host = "com.local.aiusagebar.gemini";

function showStatus(tabId, text, title) {
    chrome.action.setBadgeText({ tabId, text });
    chrome.action.setBadgeBackgroundColor({ tabId, color: text === "OK" ? "#16764c" : "#9b3b17" });
    chrome.action.setTitle({ tabId, title });
}

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    const provider = usageProvider(sender.url);
    if (!provider || !sender.tab || sender.frameId !== 0) return;
    const tabId = sender.tab.id;
    if (!message?.quota) {
        showStatus(tabId, "?", "Check sign-in and the Usage page");
        sendResponse({ synced: false });
        return;
    }

    chrome.runtime.sendNativeMessage(host, { ...message.quota, provider }, response => {
        const synced = !chrome.runtime.lastError && response?.ok === true;
        showStatus(tabId, synced ? "OK" : "!", synced
            ? "Synced to AI Usage Bar" : "Sync failed — reconnect Chrome in AI Usage Bar");
        sendResponse({ synced });
    });
    return true;
});
