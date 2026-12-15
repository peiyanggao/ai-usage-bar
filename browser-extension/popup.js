async function openUsage(provider) {
    const url = usagePages[provider];
    if (provider !== "gemini") {
        const allowed = await chrome.permissions.request({ origins: [new URL(url).origin + "/*"] });
        if (!allowed) return;
        const script = {
            id: "usage-" + provider,
            matches: [url + "*"],
            js: ["quota.js", "content.js"],
            persistAcrossSessions: true
        };
        const registered = await chrome.scripting.getRegisteredContentScripts({ ids: [script.id] });
        if (registered.length) {
            await chrome.scripting.updateContentScripts([script]);
        } else {
            await chrome.scripting.registerContentScripts([script]);
        }
    }
    await chrome.tabs.create({ url });
}

for (const button of document.querySelectorAll("button")) {
    button.addEventListener("click", async () => {
        try {
            await openUsage(button.dataset.provider);
        } catch {
            document.getElementById("status").textContent = "Check Chrome site permissions and try again.";
        }
    });
}
