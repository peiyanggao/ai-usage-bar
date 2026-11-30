const geminiUsageURL = "https://gemini.google.com/usage";

function isGeminiUsagePage(value) {
    try {
        const url = new URL(value);
        return url.origin === "https://gemini.google.com"
            && /^\/(?:u\/\d+\/)?usage\/?$/.test(url.pathname);
    } catch {
        return false;
    }
}

function readGeminiQuota(text) {
    const headings = new Map([
        ["current usage", "fiveHour"], ["weekly limit", "weekly"],
        ["当前用量", "fiveHour"], ["每周限额", "weekly"], ["每周额度", "weekly"],
        ["目前用量", "fiveHour"], ["目前使用量", "fiveHour"],
        ["每週用量上限", "weekly"], ["每週上限", "weekly"], ["每週限額", "weekly"]
    ]);
    const lines = text.normalize("NFKC").split("\n").map(line => line.trim()).filter(Boolean);
    const quota = {};

    for (let index = 0; index < lines.length; index++) {
        const kind = headings.get(lines[index].toLowerCase());
        if (!kind) continue;

        const details = [];
        for (const line of lines.slice(index + 1, index + 5)) {
            if (headings.has(line.toLowerCase())) break;
            details.push(line);
        }
        const percent = details
            .map(line => /^(?:已使用\s*|已用\s*)?(\d{1,3}(?:[.,]\d+)?)\s*%(?:\s+used|\s*已使用)?$/i.exec(line))
            .find(Boolean);
        if (!percent) continue;
        const usedPercent = Number(percent[1].replace(",", "."));
        if (usedPercent > 100 || (quota[kind] && usedPercent <= quota[kind].usedPercent)) continue;

        const resetLabel = details
            .map(line => /^(?:resets?\b\s*:?\s*(?:(?:at|on)\s+)?|(?:重置|重設)(?:时间|時間)?\s*[:：]?\s*)(.*)$/i.exec(line)?.[1]
                ?? /^(.*?)\s*(?:重置|重設)$/.exec(line)?.[1])
            .find(label => label && label.length <= 96 && /\d/.test(label));
        quota[kind] = { usedPercent, ...(resetLabel ? { resetLabel: resetLabel.trim() } : {}) };
    }
    return quota.fiveHour || quota.weekly ? quota : null;
}
