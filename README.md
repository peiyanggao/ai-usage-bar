# AI Usage Bar

A native Swift/AppKit **macOS menu-bar + Touch Bar** app that shows how much of your
**Claude Code**, **Codex**, and **Gemini Apps** quota is left — 5-hour and weekly windows, as
segmented "battery" bars with remaining percentage and reset time.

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
    <td valign="top"><img src="docs/screenshots/menubar.png" alt="Menu bar with Claude, Codex, and Gemini percentages" width="340"></td>
    <td valign="top"><img src="docs/screenshots/dropdown.png" alt="Dropdown with 5-hour and weekly limits for all three providers" width="540"></td>
  </tr>
</table>

<p align="center"><sub><b>Touch Bar — Claude Code | Codex | Gemini</b></sub></p>
<p align="center"><img src="docs/screenshots/touchbar.png" alt="Touch Bar showing Claude Code, Codex, and Gemini usage" width="660"></p>

## Features

- The **menu bar** shows a battery icon and remaining percentage per provider. It uses the 5-hour window when available.
- The **dropdown** shows segmented bars, remaining percentages, and reset times for both windows.
- The **Touch Bar** shows compact 5-hour and weekly bars for all three providers.
- Claude and Codex are polled every 3 minutes. Gemini syncs as its Chrome usage tab refreshes.
- Color-coded: green ≥ 50 %, orange ≥ 20 %, red < 20 % remaining.

## Connect Gemini in Chrome

Gemini support reads the [Gemini Apps Usage limits page](https://gemini.google.com/usage),
which shows the usage of your signed-in Google account. Use the bundled app from
version **0.2.0** or build it from this repository.

1. Open **AI Usage Bar.app** from a permanent location. In the menu bar, choose
   **连接 Gemini（Chrome）…** → **显示扩展文件夹**. The app registers its Chrome messaging host
   and reveals the bundled `Gemini Chrome Extension` folder.
2. In Google Chrome, go to `chrome://extensions`, turn on **Developer mode**, select
   **Load unpacked**, and choose that folder.
3. In the same Chrome profile, sign in to Gemini and open or reload
   [Usage limits](https://gemini.google.com/usage). The extension badge shows **OK**
   after AI Usage Bar receives your quota.
4. Keep one Usage limits tab open for the account you want to track. The extension
   reloads it every 3 minutes. After 8 minutes without a successful sync, the app
   marks the saved values with `*` in the menu bar and **缓存** in the dropdown.

The extension recognizes English and Chinese usage pages. If Google shows several
cards for one window, the bar shows the lowest remaining percentage for that window.
To refresh immediately, reload the Gemini Usage limits tab. If you move the app
bundle, repeat step 1 and reload the extension from its new folder.

This integration covers [Gemini Apps usage limits](https://support.google.com/gemini/answer/16275805).
Gemini CLI, Antigravity, and the Gemini API have separate quota systems.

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

- Spawns `/Applications/Codex.app/Contents/Resources/codex app-server --listen stdio://`.
- Performs JSON-RPC `initialize` → `initialized` → `account/rateLimits/read`.

Remaining quota is computed as `100 - usedPercent`.

**Gemini Apps** reports used percentages on its Usage limits page. The Chrome
extension reads the two displayed quota windows and sends the percentages and
reset labels to the app using Chrome Native Messaging. The app converts them to
remaining percentages and saves the latest reading for the next launch.

## Privacy & security

- Claude uses Anthropic's usage and token endpoints. Codex uses the local app-server.
- The app reads and refreshes the `Claude Code-credentials` Keychain item.
- Gemini sign-in stays in Chrome. The extension sends only quota percentages and
  reset labels to the local app, which stores them with the sync timestamp in
  `~/Library/Application Support/AI Usage Bar/gemini-usage.json`.
- On first launch macOS will ask to allow Keychain access; click **Always Allow**.
- For troubleshooting it caches the latest usage *response* to
  `~/.claude-usage-debug.json` (usage numbers only — **no tokens**). Delete it any time.

## Requirements

- macOS 13+
- Swift 6 toolchain (Xcode or Command Line Tools)
- Sign in to each provider you want to track. Gemini requires Google Chrome and the
  bundled extension. Codex uses the Codex app or CLI.
- A physical Touch Bar is only present on 2016–2019 Intel MacBook Pros; on other Macs the
  menu-bar UI is the usable surface (the Touch Bar code is included for parity)

## Download & install

For Gemini support, use version **0.2.0** or the source build below.

Grab the prebuilt app from the [**latest release**](https://github.com/peiyanggao/ai-usage-bar/releases/latest),
or install it straight from the command line:

```bash
# Download the latest release, unquarantine, and install into /Applications
curl -L -o AI-Usage-Bar.zip \
  https://github.com/peiyanggao/ai-usage-bar/releases/latest/download/AI-Usage-Bar.zip
unzip -o AI-Usage-Bar.zip
xattr -dr com.apple.quarantine "AI Usage Bar.app"   # skip the Gatekeeper prompt for this local build
mv -f "AI Usage Bar.app" /Applications/
open "/Applications/AI Usage Bar.app"
```

Or with the [GitHub CLI](https://cli.github.com):

```bash
gh release download --repo peiyanggao/ai-usage-bar --pattern 'AI-Usage-Bar.zip'
unzip -o AI-Usage-Bar.zip && mv -f "AI Usage Bar.app" /Applications/
```

The app is **locally self-signed** (not notarized by Apple). The `xattr` line above clears
the quarantine flag so it launches directly; if you skip it, open the app the first time via
**right-click → Open** (or **System Settings → Privacy & Security → Open Anyway**).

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

The app is ad-hoc signed, so the first time you may need to right-click → **Open** to get
past Gatekeeper, and **Always Allow** the Keychain prompt.

Use the bundled `.app` for Gemini setup. It includes the Chrome extension and
registers the native messaging host from its menu.

## Limitations

- Uses undocumented endpoints; field names/shapes may change. The Claude parser is
  intentionally tolerant and falls back gracefully.
- The Gemini extension depends on the labels displayed by the Usage limits page.
- The token refresh endpoint is aggressively rate-limited per account — the app backs off
  on HTTP 429 and reuses the cached token until it expires.

## Acknowledgements

The Codex side reuses the `codex app-server` JSON-RPC pattern from the companion
Codex Usage Bar project.

## License

[MIT](LICENSE)
