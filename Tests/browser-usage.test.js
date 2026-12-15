const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("node:test");
const vm = require("node:vm");

const script = file => readFileSync(join(__dirname, "../browser-extension", file), "utf8");
const context = vm.createContext({ URL });
vm.runInContext(script("quota.js"), context);

function read(text, provider) {
    return structuredClone(context.readQuota(text, provider));
}

test("Gemini handles Chinese and English labels, including remaining percentages", () => {
    const zh = read("当前用量\n已使用 ０％\n重置时间：14:04\n每周限额\n重置时间：12月14日 19:20\n已使用 72.5%", "gemini");
    assert.deepEqual(zh, {
        fiveHour: { usedPercent: 0, resetLabel: "14:04" },
        weekly: { usedPercent: 72.5, resetLabel: "12月14日 19:20" }
    });
    assert.deepEqual(read("Current usage\n20% left\nWeekly limit\n90% used", "gemini"), {
        fiveHour: { usedPercent: 80 }, weekly: { usedPercent: 90 }
    });
    assert.deepEqual(read("每週上限\n剩餘 18%\n明天 13:15 重設", "gemini"),
        { weekly: { usedPercent: 82, resetLabel: "明天 13:15" } });
});

test("Claude model limits stay separate and Codex can return only a weekly allowance", () => {
    const sample = "Current session\n1% used\nWeekly limits\nAll models\n13% used\nSonnet only\n100% used";
    assert.deepEqual(read(sample, "claude"), {
        fiveHour: { usedPercent: 1 }, weekly: { usedPercent: 13 }, sonnet: { usedPercent: 100 }
    });
    assert.deepEqual(read("Weekly usage limit\n42% remaining\nCode review\n12% left", "codex"),
        { weekly: { usedPercent: 58 } });
    assert.equal(read("Weekly limit\n85%", "codex"), null);
    assert.equal(read("Current usage\n102% used", "gemini"), null);
});

test("split and inline cards preserve the direction of usage", () => {
    assert.deepEqual(read("5h limit\n94\n%\nremaining\nWeekly usage limit: 81% left", "codex"),
        { fiveHour: { usedPercent: 6 }, weekly: { usedPercent: 19 } });
    assert.deepEqual(read("目前使用量\n20%\n剩餘\n每週限額\n已使用\n10%", "gemini"),
        { fiveHour: { usedPercent: 80 }, weekly: { usedPercent: 10 } });
    assert.deepEqual(read("当前会话：已使用 6%\n所有模型 1% 已用\nOpus only 80% used", "claude"),
        { fiveHour: { usedPercent: 6 }, weekly: { usedPercent: 1 }, opus: { usedPercent: 80 } });
    assert.deepEqual(read("每日额度\n剩余: 40%\n每月限额 50% 已用", "gemini"),
        { daily: { usedPercent: 60 }, monthly: { usedPercent: 50 } });
    assert.equal(read("Weekly limit\nused 85% remaining", "codex"), null);
});

test("only permitted usage paths match, including alternate Gemini accounts", () => {
    assert.equal(context.usageProvider("https://gemini.google.com/u/2/usage?hl=en"), "gemini");
    assert.equal(context.usageProvider("https://claude.ai/settings/usage"), "claude");
    assert.equal(context.usageProvider("https://chatgpt.com/codex/settings/usage/"), "codex");
    for (const url of ["https://gemini.google.com/app", "https://gemini.google.com.example.org/usage",
        "https://claude.ai/settings/usage-other", "https://chatgpt.com/c/123"]) {
        assert.equal(context.usageProvider(url), null);
    }
});

test("a slow page retries and a later chat is never reloaded", async () => {
    const calls = [];
    const timers = [];
    const location = { href: "https://gemini.google.com/usage", reload: () => calls.push("reload") };
    const runtime = { id: "test", sendMessage: message => calls.push(message.quota) };
    let now = 0;
    const page = vm.createContext({
        URL, location, chrome: { runtime }, document: { querySelector: () => null },
        Date: { now: () => now }, setTimeout: (callback, delay) => timers.push({ callback, delay })
    });
    vm.runInContext(script("quota.js"), page);
    vm.runInContext(script("content.js"), page);
    now += 16000;
    await timers.shift().callback();
    assert.deepEqual(calls, [undefined]);
    assert.equal(timers[0].delay, 180000);
    location.href = "https://gemini.google.com/app";
    timers.shift().callback();
    assert.deepEqual(calls, [undefined]);
});
