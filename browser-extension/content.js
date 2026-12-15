(() => {
    const sourceURL = location.href;
    const provider = usageProvider(sourceURL);
    if (!provider) return;
    const deadline = Date.now() + 15_000;

    async function syncUsage() {
        if (location.href !== sourceURL || !chrome.runtime?.id) return;
        const main = document.querySelector("main, [role=main]") ?? document.body;
        const quota = main && readQuota(main.innerText, provider);
        if ((!quota?.fiveHour || !quota?.weekly) && Date.now() < deadline) {
            setTimeout(syncUsage, 500);
            return;
        }

        try {
            await chrome.runtime.sendMessage({ quota });
        } catch {
            // An extension update can invalidate an already open tab.
        }
        // Retry slow or temporarily unavailable usage pages too. Never reload a chat.
        setTimeout(() => {
            if (location.href === sourceURL && chrome.runtime?.id) location.reload();
        }, 180_000);
    }

    syncUsage();
})();
