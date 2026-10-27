# SQL Backup Synchronization

Synchronizes the latest available SQL backups from `backup18` and `backup22` to the central backup server, `backup17`.

## Configuration

| Setting | Value |
|---|---|
| Source servers | `backup18`, `backup22` |
| Destination server | `backup17.irandns.com` |
| SSH port | `3131` |
| Authentication | SSH key-based |
| Backup types | `sql1`, `sql2` |

## Features

- Automatically selects the latest available dated backup directory.
- Supports both `YYYY-MM-DD` and `YYYY_MM_DD` directory naming formats.
- Handles flat ZIP archives on `wh022` and `wh026`.
- Logs operations and reports successful, failed, and skipped transfers.
- Supports dry-run mode before actual synchronization.
- Does not delete or modify source backups.
- Does not use the `rsync --delete` option.

## Requirements

- Bash
- `rsync`
- SSH access from the source server to the destination
- Configured SSH key: `/root/.ssh/backup17_sync`

## Usage

Run the script on `backup18` or `backup22`:

```bash
chmod 700 /root/sync-latest-sql.sh
bash /root/sync-latest-sql.sh
```

Run long transfers inside `tmux` to keep them running after disconnecting:

```bash
tmux new -s sql-sync
```

## Dry Run

Dry-run mode is enabled by default:

```bash
DRY_RUN=1
```

Review the log before enabling actual transfers. To perform synchronization, change the setting to:

```bash
DRY_RUN=0
```

## Destination Structure

Dated backups are organized by source server and database type:

```text
/home/backupeu/
├── server_name/
│   ├── sql1/
│   │   └── YYYY-MM-DD/
│   └── sql2/
│       └── YYYY-MM-DD/
```

For `wh022` and `wh026`, ZIP archives are stored directly under their respective `sql1` or `sql2` directories.

## Logs

Log file:

```text
/var/log/sync-latest-sql.log
```

View the latest summary:

```bash
grep -E '^(START:|SOURCE:|SUCCESS:|ERROR:|SKIP:|FINISHED:|SUCCESSFUL OPERATIONS:|FAILED OPERATIONS:|SKIPPED OPERATIONS:|DRY_RUN:)' \
  /var/log/sync-latest-sql.log | tail -n 100
```

## Safety Notes

- Verify the source server and destination before execution.
- Confirm SSH key-based authentication is working.
- Review dry-run results before setting `DRY_RUN=0`.
- Keep the private SSH key out of Git.
- The script is designed for `backup18` and `backup22` only.

## Author

**Ar.hosseini**