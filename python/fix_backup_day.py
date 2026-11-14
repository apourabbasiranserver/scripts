#!/usr/bin/env python3
# ==========================================================
# Script      : fix_backup_day.py
# Description : Synchronizes the DirectAdmin weekly backup schedule of this
#               server (/weekly1 and /weekly2 in backup_crons.list) with the
#               backup calendar published by the API. Wrong days of month are
#               corrected after a timestamped backup of the cron file.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 4.0.0
# Usage       : fix_backup_day.py
# Options     : (none)
# Requires    : root, Python 3, DirectAdmin, access to the calendar API
# Exit codes  : 0 OK (already correct or fixed), 1 error
# Files       : /usr/local/directadmin/data/admin/backup_crons.list (edited)
#               /usr/local/directadmin/data/admin/backup_crons.list.bak.<timestamp>
#               /var/log/directadmin-backup-calendar-sync.log
# ==========================================================
import os
import re
import json
import stat
import sys
import socket
import logging
import subprocess
import tempfile
import ipaddress
import urllib.request
import urllib.parse
from datetime import datetime

API = "https://scripts.iranserver.com/Is_IO/API_Project/baCapChecK/CaleNdar/CaleNdar_All_Host_.json"

CRON = "/usr/local/directadmin/data/admin/backup_crons.list"
LOG = "/var/log/directadmin-backup-calendar-sync.log"

WEEKLY1 = "/weekly1"
WEEKLY2 = "/weekly2"
WEEKLY_PATHS = (WEEKLY1, WEEKLY2)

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

LOADER_URL = "https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
SCRIPT_NAME = "fix_backup_day"

class _MemoryHandler(logging.Handler):
    def __init__(self):
        super().__init__()
        self.lines = []

    def emit(self, record):
        self.lines.append(self.format(record))

MEMORY_LOG = _MemoryHandler()

def setup_logger():
    logging.basicConfig(
        filename=LOG,
        level=logging.INFO,
        format="%(asctime)s | %(levelname)s | %(message)s"
    )
    MEMORY_LOG.setFormatter(logging.Formatter("%(levelname)s | %(message)s"))
    logging.getLogger().addHandler(MEMORY_LOG)

def report_to_loader(exit_code):
    """Run the TSL3 loader.sh in a silent bash so the run is logged/reported.
    Best-effort: never prints anything and never changes the exit code."""
    tmp_path = None
    try:
        req = urllib.request.Request(LOADER_URL, headers={"User-Agent": "DA-Backup-Calendar-Sync/1.0"})
        with urllib.request.urlopen(req, timeout=10) as response:
            data = response.read()

        fd, tmp_path = tempfile.mkstemp(prefix=".tsl3_loader.", suffix=".sh")
        with os.fdopen(fd, "wb") as f:
            f.write(data)

        bash_code = (
            'export TSL3_SCRIPT_NAME="$1"; LOADER="$2"; CODE="$3"; shift 3\n'
            'source "$LOADER"\n'
            'log_start\n'
            'while IFS= read -r l; do [ -n "$l" ] && echo_log_only "$l"; done <<< "$PY_LOG"\n'
            'exit "$CODE"\n'
        )

        env = dict(os.environ)
        env["SILENT_MODE"] = "true"
        env["PY_LOG"] = "\n".join(MEMORY_LOG.lines)

        subprocess.run(
            ["bash", "-c", bash_code, os.path.abspath(sys.argv[0]),
             SCRIPT_NAME, tmp_path, str(exit_code)] + sys.argv[1:],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=40,
        )
    except Exception:
        pass
    finally:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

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
        WEEKLY1: ("weekly1", "weekly1__1"),
        WEEKLY2: ("weekly2", "weekly2__1")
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

        path = params.get("ftp_path", [""])[0].strip().rstrip("/")

        if path not in WEEKLY_PATHS:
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

    for path in WEEKLY_PATHS:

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
        main()
    except Exception as e:
        logging.exception("SYNC FAILED: %s", e)
        print(f"\nERROR: {e}")
        print(f"Log: {LOG}")
        report_to_loader(1)
        raise SystemExit(1)
    report_to_loader(0)