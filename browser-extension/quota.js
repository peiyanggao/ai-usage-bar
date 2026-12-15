const usagePages = {
    gemini: "https://gemini.google.com/usage",
    claude: "https://claude.ai/settings/usage",
    codex: "https://chatgpt.com/codex/settings/usage"
};

function usageProvider(value) {
    try {
        const url = new URL(value);
        const path = url.pathname.replace(/\/$/, "");
        if (url.origin === "https://gemini.google.com" && /^\/(?:u\/\d+\/)?usage$/.test(path)) {
            return "gemini";
        }
        for (const provider of ["claude", "codex"]) {
            if (url.origin + path === usagePages[provider]) return provider;
        }
    } catch {
        // Ignore messages without a normal page URL.
    }
    return null;
}

const periods = [
    ["fiveHour", /^(?:current (?:usage|session)|(?:5|five)[ -]?h(?:ours?)?(?: (?:usage|rate))?(?: limit)?|当前(?:用量|使用量|会话|会话用量)|目前(?:用量|使用量|工作階段)|5\s*(?:小时|小時)\s*(?:用量|使用|使用量)?(?:限额|限額|上限|额度|額度|限制)?)$/i],
    ["daily", /^(?:daily(?: usage)? limit|每日(?:用量|使用量)?(?:限额|限額|上限|额度|額度))$/i],
    ["weekly", /^(?:weekly(?: usage| rate)? limit|(?:每周|每週|本周|本週|周|週)(?:用量|使用|使用量)?(?:限额|额度|上限|限額|額度|限制))$/i],
    ["monthly", /^(?:monthly(?: usage)? limit|每月(?:用量|使用量)?(?:限额|上限|额度|限額|額度))$/i]
];

function periodFor(line, provider) {
    if (provider === "claude") {
        if (/^(?:all models|所有模型|全部模型)$/i.test(line)) return "weekly";
        const model = /^(?:weekly\s+)?(opus|sonnet|fable)(?:\s+only|\s+models?|\s+weekly(?: limit)?|\s*專用|\s*专用)?$/i.exec(line);
        if (model) return model[1].toLowerCase();
    }
    return periods.find(([, pattern]) => pattern.test(line))?.[0];
}

function usedPercentage(line, provider) {
    const value = /^(?:(used|remaining|available|已使用|已用|已使用了|剩余|剩餘|还剩|可用)\s*:?\s*)?(\d{1,3}(?:[.,]\d+)?)\s*%\s*(used|left|remaining|available|已使用|已用|剩余|剩餘|可用)?$/i.exec(line);
    if (!value) return null;
    const percent = Number(value[2].replace(",", "."));
    if (percent > 100) return null;
    if (value[1] && value[3]) return null;
    const label = value[1] || value[3];
    // Bare percentages on a Codex page are ambiguous across dashboard versions.
    if (!label && provider === "codex") return null;
    const remaining = /^(?:left|remaining|available|剩余|剩餘|还剩|可用)$/i.test(label);
    return remaining ? 100 - percent : percent;
}

function resetText(line) {
    const label = /^(?:resets?\b\s*:?\s*(?:(?:at|on)\s+)?|(?:重置|重設|重设)(?:时间|時間)?\s*:?\s*)(.*)$/i.exec(line)?.[1]
        ?? /^(.*?)\s*(?:重置|重設|重设)$/.exec(line)?.[1];
    if (label && label.length <= 96 && /\d/.test(label) && !/[%@/]{2}|https?:/i.test(label)) {
        return label.trim();
    }
    return null;
}

function readQuota(text, provider) {
    // A dashboard can place the number, unit and label in separate block elements.
    const lines = text.normalize("NFKC").replace(/(\d)\s*\n\s*%/g, "$1%")
        .split(/\r?\n/).map(line => line.trim().replace(/\s+/g, " ")).filter(Boolean);
    const quota = {};
    let period;
    let details = [];
    function finishWindow() {
        if (!period) return;
        let usedPercent = null;
        for (let i = 0; i < details.length; i++) {
            const line = details[i];
            // Check adjacent labels first so "20%\nremaining" never becomes 20% used.
            usedPercent = usedPercentage(line + " " + (details[i + 1] ?? ""), provider)
                ?? usedPercentage(line, provider);
            if (usedPercent !== null) break;
        }
        if (usedPercent == null || (quota[period] && usedPercent <= quota[period].usedPercent)) return;
        const resetLabel = details.map(resetText).find(Boolean);
        quota[period] = resetLabel ? { usedPercent, resetLabel } : { usedPercent };
    }

    for (const line of lines) {
        let heading = periodFor(line.replace(/:$/, ""), provider);
        let inlineValue;
        if (!heading && line.includes("%")) {
            // Some cards put both the heading and the value on a single line.
            for (const sep of line.matchAll(/\s*:\s*|\s+/g)) {
                const title = line.slice(0, sep.index);
                const value = line.slice(sep.index + sep[0].length);
                if (!periodFor(title, provider) || usedPercentage(value, provider) === null) continue;
                heading = periodFor(title, provider);
                inlineValue = value;
                break;
            }
        }
        if (heading || /^(?:weekly limits|extra usage|usage credits|credits|code review|追加用量|额外用量|額外用量|积分|代码审查)$/i.test(line)) {
            finishWindow();
            period = heading;
            details = inlineValue ? [inlineValue] : [];
        } else if (period && details.length < 5) {
            details.push(line);
        }
    }
    finishWindow();
    return Object.keys(quota).length ? quota : null;
}
