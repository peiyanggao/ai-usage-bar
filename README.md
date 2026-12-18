# AI Usage Bar

A native Swift/AppKit menu bar and Touch Bar app for macOS. Track remaining
**Claude**, **GPT / Codex**, and **Gemini Apps** allowances and their reset times.
The dropdown adapts to the windows your account reports. The app and extension
use English, including on Macs with a different system language.

[Download v0.4.0 for Mac](https://github.com/peiyanggao/ai-usage-bar/releases/download/v0.4.0/AI-Usage-Bar.zip) · [Choose services](#choose-services) · [Chrome setup](#connect-gemini-in-chrome) · [中文设置步骤](#中文设置步骤)

> **Unofficial.** This project is not affiliated with, endorsed by, or supported by
> Anthropic, OpenAI, or Google. Provider names are trademarks of their respective owners.
> Some integrations use undocumented interfaces that may change.

## Screenshots

<table>
  <tr>
    <td align="center"><sub><b>Menu bar</b></sub></td>
    <td align="center"><sub><b>Dropdown</b></sub></td>
  </tr>
  <tr>
    <td valign="top"><img src="docs/screenshots/menubar.png" alt="Menu bar with Claude, GPT, and Gemini percentages" width="340"></td>
    <td valign="top"><img src="docs/screenshots/dropdown.png" alt="Dropdown with a model limit for Claude and a weekly-only GPT allowance" width="540"></td>
  </tr>
</table>

## Choose services

Click AI Usage Bar in the macOS menu bar. Choose **Menu Bar Services** to
change the status item and its dropdown. The Touch Bar follows that choice
until you customize **Touch Bar Services**. Both bars start with all three
services on a fresh install. Upgrading preserves your previous selection.

| To show on the Touch Bar | Choose under **Touch Bar Services** |
| --- | --- |
| GPT and Gemini | Leave **GPT / Codex** and **Gemini** checked. With all three visible, click **Claude** once. |
| GPT alone | Select **GPT Only**. There are shortcuts for Claude and Gemini too. |
| All three | Select **Show All**. |
| Whatever is on the menu bar | Turn on **Match Menu Bar**. |

You can also select **Show Touch Bar** and tap **Services** on the Touch Bar
itself. Tap the services you want to show or hide, then close the picker.
Changes take effect immediately and persist across launches. Each bar keeps
at least one service visible.

<p align="center"><sub><b>Touch Bar usage area · All services</b></sub></p>
<p align="center"><img src="docs/screenshots/touchbar.png" alt="Claude, GPT and Gemini" width="660"></p>
<p align="center"><sub><b>GPT and Gemini</b></sub></p>
<p align="center"><img src="docs/screenshots/touchbar-gpt-gemini.png" alt="GPT and Gemini sharing the available width" width="660"></p>
<p align="center"><sub><b>GPT only</b></sub></p>
<p align="center"><img src="docs/screenshots/touchbar-gpt.png" alt="GPT weekly usage with its reset time" width="660"></p>

## What the bar shows

- The app refreshes services visible on either bar. Hiding a service on both
  bars stops native polling for it. Close its Chrome usage tab to stop web sync.
- Each column shows the available windows, the source, and when it last updated.
  A weekly-only plan gets one bar. Additional model limits appear on their own rows.
  The dropdown lists up to five rows per service, with overflow under **More Limits**.
- In the menu bar, `5h`, `1d`, `7d` and `1mo` mean five hours, daily, weekly and monthly.
  The bar usually shows the shortest shared window. A depleted shared window
  takes priority. The Touch Bar shows up to two rows per service. When one
  service has enough space, it also shows the reset time if available.
- The bar marks cached readings with `*` and hides stale percentages from the menu
  bar. The dropdown labels the last reading **Cached** for up to 24 hours.
  A `!` next to GPT indicates an account notice in the dropdown.
- Native sources refresh independently every 3 minutes and after wake. The app
  prefers a fresh native reading. If that fails, it can use the latest Chrome
  reading for the same service. Sign into the intended account on each device.

## Connect Gemini in Chrome

Version **0.4.0** includes the same Chrome extension **1.1.0** as v0.3.0. Gemini uses Chrome.
Claude and GPT can also use Chrome when Claude Code or Codex is unavailable.
If you are upgrading from the original Gemini-only extension, reload it in
`chrome://extensions` after updating, then refresh your usage tabs.

1. **Set up the app.** Open **AI Usage Bar.app** from a permanent location. Choose
   **Connect Chrome Extension…** → **Show Extension Folder** in the menu. This registers the local
   receiver and reveals the bundled extension.
2. **Load it once per Chrome profile.** Enter `chrome://extensions` in Chrome,
   enable **Developer mode** and select **Load unpacked**. Press **⌘⇧G** in the
   folder picker and paste the path below, or select the folder revealed in step 1.

   ```text
   /Applications/AI Usage Bar.app/Contents/Resources/Gemini Chrome Extension
   ```

3. **Pick a service.** Click **AI Usage Bar** in Chrome's extensions menu. Choose
   Gemini, Claude, or GPT / Codex. Chrome asks for the corresponding site permission
   the first time you enable Claude or GPT. The extension registers its script only
   for that site's usage page. Sign in, then open or reload the usage page.
4. **Check the badge on the usage tab.** Pin the extension to see **OK** on success.
   **?** means the extension could not identify an allowance. Check your login
   and the English or Chinese page labels. **!** means delivery failed. Repeat
   step 1 and reload the usage page.

Keep one signed-in usage tab open per web service. It reloads about every
3 minutes. To force a web update, reload the tab. After 8 minutes without a
successful sync the app marks the reading as cached. If multiple profiles send
the same service, the latest web reading wins.

### 中文设置步骤

**选择显示的服务**

v0.4.0 的通用安装包支持 Apple 芯片和 Intel 机型，需要 macOS 13 或更高版本。
点击 Mac 菜单栏上的 AI Usage Bar。**Menu Bar Services** 控制菜单栏和下拉面板，
**Touch Bar Services** 可以单独设置 Touch Bar。首次安装默认显示全部三家，升级会保留原有选择。

- 只看 GPT 和 Gemini 时，从默认状态取消勾选 **Claude** 即可。
- 只看 GPT 时，点击 **GPT Only**。点击 **Show All** 可恢复全部三家。
- 开启 **Match Menu Bar** 后，Touch Bar 会跟随菜单栏。单独修改 Touch Bar 的服务时会自动解除联动。
- 也可以点击 **Show Touch Bar**，直接在触控栏上轻点 **Services** 进行多选。每处至少保留一家，重启后仍会记住选择。

**连接 Chrome**

**0.4.0 内含 1.1.0 版 Chrome 扩展。** 应用和扩展使用英文界面，支持识别中英文用量页。
菜单栏的 `5h`、`1d`、`7d`、`1mo` 分别代表 5 小时、每日、每周和每月额度，百分比代表剩余额度。
仅有周额度的账户只显示 `7d`。从 v0.3.0 原路径升级且扩展已是 1.1.0 时，可继续使用现有连接。
如果仍在使用早期的 Gemini 专用扩展，请在 `chrome://extensions` 找到它，点一次「重新加载」，再刷新用量页。

1. **连接应用。** 打开 AI Usage Bar，选择 **Connect Chrome Extension… → Show Extension Folder**。
2. **首次加载。** 在 Chrome 地址栏输入 `chrome://extensions`，开启 **开发者模式**，
   点击 **加载已解压的扩展程序**。按 **⌘⇧G**，粘贴下面的路径，选择该文件夹。
   如果应用装在其他位置，请选择第 1 步显示的文件夹。

   ```text
   /Applications/AI Usage Bar.app/Contents/Resources/Gemini Chrome Extension
   ```

3. **选择服务。** 点击 Chrome 扩展菜单里的 **AI Usage Bar**，选择需要同步的服务。
   Gemini 通过网页读取。Claude Code 和 Codex 可从本机读取，网页同步为可选项。
   首次开启 Claude 或 GPT 网页同步时，Chrome 会单独请求相应网站的权限。
4. **核对数值。** 登录目标账户，保持对应的用量页打开。每项服务只保留一个账户的用量页，
   多个账户同时同步时以最近一次网页读数为准。菜单栏显示剩余百分比，
   下拉面板会注明数据来源。隐藏服务不会关闭网页，如需停止网页同步，请关闭相应用量页。

在用量页固定扩展图标后，**OK** 表示同步成功，**?** 提示检查登录状态和用量页，
**!** 提示重新连接 Chrome 扩展。网页约每 3 分钟自动刷新一次，刷新标签页可立即同步。
超过 8 分钟没有同步时，菜单栏会显示 `*`，下拉面板会标明 **Cached**。
缓存超过 24 小时后，界面会提示重新打开用量页。

## How it works

**Claude Code** has no local server, so usage comes from the account usage endpoint:

- Reads the OAuth token from the macOS Keychain item `Claude Code-credentials`
  (the same item Claude Code itself uses).
- Calls `GET https://api.anthropic.com/api/oauth/usage`
  (header `anthropic-beta: oauth-2025-04-20`).
- If the access token is expired, it refreshes via
  `POST https://console.anthropic.com/v1/oauth/token` and **writes the rotated tokens
  back to the same Keychain item** so Claude Code stays in sync.

**Codex** exposes a local app-server, so usage comes from there (no network of our own):

- Locates the CLI in ChatGPT.app, Codex.app, or a standalone installation.
  Set `CODEX_PATH` to override discovery.
- Performs JSON-RPC `initialize` → `initialized` → `account/rateLimits/read`.

Remaining quota is computed as `100 - usedPercent`.

The **GPT / Codex** column reflects what the selected Codex account exposes.
Some plans share an allowance with ChatGPT. Individual feature limits only
appear when the source supplies them. [OpenAI usage limits](https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-shared-usage-limits)

**Chrome** reads the displayed usage percentages and reset labels. The supported
pages are [Gemini Apps](https://gemini.google.com/usage),
[Claude](https://claude.ai/settings/usage), and [GPT / Codex](https://chatgpt.com/codex/settings/usage).
Gemini CLI, Antigravity, and API billing have separate quotas.

## Privacy & security

- Claude uses Anthropic's usage and token endpoints. Codex uses the local app-server.
- The app reads and refreshes the `Claude Code-credentials` Keychain item.
- The extension keeps sign-in in Chrome. It sends the service identifier, usage
  percentages and reset labels through Chrome Native Messaging. The app saves one
  reading per service with its timestamp under `~/Library/Application Support/AI Usage Bar/`.
- macOS may ask for Keychain access on first launch.

## Requirements

- macOS 13+
- Swift 6 toolchain for building from source
- Sign in to each provider you want to track. Gemini requires Google Chrome and the
  bundled extension. Claude and GPT also support optional web sync through Chrome.
- The menu bar works on Macs with or without Touch Bar hardware.

## Download & install

Download [AI-Usage-Bar.zip](https://github.com/peiyanggao/ai-usage-bar/releases/latest/download/AI-Usage-Bar.zip)
for **Apple silicon and Intel**. Unzip it, quit any running copy of AI Usage Bar and move
**AI Usage Bar.app** to Applications. Open the app. The icon appears in the
menu bar.

The prebuilt app is ad-hoc signed and has not been notarized by Apple.
Only open a build you trust. If macOS blocks it, review the app under
**System Settings → Privacy & Security**.

If you upgraded from the original Gemini-only extension, reload it in
`chrome://extensions`. Choose **Connect Chrome Extension…** again if the app
moved to a different folder. See [Chrome setup](#connect-gemini-in-chrome).

## Build & run

Development run:

```bash
swift run
```

Package a `.app` bundle (ad-hoc signed):

```bash
chmod +x scripts/build-app.sh
./scripts/build-app.sh
open "build/AI Usage Bar.app"
```

To package a universal app for both Apple silicon and Intel, run
`AI_USAGE_UNIVERSAL=1 ./scripts/build-app.sh`.

The script uses a local signing identity when available and falls back to an
ad-hoc signature. macOS may request Keychain access for Claude Code.

Use the bundled `.app` for Chrome setup. It includes the Chrome extension and
registers the native messaging host from its menu.

## Limitations

- Uses undocumented endpoints; field names/shapes may change. The Claude parser is
  intentionally tolerant and falls back gracefully.
- The extension depends on usage page labels and supports English and Chinese. Browser updates may change them.
- The token refresh endpoint is aggressively rate-limited per account — the app backs off
  on HTTP 429 and retries after the cooldown.

## Acknowledgements

The Codex side reuses the `codex app-server` JSON-RPC pattern from the companion
Codex Usage Bar project.

## License

[MIT](LICENSE)
