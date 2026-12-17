# install_wazuh_agent 1.3.9 audit

## 1.3.9 UPDATE

Source mode probes execution of a copied native `true` binary inside a private
workspace before installing dependencies or fetching source. Try /var/tmp first,
then /root if execution is denied (e.g. noexec); fail if both probes fail. Do not
change mounts, SELinux, or other security policy. Package mode retains /var/tmp
without requiring execution. Install destination remains /opt/wazuh. Cleanup
accepts only the two fixed private-workspace prefixes, with a non-symlink check;
EXIT/signal cleanup traps are installed before workspace selection. Retain all
1.3.8 fixes. Real Linux noexec/build integration NOT RUN. A successful native
probe does not guarantee all interpreters or build commands are policy-permitted.

## 1.3.8 UPDATE

On RPM systems, reuse an existing working python3 >= 3.6 with json/pathlib.
Otherwise request the /usr/bin/python3 file provider rather than the literal
python3 package name (EL8 may name it python36). Revalidate the interpreter after
dependency installation. Do not reset/enable modules, bypass modular filtering,
or change repositories. Dependency transaction errors now point to the actual
package-manager output rather than implying every failure is libstdc++-static.
Real EL8 provider resolution and Linux installation NOT RUN.

## 1.3.7 UPDATE

Request THREADS=1 rather than 2 in the vendor installer environment to reduce
source-build memory pressure. Retain all 1.3.6 compatibility patches. Reported
SIGKILL of cc1plus is consistent with OOM/resource enforcement, but needs host
kernel/resource-limit logs to confirm. This is a mitigation, not a memory
guarantee: nested dependency builds may have their own concurrency settings.
No swap, resource limits, or system services are modified. Linux build NOT RUN.

## 1.3.6 UPDATE

Add the conditional GNU GCC 8 `stdc++fs` link dependency to `sysinfo` in the
pinned data_provider CMake file. The reported 72% failure in sysinfo_test_tool
was not covered by the previous sync-protocol-only fix. PUBLIC linkage covers
the shared library and propagates the dependency to its consumers. Preserve
the NPM and sync protocol patches; do not disable inventory or test tools.
The transformation rejects an unexpected target shape and is idempotent.
GCC 9+ and non-GNU compilers are unchanged. Linux integration NOT RUN.

## 1.3.5 UPDATE

Retain the conditional GCC 8 filesystem link fix. Additionally replace the single
`NPM().getPackages(...)` factory call in modernPackageDataRetriever.hpp with
`NPM<>().getPackages(...)`: explicitly use the default PackageMetadataJsonReader
template argument instead of relying on class template argument deduction with
the defaulted constructor argument (rejected by the reported GCC 8 toolchain).
No package-inventory functionality is disabled. Reject unexpected call shapes;
the transformation is idempotent. Full Linux compilation remains NOT RUN.

## 1.3.4 UPDATE

After verifying the pinned source commit/version, apply a narrowly scoped local
CMake compatibility patch: link `agent_sync_protocol` PUBLIC to `stdc++fs` only
for GNU C++ versions 8.x. Consumers (including sync_protocol_test_tool) inherit
the filesystem link dependency. GCC 9+ and non-GNU compilers are unchanged.
Source is now pinned upstream plus this documented local build patch, not an
unmodified checkout. Patch rejects an unexpected target shape and is idempotent.
Actual linking on GCC 8 Linux hosts has NOT been tested.

## 1.3.3 UPDATE

Check both `g++` and CMake's default `c++` driver for a readable `libstdc++.a`
and successful static-runtime linking in the same cleared environment as the
vendor installer. Fail before source acquisition if either driver is unusable.
The `libstdc++-static` prerequisite introduced in 1.3.2 remains required on RPM.
No compiler symlinks or repository settings are changed. Linux integration NOT RUN.

## 1.3.2 UPDATE

RPM source-build prerequisites include `libstdc++-static`: Flatbuffers links its
compiler checks with `-static-libstdc++ -static-libgcc`. Before fetching Wazuh,
both OS families now compile/link (without executing) a small C++ program with
these flags in the private workspace. No repository is enabled automatically
when the static runtime package is unavailable. Linux integration NOT RUN.

## 1.3.1 UPDATE

Source mode now defaults to `EXTERNAL_SRC_ONLY=yes` in the vendor installer's
environment, avoiding prebuilt external archives incompatible with older linkers
(reported cJSON `.debug_info` decompression failures). `--source-deps prebuilt`
opts back into vendor prebuilt dependencies. This costs additional compilation
time and still requires a sufficiently recent compiler/CMake/toolchain. Proxy
CONNECT errors now have a specific diagnostic; proxy settings are not bypassed
or exposed. Real builds on the affected hosts have NOT been verified.

## 1.3.0 UPDATE (supersedes source-only descriptions below)

- Package mode is now default: fixed RC3 official staging RPM/DEB, installed via
  apt-get or dnf/yum into `/var/ossec`. `--method source` preserves the pinned
  source workflow in `/opt/wazuh`. No custom package is built.
- Package mode refuses an existing `/var/ossec`; both modes refuse existing
  `/opt/wazuh`, installed Wazuh agent packages and existing Wazuh units.
