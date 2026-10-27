# cPanel/WHM Ghost & Orphaned Account Purger

A lightweight Bash script designed for Linux Server Administrators and DevOps Engineers to clean up **ghost, orphaned, or broken** cPanel accounts from CloudLinux/cPanel WHM environments.

## 📋 Overview

When a cPanel account termination fails via WHM (e.g., throwing `API failure: You do not have a user named "x"` or showing `*unknown*` IP/owner), it leaves behind orphaned configuration files and database entries. 

This script safely and completely purges all remnants of such broken accounts from the system.

## ✨ Features

- **Configuration Cleanup:** Purges user entries from `/etc/trueuserowners`, `/etc/trueuserdomains`, and `/etc/userdomains`.
- **cPanel Metadata Removal:** Deletes files from `/var/cpanel/users/` and `/var/cpanel/databases/`.
- **System & Directory Wipe:** Forcefully removes the system Linux user and purges `/home/USERNAME`.
- **MariaDB / MySQL Privileges Cleanup:** Drops all databases users linked to the account prefix (`USERNAME_%`) and cleans `mysql.db` / `mysql.tables_priv`.
- **Cache Synchronization:** Executes `/usr/local/cpanel/scripts/updateuserdomains` to sync WHM UI state.

## 🚀 Usage

### Prerequisites
- Operating System: AlmaLinux / CloudLinux
- Control Panel: cPanel / WHM
- Privileges: `root` access required

### Direct Execution

1. Clone or download the script:
   ```bash
   chmod +x purge_ghost_account.sh