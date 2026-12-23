#!/usr/bin/env python3
"""Capture ONLY Claude Code status-line metering into an explicitly selected JSON file.
Example: python3 /path/to/record-usage.py ~/Documents/claude-usage.json < status-line-input.json
For live updates, opt into Claude Code's statusLine command yourself, or tee its structured
stdin to this program alongside your existing formatter; this collector prints no UI text.
The helper never installs hooks, scans transcripts, calls APIs, or handles credentials.
context_window totals describe the latest response's context, NOT cumulative billed tokens.
Retains only official 5h/7d subscription fields when provided; does not guess missing windows.
Source: https://code.claude.com/docs/en/statusline
"""
import argparse
import fcntl
import json
import math
import os
from pathlib import Path
import sys
import tempfile
import time

FORMAT = "coronagraph.claude-status.v1"
LIMIT = 8 * 1024 * 1024

def counter(n):
    if type(n) is not int or not 0 <= n <= (2**63 - 1):
        raise ValueError("missing or invalid token counter")
    return n

def metering(source, captured_at):
    sid = source.get("session_id")
    if not isinstance(sid, str) or not 0 < len(sid) <= 256:
        raise ValueError("missing or invalid session id")
    c = source.get("context_window", {})
    ci, co = counter(c.get("total_input_tokens")), counter(c.get("total_output_tokens"))
    counter(ci + co)
    row = {"session_id": sid, "context_window": {
        "total_input_tokens": ci, "total_output_tokens": co}}
    if type(captured_at) in (float, int) and 0 < captured_at < 32_503_680_000:
        row["observed_at"] = captured_at
    model = source.get("model") or {}
    if isinstance(model, dict) and isinstance(model.get("id"), str):
        row["model"] = {"id": model["id"][:256]}
    cost = (source.get("cost") or {}).get("total_cost_usd")
    if type(cost) in (float, int) and math.isfinite(cost) and cost >= 0:
        row["cost"] = {"total_cost_usd": cost}
    quota = source.get("rate_limits")
    if isinstance(quota, dict):
        windows = {}
        for key in ("five_hour", "seven_day"):
            if not isinstance(bucket := quota.get(key), dict):
                continue
            window = {}
            used, reset = bucket.get("used_percentage"), bucket.get("resets_at")
            if type(used) in (float, int) and 0 <= used <= 100:
                window["used_percentage"] = used
            if type(reset) in (float, int) and 0 < reset < 32_503_680_000:
                window["resets_at"] = reset
            if window:
                windows[key] = window
        if windows:
            row["rate_limits"] = windows
    return row

def collect(source, destination):
    row = metering(source, time.time())
    sid = row["session_id"]
    target = Path(destination).expanduser()
    if target.suffix.lower() != ".json" or not target.parent.is_dir() or target.is_symlink():
        raise ValueError("choose a JSON path in an existing directory")
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    with os.fdopen(os.open(str(target) + ".lock", flags, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if target.exists():
            if target.stat().st_size > LIMIT:
                raise ValueError("existing snapshot is too large")
            with target.open() as fh:
                previous = json.load(fh)
            if previous.get("format") != FORMAT or not isinstance(previous.get("sessions"), list):
                raise ValueError("refusing to overwrite an unrelated file")
            rows = [metering(old, old.get("observed_at")) for old in previous["sessions"]]
        else:
            rows = []
        # Replacement avoids double counting on redraws. Keep the newest 1000 sessions.
        rows = [row] + [r for r in rows if r["session_id"] != sid][:999]
        fd, tmp = tempfile.mkstemp(prefix=".coronagraph-", dir=target.parent)
        try:
            with os.fdopen(fd, "w") as out:
                json.dump({"format": FORMAT, "sessions": rows}, out, allow_nan=False)
            os.replace(tmp, target)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", help="explicit output JSON path (no default)")
    args = parser.parse_args()
    try:
        raw = sys.stdin.buffer.read(1024 * 1024 + 1)
        if len(raw) > 1024 * 1024:
            raise ValueError("status payload too large")
        collect(json.loads(raw), args.output)
    except (ValueError, TypeError, OSError, KeyError, AttributeError, OverflowError) as error:
        sys.exit("Could not record status-line counters: " + str(error))
