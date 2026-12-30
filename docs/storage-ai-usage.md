# Live metrics, storage and AI usage

## Live metrics and history

Choose Memory, CPU, GPU, Battery or Traffic in the main window. Switch between Live and Statistics to see current readings or recorded history. Gaps indicate missing samples. In Live Memory, search by process name or PID and use a row's menu to reveal the app in Finder or request that it quit. Force quitting can lose unsaved work.

## Storage

Open Storage to review disk space, recorded history, network cache and upgrade backups. Select files or folders to inspect their allocated space without changing them. Shared APFS blocks can make this total larger than the space you would recover by deleting a file.

Review the selected items before confirming cleanup. Compacting the database preserves recorded samples and requires free space of about twice the database size. Move upgrade backups to the Trash only after checking that your history opens correctly.

## AI usage

Select AI Usage in the main window. Choose a date range and currency, then select a point or drag across the cost chart to inspect a time interval. Expand a provider to compare sessions, agents, models and projects. Costs are estimates based on local usage records. A provider's remaining subscription allowance and account balance come from separate sources.

In **Settings → AI**, enable automatic reading and choose a provider, quota window and the contents of the two menu bar lines. In **Settings → Display**, show AI alongside the system metrics. The default shows remaining percentage and a reset countdown. By default, Auto compares subscription windows and shows the one with the lowest remaining percentage; the five-hour, weekly and monthly options select a specific window when available.

In the popover, select **AI** to see remaining allowance bars and reset times. Longer windows with a known duration can show a pace marker. Reset cards appear only when reported. Expired percentages disappear until the next update. The main window button opens AI Usage. Use the gear button, `⌘,` or `coronagraph://settings` to open Settings.

### Official account APIs

**Settings → Providers** lists only providers detected from local agent configurations or explicitly added with **Add Provider…**. Automatic connections are shown for Codex, Claude Code and Antigravity when their local configuration or records exist. Right-click a provider to remove it from the list without deleting its saved key or local login. Hidden automatic providers can be restored from **Add Provider…**, and hidden API-key providers can be added again there. Codex and Antigravity show the account reported by their official CLIs and offer login-command copying plus a confirmed sign-out action. Codex uses the CLI's existing ChatGPT sign-in; OpenAI API is a separate API-key connection and does not provide subscription quota windows.

The provider catalog includes OpenAI API, Anthropic API, Google Gemini API, xAI API, DeepSeek, OpenRouter API, Mistral API, Groq API, Together API and OpenCode Go. Added providers persist across launches; existing keychain keys are imported into the list automatically unless the provider was removed from the list. API keys are verified against each provider's official models or key endpoint before showing a verified state. When a key is stored, the empty key field shows a fixed-length password placeholder rather than the key or its length; its masked length may differ from the stored key.

Select OpenCode Go or DeepSeek to configure their quota/balance keys. You can replace or remove the key on the same page. Coronagraph stores the keys together in the macOS Keychain item `com.terencedotl.Coronagraph`. The signed XPC build checks the app and helper signing identities before exchanging credentials. First use may prompt for access to each legacy item. Legacy copies are retained for rollback. It does not import credentials from other tools. Neither integration requires a local CLI.

With **Automatically Read AI Quotas** enabled, Coronagraph sends authenticated HTTPS GET requests only to the corresponding endpoint. It rejects redirects and does not run model requests.

- [OpenCode Go](https://opencode.ai/docs/console/go/#usage) uses `https://opencode.ai/inference/go/v1/usage`. Use a key covered by Go. The five-hour, weekly and monthly bars show 100% minus the reported usage, with the provider’s reset times. Go participates in automatic selection and can be pinned. These readings do not establish local session costs or historical usage.
- [DeepSeek](https://api-docs.deepseek.com/api/get-user-balance/) uses `https://api.deepseek.com/user/balance`. The popover shows the available balance for each reported currency. The main window splits it into topped-up and promotional balances. The app flags insufficient funds when the provider reports that API calls are unavailable. These amounts stay in their original currencies and are excluded from subscription percentages and estimated costs.

An invalid key or access denial appears on the corresponding account. Check the key and its permissions in Settings. Removing a key stops checks for that service. Both API readings stay in memory and are excluded from saved quota snapshots. A timeout or temporary connection failure while reading OpenCode Go keeps showing its last successful in-memory quota, with the original observation time, until a new reading succeeds.

### AI quota refresh and menu bar selection

With automatic reading enabled, Coronagraph restores the last subscription quota snapshot from local preferences before drawing the status item or popover. Startup and wake trigger a background check even when the AI metric is hidden. While the Mac is awake, the next check runs 60 seconds after the previous check finishes. Opening the AI tab shows the current cards immediately and requests an update if the last check was at least 60 seconds ago. The refresh button rescans local sources. Concurrent requests share a refresh, and authenticated probes reuse their results for 60 seconds. The first scan on a Mac with no saved snapshot can take time.

The cache contains only provider and bucket metadata, quota windows, remaining percentages, reset times, reset card counts and expiry dates, and observation and check times. It excludes credentials, headers, session records, prompts, token counts and costs. Turning off automatic reading stops quota polling and clears the snapshot. A timeout or temporary service outage can leave the last observed cards visible. Each card shows its own observation age when available, warns after one hour, and hides expired percentages until the source reports a new window.

Automatic selection outlines the bucket with the lowest remaining percentage for the configured window. Click a card or focus it and press Space to pin that bucket, including the one currently selected automatically. A stronger accent border, tinted background and pin mark the selection. Antigravity model groups have separate cards. A missing pinned bucket shows unavailable data until it returns. The menu bar and Settings preview use the same selection and line settings. Choosing a provider in Settings clears the bucket pin and follows the lowest eligible bucket for that provider. Choose Auto to compare providers again. The main analytics window keeps its grouped quota cards read-only.

### Quota reset effects

Open **Settings → AI → Quota Reset Effects**. Choose a style and click **Preview Effect** to try it without changing quota data or contacting a provider. Corona is preselected. Random picks a style for each playback. The transparent overlay lasts two seconds on the display containing the pointer and lets clicks pass through. Turn on **Reduce Motion** in macOS to pause both previews and automatic playback.

Automatic playback is off by default. Enable **Automatically Read AI Quotas** and choose **On quota reset** to play when a new subscription window restores quota. **Only after running out** also requires the last valid remaining percentage to be zero. The menu bar provider, pinned model group and window narrow the scope. Auto includes every matching subscription, even when the menu bar displays only the lowest percentage. Account balances and reset card counts do not trigger effects.

Coronagraph compares readings for the same provider, group and window. The previous reset time must have passed by the time of the new observation, the new reset time must be in the future, and the remaining percentage must have increased. Several resets in one check produce one effect. Cached snapshots, failed checks and the countdown reaching zero cannot trigger playback on their own. The first valid reading after launch, wake or re-enabling quota checks establishes a baseline. For local status files, playback can occur only after a new observation is recorded.

### Local usage sources

Codex and Antigravity use their existing CLI sign-ins for quota checks. Pi reads local session records. To capture Claude Code status line usage, pass the status line JSON to the included script and keep the output in your own account.

```sh
python3 tools/record-usage.py "$HOME/Library/Application Support/Coronagraph/claude-usage.json"
```
