#!/usr/bin/env bash
# shellcheck disable=SC2164,SC2337  # container test script: loose quoting/cd checks are fine here; grep -q reads small finished outputs
# End-to-end test of backup data/verify/schedule/restore through the real CLI.
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq mysql-server age rsync nginx-core python3 >/dev/null 2>&1
service mysql start >/dev/null 2>&1 || { echo "mysql did not start"; exit 1; }
cp -R /src /root/simai-env; cd /root/simai-env
id simai >/dev/null 2>&1 || useradd -m simai
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
cli() { local arg; for arg; do if [[ "$arg" == --confirm || "$arg" == --confirm=* ]]; then bash ./simai-admin.sh "$@"; return; fi; done; bash ./simai-admin.sh "$@" --confirm yes; }

D=shop.example.com
root=/home/simai/www/$D
mkdir -p "$root/public" "$root/storage/logs" "$root/node_modules/x"
echo '<?php echo 1;' >"$root/public/index.php"; echo big >"$root/storage/logs/app.log"; echo dep >"$root/node_modules/x/i.js"
# An already compressed backup kept outside the docroot after a restore.
mkdir -p "$root/restore-archive"; echo old >"$root/restore-archive/old-site.tar.gz"
chown -R simai "$root"
# PATH wrappers record the CPU nice value and I/O class each heavy tool runs
# with, then exec the real binary: no timing involved.
wrap=/tmp/prio-bin; mkdir -p "$wrap"; : >/tmp/prio.log
for t in tar gzip mysqldump sha256sum; do
  real=$(command -v "$t") || continue
  cat >"$wrap/$t" <<EOF
#!/bin/bash
echo "$t ni=\$(awk '{print \$19}' /proc/\$\$/stat) io=\$(ionice -p \$\$ 2>/dev/null) args=\$*" >>/tmp/prio.log
exec $real "\$@"
EOF
  chmod +x "$wrap/$t"
done
mkdir -p /etc/nginx/sites-available
source lib/site_metadata.sh; set +e
{ site_nginx_metadata_render "$D" shop-example-com generic "$root" shop-example-com 8.2 none "" "" shop-example-com nginx-generic public; echo 'server { listen 80; }'; } \
  >/etc/nginx/sites-available/$D.conf
mysql -uroot -e "CREATE DATABASE shop; CREATE TABLE shop.orders (id INT PRIMARY KEY, total INT); INSERT INTO shop.orders VALUES (1,100),(2,250);"
install -d -m 0700 /etc/simai-env/sites/$D
printf 'DB_NAME=shop\nDB_USER=shop\nDB_PASS=x\n' >/etc/simai-env/sites/$D/db.env

