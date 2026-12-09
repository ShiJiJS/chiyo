# SSH session transport contract

Implements #146 as revised by T2–T4 (#150, #151, #152) and [ADR0034](../adr/0034-app-hub-and-session-token.md).

## Ownership

- Common/Mac chat owns `packages/info_cli/lib/ssh_session*.dart` except
  `ssh_session_windows.dart`, `chiyo_ssh.dart`, shared CLI/host/core/server wiring,
  common tests, and this document.
- Windows chat owns `packages/info_cli/lib/ssh_session_windows.dart`,
  `packages/info_cli/windows/ssh_session/`,
  `packages/info_cli/test/ssh_session_windows*_test.dart`, and dedicated Windows
  build scripts. Request common changes instead of duplicating the state machine.
- Integration chat owns the approved specification, final approval UI and
  compatibility review, and integration.

## Platform API

`ssh_session_transport.dart` defines `SshTransportLauncher.start(SshTransportLaunch)`
returning `SshTransportProcess`. Launch contains the exact OpenSSH executable,
arguments, nonsecret environment, and a login challenge handler. No password is a
launch argument or environment value.

The process exposes `Stream<List<int>> output` (SSH PTY stdout),
`diagnostics` (SSH stderr), `Future<int> exitCode`, `send(List<int>)`,
`closeInput()`, and `terminate()`. Common code serializes protocol writes, frames
commands with random POSIX shell `START`/`END` markers, and filters known secrets
from returned output. Platform code must not parse terminal prompts, retry, enqueue
commands, or recognize output markers. It releases the private ASKPASS endpoint on
termination.

`SshLoginChallenge` binds a challenge ID and password prompt category to the
verified SSH child process identity. Both password and `keyboard-interactive`
login challenges are supported with three guards in the native ASKPASS helper:
at most one password response per handshake (`ssh_login_challenge_repeated` on
subsequent prompts), prompt keyword allowlist/blocklist (`ssh_login_challenge_unsupported`
on 2FA/OTP/passphrase/password-change prompts), and strict host key verification
(`StrictHostKeyChecking=yes`).

Windows exports `WindowsSshTransportLauncher`; its constructor may require an
explicit bundled helper path. It must run without a foreground terminal. Exact
Dart declarations are in `ssh_session_transport.dart`.

## Native PTY shell and zero remote helper

`sshSessionLaunch` opens a persistent remote PTY login shell (`ssh -tt`, `TERM=dumb`)
directly through system OpenSSH with zero remote Python or Bash dependency, supporting
standard Linux, macOS, OpenWrt (`ash`), and minimal Alpine (`sh`) targets. User
`~/.ssh/config`, `ProxyJump`, `ProxyCommand`, and `ssh-agent` remain enabled;
`IdentitiesOnly=yes` is added only for `--auth publickey` launches.

Each `run` wraps a single POSIX shell command block between random nonce markers
(`__CHIYO_START_<nonce>__` and `__CHIYO_END_<nonce>__:<exitCode>__`) so working
directory (`cd`) and shell environment (`export`) persist across runs while exit
codes and output boundaries are parsed reliably on the local host. Interactive
prompts (`y/n`) accept bounded `input`, and `interrupt` sends `Ctrl+C` (`0x03`)
with a bounded exit-code probe.

## sudo gate (`sudo -S -p`)

When a run is paired with an approved `sudo` credential (`--sudo-request`), the
session host strips a leading `sudo` keyword, rejects unquoted compound shell
operators (`;`, `&&`, `||`, `|`, `<`, `>`), and wraps the single command as
`sudo -S -p "__CHIYO_SUDO_<nonce>__" <command>`.

The local PTY state machine watches for that exact random prompt nonce and writes
the password followed by `\n` at most once (re-checking live authorization immediately
before sending, cancelling with EOF `0x04` on any second prompt, and skipping password
delivery entirely when remote `sudo` is cached). All returned output passes through
`CredentialOutputFilter` so terminal echo never leaks the password into Agent context.

## Common responsibilities

Common code owns controller/library/device binding, live authorization checks,
ready/busy/draining/closed/lost, operation digests and deduplication, bounded secret
filtering, and cursor gaps. CLI exit does not close the resident host. Revocation
rejects run/input/credential but permits the original controller to query,
interrupt, or close; an existing run may finish naturally. Lost transports never
reconnect or replay, and unfinished runs become unknown.

## Authentication regression fixture

`ssh_session_authentication_test.dart` uses the self-made loopback
`scripts/qa/ssh-session-fixture/keyboard_interactive.py`, an isolated Python with
Paramiko, the built native helper, and real system OpenSSH. From
`packages/info_cli`, set `CHIYO_SSH_TEST_HELPER` and
`CHIYO_SSH_AUTH_TEST_PYTHON` to those absolute executables, then run
`dart test test/ssh_session_authentication_test.dart`. It skips when either
explicit prerequisite is absent. `ssh_session_launch_test.dart` separately checks
OpenSSH's actual config parsing for material paths containing spaces and literal
percent characters.
