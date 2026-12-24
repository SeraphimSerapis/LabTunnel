# AGENTS.md

LabTunnel is a macOS 14+ menu bar app in Swift 6 (AppKit and SwiftUI) that manages one `ssh -L` process per saved tunnel, paired with a `labtunnel` CLI over a Unix socket.

## Verify

Checks run locally via `.githooks/pre-commit` (`git config core.hooksPath .githooks`), which runs `swift test` and `SIGN_IDENTITY=- ./scripts/build-app.sh`.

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

- **Process inspection**: `PIDRegistry` uses `sysctl(KERN_PROCARGS2)` (parsed via `parseProcArgs2`) and `proc_pidpath`, never `/bin/ps`. `PIDRegistry.isLabTunnelSSHArguments` matches flags produced by `Tunnel.sshArguments` (`-N`, `ControlPath=none`, `-L 127.0.0.1:` split or joined). Change both together. `reapOrphans()` and `clear()` skip disk writes when the file is missing or already `[]`.
- **Process ownership**: `TunnelManager.processExited` checks `runtime[id]?.process === process` before touching `pidRegistry` or `watchdog` so deliberate teardowns never race with recycled PIDs. `TunnelManager.save(_:)` skips `persist()` on no-op edits (`old == tunnel`), and `NWPathMonitor` runs lazily only while at least one tunnel is active.
- **Connection identity**: `Tunnel.sameConnection` (`host`, `remoteHost`, `remotePort`, `localPort`, `useFreePortIfBusy`) and `TunnelFields.changesConnection` in `CLI.swift` must stay identical.
- **Canonical keys**: `Tunnel.normalizedKey` (trimmed, lowercased) governs name uniqueness, group matching, and handler target lookup (`"Straße"` vs `"straße"`).
- **Watchdog FD safety**: One shared `/bin/sh` `Watchdog` sets `IFS=' '`, waits via `DispatchSemaphore` on `stop()`, and fires on lifeline EOF; spawn children through `Process` so no extra FDs leak.
- **Traffic monitor**: One lazy `/usr/bin/nettop` PTY (passing `-p ssh` when using `/usr/bin/ssh`) runs only while a tunnel is connected, polling at 1s with the popover open and 5s while closed, suppressing redundant idle zero-delta dispatches via `TrafficStreamFilter`, and closing the slave FD in the parent right after `process.run()`. Call `TrafficCounter.pauseRates()` on `nettop` restarts (including interval switches) and `endSession()` only when `ssh` exits so cumulative kernel counters are never double-counted.
- **IPC & single instance**: `InstanceLock` (`flock` in `Sources/LabTunnelControl/UnixSocket.swift`) and `ControlClient.isRunning()` enforce one instance per `0700` data directory. `ControlServer` sets `FD_CLOEXEC` on accepted client FDs; `stop()` unlinks the socket only when `listenSource != nil`, fast-paths `ping`, and clamps `wait` timeouts (`<= 86400s`).
- **Persistence & protocol compatibility**: Decode new `Tunnel` fields with `decodeIfPresent` + defaults in `init(from:)`. Keep `Protocol.swift` additive (`ByteFormat.clampedRate` clamps non-finite/negative/extreme rates), and ensure `CLI` `--json` exits (`connect`, `open`, `UsageError`) emit `ok: false` with `code` and `error`. Update `CLI.usage`, `skills/labtunnel/SKILL.md`, and `README.md` together when CLI contracts change.
- **Module boundaries & UI**: Keep `LabTunnelControl` free of AppKit/SwiftUI. Build CLI as `labtunnel-cli` (`Contents/Helpers/labtunnel` in bundle) for case-insensitive APFS. Format ports as `String` + `Text(verbatim:)`, drain child pipes continuously with `OutputTail` (`deinit { close() }`), and release `popover = nil` in `popoverDidClose(_:)` to drop the idle SwiftUI view graph. `SSHConfig.loadHosts` reads regular files only (2 MB / 256-file caps).
