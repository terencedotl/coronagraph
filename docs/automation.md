# Script and Agent Integration

Coronagraph exposes recorded monitoring data through a command-line tool and an optional
local HTTP API. Both use the same history queries as the application, including its
application traffic attribution and coverage calculations. Neither starts another collector.

## Install the CLI

The npm tarball includes the CLI and an optional GUI installer. Installing the tarball adds `coronagraph` and `coronagraph-install-gui` to the npm bin directory. Run the installer explicitly to copy the bundled app. See the [installation instructions](../README.md#install).

Build the standalone executable with Xcode's Swift toolchain on an Apple silicon Mac running macOS 26 or later.

```sh
swift build -c release --scratch-path build/cli
mkdir -p "$HOME/.local/bin"
install -m 755 build/cli/release/coronagraph "$HOME/.local/bin/coronagraph"
```

Ensure `$HOME/.local/bin` is on `PATH`, or invoke `build/cli/release/coronagraph` directly.
The GUI application and CLI can be built and updated independently.

## CLI

```sh
coronagraph --help
coronagraph traffic summary --range today
coronagraph traffic applications --range yesterday
coronagraph traffic applications --range today --source mihomo
coronagraph traffic destinations --range today --app-id bundle:com.apple.Safari
coronagraph traffic trend --source interfaces --range last-24h
coronagraph resources cpu --range today
coronagraph resources memory --range month
coronagraph resources energy --only-battery true --range yesterday
coronagraph metrics latest
```

Use `--range today|yesterday|month|last-24h` or an explicit interval:

```sh
coronagraph traffic applications \
  --from '2026-11-28T00:00:00+08:00' \
  --to '2026-11-29T00:00:00+08:00'
```

Explicit timestamps must include a time zone and align to a minute. The end is exclusive.
The `last-24h` preset covers 1,440 minutes including the current minute, matching Statistics.
Presets use Coronagraph's configured history time zone, falling back to the current system
time zone if none is stored. The default range is today, except for `metrics latest`,
which defaults to the last 24 hours.

Successful queries write one JSON object to stdout and exit with status 0.
Errors write a diagnostic to stderr and exit with a nonzero status. An empty
result is not an execution error.

## Local HTTP API

Use the CLI directly for shell scripts and agents that can launch subprocesses.
Use the HTTP API when a client needs a persistent request endpoint, such as a local
dashboard. While the Coronagraph application is running, it automatically listens
on `$TMPDIR/pulseatlas.sock` (retained for compatibility) with owner-only permissions and same-user peer
validation. The listener remains idle until a request arrives. No terminal
process is required.

Call the API directly:

```sh
curl --unix-socket "$TMPDIR/pulseatlas.sock" \
  'http://localhost/v1/traffic/summary?range=today'

curl --unix-socket "$TMPDIR/pulseatlas.sock" --get \
  --data-urlencode 'from=2026-11-28T00:00:00+08:00' \
  --data-urlencode 'to=2026-11-29T00:00:00+08:00' \
  'http://localhost/v1/traffic/applications'
```

The `localhost` URL identifies the HTTP request; the transport is a Unix domain
socket, not TCP. Clients must support Unix sockets. The server handles one request
at a time, closes each HTTP connection after its response, and returns 400 for
invalid parameters, 404 for unknown routes, 405 for unsupported methods, 503 for
unavailable history, and 500 for unexpected query failures. Quitting the
application stops its listener and removes the socket.

To query recorded history over HTTP when the application is not running, use:

```sh
coronagraph serve
```

The standalone server prints its socket path as JSON. Stop it with Ctrl-C or
SIGTERM. A second server cannot replace an active listener. When the application
starts while a standalone server owns the default socket, it takes over after
the standalone server exits. An abandoned same-user socket can be recovered on
startup; ordinary files are never removed. A separate socket can be specified
with `coronagraph serve --socket /absolute/path.sock`.

## Query reference

Every route is a read-only HTTP GET. The HTTP query parameter names match CLI flag
names without the leading `--`. All endpoints accept the time range options.

| CLI | HTTP path | Result |
| --- | --- | --- |
| `traffic summary` | `/v1/traffic/summary` | Physical interface totals and coverage |
| `traffic applications` | `/v1/traffic/applications` | Application traffic estimate; `source=applications` (default), `processes`, or `mihomo` |
| `traffic destinations` | `/v1/traffic/destinations` | Fused application totals, known destinations and unattributed bytes; optional `app-id` |
| `traffic trend` | `/v1/traffic/trend` | Minute totals; `source=interfaces` (default), `applications`, `processes`, or `mihomo` |
| `resources cpu` | `/v1/resources/cpu` | CPU time, average CPU utilization, and CPU energy by application |
| `resources memory` | `/v1/resources/memory` | Average and peak memory from minute snapshots; legacy daily averages are separate |
| `resources gpu` | `/v1/resources/gpu` | Observed GPU activity and relative share by application |
| `resources energy` | `/v1/resources/energy` | CPU energy by application; optional `only-battery=true` |
| `resources battery` | `/v1/resources/battery` | Battery percentage, power source, and charging state samples |
| `resources utilization` | `/v1/resources/utilization` | Device-wide CPU, memory, and GPU utilization samples |
| `metrics latest` | `/v1/metrics/latest` | Last persisted utilization, battery, and physical traffic minute with their timestamps |

## Response contract

The CLI and HTTP API share the same JSON envelope. An example physical traffic
summary, with illustrative byte values:

```json
{
  "schema_version": 1,
  "endpoint": "traffic/summary",
  "range": {
    "start": "2026-11-28T00:00:00Z",
    "end": "2026-11-29T00:00:00Z"
  },
  "time_zone": "GMT",
  "as_of": "2026-11-29T02:00:00Z",
  "data": {
    "source": "interfaces",
    "total": { "down": 123456, "up": 23456 },
    "observed_seconds": 86400,
    "missing": [],
    "rows": [
      { "app": { "id": "", "name": "Total" }, "bytes": { "down": 123456, "up": 23456 }, "destinations": [] }
    ]
  }
}
```

- `as_of` is the query time, not a guarantee of data freshness. All timestamps in
  the JSON response are expressed in UTC. Check sample timestamps, coverage, and
  missing intervals when interpreting historical data.
- Byte counts are integer bytes, `cpu_seconds` is accumulated CPU time,
  `cpu_percent` uses 100% for one CPU core, `cpu_joules` is estimated CPU energy,
  and `memory_bytes` and `memory_peak_bytes` are in bytes.
- Device utilization and battery percentage are percentages. GPU activity has
  unconfirmed units and is not GPU execution time; GPU share is relative to the
  observed applications.
- Optional unavailable fields are omitted, not replaced by zero. A traffic
  response without recorded data has no `total` field. `missing` reports gaps
  within the elapsed portion of the requested range.
- Application traffic uses verified physical-interface socket deltas from new native
  samples and Mihomo's application records. Loopback, tunnel and unknown-interface
  bytes remain in the raw `--source processes` view rather than being treated as
  confirmed direct traffic. Legacy records without interface evidence retain the
  conservative fusion rule. Same-app overlapping estimates use the per-direction
  maximum. Proxy destinations and initiator evidence take precedence only in
  directions with proxy bytes.
- Merged application and destination queries group verified tool traffic under the
  initiating app after combining sources. A row's optional `executors` array lists
  the contributing tools. Each child has an `app`, `bytes`, and `destinations` field.
  Destination queries populate known targets per tool. The parent already includes
  the children. Subtract their bytes from the parent to obtain its remaining traffic.
  Filter destinations using the initiating app's `app-id`. Raw `processes` and
  `mihomo` application queries keep the executing program's identity. Records without
  observed ancestry retain their original attribution.
- For complete minutes covered by the interfaces and application collectors, the
  `link-unexplained` row contains the positive per-direction difference between
  the measured physical interface bytes and the fused application estimate,
  including any proxy residual. It is not proof of additional application traffic.
  The optional `reconciliation` object in merged application and trend queries
  reports fully observed minutes (including idle minutes), their physical bytes, the unexplained
  difference and the excess of estimates over measurements. Excess is not
  subtracted from application rows or offset against another minute. Do not add
  the application estimate to physical interface totals. Destination rows
  include explicitly unattributed bytes. The GUI groups unidentified traffic
  categories for display; the API retains their original IDs and byte counts.
- Only minute-based records appear as minute trend points. Legacy daily totals
  can contribute to whole-day summaries without being assigned to a minute.
- The API reads the persisted SQLite history in read-only mode. Each request opens
  a fresh read snapshot; it does not change the schema or write measurements.
  The GUI must run to collect new data. Buffered writes and minute sampling mean
  that `metrics latest` is not a live instantaneous reading.
