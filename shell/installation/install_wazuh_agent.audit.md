# install_wazuh_agent 1.1.0 audit

## AUDIT STATUS

REVIEW — Linux integration tests and live enrollment have not been run.

## SUMMARY

- Installs only the selected RC3 x86_64/amd64 artifact, not a repository candidate.
- Reads the agent name from `hostname`; does not accept an override.
- Reads the token from `/root/.config/tsl3/wazuh-enrollment.token` by default.
- Tries official staging first, then the loader's `fetch_file` mirror.
- Verifies a pinned SHA-256 for both sources before inspecting/installing the package.
- Refuses existing `/opt/wazuh`, `/var/ossec`, and installed agent packages.

## LOADER COMPLIANCE / HEADER

Uses the official bootstrap, identity, logging, root/binary/OS/regex helpers,
`fetch_file`, dry-run helper, and chained EXIT reporting. Author: a.pourabbas.

## SECURITY / INPUT VALIDATION / LOGGING

Tokens are not command arguments and package output is suppressed. Token files
must be root-owned, regular, non-symlink files with mode 400 or 600 and a bounded
single-line value. Environment credentials remain visible to privileged process
inspection; this does not protect secrets against root. The source token file is
retained. Loader logs/reports remain enabled, including during dry-run.

Package digests pin the bytes retrieved over HTTPS from the official staging
host; they are not a claim that a separate publisher signature was verified.
The fallback must contain byte-identical files. No signature checks are disabled.

## ERROR HANDLING / DEPENDENCIES

Checks critical command statuses, uses standard exit codes, a private temporary
workspace, an exclusive installation lock, and signal/EXIT cleanup. No Wazuh
repository is added. APT packages are held; RPM upgrade policy is unchanged.

## SHELLCHECK

ShellCheck 0.11.0: `shellcheck -x shell/installation/install_wazuh_agent.sh` clean.

## PRACTICAL TESTS

Tests below used Git Bash on Windows and mocked loader/network/package commands.
They are unit checks, not proof of a successful Linux installation.

| Test | Expected / actual | Exit | Terminal / log | Status |
| --- | --- | --- | --- | --- |
| `bash -n` | Valid Bash syntax | 0 | No diagnostics / N/A | PASS |
| `--help`, `--version` with mock loader | Usage and 1.1.0 | 0 | Correct output / N/A | PASS |
| Removed `--agent-name` option | Usage error | 2 | Safe error / N/A | PASS |
| Default token selection | Protected default path selected | 0 | No secret printed / N/A | PASS |
| OS-family package selection | Fixed DEB/RPM filenames | 0 | N/A / N/A | PASS |
| Official download succeeds | Mirror not called | 0 | Mock messages / N/A | PASS |
| Official network failure | Mirror called | 0 | Mock messages / N/A | PASS |
| Official checksum mismatch | Mirror called | 0 | Mock messages / N/A | PASS |
| Mirror checksum mismatch | Stop before install | 1 | Safe error / N/A | PASS |
| DEB identity/architecture | Accept wazuh-agent amd64 | 0 | Mock messages / N/A | PASS |
| Root/permissions, real dry-run, missing binaries | Linux environment required | N/A | N/A | NOT RUN |
| RPM/DEB installation, repeats, concurrency, connectivity | Disposable systemd hosts required | N/A | N/A | NOT RUN |
| Remote execution and real log/report verification | Linux environment required | N/A | N/A | NOT RUN |

## RECOMMENDED ACTIONS

Test on disposable Debian/Ubuntu and RHEL-compatible systemd hosts, including
token permissions, both download paths, pre-existing source installation,
service startup, and actual RC3 manager enrollment before production rollout.
