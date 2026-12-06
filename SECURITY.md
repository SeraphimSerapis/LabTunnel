# Security policy

## Report a vulnerability

Report security issues privately via GitHub's [vulnerability reporting form](https://github.com/SeraphimSerapis/LabTunnel/security/advisories/new) with the commit, macOS version, and reproduction steps. Do not open public issues for security bugs. Fixes land on `main`.

## Security model

LabTunnel trusts processes running as your macOS user:

- Tunnels bind `127.0.0.1` only, blocking network access from other machines (other local macOS users on the same Mac can still reach loopback ports).
- `control.sock` lives inside a `0700` directory with mode `0600`, allowing any process running as your user to manage tunnels.
- LabTunnel never stores passwords or private keys; `ssh` runs with `BatchMode=yes` using your `ssh-agent` and `~/.ssh/config`.
- Validation rejects control characters, newlines, leading `-`, and invalid IPv6/host characters in `host` and `remoteHost`, and passes `host` to `ssh` after `--` to prevent `ssh` option injection.
