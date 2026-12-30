# Coronagraph

[简体中文](README_zh.md)

Coronagraph is a menu bar monitor for Apple silicon Macs. Track AI usage and estimated costs by session, check provider quotas, and review system activity over time. Explore network traffic by app or destination.

## Install

Coronagraph requires an Apple silicon Mac running macOS 26 or later.

Download the DMG or ZIP from [GitHub Releases](https://github.com/terencedotl/coronagraph/releases/latest) for the Mac app, or install the CLI from [npm](https://www.npmjs.com/package/coronagraph).

```sh
npm install -g coronagraph
```

The npm package includes the Mac app. To install it, run this optional command separately.

```sh
coronagraph-install-gui
```

The installer checks both Applications folders and copies the app to `~/Applications/Coronagraph.app`. Use `coronagraph-install-gui /Applications` to choose the system folder. The installer refuses to overwrite an existing copy. Quit and back up the app before upgrading. Uninstalling the npm package leaves the installed app in place.

The Mac app is self-signed and has not been notarized by Apple. macOS may block the first launch.

See [Script and Agent Integration](docs/automation.md) for CLI commands and the local HTTP API, and [Build and test](#build-and-test) for source builds.

## Run locally

1. Open `Coronagraph.xcodeproj` in Xcode.
2. Select the `Coronagraph` scheme and your Mac, then run the app.
3. Coronagraph opens the main window by default. Click the menu bar item or use the Window menu to open Live Details. The chart button opens statistics for the current metric. The gear opens settings for general behavior, displayed metrics, and proxy attribution sources.

In **Settings → General → Language**, choose **System Default** to follow the macOS language for Coronagraph, or select English, Simplified Chinese, Traditional Chinese, Japanese or Spanish. Changes apply immediately and persist across launches without changing macOS settings.

Command-1 opens the main window and Command-2 opens standalone Live Details. Command-W closes the current window. By default, closing the last standalone window hides the Dock icon while leaving the menu bar item and background collection active. Open standalone windows keep the standard application menu. Command-M minimizes a standalone window, and Esc closes the menu bar popover. Command-comma opens Settings and Command-Q quits Coronagraph.

The standard build supports macOS 26 or later and runs with standard user permissions. For the system Live Activity build, use Xcode 27.3 or later and select the `Coronagraph with Live Activity` scheme. On macOS 27.3 or later, start a monitoring session from Settings. macOS controls where the activity appears, when it refreshes, and when it ends. On supported Macs, the Dynamic Island shows a summary at the top of the display.

## General settings

Open **Settings → General** from the gear button or with Command-comma.

- **Launch at Login** registers the main app as a macOS login item. The displayed status reflects System Settings, including requests awaiting approval. A running monitoring session continues if you turn this off.
- **Open on Launch** starts in the menu bar only, the main window (default), or standalone Live Details. Monitoring and the local API start in all three modes.
- **Window behavior** controls whether the Dock icon appears whenever a standalone window is open (default) or always. Statistics, standalone Live Details, and Settings retain the standard macOS application menu, including when minimized. Choose whether standalone Live Details stays on top and which desktop spaces it appears in. Statistics and standalone Live Details can be resized and restore their layouts across launches. Statistics supports native zoom, full screen (Control-Command-F), and tiling.
- **Double-Click Title Bar** defaults to **Fill or Restore to Center**. Double-click an empty part of the title bar in the main window or standalone Live Details to fill the current display between the menu bar and Dock. Double-click again to restore the previous size in the center of that display. Choose **System Default** to use your macOS setting.
- **Reset Window Layout** restores default sizes and positions, including the Settings window, while preserving history and other preferences. Restored windows stay reachable on the available displays.
- **Default Views** sets the initial Live Details and Statistics metrics and a relative statistics range. The defaults are Memory, Traffic, and Last 24 Hours.

The menu bar popover uses a fixed compact size. Monitoring continues when a window closes or minimizes. Quit Coronagraph to stop collection.

In **Settings → Display**, choose the menu bar display location, which menu bar metrics appear and their order, and drag the handle beside each tab to reorder the tabs shared by the popover and standalone Live Details.

## Application resource usage

Switch between Live and Statistics for CPU, memory, GPU, battery, and traffic in the main window. Live Memory includes searchable process controls. Use the sidebar for Storage and AI allowances; see [setup and data coverage](docs/storage-ai-usage.md). Live Details defaults to the last 30 minutes, or available battery readings from the last 24 hours, and shows live app rankings. All five Statistics tabs share the same time range and default to totals or averages for the last 24 hours. Both views use the current minute as the right edge of the live timeline.

To monitor [OpenCode Go usage and DeepSeek balances](docs/storage-ai-usage.md#official-account-apis), open **Settings → Providers** and choose **Add Provider…** to add OpenAI API, Anthropic API, Google Gemini API, xAI API, DeepSeek, OpenRouter API, Mistral API, Groq API, Together API or OpenCode Go. Only providers detected from local Codex, Claude Code and Antigravity configurations or added here appear in the list. Right-click a provider to remove it from the list without deleting its saved key or local login; use **Add Provider…** to restore a removed provider. Save each API key in macOS Keychain and enable **Automatically Read AI Quotas** in **Settings → AI**. Stored keys appear as a masked placeholder in the key field. The AI popover and main window show Go’s five-hour, weekly and monthly allowances and DeepSeek balances in their original currencies. Only subscriptions participate in the menu bar percentage comparison.

In **Settings → AI → Quota Reset Effects**, choose **Corona** (the default style), **Meteor Shower**, **Constellations**, **Confetti**, **Fireworks**, or **Random**. **Preview Effect** works even with quota checks off. Automatic playback is off by default. With automatic quota checks enabled, choose **On quota reset** or **Only after running out**. A new reading must confirm that the quota window rolled over and the remaining percentage increased. Effects play for two seconds on the display under the pointer. macOS Reduce Motion pauses all effects. See [reset detection and selection](docs/storage-ai-usage.md#quota-reset-effects).

| Metric | Trend chart | Application details |
| --- | --- | --- |
| CPU | System utilization, with a per-minute CPU time option in Statistics | Live CPU utilization and power, plus historical CPU time, energy, and sample-based average utilization |
| Memory | System memory utilization | Live usage, app snapshots for the selected minute, range averages, and peaks from recorded minute snapshots |
| GPU | System GPU utilization | Driver activity counter deltas and relative shares for apps with observable data |
| Battery | Battery level by power state, with a per-minute CPU energy option | Live app CPU power and historical app CPU energy |
| Traffic | Separate upload and download series | Traffic by application or destination |

For app CPU utilization, 100% represents one fully utilized core. Historical averages use the recorded duration. System CPU utilization is available for periods with utilization samples, and earlier periods can still show CPU time. Legacy daily memory records contribute only for full calendar days and are tallied separately from minute snapshots. App GPU activity uses deltas from cumulative Apple silicon GPU driver counters for observable clients that can be mapped to apps. Counter units are unconfirmed. Read the share as a relative measure of observed app activity. Some models may lack these counters.

The Battery view shows the current level and power state. While charging or running on battery, it shows the system's estimate of time to full charge or remaining runtime, when available. App energy rankings estimate CPU energy only. In **Battery Power Only** mode, historical energy totals include complete minutes bounded by consecutive readings that confirm battery power. The battery chart still shows the observed power state and level. The menu bar uses a circled bolt when an adapter is connected and the battery is idle.

The Statistics date control follows the visible chart range. Pinch or scroll to zoom, and swipe or drag to pan beyond the current range. The chart uses a sliding cache of aligned time slices and fetches uncached intervals as you pan. The visible data determines the vertical scale. While panning, the scale expands only for a newly visible peak above its upper bound. Zooming or setting a different date range recalculates the fit. Totals use the minutes in the selected range.

With no chart selection, the detail list covers the date range. Click the chart to highlight one minute, then click another minute to select the interval including both endpoints. The same bar highlight marks the selected range. A third click starts a new selection. Zooming, panning, or resetting the timeline preserves the selection and its details, even when it moves offscreen. **Clear Selection** at the top of Statistics returns to date-range totals. **Jump to Now** clears the selection and returns to the configured default range ending at the current minute. If the default is Yesterday, it shows the last 24 hours. Focus the chart and use the arrow keys to select a minute, or hold Shift to extend the range. Use the reset button beside the chart title to return to the selected date range. Live Details supports hover previews, a click to pin, and a double-click to reset the timeline. Missing records show a no-data state.

## Traffic statistics

| Source | What it measures |
| --- | --- |
| Physical interfaces | Bytes sent and received by active Wi-Fi and wired interfaces, including encrypted proxy or VPN traffic on the link |
| Estimated app traffic | Native process observations and optional Mihomo connection records, combined by app, minute, and direction to rank apps and destinations |

Live Details and Statistics both show a unified app ranking. The top panel shows measured interface rates and byte totals, with Statistics totaling the selected date range. The app estimates appear below. Click the Download or Upload column to sort. Dashed segments connect measured points across collection gaps. Hover over a missing minute to see its collection status, or over a partially recorded minute to see its reading and a partial-coverage indicator. Coverage warnings apply to elapsed time. The interface overview tooltip indicates gaps in the selected date range. App and destination rankings support live and historical selections. Bytes without an identified destination are listed as unattributed. Read physical interface totals and app estimates separately, as they use different measurement scopes.

**Initiating apps.** When Codex starts `curl` through a shell, the app ranking can show `codex · curl`. Expand it to compare the app's own transfers with each tool's destinations and byte counts. Coronagraph checks the live parent chain of supported standalone tools such as `curl`, Git, Python, and Node.js. It uses the nearest macOS app bundle or recognized CLI executable (`codex`, `claude`, or `gemini`). For Mihomo TCP connections, the executable path and both socket endpoints must also match a live local process.

Coronagraph combines observations by executing program before moving verified bytes to the initiating app. It handles downloads and uploads separately. When both sources report bytes in the same direction, proxy attribution takes precedence and any excess stays with the executing program. A proxy upload alone leaves the native download's initiator and destination intact. Raw process and Mihomo queries keep their original identities. Short-lived tools, shared services, or incomplete parent chains can leave traffic under the tool or unattributed. Earlier history is unchanged. These estimates identify process ancestry, without recording command arguments, agent sessions, or individual HTTP requests.

Native collection records confirmed physical-interface bytes and a subset of destinations. Confirmed direct app traffic requires an identified app and a connection verified on physical Wi-Fi or Ethernet. Raw observations for loopback, tunnel, and unknown interfaces are retained separately. Mihomo supplies app and destination attribution for proxy traffic. When sources overlap for the same app, minute, and direction, Coronagraph takes the larger observation and adds only traffic it can confirm is independent. Proxy destinations take precedence. With Mihomo records available, the estimate excludes identified proxy forwarding processes and lists global proxy bytes that known apps do not explain as unattributed. Without proxy records, physical-interface traffic from identified proxy cores is recorded as unattributed proxy traffic. Legacy process data without an interface uses a conservative estimate.

Historical reconciliation uses measured physical-interface traffic as its baseline. For complete minutes covered by both collectors, Coronagraph calculates Unexplained Interface Traffic separately for upload and download as the positive difference between measured bytes and app estimates, including unattributed proxy traffic. This difference can include protocol overhead, unidentified app traffic, and missed samples. The app ranking groups bytes without a known app under a single expandable entry, with unattributed traffic and the unexplained difference shown separately in the breakdown. The underlying direction totals and reconciliation values are preserved. When app estimates exceed interface bytes, Coronagraph displays that difference separately and retains the estimates. Reconciliation operates per minute, so the app total can differ from the interface total. Only complete minutes with synchronized coverage contribute to interface reconciliation. Legacy daily records without minute details contribute to daily totals for full calendar days. Raw samples and historical records stay in separate storage. Historical queries reuse minute attribution for completed hours. The cache holds up to 72 hours and 80,000 app records and invalidates affected results when a source backfills data.

When short-term traffic alerts are enabled in network settings, Coronagraph totals each app's upload and download bytes from native process samples over the last 60 seconds and sends a macOS notification at the configured threshold. Alerts default to off. The default threshold is 100 MB, with options of 50 MB, 100 MB, 250 MB, 500 MB, and 1 GB. The setting persists across launches and alerts are limited to one per app every five minutes. Collection resumes with a fresh accumulation window after gaps or sleep, using available native samples only. macOS requires notification permission on first use and controls whether banners appear.

Expand an app to inspect destination IPs and ports, proxy-reported domains, and sent and received bytes in both live and historical views. Native collection keeps one system `nettop` process running and reads a delta report every two seconds. A terminal forwarding helper keeps collector reads blocking. Coronagraph monitors the report heartbeat, CPU use, and memory, and restarts the collector on failure. The first report establishes a baseline. The next report header confirms that the preceding report is complete, so live details lag by about one sampling interval. App totals use process deltas and can include bytes from closed connections. Traffic with an unverified app or destination remains unattributed. Restarts, sleep, and invalid reports appear as gaps. Use physical interface totals for system traffic. Reverse lookup queries system DNS for a hostname associated with an IP, which can differ from the website visited. Collection is limited to connection metadata and byte counts. Proxied native connections may show only the proxy address. Historical destinations are available for periods recorded with destination collection enabled.

Mihomo totals come from deltas in successive global upload and download counters. Connections without an identified app are listed under an unknown app. Global bytes that connection details cannot explain are recorded as unattributed, including traffic from connections that opened and closed between samples. If connection deltas exceed the global delta, the sample records only the global delta as unattributed. A decreasing global counter resets the baseline. Coronagraph records a destination only when the reported domain or destination IP remains stable and the counter delta is valid. Domain attribution uses the proxy's reported domain. Unattributed global traffic stays unattributed.

Mihomo is optional. For proxy traffic attribution, Coronagraph can automatically detect a running local controller, or you can manually configure the protocol (HTTP/HTTPS), host, port and optional secret. The secret is stored in Keychain; HTTPS uses system certificate validation.

## Local history

Coronagraph keeps the existing PulseAtlas data available across app upgrades and restarts by using `~/Library/Application Support/PulseAtlas/traffic.sqlite3`. Statistics supports the last 30 minutes, the last 24 hours, today, yesterday, this month, and custom minute-level ranges. Today and this month end at the current minute. The selected end minute is the exclusive upper bound, so its records belong to the next interval.

CPU and memory summaries for complete calendar days use a bounded in-session daily cache. Partial days query the original minute records. Late or corrected records invalidate the affected cache entries. App CPU time, CPU energy, GPU activity, and traffic accumulate by minute. System CPU, memory, and GPU utilization are sampled by minute, with battery sampled by minute and on changes to power or charging state. The local history queue writes app resource and traffic records in batches. Full-day selections include existing daily CPU and traffic records, and existing battery samples remain available.

## Automation

Scripts and agents can query recordings through the [CLI and local HTTP API](docs/automation.md), using Coronagraph's existing collector.

## Build and test

Open **Coronagraph → About Coronagraph** to check the version and build number. The initial commit corresponds to 0.1.0 (build 1). Each subsequent first-parent commit that changes the app, extension, shared resources, Xcode project, version script or npm publishing workflow increments the patch and build numbers by one. Rebuilding the same commit keeps the same version. Shallow clones and source archives use the base version.

```sh
swift test

xcodebuild -project Coronagraph.xcodeproj -scheme Coronagraph \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/local test

xcodebuild -project Coronagraph.xcodeproj -scheme Coronagraph \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/local CODE_SIGN_IDENTITY=- CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build
```

The standard Release build uses ad hoc signing for local testing on Apple silicon Macs running macOS 26 or later. It requires no Apple Developer Program membership or signing certificate. To archive the app and verify its signature after extraction, run the following commands from the project root.

```sh
app=build/local/Build/Products/Release/Coronagraph.app
ditto -c -k --sequesterRsrc --keepParent "$app" build/Coronagraph.zip
check_dir=$(mktemp -d)
ditto -x -k build/Coronagraph.zip "$check_dir"
codesign --verify --deep --strict --verbose=2 "$check_dir/Coronagraph.app"
shasum -a 256 build/Coronagraph.zip
```

The ZIP preserves the local signature. It has no Developer ID signature or Apple notarization, so [Gatekeeper](https://support.apple.com/en-us/102445) may block first launch after an internet download. For `Coronagraph with Live Activity`, use a separate build directory such as `build/activity`. Its WidgetKit extension requires macOS 27.3 or later and is absent from the standard build.

### Signed Keychain helper

Use the same local code signing identity for upgrades. Export `CORONAGRAPH_SIGNER` with its 40-digit hexadecimal SHA-1 certificate fingerprint. These commands test isolated credentials and build the standard app with a dedicated XPC service for Keychain access.

```sh
bash tools/tests/keychain-fixture.sh
bash tools/sign-keychain-app.sh
```

Install `build/signed/Build/Products/Release/Coronagraph.app`. The script reuses the locally signed helper and checks its code hash. If the helper source changes, review the change, move the corresponding `~/Library/Application Support/Coronagraph/Signing/<fingerprint>` directory to a backup location and rebuild. Replacing the helper, changing identities or installing an ad hoc build may require fresh authorization.

Coronagraph stores provider keys and the optional manual Mihomo controller secret separately within one Keychain item. First use can prompt for each legacy credential. Migration retains the original items for rollback. Removing a migrated key prevents automatic reimport and leaves the legacy copy in Keychain. Revoke the key with its provider to invalidate it.

### Package the CLI and GUI

Build the signed XPC app at the default path first. The prepack check verifies the app version, signatures, helper and notices before building the CLI and archiving the app. Leave npm lifecycle scripts enabled.

```sh
npm pack --dry-run
npm pack
```

## License and data handling

Copyright (C) 2026 Terence.L

Coronagraph's original code is licensed under the [GNU General Public License v3.0 only](LICENSE) (`GPL-3.0-only`). Distribute the corresponding source and build instructions with each binary release.

[Third-party notices](THIRD_PARTY_NOTICES.md) · [Privacy and data controls](PRIVACY.md) · [Security reporting](SECURITY.md)
