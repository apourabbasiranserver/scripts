# به‌روزرسانی مخزن tsl3/scripts — گزارش اجرا به پنل + ایمیل

فایل‌های این بسته را در مخزن `https://git.greenweb.ir/tsl3/scripts` (شاخه main) جایگزین و commit کنید:

| فایل | تغییر |
|---|---|
| `lib/loader.sh` | نسخه 1.0.5: در پایان هر اجرا (`log_end`) نتیجه به پنل `https://api.techsup.ir/api/scripts/run` و ایمیل به `tsl3@iranserver.com` می‌رود: شناسه اجرا، دستور و آرگومان‌ها (رمز/توکن/کلید با ****)، مسیر اسکریپت و پوشه اجرا، سرور، IP، کاربر، PID، OS، کنترل‌پنل، مدت، کد خروج، مسیر لاگ؛ لاگ کامل یک بار به پنل؛ ایمیل با لینک مستقیم همان اجرا و — فقط اگر ناموفق بود — ۳۰ خط آخر لاگ. بقیه loader دست نخورده است. |
| `shell/disk_healthcheck.sh` | خط ۴: `TSL3_SCRIPT_NAME="disk_healthcheck"` (اشتباهاً `cpanel_live_dump_database` بود) + پایان خط LF |
| ۸ اسکریپت دیگر (پایین) | **فقط پایان خط‌ها**: CRLF ویندوزی → LF. با CRLF، bash روی خط ۷ (بلوک loader) خطای syntax می‌دهد و اسکریپت اصلاً اجرا نمی‌شود. متن اسکریپت‌ها یک حرف هم تغییر نکرده. |
| `.gitattributes` | جدید: `*.sh text eol=lf` تا گیت دیگر CRLF وارد اسکریپت‌ها نکند. |

اسکریپت‌هایی که فقط پایان خطشان درست شد:
`shell/backup/list_lh_backups_csv.sh`، `shell/backup/list_lh_backups_json.sh`، `shell/backup/list_old_backupfiles.sh`، `shell/backup/sync_latest_sql_backup.sh`، `shell/cpanel_live_dump_database.sh`، `shell/cpanel_remove_users.sh`، `shell/cpanel_reseller_fixer.sh`، `shell/directadmin_ssl_issuer.sh`.

> برای اینکه دوباره CRLF نشود: اسکریپت‌ها را در ویرایشگر وب GitLab یا روی ویندوز (Notepad) ویرایش نکنید، یا در VS Code پایین‌راست «CRLF» را «LF» کنید. چک سریع: `grep -lr $'\r' --include=*.sh .` باید خالی باشد.

```bash
git clone https://git.greenweb.ir/tsl3/scripts.git && cd scripts
cp -r /path/to/tsl3-scripts-update/lib /path/to/tsl3-scripts-update/shell /path/to/tsl3-scripts-update/.gitattributes .
git add .gitattributes lib shell
git diff --cached --stat
for f in $(git ls-files '*.sh'); do bash -n "$f" || echo "SYNTAX: $f"; done   # باید هیچ خطی چاپ نکند
git commit -m "loader 1.0.5: run report to the TSL3 panel and email; LF line endings; fix disk_healthcheck name"
git push
```

اسکریپت‌ها هر بار loader را تازه از گیت می‌گیرند، پس بعد از push همه اسکریپت‌های دارای loader گزارش می‌دهند؛ خود اسکریپت‌ها تغییری نمی‌خواهند.

تنظیم‌های اختیاری (متغیر محیطی، قبل از اجرای اسکریپت یا در خود اسکریپت پیش از بلوک loader):

| متغیر | پیش‌فرض | کار |
|---|---|---|
| `TSL3_MAIL_ON` | `all` | `failed` = فقط اجراهای ناموفق/لغوشده ایمیل شوند، `off` = بدون ایمیل |
| `TSL3_MAIL_TO` | `tsl3@iranserver.com` | گیرنده ایمیل؛ خالی = بدون ایمیل |
| `TSL3_REPORT_URL` | `https://api.techsup.ir/api/scripts/run` | آدرس پنل؛ خالی = بدون گزارش پنل |
| `TSL3_REPORT_TOKEN` | خالی | فقط اگر در پنل «توکن گزارش اجرا» گذاشته شود |
| `TSL3_SKIP_REPORT` | `false` | `true` = این اجرا گزارش نشود (مثلاً در شاخه `-h` / `-V`) |
| `TSL3_REPORT_LOG` | `true` | لاگ کامل اجرا هم به پنل برود (`false` = نه) |
| `TSL3_MAIL_LOG_LINES` | `30` | چند خط آخر لاگ در ایمیلِ اجرای ناموفق (`0` = هیچ) |
| `TSL3_PANEL_URL` | `http://dash.techsup.ir:3000` | آدرس پنل برای لینک‌های ایمیل (بعد از Traefik روی ۴۴۳: `https://dash.techsup.ir`) |

تست: یک اسکریپت را روی یک سرور اجرا کنید؛ نتیجه در پنل «اسکریپت‌ها ← جستجوی اجراها» و در صندوق tsl3@iranserver.com.
اسکریپت بدون `TSL3_SCRIPT_NAME` (یعنی `remote_script`) گزارش نمی‌دهد. گزارش و ایمیل هرگز کد خروج اسکریپت را عوض نمی‌کنند و چیزی روی ترمینال چاپ نمی‌کنند (فقط در لاگ اگر پنل در دسترس نبود).
