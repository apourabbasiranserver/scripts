---
name: tsl3_scripting_standards
description: Standards and audit process for Tech Support L3 Bash scripts - writing, reviewing, fixing, testing and auditing scripts that use the TSL3 loader. Use for any Bash script in the tsl3/scripts repository.
---

# TSL3 Bash Scripting Standards & Audit Skill

Official standard for the Tech Support L3 team. It covers writing new scripts, auditing existing ones, fixing them, and the final decision (PASS / REVIEW / REJECT).

Repository: `https://git.greenweb.ir/tsl3/scripts`

| Path | Content |
|---|---|
| `/` (root) | Scripts |
| `lib/loader.sh` | The official loader (the only loader allowed) |
| `files/` | Support files used by scripts |

Raw base URL: `https://git.greenweb.ir/tsl3/scripts/-/raw/main/`

Scripts are usually executed **remotely** (`curl ... | bash` or `bash <(curl ...)`), so every rule below must work without a local copy of the script.

## 1. Mandatory structure

Order is fixed:

```text
Shebang -> Script identity -> Loader -> log_start -> Header -> Argument parsing -> Validation -> Execution
```

Rules:

- Shebang is `#!/usr/bin/env bash`.
- Declare `TSL3_SCRIPT_NAME` immediately after the shebang, before loading the loader. Its value must be the script filename without the `.sh` suffix and must match the `Script` header field. This explicit identity is required for correct log names during remote execution.
- The loader is loaded immediately after this identity declaration with the **standard bootstrap block** below, then `log_start` is called.
- Never reimplement anything the loader already provides (logging, root check, panel/OS/web server detection, IP validation, binary check, file download, dry-run). Reimplementation is **CRITICAL**.
- Never assume a loader function exists. Read `lib/loader.sh` first and use only what is defined there. If the file cannot be fetched (the Git server may block automated access), ask the user to provide it instead of guessing.
- `set -euo pipefail` is **not mandatory**. If a script uses it, it must be deliberate, and the script must still log failures through `echo_error` (the loader traps `EXIT`). Unchecked critical commands in scripts without `set -e` are a finding (MEDIUM).

### Standard bootstrap block

Every script starts with exactly this block (only the shebang line comes before it):

```bash
#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="<script_name>"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start
```

Why this form and not `source <(curl ...)`:

- With `source <(curl ...)` a failed download gives an empty file, `source` succeeds, and the script keeps running without any loader function. The block above stops with exit code 3 instead.
- It does not use `eval`.
- It works the same for local runs, `bash <(curl ...)` and `curl ... | bash`.
- `TSL3_SCRIPT_NAME` is mandatory because `$0` is not a reliable filename during remote execution. The loader validates this value and uses it for both the log filename and start/end messages. For example, `TSL3_SCRIPT_NAME="create_backup_user"` produces `create_backup_user_YYYY-MM-DD_HH-MM-SS.log` rather than `remote_script_...`.
- The script identity declaration is the only permitted script-specific variable before the loader; it is part of the official bootstrap block.

Rules:

- This is the only place where plain `echo` to stderr is allowed before the loader exists.
- Any other way of loading the loader (copy of the loader inside the script, a different URL, a local path) is **CRITICAL**, because the script would not match the official logging, exit codes and helpers.
- Omitting `TSL3_SCRIPT_NAME`, or setting it to a value that does not match the script filename/header, is **MEDIUM** because logs may be mislabeled or fall back to `remote_script`.
- Security note: the loader runs with the privileges of whoever runs the script (often root), so write access to `main` is effectively remote code execution on all servers. Keep branch protection on `main` and require review for `lib/loader.sh`. For sensitive scripts, replace `main` in the URL with a tag (for example `v1.0.1`) to pin the loader version.

## 2. Header (required in every script)

There is no README per script, so the header is the documentation. All fields below are required unless marked optional. Comments and text are English only.

```bash
#!/usr/bin/env bash
# ==========================================================
# Script      : <file name>
# Description : <what it does, 1-3 lines>
# Team        : Tech Support L3
# Author      : <AUTHOR_NAME>
# Version     : <MAJOR.MINOR.PATCH>
# Usage       : <command line with all options>
# Options     : <each option and its meaning>
# Requires    : <binaries, root or not, control panel, OS>
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : <files fetched from files/ folder, or "none"> (optional)
# Changelog   : see git history
# ==========================================================
```

