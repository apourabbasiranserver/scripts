#!/usr/bin/env python3
# v3 - TSL3 Loader integrated

import os
import re
import sys
import json
import stat
import socket
import logging
import tempfile
import ipaddress
import subprocess
import urllib.request
import urllib.parse
from datetime import datetime


# ==========================================================
# TSL3 LOADER BOOTSTRAP
# ==========================================================

LOADER_URL = (
    "https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
    "?ref_type=heads"
)


def run_with_tsl3_loader():
    """
    Bootstrap the TSL3 loader.

    The Python script is executed again by the Bash wrapper.
    The wrapper sources loader.sh, starts logging, captures
    Python stdout/stderr with tee, and preserves Python exit code.
    """

    if os.environ.get("TSL3_LOADER_BOOTSTRAPPED") == "1":
        return

    temporary_files = []

    try:
        # --------------------------------------------------
        # Make script accessible when invoked via /dev/fd
        # --------------------------------------------------

        script_path = os.path.abspath(__file__)

        if script_path.startswith(("/dev/fd/", "/proc/self/fd/")):
            fd, script_temp = tempfile.mkstemp(
                prefix="fix_backup_day_",
                suffix=".py"
            )

            with os.fdopen(fd, "wb") as destination:
                with open(__file__, "rb") as source:
                    destination.write(source.read())

            script_path = script_temp
            temporary_files.append(script_temp)

        # --------------------------------------------------
        # Find local loader.sh or download it
        # --------------------------------------------------

        configured_loader = os.environ.get("TSL3_LOADER_PATH", "")

        local_loader = os.path.join(
            os.path.dirname(os.path.abspath(__file__)),
            "loader.sh"
        )

        if configured_loader and os.path.isfile(configured_loader):
            loader_path = configured_loader

        elif os.path.isfile(local_loader):
            loader_path = local_loader

        else:
            result = subprocess.run(
                [
                    "curl",
                    "-kfsSL",
                    "--connect-timeout", "10",
                    "--max-time", "30",
                    LOADER_URL
                ],
                capture_output=True,
                text=True,
                check=True
            )

            loader_content = result.stdout

            if "log_start()" not in loader_content:
                raise RuntimeError(
                    "Downloaded loader.sh is invalid: log_start() not found"
                )

            if "report_run()" not in loader_content:
                raise RuntimeError(
                    "Downloaded loader.sh is invalid: report_run() not found"
                )

            fd, loader_temp = tempfile.mkstemp(
                prefix="tsl3_loader_",
                suffix=".sh"
            )

            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(loader_content)

            loader_path = loader_temp
            temporary_files.append(loader_temp)

        # --------------------------------------------------
        # Bash wrapper
        # --------------------------------------------------

        bash_code = r'''
loader_path="$1"
script_path="$2"
shift 2

export TSL3_SCRIPT_NAME="fix_backup_day"
export TSL3_LOADER_BOOTSTRAPPED=1

source "$loader_path" || exit 1

# Use the actual Python script path in the TSL3 report.
TSL3_SCRIPT_PATH="$script_path"
TSL3_COMMAND_PREFIX="python3 <(curl -kLs …/fix_backup_day.py)"

log_start

# Show Python output in terminal and append it to TSL3 log.
python3 -u "$script_path" "$@" 2>&1 | tee -a "$LOG_FILE"

# Capture Python exit code immediately after the pipeline.
python_status=${PIPESTATUS[0]}

# EXIT trap in loader.sh will run log_end and report_run.
exit "$python_status"
'''

        environment = os.environ.copy()

        result = subprocess.run(
            [
                "bash",
                "-c",
                bash_code,
                "tsl3-bootstrap",
                loader_path,
                script_path,
                *sys.argv[1:]
            ],
            env=environment
        )

        raise SystemExit(result.returncode)

    finally:
        for path in temporary_files:
            try:
                os.unlink(path)
            except OSError:
                pass


# ==========================================================
# ORIGINAL BACKUP CALENDAR SCRIPT
# ==========================================================

API = (
    "https://scripts.iranserver.com/Is_IO/API_Project/"
    "baCapChecK/CaleNdar/CaleNdar_All_Host_.json"
)

CRON = "/usr/local/directadmin/data/admin/backup_crons.list"
LOG = "/var/log/directadmin-backup-calendar-sync.log"


# Backup servers whose ftp_ip is a raw IP without a usable reverse DNS name
# ftp_ip -> backup server (backupNN.irandns.com)

BACKUP_IPS = {
    "5.9.200.49": "backup18",
    "185.255.90.205": "backup19",
    "45.159.112.149": "backup21",
    "88.198.128.105": "backup22",
    "193.141.127.76": "backup23",
    "185.255.90.104": "backup25",
}


def setup_logger():
    logging.basicConfig(
        filename=LOG,
        level=logging.INFO,
        format="%(asctime)s | %(levelname)s | %(message)s"
    )


def encode_value(value):
    return "".join("%%%02X" % b for b in value.encode())


def get_api_data(hostname):
    req = urllib.request.Request(
        API,
        headers={"User-Agent": "DA-Backup-Calendar-Sync/1.0"}
    )

    with urllib.request.urlopen(req, timeout=30) as response:
        data = json.loads(response.read().decode("utf-8"))

    matches = [
        item for item in data
        if str(item.get("Host Name", "")).strip().lower() == hostname
    ]

    if len(matches) != 1:
        raise RuntimeError(
            f"Expected exactly one API record for {hostname}, found {len(matches)}"
        )

    return matches[0]