- No automatic fallback after package failure: a failed package transaction can
  leave files, enrollment or services behind. Source mode must be explicitly selected.
- RPM requires an official-key signature and digest verification, and local
  package signature checks are explicitly enabled. DEB relies on verified HTTPS
  and metadata inspection, NOT a pinned digest or independent signature. Neither
  package path currently uses the Git mirror. Post-install control revision must
  be `rc3`; metadata checks alone do not authenticate a DEB prerelease stage.
- Package deployment receives token and hostname in a private child environment;
  package output is suppressed. Package scripts may start services during the
  transaction; the final explicit service commands are not the only possible start.
- Package automatic upgrade policy is unchanged; no Wazuh repository is added.
- 1.3.0: Bash syntax, ShellCheck and diff checks pass. Mock parser/preview checks
  pass. Real apt/dnf/yum transactions, signatures, enrollment and coexistence have
  NOT been tested. Earlier source-only test results below are historical.

## AUDIT STATUS

REVIEW — Linux integration tests and live enrollment have not been run.

## SUMMARY

- Builds official Wazuh RC3 into `/opt/wazuh` using the vendor `install.sh`.
- Reads the agent name from `hostname`; does not accept an override.
- Reads the token from `/root/.config/tsl3/wazuh-enrollment.token` by default.
- Fetches commit `d474bba8f861e9f290fb032625ef4ad96898525a` over verified HTTPS
  and checks both Git object identity and `VERSION.json` (`5.0.0`, `rc3`).
- Allows `/var/ossec`; does not stop or target OSSEC services. Refuses existing
  `/opt/wazuh`, Wazuh agent packages and Wazuh agent/manager service definitions.
- Disables vendor service registration and active response; installs the vendor
  systemd template with `/opt/wazuh` substituted after successful enrollment.
- RPM/DEB mirror fallback was removed: those packages target `/var/ossec`.

## LOADER COMPLIANCE / HEADER

Uses the official bootstrap, identity, logging, root/binary/OS/regex helpers,
dry-run-aware service commands and chained EXIT reporting. Author: a.pourabbas.

## SECURITY / INPUT VALIDATION / LOGGING

Tokens are not command arguments; enrollment uses stdin and its output is suppressed. Token files
must be root-owned, regular, non-symlink files with mode 400 or 600 and a bounded
single-line value. Environment credentials remain visible to privileged process
inspection; this does not protect secrets against root. The source token file is
retained. Loader logs/reports remain enabled, including during dry-run.

Git commit pinning is not a claim of independent publisher signature verification.
The source build downloads additional vendor dependencies. This is not a fully
reproducible/offline build. The vendor installer runs in a cleared environment,
without the enrollment token. A localhost placeholder endpoint is replaced by
`wazuh-agent-auth` using the token's manager. The configured enrollment name is
explicitly set from the validated server hostname before enrollment.

## ERROR HANDLING / DEPENDENCIES

Checks critical command statuses, uses standard exit codes, a private temporary
workspace, an exclusive installation lock, and signal/EXIT cleanup. No Wazuh
repository is added. OS build dependencies are installed. Failed/partial installs
are retained for inspection; reruns refuse overlaying them. Source-built Wazuh is
not managed or held by APT/RPM. Compilation is limited to two jobs.

## SHELLCHECK

ShellCheck 0.11.0: `shellcheck -x shell/installation/install_wazuh_agent.sh` clean.

## PRACTICAL TESTS

Tests below used Git Bash on Windows and mocked network/host commands.
They are unit checks, not proof of a successful Linux installation.

| Test | Expected / actual | Exit | Terminal / log | Status |
| --- | --- | --- | --- | --- |
| `bash -n` | Valid Bash syntax | 0 | No diagnostics / N/A | PASS |
| Removed `--agent-name` option | Usage error | 2 | Safe error / N/A | PASS |
| `-y` and default token selection | Confirmation/default path selected | 0 | No secret printed / N/A | PASS |
| Invalid token | Rejected before enrollment | 1 | Suppressed / N/A | PASS |
| Full main preview with mocked host | No token read or build invoked | 0 | Mock messages / N/A | PASS |
| Wrong source commit | Rejected before checkout | 1 | Suppressed / N/A | PASS |
| Static coexistence guards | No OSSEC path refusal/package fallback; deletion/service takeover disabled | 0 | N/A / N/A | PASS |
| Root/permissions, real dry-run, missing binaries | Linux environment required | N/A | N/A | NOT RUN |
| Source compilation, repeats, concurrency, connectivity, OSSEC coexistence | Disposable systemd hosts required | N/A | N/A | NOT RUN |
| Remote execution and real log/report verification | Linux environment required | N/A | N/A | NOT RUN |

## RECOMMENDED ACTIONS

Test on disposable Debian/Ubuntu and RHEL-compatible systemd hosts, including
token permissions, compiler/CMake compatibility, dependency downloads, existing
Wazuh refusal, unchanged OSSEC files/services, service startup, SELinux behavior
for `/opt/wazuh`, and actual RC3 manager enrollment before production rollout.
Separate paths do not prove simultaneous operation; duplicate collectors/scans
may increase resource usage. OSSEC and Wazuh remain privileged host software.
