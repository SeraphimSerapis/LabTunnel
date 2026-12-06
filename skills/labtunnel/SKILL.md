---
name: labtunnel
description: Manage SSH port tunnels in the LabTunnel macOS menu bar app via the `labtunnel` CLI. Use to list, add, update, connect, open, recheck, or disconnect tunnels forwarding remote host:port services to `127.0.0.1`.
---

# LabTunnel

LabTunnel forwards `127.0.0.1:<local>` on this Mac to `<remote-host>:<remote>` (default `127.0.0.1:<remote>`) on an SSH host. The first CLI call launches `LabTunnel.app` if it is not running.

## Steps

1. **Inspect existing tunnels.** Run `labtunnel list --json`. Done when you know whether a matching tunnel already exists so you reuse it instead of adding a duplicate.
2. **Add if missing.** Run `labtunnel add --name <name> --host <ssh-host> --remote-port <port> --json`. Done when `ok` is `true`.
   - Run `labtunnel hosts --json` for `~/.ssh/config` aliases. Auth must succeed with `BatchMode=yes`.
   - Optional flags: `--local-port P` (defaults to remote port), `--remote-host ADDR` (bastion target), `--scheme http|https|tcp`, `--group G`, `--free-port`, `--connect-on-launch`.
3. **Connect and hand over URL.** Run `labtunnel connect <name> --json` (or `labtunnel open <name> --json` to connect and open the browser). Done when `state` is `connected`.
   - Give the user `url` (or `127.0.0.1:<activeLocalPort>` for `tcp`).
   - If `remote` is `notListening`, tell the user the remote port is closed and run `labtunnel recheck <name> --json` once the service starts.
4. **Disconnect when asked.** Run `labtunnel disconnect <name> --json` when the user confirms they are done.

## Commands

```sh
labtunnel list [--group G] [--json]
labtunnel status [TUNNEL...] [--group G] [--json]
labtunnel add --name N --host H --remote-port P [--local-port P] [--remote-host ADDR] [--scheme http|https|tcp] [--group G] [--connect-on-launch] [--free-port] [--connect] [--no-wait] [--timeout SECONDS] --json
labtunnel update TUNNEL [--name N] [--host H] [--remote-port P] [--local-port P] [--remote-host ADDR] [--scheme S] [--group G] [--[no-]connect-on-launch] [--[no-]free-port] [--no-wait] [--timeout SECONDS] --json
labtunnel remove TUNNEL... --json
labtunnel connect TUNNEL... | --group G | --all [--no-wait] [--timeout SECONDS] --json
labtunnel disconnect TUNNEL... | --group G | --all --json
labtunnel open TUNNEL [--no-connect] [--timeout SECONDS] --json
labtunnel recheck TUNNEL... | --group G | --all --json
labtunnel hosts|doctor|version --json
labtunnel setup
```

`TUNNEL` matches name (case-insensitive), id, or id prefix (4+ chars). Use `--` before names starting with `-`.

## Output & rules

- Every `--json` response includes `ok` and `tunnels[]` (`hosts` adds `hosts[]`, `version` uses `{ok, version, appVersion}`, `doctor` uses `{ok, checks[]}`). Failures return `ok: false`, `error`, and `code` (`usage`, `invalid`, `exists`, `not_found`, `ambiguous`, `unreachable`, `connect_failed`, `timeout`, `internal`).
- Tunnel fields: `state` (`idle`, `connecting`, `connected`, `reconnecting`, `failed`), `activeLocalPort`, `url`, `remoteHost`, `remote` (`listening`, `notListening`, `unknown`), `uptimeSeconds`, `traffic`.
- Exit codes: `0` ok, `1` error, `2` usage/invalid, `3` not found/ambiguous, `4` app unreachable, `5` connect failed/timeout.
- Never pass `--free-port` for OAuth/login flows whose redirect URI pins the local port.
- On auth or host-key failure, inspect `error` via `status` or run `labtunnel doctor --json`; for host-key prompts, ask the user to run `ssh <host>` once.
- Never `remove` saved tunnels unless asked. Tunnels bind `127.0.0.1` only.