- `Team` is always the fixed text `Tech Support L3`.
- `Author` is a real name, never a placeholder.
- `Version` is Semantic Versioning (`1.2.0`). Bump MAJOR for breaking changes in options or behavior, MINOR for new features, PATCH for fixes. The version must be defined as a variable (`SCRIPT_VERSION="1.2.0"`), matched with the header, and printed by `-V` / `--version` and logged at start via `echo_info`.
- The changelog is taken from git, so do not duplicate it in the file.
- `-h` / `--help` is required and must print Usage and Options.

Missing header, missing Author or missing Version is **HIGH**. Header version differing from `SCRIPT_VERSION` is **MEDIUM**.

## 3. Logging

- All operational output goes through the loader functions: `echo_info`, `echo_success`, `echo_warning`, `echo_error`, `echo_notice`, `echo_trace`, `echo_message`, `echo_log_only`, `echo_no_log`, `log_separator`.
- Plain `echo` or `printf` for status or error messages is **MEDIUM**. Plain `echo` is fine for values returned from functions and for machine-readable output.
- Technical details that do not belong on the terminal go to `echo_log_only`.
- Levels: ERROR, WARNING, INFO, NOTICE, TRACE, SUCCESS, MESSAGE. Use ERROR only for real failures.
- `-v` / `--verbose` is optional; when present, it enables `echo_trace` output.
- Logs are written to `/var/log/IO_LOG/tsl3/`. For non-root runs, where that directory is not writable, the loader falls back to `/tmp/tsl3_<uid>/logs`.
- The log filename must start with the declared script name, not `remote_script`, for all scripts that follow the current bootstrap standard.
- Never log secrets (passwords, tokens, API keys, full cookies). Secret in log is **CRITICAL**.
- Do not call `log_end` manually; the loader traps `EXIT`.

## 4. Error handling and exit codes

Standard exit codes (defined in the loader):

| Code | Variable | Meaning |
|---|---|---|
| 0 | `TSL3_EXIT_OK` | Success |
| 1 | `TSL3_EXIT_ERROR` | General error |
| 2 | `TSL3_EXIT_USAGE` | Wrong or missing arguments |
| 3 | `TSL3_EXIT_DEPENDENCY` | Required binary or file missing |
| 4 | `TSL3_EXIT_PERMISSION` | Not enough privileges |

- Check every dependency up front with `check_binary` and exit with code 3.
- Use `require_root` when root is needed and exit with code 4 if it fails.
- Check the exit status of every command whose failure matters, log the reason with `echo_error`, and exit with the proper code.
- Quote every variable expansion. Use `local` inside functions.
- Cleanup of temp files uses `trap`. Do not replace the loader's `EXIT` trap; if you need cleanup, wrap it in a function and call the loader behavior from it, or chain it explicitly so `log_end` still runs.

## 5. Destructive operations

Deleting, overwriting, truncating, restarting services, killing processes, changing permissions or ownership recursively, and anything on production data are destructive.

- Support `--dry-run` that sets `TSL3_DRY_RUN=true`, and run the action through `run_or_dry`.
- Add a confirmation prompt or a `--yes` flag when the action cannot be undone and the script is meant to be run interactively.
- Never use `rm -rf` with a variable that can be empty. Validate it first.
- Destructive action without any control (dry-run, confirmation or strict validation) is **CRITICAL**. The author decides which control fits, and the audit must state why it is enough.

## 6. Input validation and security

- Validate every external input: arguments, environment variables, file content, command output used in decisions.
- Use loader validators where they exist (`check_ip`, `check_regex`). Domain and email validators are intentionally not in the loader; write a strict `check_regex` pattern in the script when needed.
- Forbidden with external input: `eval`, `bash -c "$var"`, `sh -c "$var"`, unquoted expansions in commands, building commands from strings. Violation is **CRITICAL**.
- No hardcoded secrets (**CRITICAL**). Read them from a protected file or environment, never from arguments (they show in `ps`).
- Least privilege: do not require root unless needed.
- Reject path traversal in any file name that comes from outside.

## 7. Temporary files

- Directory is `$TSL3_TMP_DIR` (`/tmp/tsl3/`, or `/tmp/tsl3_<uid>/` for a non-root user), created by the loader. Never hardcode the path, always use the variable.
- Create files with `mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX"`.
- Always remove temp files with `trap` cleanup. Predictable temp names are **MEDIUM**.

## 8. Network and support files

- HTTPS only. Every `curl` has `--connect-timeout` and `--max-time`; every `wget` has `--timeout`.

```bash
curl -fsS --connect-timeout 10 --max-time 30 "https://example.com"
```

- Support files are uploaded to the public `files/` folder of the repo. Use the loader function, not a custom download:

```bash
fetch_file "template.conf" "${TSL3_TMP_DIR}/template.conf"
fetch_file "tool.sh" "${TSL3_TMP_DIR}/tool.sh" "<sha256>"
```

