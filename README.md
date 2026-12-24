<h1 align="center">
  <img src="docs/banner.png" alt="LabTunnel" width="800">
</h1>

<p align="center">
  <a href="https://github.com/SeraphimSerapis/LabTunnel/releases/latest"><img src="https://img.shields.io/github/v/release/SeraphimSerapis/LabTunnel" alt="Latest release"></a>
  <a href="https://github.com/SeraphimSerapis/LabTunnel/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20silicon-black?logo=apple" alt="macOS 14+ on Apple silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
</p>

LabTunnel is a macOS menu bar app that forwards ports on an SSH host to `127.0.0.1` on your Mac. It ships with a `labtunnel` CLI and an agent skill so scripts and coding agents manage the same tunnels as the UI.

> [!NOTE]
> **For AI agents.** Follow [skills/labtunnel/SKILL.md](skills/labtunnel/SKILL.md) to operate LabTunnel. Read [AGENTS.md](AGENTS.md) before changing code.

## Quick start

1. Download `LabTunnel-<version>.zip` from the [latest release](https://github.com/SeraphimSerapis/LabTunnel/releases/latest), unzip it, and move `LabTunnel.app` to `/Applications`.
2. Open `LabTunnel.app` (it appears only in the menu bar).
3. In the gear menu, choose **Set Up CLI & Agent Skill…** to symlink `~/.local/bin/labtunnel` and install `~/.agents/skills/labtunnel/SKILL.md`.
4. Add and open a tunnel (using any host `ssh` reaches without prompts):

   ```sh
   labtunnel add --name Grafana --host homelab --remote-port 3000 --connect
   labtunnel open Grafana
   ```

## Requirements

- Mac with Apple silicon running macOS 14 Sonoma or later.
- Non-interactive SSH auth (`BatchMode=yes`): use SSH keys or `ssh-agent`, and run `ssh <host>` once in Terminal to accept host keys.
- Xcode 15+ or Command Line Tools if building from source.

## Install from source & uninstall

```sh
git clone https://github.com/SeraphimSerapis/LabTunnel.git
cd LabTunnel
./scripts/install.sh   # builds release app, signs, copies to /Applications (or DEST=...), runs setup
```

To upgrade a release install, quit LabTunnel, replace `/Applications/LabTunnel.app`, reopen it, and re-run **Set Up CLI & Agent Skill…** to refresh the skill.

To uninstall, turn off **Launch at Login**, quit LabTunnel, and delete `/Applications/LabTunnel.app`, `~/.local/bin/labtunnel`, `~/.agents/skills/labtunnel/`, and `~/Library/Application Support/LabTunnel/`.

## Menu bar app

Click the menu bar icon and press `Cmd+N` (**Add Tunnel**). When 6 or more tunnels exist (or on `Cmd+F`), a search bar filters by name, host, remote host, group, or port.

| Field | Behavior |
| --- | --- |
| Name | Unique tunnel label (case-insensitive). |
| Group | Optional section header with group connect/disconnect controls. |
| Host | SSH destination (`~/.ssh/config` alias, hostname, or `user@host`), with config suggestions. |
| Remote port | Target port on the SSH side. |
| Local port | Port on `127.0.0.1` (defaults to remote port). |
| Remote bind | Under **Advanced**. Target host from the SSH host's view (defaults to `127.0.0.1`). |
| Type | `HTTP`, `HTTPS` (adds **Open in Browser** / **Copy URL**), or `TCP` (**Copy Address**). |
| Free port fallback | Picks the next free local port if busy. Keep off for fixed OAuth redirect URIs. |
| Connect on launch | Connects at app start (pair with **Launch at Login** in the gear menu). |

| Dot | State |
| --- | --- |
| Gray | Off. |
| Orange | Connecting or reconnecting after a drop. |
| Green | Connected. |
| Yellow | Connected, but nothing answers on the remote port. |
| Red | Failed (row shows the `ssh` error). |

Connected rows display payload bytes sent/received and live transfer rates across automatic reconnects.

## CLI

`labtunnel` talks to the running app over a Unix socket and starts the app in the background if needed. Target tunnels by case-insensitive name, id, or id prefix (4+ chars); pass `--` before names starting with `-`. Run `labtunnel help` (or `-h`) for full command flags.

```sh
labtunnel list [--group G] [--json]
labtunnel status [TUNNEL...] [--group G] [--json]
labtunnel add --name Grafana --host homelab --remote-port 3000 --connect --json
labtunnel update Grafana --local-port 4000
labtunnel open Grafana [--no-connect] [--timeout 20]
labtunnel connect Grafana | --group G | --all [--no-wait] [--timeout 20]
labtunnel disconnect|recheck Grafana | --group G | --all
labtunnel remove Grafana
labtunnel hosts | doctor | version [--json]
```

With `--json`, every command outputs one JSON object with `ok`, `tunnels[]`, and (on failure) `error` and `code`.

| Exit code | Meaning | JSON `code` |
| --- | --- | --- |
| 0 | Success | |
| 1 | Other error | `internal` |
| 2 | Invalid usage, bad value, or duplicate name | `usage`, `invalid`, `exists` |
| 3 | Unknown or ambiguous tunnel | `not_found`, `ambiguous` |
| 4 | App unreachable | `unreachable` |
| 5 | Connect failed or timed out | `connect_failed`, `timeout` |

## Architecture & data files

- **One `ssh -N` per tunnel**: disables `ControlMaster` (`ControlPath=none`) so LabTunnel owns each child lifetime, binds `127.0.0.1:<local>:<remote-host>:<remote>`, and checks remote reachability on connect.
- **Auto-reconnect**: retries dropped connections with 1s, 2s, 4s, 8s, 16s, 30s backoff and restarts immediately on wake or `NWPathMonitor` network recovery.
- **Crash cleanup & single instance**: one shared `/bin/sh` lifeline watchdog stops active tunnels if the app crashes; `ssh-pids.json` reaps leftovers on next launch; `instance.lock` (`flock`) enforces one instance per data directory.
- **Traffic accounting**: one lazy `/usr/bin/nettop` PTY filtered to `ssh` monitors loopback bytes only while at least one tunnel is connected (1s while the popover is open, 5s while closed).

State lives in `~/Library/Application Support/LabTunnel/` (`0700`): `tunnels.json`, `ssh-pids.json`, `instance.lock`, and `control.sock` (`0600`).

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `Host key verification failed.` | Run `ssh <host>` once in Terminal to accept the key. |
| `Permission denied (publickey)` | Load your key (`ssh-add --apple-use-keychain <key>`). Verify `ssh -o BatchMode=yes <host> true`. |
| `Local port N is already in use.` | Check `lsof -nP -iTCP:N -sTCP:LISTEN`, pick another port, or enable free-port fallback. |
| Yellow dot | Nothing accepts connections on `<remote-host>:<remote>` on the remote host. |
| `LabTunnel is not reachable` (4) | Open `LabTunnel.app` once, or run `labtunnel doctor` to inspect socket and agent health. |
| Launch at Login stays off | Move `LabTunnel.app` to `/Applications` and approve it under System Settings > Login Items. |

## Development

```sh
swift build                   # debug build
swift test                    # unit and integration tests (offline)
./scripts/build-app.sh        # assemble and sign build/LabTunnel.app
```

| Path | Contents |
| --- | --- |
| `Sources/LabTunnel/` | Menu bar app, tunnel lifecycle, `ssh`/`nettop`/watchdog management, socket server. |
| `Sources/LabTunnelCLI/` | `labtunnel` CLI parser, runner, and formatters. |
| `Sources/LabTunnelControl/` | Shared wire protocol, `UnixSocket`, `InstanceLock`, `ControlClient`, and `AgentSetup`. |
| `Tests/LabTunnelTests/` | Offline XCTest suites (`ModelAndEngineTests`, `ManagerAndControlTests`, `CLITests`, `FuzzTests`). |
| `skills/labtunnel/` | Agent skill bundled into the app. |
| `scripts/`, `Resources/` | Build, install, sign, notarize, release, icon/banner scripts, and plist/icns. |

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). LabTunnel is released under the [MIT License](LICENSE).
