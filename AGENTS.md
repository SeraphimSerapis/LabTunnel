# AGENTS.md

LabTunnel is a macOS 14+ menu bar app in Swift (AppKit and SwiftUI) that manages one `ssh -L` process per saved tunnel, paired with a `labtunnel` CLI over a Unix socket.

## Verify

- `swift test` runs all offline tests.
- `./scripts/build-app.sh` assembles and signs `build/LabTunnel.app`. Run it after changing `scripts/`, `Resources/`, `Package.swift`, or `skills/`.

## Isolated dev run

Your installed LabTunnel is probably running. Isolate state and socket via `CFFIXED_USER_HOME` and start the app before the CLI:

```sh
export CFFIXED_USER_HOME=/tmp/labtunnel-dev
.build/debug/LabTunnel &
.build/debug/labtunnel-cli list
```

## Invariants

- **Process inspection**: `PIDRegistry` uses `sysctl(KERN_PROCARGS2)` and `proc_pidpath`, never `/bin/ps`. `PIDRegistry.isLabTunnelSSHArguments` matches flags produced by `Tunnel.sshArguments` (`-N`, `ControlPath=none`, `-L 127.0.0.1:` split or joined). Change both together.
- **Process ownership**: `TunnelManager.processExited` checks `runtime[id]?.process === process` before touching `pidRegistry` or `watchdog` so deliberate teardowns never race with recycled PIDs.
- **Connection identity**: `Tunnel.sameConnection` (`host`, `remoteHost`, `remotePort`, `localPort`, `useFreePortIfBusy`) and `TunnelFields.changesConnection` in `CLI.swift` must stay identical.
- **Canonical keys**: `Tunnel.normalizedKey` (trimmed, lowercased) governs name uniqueness, group matching, and handler target lookup (`"Straße"` vs `"straße"`).
- **Watchdog FD safety**: One shared `/bin/sh` `Watchdog` sets `IFS=' '` and fires on lifeline EOF; spawn children through `Process` so no extra FDs leak.
- **Traffic monitor**: One lazy `/usr/bin/nettop` PTY runs only while a tunnel is connected; close the slave FD in the parent right after `process.run()`. Call `TrafficCounter.pauseRates()` on `nettop` restarts and `endSession()` only when `ssh` exits so cumulative kernel counters are never double-counted.
- **IPC & single instance**: `InstanceLock` (`flock` in `Sources/LabTunnelControl/UnixSocket.swift`) and `ControlClient.isRunning()` enforce one instance per `0700` data directory. `ControlServer.stop()` unlinks the socket only when `listenSource != nil`, fast-paths `ping`, and clamps `wait` timeouts (`<= 86400s`).
- **Persistence & protocol compatibility**: Decode new `Tunnel` fields with `decodeIfPresent` + defaults in `init(from:)`. Keep `Protocol.swift` additive, and ensure `CLI` `--json` exits (`connect`, `open`, `UsageError`) emit `ok: false` with `code` and `error`. Update `CLI.usage`, `skills/labtunnel/SKILL.md`, and `README.md` together when CLI contracts change.
- **Module boundaries & UI**: Keep `LabTunnelControl` free of AppKit/SwiftUI. Build CLI as `labtunnel-cli` (`Contents/Helpers/labtunnel` in bundle) for case-insensitive APFS. Format ports as `String` + `Text(verbatim:)`, and drain child pipes continuously with `OutputTail`.
