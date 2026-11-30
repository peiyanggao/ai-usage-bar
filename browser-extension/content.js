if (isGeminiUsagePage(location.href)) {
    const deadline = Date.now() + 15_000;

    async function syncUsage() {
        if (!isGeminiUsagePage(location.href)) return;
        const main = document.querySelector("main, [role=main]");
        const quota = main && readGeminiQuota(main.innerText);
        if ((!quota?.fiveHour || !quota?.weekly) && Date.now() < deadline) {
            setTimeout(syncUsage, 500);
            return;
        }
        if (!quota) return;

        try {
            await chrome.runtime.sendMessage({ quota });
        } catch {
            // Chrome can invalidate the content script when the extension is reloaded.
        }
        setTimeout(() => {
            if (isGeminiUsagePage(location.href)) location.reload();
        }, 180_000);
    }

    syncUsage();
}