- A checksum is **required** when the downloaded file is executed or sourced. It is optional for static data, but recommended.
- Never pipe a downloaded file straight into a shell inside a script.

## 9. Commenting

- English only. No other language in comments, log messages or help text.
- Every function has a header block:

```bash
# Function    : name
# Description : what it does
# Arguments   : $1 - ..., $2 - ...
# Returns     : exit status or printed value
```

- Inline comments explain **why**, not what. Complex pipes, regexes and arithmetic must be explained.
- Missing function headers are **LOW**; missing header on complex logic is **MEDIUM**.

## 10. Style

- Constants are UPPER_CASE, locals are lower_case, functions are snake_case.
- Script-specific globals must not collide with the loader's (`SCRIPT_NAME`, `LOG_FILE`, `TSL3_*`, `COLOR_*`), except for the required `TSL3_SCRIPT_NAME` declaration in the standard bootstrap block.
- Put logic in functions and use a `main` function called at the end with `"$@"`.
- Support remote execution: do not depend on `$0`, the script directory, or files next to the script.

## 11. ShellCheck

ShellCheck on the final version is mandatory.

```bash
shellcheck -x script.sh
```

Every finding is either fixed or documented with an inline `# shellcheck disable=SCxxxx` and a reason. Unexplained suppression is **MEDIUM**. Do not suppress security-related findings (quoting, injection).

## 12. Practical testing

A script cannot get PASS from code reading alone. Run the relevant tests on a safe host or a test environment.

Minimum, when relevant: Happy Path, Invalid Input, Missing Dependency, Permission Failure, `--help`, `--version`, `--dry-run` (for destructive scripts).

Add when relevant: Empty Input, Boundary Values, Network Failure, Command Failure, Unexpected Output, Repeated Execution, Concurrent Execution, Service Unavailable, Missing Configuration, Corrupt Input, Remote Execution (`curl | bash` style), and verification that the log filename starts with `TSL3_SCRIPT_NAME`.

Record each test with: Test, Command, Input, Expected, Actual, Exit Code, Terminal Result, Log Result, Status.

If a test environment is not available, the test is reported as **NOT RUN** with the reason, and the final result cannot be PASS.

## 13. Severity model

| Severity | Meaning | Default result |
|---|---|---|
| CRITICAL | Security issue or breaking a mandatory rule | REJECT |
| HIGH | Serious operational or engineering problem | REVIEW |
| MEDIUM | Robustness, maintainability or quality problem | REVIEW |
| LOW | Minor quality or documentation issue | REVIEW |

CRITICAL examples: no loader, no `log_start`, reimplementing loader features, hardcoded secret, secret in log, command injection, unsafe `eval`, no validation on sensitive input, uncontrolled destructive operation, `curl | sh` of unverified content inside a script.

## 14. Final decision

Exactly one of three: `PASS`, `REVIEW`, `REJECT`.

- **PASS**: no CRITICAL, loader rules followed, header complete, inputs validated, dependencies handled, logging standard, tests done, ShellCheck clean or explained, final version fully audited.
- **REVIEW**: no CRITICAL, but fixes are needed, tests are incomplete, or more verification is required.
- **REJECT**: at least one CRITICAL finding or a mandatory structural violation.

## 15. Process

New script:

```text
Requirements -> Loader capability review -> Implementation -> Static audit -> ShellCheck -> Security audit -> Practical tests -> Full final audit -> Decision
```

Existing script:

```text
Original -> Full audit -> Findings -> Correction -> ShellCheck -> Practical tests -> Full final audit -> Decision
```

After any correction, the **whole** final version is audited again (static, security, loader compliance, ShellCheck, tests). Only the audit of the final version counts.

Agent rules:

1. Understand requirements.
2. Read `lib/loader.sh` and list available functions.
3. Design, then implement.
4. Audit, run ShellCheck, run tests.
5. Fix and re-audit fully.
6. Never guess loader features. Never report PASS for an untested script.
7. When something is unclear (target OS, panel, destructive scope), ask before writing the script.

## 16. Audit report format

```text
AUDIT STATUS
SUMMARY
CRITICAL FINDINGS
HIGH FINDINGS
MEDIUM FINDINGS
LOW FINDINGS
LOADER COMPLIANCE
HEADER (Author, Version, fields)
SECURITY
INPUT VALIDATION
LOGGING
ERROR HANDLING
DEPENDENCIES
SHELLCHECK
PRACTICAL TESTS
RECOMMENDED ACTIONS
```

For corrected scripts also add: `ORIGINAL ISSUES`, `CORRECTIONS`, `RE-TEST RESULTS`, `FINAL AUDIT`.
