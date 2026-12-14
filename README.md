# Scripts

Frequently used scripts. Every command below runs the script directly from the repo.

<!-- BEGIN GENERATED -->

## powershells

| Script | Description | Run |
|---|---|---|
| [Customize-PleskClone.ps1](powershells/Customize-PleskClone.ps1) | TODO: add description | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Customize-PleskClone.ps1)` |
| [Fix-CVE-2026-111497-DotNet-Runtimes.ps1](powershells/Fix-CVE-2026-111497-DotNet-Runtimes.ps1) | Audits and installs patched .NET and ASP.NET Core shared runtimes for x64 and x86. | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Fix-CVE-2026-111497-DotNet-Runtimes.ps1)` |
| [Fix-CVE-2026-114146-114149-ASPNETCore.ps1](powershells/Fix-CVE-2026-114146-114149-ASPNETCore.ps1) | Audits and installs patched ASP.NET Core shared runtimes to address CVE-2026-114146 (SignalR Identity Binding) and CVE-2026-114149 (Multipart Form DoS). | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Fix-CVE-2026-114146-114149-ASPNETCore.ps1)` |
| [Fix-MailEnableAppPool.ps1](powershells/Fix-MailEnableAppPool.ps1) | Diagnoses and fixes HTTP 503 (AppOffline) on the MailEnable web services (WebAdmin :8383, WebMail, ActiveSync) caused by an invalid IME_ADMIN identity on the MailEnable IIS app pools. | `$Script="$env:TEMP\Fix-MailEnableAppPool.ps1"; irm "https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Fix-MailEnableAppPool.ps1" -OutFile $Script; Unblock-File $Script; & $Script -Fix` |
| [Win_exporter.ps1](powershells/Win_exporter.ps1) | Installs the TSL3 extra metrics for windows_exporter on a Windows server. | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/Win_exporter.ps1)` |
| [add_iranserver.ps1](powershells/add_iranserver.ps1) | Creates the local administrator account 'iranserver' with a random password and adds it to the Administrators group. | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/add_iranserver.ps1)` |
| [chage_pass.ps1](powershells/chage_pass.ps1) | Sets a new random password on the local Administrator account and prints it. | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/chage_pass.ps1)` |
| [disk_cleanup_audit.ps1](powershells/disk_cleanup_audit.ps1) | Audits disk usage on Windows shared-hosting servers running Plesk and IIS. | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/disk_cleanup_audit.ps1)` |
| [windows_update.ps1](powershells/windows_update.ps1) | Scan, download and install applicable Windows software updates using the Windows Update Agent. | `iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/windows_update.ps1)` |

## python

| Script | Description | Run |
|---|---|---|
| [fix_backup_day.py](python/fix_backup_day.py) | Synchronizes the DirectAdmin weekly backup schedule of this server (/weekly1 and /weekly2 in backup_crons.list) with the backup calendar published by the API. | `python3 <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/python/fix_backup_day.py)` |

## shell

| Script | Description | Run |
|---|---|---|
| [audit_cloudlinux_kernel_cves.sh](shell/audit_cloudlinux_kernel_cves.sh) | Read-only audit of running and installed CloudLinux kernels against the supplied fixed-kernel thresholds for three CVEs. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/audit_cloudlinux_kernel_cves.sh)` |
| [change_password_and_email.sh](shell/change_password_and_email.sh) | Sets new random passwords for root and the panel admin user ('staff' on cPanel, 'admin' on DirectAdmin) and e-mails them. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/change_password_and_email.sh)` |
| [check_modsecurity_cve_2026_73857.sh](shell/check_modsecurity_cve_2026_73857.sh) | Checks ModSecurity versions against CVE-2026-73857. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/check_modsecurity_cve_2026_73857.sh)` |
| [cpanel_live_dump_database.sh](shell/cpanel_live_dump_database.sh) | Online (no downtime) backup of every MySQL user and its privileges, one file per user plus one full dump, and the MySQL / cPanel MySQL configuration files. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/cpanel_live_dump_database.sh)` |
| [cpanel_perm_fixer.sh](shell/cpanel_perm_fixer.sh) | Fixes ownership and permissions of cPanel account web content (public_html and document roots outside it) to match the suPHP / FastCGI / LSAPI scheme. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/cpanel_perm_fixer.sh)` |
| [cpanel_remove_users.sh](shell/cpanel_remove_users.sh) | Completely purges an orphaned/broken (ghost) cPanel account: cPanel config entries, Linux user, home directory and the account's MySQL users. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/cpanel_remove_users.sh)` |
| [cpanel_reseller_fixer.sh](shell/cpanel_reseller_fixer.sh) | cPanel account ownership audit and migration: accounts owned by root or by a nonexistent owner are moved to 'staff'; valid resellers are left unchanged and package settings are never modified. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/cpanel_reseller_fixer.sh)` |
| [dedicate_first_init.sh](shell/dedicate_first_init.sh) | Installs essential server packages and runs SSH, CSF, Security, Node Exporter and Python installers. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/dedicate_first_init.sh)` |
| [directadmin_dns_cluster_sync.sh](shell/directadmin_dns_cluster_sync.sh) | Adds a temporary TXT record to each DirectAdmin DNS zone and deletes it to trigger DNS cluster synchronization. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/directadmin_dns_cluster_sync.sh)` |
| [directadmin_ssl_issuer.sh](shell/directadmin_ssl_issuer.sh) | DirectAdmin bulk SSL issuance. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/directadmin_ssl_issuer.sh)` |
| [disk_healthcheck.sh](shell/disk_healthcheck.sh) | Comprehensive disk and RAID health report (HP Smart Array, mdadm software RAID or standalone disks, SMART, partitions). | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/disk_healthcheck.sh)` |
| [disk_type.sh](shell/disk_type.sh) | Lists the physical disks of the server and classifies each one as NVMe SSD, SATA SSD or HDD. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/disk_type.sh)` |
| [fix_apache_pcre2.sh](shell/fix_apache_pcre2.sh) | Install PCRE2 development files, expose pcre2-config in /usr/local/bin when absent, validate it, and rebuild Apache via DirectAdmin. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/fix_apache_pcre2.sh)` |
| [fix_pam.sh](shell/fix_pam.sh) | Comments out the '-session optional pam_systemd.so' line in every file under /etc/pam.d. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/fix_pam.sh)` |
| [lve_chart_link.sh](shell/lve_chart_link.sh) | Builds a CloudLinux LVE usage chart (SVG) for a user with lvechart and prints a one-time link to it. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/lve_chart_link.sh)` |
| [manage_alt_php_extensions.sh](shell/manage_alt_php_extensions.sh) | Audits, enables and disables CloudLinux ALT-PHP extensions through selectorctl for global defaults and all existing users. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/manage_alt_php_extensions.sh)` |
| [rclocal-aapanel-Hetzner.sh](shell/rclocal-aapanel-Hetzner.sh) | First-boot script for Hetzner servers with aaPanel. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/rclocal-aapanel-Hetzner.sh)` |
| [setup_php_standard.sh](shell/setup_php_standard.sh) | Applies the TSL3 standard PHP profile (sonic, wp or linux) to CloudLinux PHP Selector: merges the profile into /etc/cl.selector/global_php.ini, aligns the selectable value lists in /etc/cl.selector/php.conf and applies the result to every alt-php version. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/setup_php_standard.sh)` |
| [suspend_list.sh](shell/suspend_list.sh) | Lists all DirectAdmin users with type, plan, disk usage, plan quota/bandwidth and creation date. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/suspend_list.sh)` |
| [update_kernel_check.sh](shell/update_kernel_check.sh) | Updates all packages (dnf or apt), reports update errors, lists installed kernels, the running kernel and the default kernel after reboot, checks /boot free space and the health of the latest installed kernel, then advises on a reboot. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/update_kernel_check.sh)` |
| [update_tar_sysbk.sh](shell/update_tar_sysbk.sh) | Makes sure GNU tar is at least 1.35 (package manager first, then a verified source build into /usr/local), then writes the standard DirectAdmin system backup path list to sysbk.custom_paths (without /var/lib/mysql) and runs sysbk.sh. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/update_tar_sysbk.sh)` |

### shell/backup

| Script | Description | Run |
|---|---|---|
| [backup_layout_creator.sh](shell/backup/backup_layout_creator.sh) | Creates a DirectAdmin backup account for a source server and reconciles its standard backup directory layout. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/backup/backup_layout_creator.sh)` |
| [get_backup_list.sh](shell/backup/get_backup_list.sh) | Builds the list of backup archives stored in the weekly directories of this backup server (DirectAdmin, cPanel and Plesk) together with the latest cluster user size logs, and uploads them over FTP to the central server. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/backup/get_backup_list.sh)` |
| [list_lh_backups_csv.sh](shell/backup/list_lh_backups_csv.sh) | Lists weekly backup archives (*.tar.gz, *.tar.zst) under /home/lh*/weekly* and writes them, newest first, to a CSV file. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/backup/list_lh_backups_csv.sh)` |
| [list_lh_backups_json.sh](shell/backup/list_lh_backups_json.sh) | Lists weekly backup archives (*.tar.gz, *.tar.zst) under /home/lh*/weekly* and writes them, newest first, to a JSON file. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/backup/list_lh_backups_json.sh)` |
| [list_old_backupfiles.sh](shell/backup/list_old_backupfiles.sh) | Reports backup archives older than 60 days in the weekly directories of DirectAdmin backup servers (/home/lh*/weekly*). | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/backup/list_old_backupfiles.sh)` |
| [sync_latest_sql_backup.sh](shell/backup/sync_latest_sql_backup.sh) | Rsyncs the latest SQL backups (sql1, sql2) of every source server from backup18 / backup22 to the central backup server backup17. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/backup/sync_latest_sql_backup.sh)` |

### shell/installation

| Script | Description | Run |
|---|---|---|
| [dedicate_first_init.sh](shell/installation/dedicate_first_init.sh) | Disables SELinux, installs essential server packages and runs the Python, SSH, CSF and Node Exporter installers. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/dedicate_first_init.sh)` |
| [install_ansible.sh](shell/installation/install_ansible.sh) | TODO: add description | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/install_ansible.sh)` |
| [install_cmc_cpanel.sh](shell/installation/install_cmc_cpanel.sh) | Installs ConfigServer ModSecurity Control (CMC) on cPanel from a pinned, SHA-256-verified archive and restarts cpsrvd. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/install_cmc_cpanel.sh)` |
| [install_redis_cpanel.sh](shell/installation/install_redis_cpanel.sh) | Installs the Redis-compatible server (Valkey on AlmaLinux 10, Redis otherwise) and the phpredis extension for every installed CloudLinux alt-php version on a cPanel server. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/install_redis_cpanel.sh)` |
| [install_solusvm.sh](shell/installation/install_solusvm.sh) | Downloads the official SolusVM (PHP 8) installer and runs it with the license key of the selected product line (isvps, isvps-ir, euvps or irvps). | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/install_solusvm.sh)` |
| [setup_bridge.sh](shell/installation/setup_bridge.sh) | Moves the IP configuration of a NetworkManager-managed interface onto a new bridge (br0) and verifies the network before removing the old connection. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/setup_bridge.sh)` |
| [setup_directadmin.sh](shell/installation/setup_directadmin.sh) | Creates the DirectAdmin admin backup crons of a server: two weekly FTP backups (/weekly1 and /weekly2, days of the month read from the shared backup calendar of this host) and one daily SQL-only FTP backup (/sql1). | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/setup_directadmin.sh)` |
| [setup_linux_packages.sh](shell/installation/setup_linux_packages.sh) | Creates a DirectAdmin reseller on a Linux (CloudLinux) shared hosting server with a generated password, then installs the user packages and CloudLinux LVE limits for that reseller from linux_packages.zip (files/ folder). | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/setup_linux_packages.sh)` |
| [setup_sonic_packages.sh](shell/installation/setup_sonic_packages.sh) | Installs the Sonic cPanel packages into /var/cpanel/packages and the CloudLinux LVE config into /etc/container/ve.cfg. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/setup_sonic_packages.sh)` |
| [setup_vg_vps.sh](shell/installation/setup_vg_vps.sh) | Creates the storage of a SolusVM node: one Linux RAID partition on each of two NVMe disks, a RAID1 array (md0) on those partitions and the LVM volume group VG_VPS on top of it. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/setup_vg_vps.sh)` |
| [setup_wordpress_packages.sh](shell/installation/setup_wordpress_packages.sh) | Creates a DirectAdmin reseller on a WordPress (CloudLinux) hosting server with a generated password and the reseller package "islh", then installs the WordPress user packages under that reseller and their CloudLinux LVE limits in /etc/container/ve.cfg. It also sets the server default LVE limits ("lvectl set default"), runs "lvectl apply all" and "cagefsctl --update-etc". | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/setup_wordpress_packages.sh)` |
| [solusvm_master_config.sh](shell/installation/solusvm_master_config.sh) | Master script that prepares a SolusVM KVM node in one run. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/solusvm_master_config.sh)` |
| [splunkforwarder_installer.sh](shell/installation/splunkforwarder_installer.sh) | Installs (or reinstalls) Splunk Universal Forwarder 9.4.2 as the splunkfwd user under systemd and points it to the deployment server dp1.issec.ir:8089. | `bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation/splunkforwarder_installer.sh)` |

<!-- END GENERATED -->
