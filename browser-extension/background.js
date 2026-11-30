importScripts("quota.js");

const host = "com.local.aiusagebar.gemini";

chrome.action.onClicked.addListener(() => chrome.tabs.create({ url: geminiUsageURL }));

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender.frameId !== 0 || !isGeminiUsagePage(sender.url) || !message?.quota) return;

    chrome.runtime.sendNativeMessage(host, message.quota, response => {
        const synced = !chrome.runtime.lastError && response?.ok === true;
        chrome.action.setBadgeText({ text: synced ? "OK" : "!" });
        chrome.action.setBadgeBackgroundColor({ color: synced ? "#16764c" : "#9b3b17" });
        chrome.action.setTitle({
            title: synced ? "Gemini synced to AI Usage Bar" : "Gemini sync failed — reconnect Chrome in AI Usage Bar"
        });
        sendResponse({ synced });
    });
    return true;
});