# 1. Backup
out=$(PATH="$wrap:$PATH" cli backup data --domain $D --keep 2 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "backup data succeeds" || { bad "backup data rc=$rc"; echo "$out" | tail -20; }
dir=$(ls -1d /var/backups/simai/$D/2* | tail -1)
for f in db.sql.gz files.tar.gz manifest.txt SHA256SUMS; do [[ -s "$dir/$f" ]] && ok "has $f" || bad "missing $f"; done
[[ -s "$dir/config.tar.gz" ]] && ok "has config.tar.gz" || echo "INFO config export skipped: $(ls "$dir")"
[[ "$(stat -c %a /var/backups/simai/$D)" == 700 && "$(stat -c %a "$dir/db.sql.gz")" == 600 ]] && ok "backup is root-only" || bad "perms $(stat -c %a "$dir/db.sql.gz")"
zcat "$dir/db.sql.gz" | grep -q "INSERT INTO \`orders\`" && ok "dump contains data" || bad "dump has no data"
tar -tzf "$dir/files.tar.gz" | grep -q 'public/index.php' && ok "files include project" || bad "project files missing"
tar -tzf "$dir/files.tar.gz" | grep -q 'node_modules\|storage/logs/app.log' && bad "caches/logs not excluded" || ok "node_modules and logs excluded"
tar -tzf "$dir/files.tar.gz" | grep -q 'restore-archive' && bad "restore-archive was archived" || ok "restore-archive excluded"
grep -q '^tar ni=10 .*-czf .*files.tar.gz' /tmp/prio.log && ok "file archive runs at nice 10" || { bad "file archive priority"; cat /tmp/prio.log; }
grep -q '^mysqldump ni=10 ' /tmp/prio.log && grep -q '^gzip ni=10 .*-c$' /tmp/prio.log && ok "dump and its gzip run at nice 10" || { bad "dump priority"; cat /tmp/prio.log; }
if ionice -c3 true >/dev/null 2>&1; then
  grep '^tar ni=10 .*files.tar.gz' /tmp/prio.log | grep -q 'io=idle' && ok "file archive runs in the idle I/O class" || { bad "file archive I/O class"; cat /tmp/prio.log; }
else
  echo "INFO ionice not permitted here; I/O class not checked"
fi

# 2. Verify + restore test
: >/tmp/prio.log
PATH="$wrap:$PATH" cli backup data-verify --path "$dir" --restore-test yes >/tmp/v 2>&1 && grep -q "restore test (1 tables" /tmp/v && ok "verify + restore test" || { bad "verify"; cat /tmp/v; }
grep -q '^tar ni=10 .*-tzf' /tmp/prio.log && grep -q '^sha256sum ni=10 ' /tmp/prio.log && grep -q '^gzip ni=10 .*-dc' /tmp/prio.log \
  && ok "verify runs at nice 10" || { bad "verify priority"; cat /tmp/prio.log; }
[[ -z "$(mysql -uroot -N -e "SHOW DATABASES LIKE 'simai_restore_check%'")" ]] && ok "scratch DB dropped" || bad "scratch DB left"
printf 'x' >>"$dir/files.tar.gz"
cli backup data-verify --path "$dir" >/dev/null 2>&1 && bad "tampered backup verified" || ok "tampering detected"

# 3. Retention (keep 2)
for _ in 1 2; do sleep 1; cli backup data --domain $D --keep 2 >/dev/null 2>&1; done
n=$(find /var/backups/simai/$D -mindepth 1 -maxdepth 1 -type d | wc -l)
[[ "$n" == 2 ]] && ok "retention keeps 2" || bad "retention left $n"

# 4. Restore
good=$(ls -1d /var/backups/simai/$D/2* | tail -1)
mysql -uroot -e "DELETE FROM shop.orders; INSERT INTO shop.orders VALUES (9,9);"
bash ./simai-admin.sh backup data-restore --domain $D --path "$good" >/tmp/plan 2>&1; grep -q "Rerun with --confirm yes" /tmp/plan && ok "restore without confirm is a plan" || bad "restore plan"
[[ "$(mysql -uroot -N -e 'SELECT COUNT(*) FROM shop.orders')" == 1 ]] && ok "plan changed nothing" || bad "plan modified DB"
cli backup data-restore --domain $D --path "$good" --confirm yes >/tmp/r 2>&1 || { bad "restore rc"; cat /tmp/r; }
[[ "$(mysql -uroot -N -e 'SELECT SUM(total) FROM shop.orders')" == 350 ]] && ok "database restored" || bad "restored data wrong"
pre=$(ls -1d /var/backups/simai/$D/2* | tail -1)
[[ "$pre" != "$good" && -s "$pre/db.sql.gz" && ! -e "$pre/files.tar.gz" ]] && zcat "$pre/db.sql.gz" | grep -q "(9,9)" && grep -q '^reason=data-restore$' "$pre/manifest.txt" && grep -q '^keep_until=' "$pre/manifest.txt" && ok "state before the restore kept as a held backup (data-restore)" || bad "no backup of the state before the restore"
[[ -d "$good" ]] && ok "the restored backup was not pruned" || bad "restored backup pruned"
ls -d "$root".restore-* >/dev/null 2>&1 && ok "files staged for review" || bad "files not staged"

# 5. Encryption
age-keygen -o /root/key.txt 2>/dev/null; pub=$(age-keygen -y /root/key.txt)
cli backup data --domain $D --keep 5 --encrypt-to "$pub" >/dev/null 2>&1 || bad "encrypted backup failed"
enc=$(ls -1d /var/backups/simai/$D/2* | tail -1)
[[ -f "$enc/db.sql.gz.age" && ! -f "$enc/db.sql.gz" ]] && ok "encrypted artifacts only" || bad "encryption layout: $(ls "$enc")"
age -d -i /root/key.txt "$enc/db.sql.gz.age" | zcat | grep -q orders && ok "encrypted dump decrypts" || bad "decrypt failed"
cli backup data-verify --path "$enc" >/dev/null 2>&1 && ok "encrypted backup checksums verify" || bad "encrypted verify"

# 6. Validation and failure handling
cli backup data --domain $D --dest /home/simai/www/b >/dev/null 2>&1 && bad "allowed dest in web root" || ok "refuses dest inside web root"
cli backup data --domain $D --keep 0 >/dev/null 2>&1 && bad "accepted keep 0" || ok "refuses keep 0"
cli backup data --domain $D --offsite 'x;rm -rf /' >/dev/null 2>&1 && bad "accepted bad offsite" || ok "refuses malformed offsite"
before=$(find /var/backups/simai/$D -mindepth 1 -maxdepth 1 -type d | wc -l)
printf 'DB_NAME=missingdb\n' >/etc/simai-env/sites/$D/db.env
cli backup data --domain $D --keep 5 >/dev/null 2>&1 && bad "backup of missing DB succeeded" || ok "failed dump makes the command fail"
after=$(find /var/backups/simai/$D -mindepth 1 -maxdepth 1 -type d | wc -l)
[[ "$before" == "$after" ]] && ok "partial backup removed" || bad "partial backup left behind"

# 7. Schedule
cli backup data-schedule --domain $D --time 02:05 --keep 3 >/dev/null 2>&1
c=/etc/cron.d/simai-backup-shop-example-com
grep -q '^5 2 \* \* \* root .*backup data --domain shop.example.com --keep 3' "$c" && ok "cron scheduled 02:05" || { bad "cron line"; cat "$c"; }
cli backup data-schedule --domain $D --time 25:00 >/dev/null 2>&1 && bad "accepted 25:00" || ok "refuses invalid time"
# --exclude: a large re-creatable directory stays out of the files archive,
# for the scheduled backup and for a manual one that names no --exclude.
root=$(dirname "$(readlink -f "/home/simai/www/$D/public" 2>/dev/null || echo "/home/simai/www/$D/public")")
mkdir -p "$root/storage/app/bundles" && echo big >"$root/storage/app/bundles/a.bin" && echo keep >"$root/storage/app/keep.txt"
cli backup data-schedule --domain $D --exclude '../etc' >/dev/null 2>&1 && bad "accepted --exclude ../etc" || ok "refuses an --exclude outside the site"
cli backup data-schedule --domain $D --time 02:05 --keep 3 --exclude storage/app/bundles >/dev/null 2>&1
grep -q -- '--exclude storage/app/bundles --confirm yes' "$c" && ok "cron carries --exclude" || { bad "cron exclude"; cat "$c"; }
cli backup data --domain $D --db no >/tmp/bx 2>&1 || bad "backup with scheduled exclude: $(tail -3 /tmp/bx)"
last=$(ls -1d /var/backups/simai/$D/2* | tail -1)
listing=$(tar -tzf "$last/files.tar.gz")
grep -q 'storage/app/keep.txt' <<<"$listing" && ! grep -q 'storage/app/bundles' <<<"$listing" && ok "excluded directory is not archived, the rest is" || bad "archive: $(grep storage/app <<<"$listing" | head -5)"
cli backup data --domain $D --db no --exclude none >/tmp/bx 2>&1; last=$(ls -1d /var/backups/simai/$D/2* | tail -1)
tar -tzf "$last/files.tar.gz" | grep -q 'storage/app/bundles/a.bin' && ok "--exclude none archives everything" || bad "exclude none"
cli backup data-schedule --domain $D --enabled no >/dev/null 2>&1; [[ ! -e "$c" ]] && ok "schedule disabled" || bad "cron left"

echo "failures=${fails}"
exit "$fails"
