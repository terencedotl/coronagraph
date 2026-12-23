# Privacy and data controls

## Local monitoring

Coronagraph records resource use and network activity on your Mac. History can identify apps, process names, destination IP addresses and ports, proxy-reported domains, traffic totals and activity times. The main database is `~/Library/Application Support/PulseAtlas/traffic.sqlite3`. Its directory may also contain SQLite sidecar files and backups from storage upgrades.

The CLI and local HTTP API can query these records. The API uses a Unix socket with owner-only permissions. Other software running as your macOS user may also reach that socket. Treat exported reports as private.

## AI usage

Coronagraph reads supported local agent records to calculate usage. Reports can include agent, provider, project, session and model identifiers, timestamps, token counts and cost estimates. Local records may contain sensitive material. Do not share them to demonstrate a usage issue.

Automatic quota reading is enabled by default. Disable it under **Settings → AI** to stop automatic checks and clear the saved quota snapshot. This also pauses the AI usage panel. Existing agent records remain on disk. Opening provider settings or saving a key may still initiate validation.

## Network requests

- Codex and Antigravity quota checks can run locally installed CLIs using their existing sign-ins. Those tools may contact their providers.
- Configured OpenCode Go and DeepSeek keys authenticate requests to their usage and balance endpoints. Other provider checks send the relevant credential to that provider's models or key endpoint.
- Currency conversion can request exchange rates from [Frankfurter](https://frankfurter.dev/).
- Optional Mihomo integration queries the detected or configured controller for traffic attribution. A configured secret is sent to that controller. Use HTTPS for remote controllers.

Each remote service can observe your IP address and request metadata. Its own policies govern the requests it receives.

## Credentials and removal

Coronagraph stores provider keys and an optional proxy secret in a shared macOS Keychain item named `com.terencedotl.Coronagraph`. The signed XPC build uses a dedicated service to access it. The app may cache credentials in process memory. Quit the app to end the process.

Hiding a provider only changes the list. Use its key settings to remove a stored credential. Older Keychain entries under `com.yoonshi.PulseAtlas.ai` and `com.yoonshi.PulseAtlas.mihomo` can remain after migration for rollback. Review those separately in Keychain Access. Revoke compromised keys with the provider. Deleting the shared item affects all credentials and can allow legacy items to be imported again.

Removing an npm package or the app bundle leaves monitoring records and Keychain items in place. To remove history, quit the app and any standalone server, then back up any records you wish to keep before removing the history database, associated sidecar files and upgrade backups. Agent-owned data is managed by each agent.