def get_expected(record):
    result = {}

    for path, keys in {
        "/weekly1": ("weekly1", "weekly1__1"),
        "/weekly2": ("weekly2", "weekly2__1")
    }.items():

        days = []

        for key in keys:
            value = record.get(key)

            if value is None or str(value).strip() == "":
                raise RuntimeError(f"Missing API field: {key}")

            day = int(value)

            if not 1 <= day <= 31:
                raise RuntimeError(f"Invalid day in API: {key}={value}")

            days.append(day)

        if len(set(days)) != 2:
            raise RuntimeError(f"Duplicate dates for {path}")

        result[path] = sorted(days)

    return result


def server_name(ftp_ip):
    ftp_ip = ftp_ip.strip().lower()

    try:
        ipaddress.ip_address(ftp_ip)
    except ValueError:
        return ftp_ip.split(".")[0]

    if ftp_ip in BACKUP_IPS:
        return BACKUP_IPS[ftp_ip]

    try:
        return socket.gethostbyaddr(ftp_ip)[0].split(".")[0].lower()
    except OSError:
        raise RuntimeError(
            f"Cannot map FTP IP {ftp_ip} to a backup server; add it to BACKUP_IPS"
        )


def read_crons():
    with open(CRON, "r") as f:
        lines = f.readlines()

    records = {}

    for index, line in enumerate(lines):
        if "=" not in line:
            continue

        _, query = line.strip().split("=", 1)
        params = urllib.parse.parse_qs(query)

        path = params.get("ftp_path", [""])[0]

        if path not in ("/weekly1", "/weekly2"):
            continue

        records.setdefault(path, []).append({
            "index": index,
            "params": params,
            "line": line
        })

    return lines, records


def atomic_write(lines):
    original = os.stat(CRON)

    fd, temp_path = tempfile.mkstemp(
        prefix=".backup_crons.",
        dir=os.path.dirname(CRON)
    )

    try:
        with os.fdopen(fd, "w") as f:
            f.writelines(lines)
            f.flush()
            os.fsync(f.fileno())

        os.chmod(temp_path, stat.S_IMODE(original.st_mode))
        os.chown(temp_path, original.st_uid, original.st_gid)

        os.replace(temp_path, CRON)

    except Exception:
        if os.path.exists(temp_path):
            os.unlink(temp_path)
        raise


def main():
    setup_logger()

    hostname = socket.gethostname().split(".")[0].lower()

    logging.info("Starting backup calendar sync | Host=%s", hostname)

    if os.geteuid() != 0:
        raise RuntimeError("Run this script as root")

    record = get_api_data(hostname)
    expected_server = str(record.get("Backup Server", "")).strip().lower()
    expected = get_expected(record)

    lines, records = read_crons()

    changes = []

    for path in ("/weekly1", "/weekly2"):

        jobs = records.get(path, [])

        if len(jobs) != 1:
            raise RuntimeError(
                f"{path}: expected exactly one cron, found {len(jobs)}"
            )

        job = jobs[0]
        params = job["params"]

        ftp_ip = params.get("ftp_ip", [""])[0]
        actual_server = server_name(ftp_ip)

        if actual_server != expected_server:
            raise RuntimeError(
                f"{path}: FTP mismatch | API={expected_server} | Actual={actual_server} ({ftp_ip})"
            )

        actual_days = sorted(
            int(x) for x in params.get("dayofmonth", [""])[0].split(",") if x
        )

        expected_days = expected[path]

        print(f"\n{path}")
        print(f"Expected: {expected_days}")
        print(f"Actual  : {actual_days}")

        if actual_days == expected_days:
            print("Status  : OK")
            logging.info("%s | Already correct | Days=%s", path, expected_days)
            continue

        new_value = ",".join(str(x) for x in expected_days)
        encoded = encode_value(new_value)

        new_line, count = re.subn(
            r'(?<=dayofmonth=)[^&\r\n]*',
            encoded,
            job["line"],
            count=1
        )

        if count != 1:
            raise RuntimeError(f"Could not safely update {path}")

        changes.append({
            "index": job["index"],
            "old": job["line"],
            "new": new_line,
            "path": path,
            "old_days": actual_days,
            "new_days": expected_days
        })

    if not changes:
        print("\nNo changes required.")
        logging.info("All backup schedules already match API")
        return

    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    backup = f"{CRON}.bak.{timestamp}"

    import shutil
    shutil.copy2(CRON, backup)

    logging.info("Backup created: %s", backup)

    for change in changes:
        lines[change["index"]] = change["new"]

    atomic_write(lines)

    for change in changes:
        print(
            f"\nFIXED: {change['path']} | "
            f"{change['old_days']} -> {change['new_days']}"
        )

        logging.info(
            "FIXED | %s | Old=%s | New=%s",
            change["path"],
            change["old_days"],
            change["new_days"]
        )

    logging.info("Backup calendar sync completed successfully")

    print(f"\nBackup file: {backup}")
    print(f"Log file   : {LOG}")
    print("\nFINAL STATUS: FIXED")


if __name__ == "__main__":
    try:
        if os.environ.get("TSL3_LOADER_BOOTSTRAPPED") != "1":
            run_with_tsl3_loader()
        else:
            main()

    except Exception as e:
        logging.exception("SYNC FAILED: %s", e)
        print(f"\nERROR: {e}")
        print(f"Log: {LOG}")
        raise SystemExit(1)