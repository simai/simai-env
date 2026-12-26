# Changelog

## 1.70.9 - 2026-12-26

- Fixed: a request to a quiet site could hang until nginx answered 504. With
  `pm = ondemand` PHP-FPM stops the last idle worker after 10 s; a request
  arriving at that moment stayed in the queue with no worker to take it
  (29 of 6026 requests in a test that aims at that moment, none with
  `dynamic`). New sites now use `pm = dynamic` with one worker always
  running, about 30 MB per site. Pools of existing sites do not change on
  update: `site perf-tune --domain D --mode balanced --confirm yes` switches
  one. A host whose `/etc/simai-env.conf` sets `SIMAI_PERF_FPM_PM=ondemand`
  (written by an earlier `self perf-apply`) keeps it until `self perf-apply`
  is run again. Mode `parked` (rarely used sites) stays on `ondemand`.

## 1.70.8 - 2026-12-08

- Added: `backup data --exclude a/b,c/d` and `backup data-schedule
  --exclude ...` leave large re-creatable directories of a site out of the
  nightly files archive. A site that stores downloaded bundles under
  `storage/` filled a 38 GB disk with seven nightly copies; the schedule now
  can name what to skip, and a manual backup follows the schedule.

## 1.70.7 - 2026-12-07

- Added: every site's PHP-FPM pool logs requests slower than 5 s with a
  stack trace to `/var/log/php<ver>-fpm-<project>.slow.log`. Existing hosts
  get it on `self update` for pools that set no slow-request timeout of
  their own; a pool that already has one keeps it.
- Fixed: per-site PHP-FPM logs (`/var/log/php*-fpm-*.log`, errors and slow
  requests) are rotated weekly, eight weeks kept; they grew without limit.

## 1.70.6 - 2026-12-06

- Changed: nginx compresses stylesheets, scripts, JSON and SVG. Stock
  `nginx.conf` on Ubuntu turns gzip on but compresses only `text/html`.
  `/etc/nginx/conf.d/simai-gzip.conf` adds the types (level 5, from 1 KB,
  `Vary: Accept-Encoding`) and writes only the directives `nginx.conf`
  does not set itself. New sites add it, `self update` adds it on existing
  hosts; `self perf-apply` keeps its own gzip set and removes this file.

## 1.70.5 - 2026-12-06

- Fixed: nginx serves ES modules (`.mjs`) as `text/javascript`. The stock
  `mime.types` of nginx before 1.25 has no `mjs`, so these files went out as
  `application/octet-stream` and browsers refused to run them as modules.
  New sites add `/etc/nginx/conf.d/simai-mime.conf`; `self update` adds it on
  existing hosts. Hosts whose `mime.types` already knows `mjs` get no file.

## 1.70.4 - 2026-12-04

- Fixed: `backup data-restore` of a Laravel site runs `schedule:clear-cache`
  as the site user after the database is restored. A dump brings back the
  scheduler locks held when it was taken (a database cache store keeps them
  in `cache_locks`), and the scheduler skipped those commands, such as a
  queue worker started by `schedule:run`, until the locks expired hours later.

## 1.70.3 - 2026-12-03

- Fixed: a site closed with basic auth through `site nginx-custom`
  (`auth_basic` at server level) still lets Let's Encrypt reach
  `/.well-known/acme-challenge/`, so `ssl letsencrypt` and renewals work;
  before, the challenge got 401 and the certificate was not issued.
  New and re-rendered sites get `auth_basic off` in that location.

## 1.70.2 - 2026-12-01

- Fixed: the first deploy of a site created empty (`site add`, then
  `site deploy` or `deploy-artifact`) completes the shared `.env` from
  `.env.example` and generates `APP_KEY`; before, the site answered 500
  ("No application encryption key") until someone ran `key:generate`.
- Fixed: files a release ships in `storage/` (for example
  `storage/app/<vendor>/...` written by an installer) seed the shared storage
  instead of being dropped; files already there are kept, copied as the site
  user.
- Deploy keys: new gate command `logs [N]` (1-500 lines, default 100) shows
  the newest `storage/logs/*.log` (read as the site user), the site's nginx
  error log and its PHP-FPM pool log, so CI can see why a release fails.

## 1.70.1 - 2026-11-28

- Fixed: the scheduler of a site with releases stays on `current/`.
  `cron add`, `site set-php`, drift repair and other callers passed the site
  root, so `/etc/cron.d/<project>` ran `artisan schedule:run` in a directory
  without `artisan` and scheduled tasks silently stopped. The cron writer now
  picks `current/` itself when the site has `releases/` and a `current` link.

## 1.70.0 - 2026-11-26

- Extra databases of a site: `site db-extra-add --domain D --name N`,
  `site db-extra-drop --domain D --name N` and `site db-extra-list --domain D`
  (`simai-db-extra/1`). The database is `<main db>_<N>` (N: 1-16 of
  `a-z0-9_`) on the site's engine, for the site's own database user (MySQL
  grants, PostgreSQL owner with `PUBLIC` shut out): no new user or password.
  `db.env` records the names as `DB_EXTRA=` (kept by `site db-rotate`).
  Plans refuse a bad name, a name the site has, a full name over the
  engine's limit (64/63), a foreign database of that name, and the drop of a
  name the site does not have (`name_invalid`, `name_taken`,
  `name_too_long`, `database_exists`, `name_unknown`).
- `site db-extra-drop` takes a last backup first (`reason=db-extra-drop`,
  kept 7 days; `--last-backup no` in the console); `site db-drop` and
  `site remove --drop-db yes` drop the extras with the main database.
- `backup data` dumps each extra database (`db-extra-<N>.sql.gz`,
  `db_extra=` in `manifest.txt`, `extra_databases` in `backup data-list`);
  `backup data-verify` checks and, with `--restore-test yes`, test-imports
  them; `backup data-restore` restores them, creating a missing one. Old
  backups without extras verify and restore unchanged.
- `site describe` / `self describe` (`database.extra`), `site db-status`,
  `site db-credentials` (`extra_databases` in the panel job result) and
  `db list --output json` (rows with `kind: main|extra`) show the names,
  never credentials.
- Panel gateway: `site:db-extra-add`, `site:db-extra-drop` (name checked
  `^[a-z0-9_]{1,16}$`; refusals named in the plan) and `site:db-extra-list`;
  Russian words in `lib/i18n/ru.json`.

## 1.69.0 - 2026-11-26

- Outdated PHP: sites may use PHP 7.4 and 8.0 again. The generic and
  wordpress profiles accept 7.4 and newer (laravel stays at 8.1, bitrix at
  8.2). These versions no longer get security fixes, so simai-env marks them
  `outdated` from one list (`SIMAI_PHP_OUTDATED` in `admin/lib/php_utils.sh`,
  read by `lib/php_support.py`): `php list` rows and its `outdated` list,
  `self describe` and `self profiles` (`php_outdated`, per profile
  `php.outdated`), `site describe` (`php_outdated`), and the `php` row of
  panel gateway plans (`outdated`, Russian words in `lib/i18n/ru.json`).
  Human output shows "(outdated, insecure)".
- Plans of `site add`, `site set-php` and `php install` with an outdated
  version carry the note "PHP 7.4 is outdated and no longer gets security
  fixes"; the plans of `site add` and `site set-php` now also refuse a
  version the site's profile does not allow.
- PHP older than 7.4 (5.6 and the like) is refused by `php install`,
  `site add`, `site set-php` and `site adopt`, and left out of the
  installable versions.
- A profile's PHP bound held again: a version below it (laravel with 7.4,
  bitrix with 8.1) passed the profile check and failed later only when it
  was not installed (an empty match read as one allowed version).
- `php install` refuses a version the Ubuntu release has no packages for
  (after the apt indexes are updated, before installing), instead of failing
  in apt-get.

## 1.68.2 - 2026-11-26

- Panel gateway with `lang: ru`: refusals carry `message`, the reason in
  Russian (new `refusals` section of `lib/i18n/ru.json`, 66 codes); plans
  carry `untranslated`, the codes the Russian words do not know yet, and a
  refusal with an unknown code names it there instead.
- `site db-create` for a site whose profile has no database (static,
  redirect, alias) is refused already in the plan: `profile_no_database`.
- `site remove` as a panel job shows its own five steps again; the last
  backup it takes first no longer adds the backup's steps (since 1.64.0).

## 1.68.1 - 2026-11-26

- Deploy gate: every call took over 1 GB of memory since 1.68.0 (a large
  bounded repeat in the `artisan-args` pattern, which glibc's regex engine
  expands), so on a small server the kernel killed the gate ("Killed"). The
  patterns no longer use large bounds; lengths are checked apart. Plain
  `artisan` arguments keep their limits (20 words, 200 characters each).
  `artisan-args` also refuses strings that are not valid UTF-8.

## 1.68.0 - 2026-11-26

- Deploy keys: `artisan-args <name> <list>` runs an allowed artisan command
  with arguments that have spaces or are in any language. `<list>` is a
  base64url JSON list of up to 20 strings of 1–1000 characters without
  control characters. No shell reads them; the allowlist and the `--env`
  refusal are unchanged.

## 1.67.0 - 2026-11-25

- `panel update-setup --trusted-keys <id>=<key>[,...] [--drill-db yes|no]`:
  what Larena Panel needs to update itself through `larena/update`. The keys
  of the trusted update servers go to the panel's `.env` as
  `LARENA_UPDATE_TRUSTED_KEYS` (checked: unique ids, 32-byte base64 public
  keys). `--drill-db yes` lets the panel's database user create and drop the
  trial databases `larena_drill_*` where `larena/backup` test-restores a copy
  (MySQL: a grant on that name pattern; PostgreSQL: `CREATEDB`).

## 1.66.3 - 2026-11-24

- `site deploy`: every level of the shared `storage/` (`storage/app`,
  `storage/framework`, `storage/framework/cache`) belongs to the site user;
  before, the first deploy left them to root and the application could not
  create folders under `storage/app`. The next deploy repairs them.

## 1.66.2 - 2026-11-24

- `laravel finalize` and `laravel perf-apply` skip `view:cache` for
  applications without `resources/views` (API-only), instead of failing.

## 1.66.1 - 2026-11-24

- `laravel finalize` and `laravel status` work on sites deployed as
  releases (`site deploy`): the application is read from `current`, the
  shared `.env` stays in the site root. A `.env` that `site add` wrote with
  the database only gets the names from the release's `.env.example` it
  does not have yet, then `APP_KEY` is generated; existing values stay.

## 1.66.0 - 2026-11-24

- Deploy keys: `site deploy-key-allow --key-id ID --artisan a,b
  --env-prefix NAME_` lets CI run the listed artisan commands as the site
  user (`ssh ... "artisan a args"`, stdin passed through) and write secrets
  into the shared `.env` (`printf %s "$V" | ssh ... "env-set NAME_X"`).
  Shell-like and destructive artisan commands and the application's own
  prefixes are refused; values never reach the log.

## 1.65.5 - 2026-11-24

- `ssl letsencrypt`: the first certificate also covers the site's extra
  names added before it (`site name-add`, wildcards left out); if one of
  them fails, the main domain is issued alone with a warning. `ssl renew`
  keeps the extra names the certificate already has.

## 1.65.4 - 2026-11-24

- Install: Composer installs when the installer runs without a login
  session (`systemd-run`, cloud-init); `HOME` defaults to `/root` there,
  as `composer-setup.php` refuses to run without it.

## 1.65.3 - 2026-11-23

- `bitrix restore-ready`: an installed site is backed up first (database and
  files, without the archive volumes) as a held backup, `reason
  bitrix-restore`, kept 7 days; `--last-backup no` skips it, a failed backup
  changes nothing. Plan `last_backup`, answer `last_backup`.
- `backup data-restore`: the current database is saved as a held backup
  (`reason data-restore`, kept 7 days) instead of an ordinary one that the
  next scheduled backup could prune.

## 1.65.2 - 2026-11-23

- Larena Panel 0.4.8: the temporary site link and bringing a removed site
  back (live restore) in the panel; these screens show on simai-env 1.65.0
  and later. Its checksum is pinned here.

## 1.65.1 - 2026-11-22

- Temporary links: nginx no longer writes the link key to
  `/var/log/nginx/simai-preview.access.log`. The key path is logged as
  `/.simai-preview/***`, the cookie and Referer are not logged, and
  `self migrate` switches links opened by 1.65.0 to this format and masks
  the keys already in the log.
- `backup data-list` (and `site describe` `backups`) items carry `profile`,
  `has_database`, `database` and `db_engine` from the backup's manifest, so
  a removed site can be added back with its profile before the restore.

## 1.65.0 - 2026-11-20

- `site preview-link --domain D [--minutes 10-1440]`: a temporary link to a
  site before its domain points here, on a port of the server address
  (`SIMAI_PREVIEW_PORTS`, 7700-7799). It opens only through the key link
  (then a cookie), proxies to the site with its Host (HTTPS when the site
  has a certificate), closes by itself, and a second call renews it.
  `preview-link-close`, `preview-link-status`; `site describe` has
  `preview_link {url, expires_at, mode}` without the key. The panel gets
  the link once (`preview_url`). ufw, when active, opens the port only
  while the link is open.
- `backup data-restore --files-live yes`: the files go straight into a new,
  empty site (after `site remove`, add the site again and restore); refused
  `root_not_empty` when the site has files of its own.
- `site transfer`: the plan's `moves` no longer start with the domain and
  the owner.

## 1.64.0 - 2026-11-20

Mistakes can be undone: a final delete is a separate, delayed step.

- `site remove --remove-files yes` / `--drop-db yes` and `site db-drop` take
  a last backup of the site first (files and/or database, kept 7 days
  whatever `--keep` says). If it fails, nothing is removed and the error
  starts with `backup_failed`. `--last-backup no` (console only) skips it.
- `backup data-list [--domain D]`: data backups, also of removed sites, with
  `reason` and `keep_until` of a last backup. Held backups of removed sites
  go after their 7 days (`self status-refresh`, hourly).
- `file write`, `file upload` and `file extract --overwrite yes` put the file
  they replace into the site trash (reason `overwritten`, 7 days, restorable
  with `trash-restore`); the answer carries `previous_trash_id` or `trashed`
  and `trash_ids`. If the old version cannot be kept, nothing is replaced
  (`trash_failed`).
- `file trash-empty --dry-run yes` answers `{items, bytes, ids}`; the panel
  plan of `file:trash-empty` carries the same as `trash`. Emptying reports
  `items` and `bytes` too.

## 1.63.4 - 2026-11-19

- `site restore-ready` for the panel: the plan names its refusal with a code
  (`file_missing`, `files_present`, `database_not_empty`, `no_database`,
  `profile_wordpress` and others) and carries what the check found (target
  folders, database and its tables, existing files, backup).
- `site status` of a PHP site shows route `restore` once an archive (step
  `restore`, next `site:restore-ready`) or only a dump (step `upload`) is in
  the site.
- Panel step titles: the step that moves the archive and the dump to the
  trash no longer reads as a site transfer in Russian.

## 1.63.3 - 2026-11-18

- `panel reset-password [--email <address>]`: resets a panel password from
  the server console. It runs the panel's own artisan command as the panel
  account; the new password is typed in the terminal, hidden, and never
  reaches arguments or logs.

## 1.63.2 - 2026-11-18

- Static sites send `Access-Control-Allow-Origin: *` on the SIMAI Framework
  icon names list
  (`/_docara/vendor/simai-framework/runtime/<40-hex>/distr/core/contracts/icon-names.v<N>.json`),
  so Docara example frames (origin `null`) load it, as fonts already do;
  other JSON stays same-origin. `self migrate` adds the location to existing
  static sites (backup, `nginx -t`, restored on failure).

## 1.63.1 - 2026-11-18

- `owner create --sites a.test,b.test`: the account and its existing sites
  in one run (and one panel job). Every site is checked first; a site that
  cannot move stops it before anything is created. The panel calls it
  "Новый аккаунт на сервере".
- The `site:transfer` plan says the site keeps serving during the move.

## 1.63.0 - 2026-11-18

- Alerts speak Russian for the panel: each has a `level` (`urgent` or
  `warning`), a `title` and a line of detail; Telegram messages are in
  Russian too. A cleared alert stays the same record, marked resolved.
- `self alerts-channel --levels urgent|all`: by default only urgent alerts
  (and their resolution) go to Telegram or the webhook (owner decision);
  the levels can change without entering the target again.

## 1.62.2 - 2026-11-18

- Files with passwords (`.env`, `wp-config.php`, Bitrix `.settings.php`
  and `dbconn.php`, keys) are marked `secret` in file listings and the
  trash. `file archive` and `file extract` take `--without-secrets yes`:
  such files are not packed, and unpacking neither creates nor overwrites
  them; the answer names what was left out. The panel passes it for
  people without the right to see these files (owner decision).

## 1.62.1 - 2026-11-18

- Larena Panel 0.4.7: a job page that says plainly whether an action is
  done, failed or still running, with "Repeat" for a failed one; the
  background jobs badge on every page; "Updates" in the panel settings
  (versions of simai-env and the panel, check and update). Its checksum
  is pinned here.

## 1.62.0 - 2026-11-18

- `service stop` and `service start` (gateway `service:stop`,
  `service:start`). Only Redis and cron can be stopped; nginx, PHP-FPM and
  the database servers are critical and refused (`critical`), they only
  restart. The plan of a stop names the sites that lose their scheduler,
  Redis cache, sessions, queue or workers. `service list` shows
  `critical` and `can_stop`.

## 1.61.0 - 2026-11-18

- `file preview` (gateway `file:preview`): an image whole (base64) or the
  start of a text file, up to 5 MiB, with its type, size and sha256, so
  the panel shows a file without downloading it all.
- The site trash keeps 7 days instead of 30 (owner decision) and empties
  itself: `self status-refresh` prunes every site's trash hourly.
- A `site:db-browser` plan is refused with its reason (`no_https`,
  `no_database`, `no_php`, `alias`, `suspended`, `no_driver`) instead of a
  bare `plan_failed`.

## 1.60.0 - 2026-11-18

- Panel jobs explain themselves. `job:status` and `job:list` carry
  `started_at`/`finished_at`, a `title` ("Копия сайта demo.test"), the
  `object` (`site`, `owner`, `php`, …), `actor.kind`, `steps` with names
  and states from the command's progress lines, `progress` ("2 of 5"), an
  `outcome` in one phrase (for a failure, the command's last error) and
  `cancel` (can it stop now, what stays done).
- `job:list` takes `before`, `limit`, `state` and `since` and answers
  `counts {running, failed_since}`: one small request for an indicator of
  running and failed jobs in the panel header.
- Requests may carry `lang: ru`: plan labels and values, titles, step names,
  states and outcomes in Russian (`lib/i18n/ru.json`). Plans carry `title`,
  `display`, `effects_words`, `consequence` and `checks {blockers, notes}`:
  what would stop the action and what is worth knowing, from the plan
  check's own errors and warnings; a failed or refused plan has them too.
- `logs nginx` and `service log`: `--format json` adds entries with the
  time and its zone, level, status, method, path and client address;
  `--status 4xx,5xx` (access log) and `--priority err` (journal) filter on
  the server; up to 10000 lines for a download.
- `self describe` has the server's `timezone` and a `panel` block: domain,
  installed and pinned version, whether an update is available.

## 1.59.2 - 2026-11-18

- Package installs and upgrades never stop on a configuration file
  question. `php update` from a panel job left `php8.3-fpm` half configured
  ("end of file on stdin at conffile prompt") because `php-fpm.conf` had
  been changed. Every command now runs with `DEBIAN_FRONTEND=noninteractive`,
  `DPKG_FORCE=security-mac,downgrade,confdef,confold` and
  `UCF_FORCE_CONFFOLD=1`: a changed file is kept, the new default goes next
  to it as `*.dpkg-dist`. A server where this happened recovers with
  `dpkg --configure -a --force-confdef --force-confold`.

## 1.59.1 - 2026-11-18

- The Larena Panel follows its own certificate: after `ssl letsencrypt` or
  `ssl install` on the panel's domain its `APP_URL` becomes `https://` and
  `SESSION_SECURE_COOKIE=true`; after `ssl remove`, or before any
  certificate, `http://` and `false`; then `optimize:clear`. A login over
  http no longer loops on a secure-only cookie.

## 1.59.0 - 2026-11-18

- `site db-credentials`: the connection details of a site's database,
  password included, for another application or a desktop client. Panel
  gateway `site:db-credentials`: the password is in the job result, handed
  out once, never in the job or admin log.
- `site db-rotate` works on Bitrix and WordPress sites: the new password is
  written into `bitrix/.settings.php` and `dbconn.php` or `wp-config.php`
  (only the value equal to the old password, as the file's owner). A
  configuration with another password is refused in the plan; a failed
  write restores the old password.

## 1.58.0 - 2026-11-17

- `site db-browser`: a temporary database browser for one site. Adminer
  (pinned version and checksum) opens on the site's own HTTPS address under
  a random path, runs in the site's PHP-FPM pool as the site's user and is
  signed in to the site's database only; the password is never shown. It
  closes by itself after `--minutes` (default 60), on `db-browser-close`
  and with `site remove`. `db-browser-status` says whether it is open.
  Panel gateway: `site:db-browser` (the address handed out once),
  `site:db-browser-close`, `site:db-browser-status`.
- Panel gateway: `site:add` takes `ssl`, `ssl-email` and `ssl-redirect`,
  so a site and its certificate are one job.
- PHP site templates include `/etc/nginx/simai-tools/<project>.conf`.

## 1.57.5 - 2026-11-17

- Panel gateway: `profile:enable` and `profile:disable` (admin only, plan
  first) so the site wizard can switch a bundled profile on, such as
  1C-Bitrix or WordPress on a fresh server. `self profiles` answers
  `disabled [{id, title}]` with the switched-off profiles.

## 1.57.4 - 2026-11-17

- `ssl letsencrypt` and `ssl renew` take the ACME webroot from the site's
  nginx `/.well-known/acme-challenge/` alias. A site deployed into the
  release layout (public dir `current/public`, such as the Larena Panel)
  failed the HTTP challenge with 404: certbot wrote into `current/public`
  while nginx answered from `<root>/public`.

## 1.57.3 - 2026-11-16

- Zipped dumps: `site restore-ready` and `wp restore-ready` take
  `--dump x.sql.zip` (exactly one `.sql` inside; `__MACOSX` entries
  ignored), streamed into the site's database as the site user. A
  `.sql.zip` given as `--files` is refused with a pointer to `--dump`.
- `wp status` lists uploaded `.zip` site archives and `.sql.zip` dumps.

## 1.57.2 - 2026-11-16

- `site restore-ready` and `wp restore-ready` failed on servers where
  root's home is closed (`find: Failed to restore initial working
  directory`): the copy as the site user now runs from inside the unpacked
  archive. The restore tests close `/root` like a server does.

## 1.57.1 - 2026-11-16

- `site restore-ready --domain D --files F [--dump S] [--overwrite yes]`
  restores a plain PHP site (generic profile) from a `.tar.gz`, `.tgz`,
  `.tar` or `.zip` archive and an optional MySQL dump, as the site user;
  a backup first when it overwrites; the archive and the dump go to the
  site's trash. Gateway `site:restore-ready`; the generic `restore` route in
  `self profiles` is available now.
- `wp restore-ready` takes a `.zip` files archive too.
- `wp restore-ready` no longer gives the web root the staging folder's
  `0700` mode when the archive has no top folder (`./` entry); the site
  answered 403/404 after such a restore.
- Stand fixtures set 35: `site:restore-ready` refusals.

## 1.57.0 - 2026-11-16

- `site remove` that keeps the database or its user moves the site's
  `db.env` to `/etc/simai-env/kept-db/<domain>-<time>.env` (root only) and
  says where, instead of leaving it in the removed site's folder.
- `site redirect-list --output json` (`simai-site-redirects/1`: path
  redirects `{from, to, code}` and the whole-domain redirect); gateway
  `site:redirect-list` (read, owner-scoped).
- `file remove` moves into the site's trash (`<site>/.simai-trash/`, owned
  by the site user, outside `public/` and `releases/`) instead of deleting;
  `--permanent yes` still deletes for good. New `file trash-list`,
  `file trash-restore --id [--to]` (refuses an existing target) and
  `file trash-empty [--id]`; entries are kept 30 days, older ones go on the
  next trash command. New `file copy --path --to` inside the site (links
  copied as links, never followed; refuses an existing target). Gateway:
  `file:copy`, `file:trash-list`, `file:trash-restore`, `file:trash-empty`;
  `file:remove` now means "to the trash".
- `site transfer --domain D --owner O` hands a site to another owner: files,
  PHP-FPM pool, cron, workers and the owner's SSH/SFTP view move to O, the
  previous owner loses access; `backup data` runs first and the site keeps
  serving. Refuses an unknown or blocked owner, the current owner and the
  panel's own site. Panel gateway: `site:transfer` (administrator only) with
  the plan's list of what moves and named refusals.
- `site isolate` rewrites and restores every worker unit of the project
  (also app manifest workers without the main queue unit), and no longer
  waits 20 seconds when the previous user is an owner that runs other sites.
- `site suspend` / `site resume` pause and resume a site (the older
  `runtime-suspend` / `runtime-resume` are the same commands): a `503`
  HTML page with `Retry-After` (ACME challenge still served), the
  scheduler, cron jobs, enabled workers and app service, and the site's own
  PHP-FPM pool stopped; data untouched. Resume starts exactly what was
  stopped. The page is an include of every site template
  (`/etc/nginx/simai-suspend/<project>.conf`), so `set-php`, `ssl`,
  `name-add`, `nginx-custom` and `apache` keep it; `set-php` and `cron
  job-*` keep a paused site's runtime stopped; `site deploy` is refused
  while paused; the pause survives a reboot and `self migrate` (which moves
  pauses made by earlier releases to the include). Plans refuse an already
  paused site, a site that is not paused and the panel's own site.
- `site status`, `site describe` and `self describe` answer `suspended`;
  server alerts no longer report a paused site as down.
- Panel gateway: `site:suspend`, `site:resume` (refusals
  `already_suspended`, `not_suspended`, `panel_site`).
- `site cache-clear --domain D` (and `site:cache-clear` in the panel
  gateway) clears one site's caches: its scripts in the OPcache (from inside
  its own PHP-FPM pool, without touching other sites of the same PHP
  version), its nginx fastcgi/proxy cache when it has one of its own, and
  the framework cache of its profile (Laravel `optimize:clear`, WordPress
  object cache and transients, Bitrix cache directories), as the site user.
  The plan lists what will be cleared and what is skipped and why; alias,
  redirect and proxy sites are refused.

## 1.56.4 - 2026-11-13

- `site remove` no longer stops half way for a site with its own PHP
  settings (`site php-ini-set`), a Bitrix restore marker, extra names or a
  certificate record: their files in `/etc/simai-env/sites/<domain>/` are
  removed with the site.
- `panel install` and `panel update` install Larena Panel 0.4.6 (0.4.5 had
  an empty New site form).
- `panel install` and `panel update` raise the panel site's upload limits
  for its file manager (up to 1 GB): PHP `upload_max_filesize` 1024M and
  `post_max_size` 1100M, nginx `client_max_body_size 1100m` as the site's
  own directive, confirmed at once.
- `site add` for a WordPress site names `wp install` and `wp restore-ready`
  as the next step instead of the web installer.

## 1.56.3 - 2026-11-10

- `panel install` and `panel update` install Larena Panel 0.4.5: profile
  rules with one-click fixes and create-site ways (Bitrix, WordPress,
  Laravel) on the site card.

## 1.56.2 - 2026-11-10

- The Laravel create-site route ends with `laravel:finalize` (app key,
  migrations, config cache) after the deploy, so the panel can run it as a
  step. Fixture set 33 adds site status answers for WordPress and Laravel
  sites along their steps.

## 1.56.1 - 2026-11-10

- 1.56.0 shipped without its profile files: `self profiles` had no
  `routes`, and the memory check had no profile minimum. They are in now;
  fixture set 32 is re-recorded with routes and resources.

## 1.56.0 - 2026-11-10

- Site creation routes for the panel wizard (1.56.0). `self profiles`
  answers `routes` per profile: `new` (simai-env prepares PHP, database,
  scheduler; the application installs itself), `restore` (from a copy) and
  `repo` (a Git or archive release), each with its inputs and steps (gateway
  commands or `open_url`, always ending on `site:doctor`). Declared in the
  profile files (`PROFILE_ROUTES`, `PROFILE_ROUTE_<ID>_INPUTS`,
  `PROFILE_ROUTE_<ID>_STEPS`). Bitrix: new and restore; Laravel and Node:
  repo; static: new and repo; generic PHP: new, restore planned (`available: false`);
  WordPress (see below): new and restore.

- New `site status --domain D` (`--output json`: `simai-site-status/1`):
  route, step, next command, wizard URL and pending items in one shape for
  every profile. Bitrix follows `bitrix status`, Laravel answers deploy,
  configure, finalize, done; other profiles prepare or done. A profile adds
  its own answer with `site_status_profile_<profile>`. Panel gateway:
  `site:status` (read). Test `routes_e2e`; fixture set 32 (not recorded
  yet).

- `bitrix restore-ready --source <path>`: restore from an archive already on
  the server. Volumes uploaded over SFTP anywhere in the site directory
  (`<name>.tar.gz`, `.tgz`, `.tar` or `.enc.gz` with parts `.1 .. .N`) are
  moved into the docroot as the site user; `..`, paths outside the site or in
  another site's directory, symbolic links and hard-linked volumes are refused
  (`source_invalid`), an existing name in the docroot is never replaced.
  `--url <https URL>` (or `--url-file`) downloads the base volume (and the
  parts of an unsigned URL) as the site user into `restore-download`, at low
  priority and resumable: https only, no redirects, public addresses only,
  `SIMAI_BITRIX_URL_MAX_GB` per file; the URL never goes on a command line and
  is logged without its query string. Encrypted `.enc.gz` archives are
  recognized and validated.
- `bitrix restore-ready` names what it found (volumes, count, total size,
  encrypted, SQL dump in the archive) and answers it with `--output json`
  (`simai-bitrix-restore-ready/1`).
- Resources in plans. `site add` and `bitrix restore-ready` refuse when the
  server cannot take the site: free disk on the docroot filesystem below three
  times the archive (`not_enough_disk`), memory below the profile's new
  `PROFILE_MIN_RAM_MB` (`not_enough_ram`; bitrix 1536 MB), and warn below
  `PROFILE_RECOMMENDED_RAM_MB` (bitrix 4096 MB). Their JSON plans carry
  `data.resources`; the handlers check again before changing anything.
- Panel gateway: plans of `site:add` and `bitrix:restore-ready` carry
  `resources` (and `archive` for a restore); `not_enough_disk`,
  `not_enough_ram`, `source_invalid` and `url_invalid` are refused before a
  plan and before a job, with what the check found. `bitrix:restore-ready`
  takes `source` and `url`. Test `bitrix_restore_source_e2e`.
- Data backups skip `restore-download` (an archive download in progress).
- WordPress by one click. `wp install --domain D --title T --admin-user U
  --admin-email E [--locale ru_RU]` (plan without `--confirm yes`): the
  official core package for the locale checked against its published SHA-1,
  `wp-config.php` from `db.env` with fresh salts, `wp core install` as the
  site user, then `wp finalize`. The generated admin password is shown once,
  only in the result (human output, `data.admin_password` of `--output
  json`, or a panel job's result) and never in a log, the audit log, a job
  log or a file kept on disk.

- `wp restore-ready --domain D --files <archive> --dump <sql|sql.gz>`: a
  copy of a site from files inside the site directory (no `..`, no
  symlinks), unpacked and imported as the site user with the site's own
  credentials, `wp-config.php` DB constants from `db.env`, `home`/`siteurl`
  and links rewritten with `wp search-replace` when the domain changed, then
  `wp finalize`; `--overwrite yes` backs the current site up first.

- `wp status --output json` (`simai-wp-status/1`): route
  new|restore|installed|none and step prepare|upload|install|finalize|done
  with `next`, `url`, `pending` and the uploaded `files`/`dumps`.

- WordPress profile rules for `site doctor` and `site check-fix`:
  `wordpress.leftovers`, `wordpress.config-perms`, `wordpress.debug-off`,
  `wordpress.cron`; `wp finalize` applies them. `wp-config.php` edits run as
  its owner and never follow a symlink.

- WP-CLI is the official phar checked against its published SHA-512, kept
  root-owned in `/usr/local/lib/simai-env/wp-cli.phar`, and always run as
  the site user; `wp installer-ready` checks the core package's SHA-1 too.

- Panel gateway: `wp:status`, `wp:install`, `wp:restore-ready`,
  `wp:finalize`; job results can hold values shown once (`job:status`
  returns `admin_password` in the first answer after the job ended, then
  `shown_once`). Test `wp_install_e2e`.

- `bitrix.db-charset` warned on a utf8mb4 database with the MySQL 8
  collation `utf8mb4_0900_ai_ci` (a real restored site): only the charset
  counts now, and `bitrix finalize` keeps such a database as it is.

- Panel gateway: `laravel:finalize {domain, migrate}`, the `next` command of
  the Laravel `configure` step (APP_KEY after a deploy from the panel).

- `wordpress.leftovers` moves dumps, `.wpress` and archives whose name says
  they are a copy of the site (backup, dump, full, site, ...); other zip or
  tar files the site serves stay.

## 1.55.1 - 2026-11-10

- `bitrix.timezone` warned when PHP said `UTC` and the server `Etc/UTC`
  (one zone, two names).
- Fixture set 31 re-recorded: the restored-site step of the recording did
  not run in 1.55.0, so `bitrix-status.finalize`, `bitrix-status.done`,
  `plan.site-check-fix`, `job-site-check-fix*` and the Bitrix doctor answer
  showed the wrong state.

## 1.55.0 - 2026-11-10

- Profile rules with a one-click fix. `site doctor` reports Bitrix rules
  learned on a restored real site (restore files in the web root, `.default`
  folders, MySQL session modes, database charset, PHP time zone vs server,
  OPcache baseline) and, for PHP sites, graceful PHP-FPM reloads. Each
  rule has a stable `key`; a failing one names its `fix`, and the JSON answer
  says `since` when it first failed. New `site check-state` and `site
  check-fix --id <key>` (plan, then `--confirm yes`), the same steps that
  `bitrix finalize` and `self migrate` run. Test `site_checks_e2e`.

- `bitrix status --output json`: the route and step of a Bitrix site
  (prepare, upload, validate, run_restore, run_setup, finalize, done) with
  the wizard URL and the rules finalize still has to fix.

- Panel gateway: `site:check-state`, `site:check-fix` (refused
  `unknown_check` / `check_ok`, the plan carries the title and what the
  button does), `bitrix:status`, `bitrix:restore-ready`, `bitrix:finalize`.
  `site:add` of a profile switched off on the server is refused
  `profile_disabled`: 1.54.0 checked it only when the site was created, and
  its recorded answer `plan.site-add-disabled-profile` showed a plain plan
  (the stand had every profile on). Fixture set 31: the stand keeps `node`
  off; new answers for Bitrix steps, rules and fixes.

## 1.54.1 - 2026-11-10

- Larena Panel 0.4.3: while the server does not answer in time, panel pages
  show its last answers under a "silent since" line.

- The installer sets PHP-FPM `process_control_timeout = 10s` on a new
  server too (existing servers already get it from `self migrate`).

## 1.54.0 - 2026-11-10

- Bitrix sites: nginx refused every `.default` folder as a hidden file, so
  admin tables and filters drew without their styles and scripts. New sites
  serve them; `self migrate` repairs existing Bitrix sites (hidden files such
  as `.env` and `.git` stay closed).

- `site add` without `--confirm yes` (and the panel gateway's plan) already
  refuses a disabled profile with the same message as the run, naming
  `profile enable --id <id>`, instead of a plan that fails on confirm.
  Test `profile_e2e`.

- PHP-FPM reloads by the toolkit (`bitrix perf-apply`, `site php-ini-set
  --apply yes`, ...) killed busy workers, so a running request got 502.
  `php install`, the installer and `self migrate` now set
  `process_control_timeout = 10s` in `[global]` of `php-fpm.conf` (an
  administrator's non-zero value stays). Test `php_e2e`.

- Bitrix hosts: `site doctor` warned about OPcache memory, interned strings,
  max accelerated files and `realpath_cache_ttl`, which a pool cannot change.
  A Bitrix `site add` / `set-php`, `bitrix php-baseline-sync` (and so
  `perf-apply`) and `self migrate` write
  `/etc/php/<version>/fpm/conf.d/99-zz-simai-opcache.ini` (256 / 16 / 20000 /
  600, never lower than other ini files set). `site doctor` and `site fix`
  read INI values as PHP-FPM sees them (FPM `php.ini` and `conf.d`, not CLI),
  and `site fix` no longer writes OPcache memory keys into the pool.
  Test `php_e2e`.

- `bitrix finalize` after a restore fixes what the Bitrix site checker
  flagged: it appends `SET SESSION sql_mode=''` and
  `SET SESSION innodb_strict_mode=0` to the restored `after_connect_d7.php`
  (charset lines and `.settings.php` stay as they are), sets the site
  database default back to `utf8mb4`/`utf8mb4_unicode_ci` (tables are not
  converted; the number still on `utf8mb3` is reported), and moves the
  archive volumes, `restore.php` and the `bitrix/backup/*.sql` dump out of
  the public docroot into `<site root>/restore-archive/` (mode 700). Each
  step shows in the result table; a second run changes nothing. Test
  `bitrix_finalize_e2e`.
- `bitrix php-baseline-sync` sets PHP `date.timezone` to the host time zone
  when the site has no such override (PHP ran in UTC while MySQL used the
  system zone), and keeps the site's other `site php-ini-set` overrides
  instead of replacing them with the baseline.
- `bitrix perf-status` reports the session modes as ready when they come
  from `after_connect_d7.php`. The Bitrix DB preseed cleans up its temp
  files if moving a file into place fails.
- `backup data` and `backup data-verify` run their heavy work (dump and
  gzip, file archive, `age`, checksums, archive and restore-test checks) at
  low priority: `nice -n 10` (`SIMAI_BACKUP_NICE`) and `ionice -c3` when
  available, for manual, scheduled and panel runs alike; exit codes are
  unchanged. Site file backups no longer pack `<site root>/restore-archive/`.
  A nightly backup of a 1 GB Bitrix site on a 2 CPU server had pushed the
  load to 14 and the panel gateway to 4-9 s per call. Test `backup_tests`.

## 1.53.0 - 2026-11-08

- A site's extra names: `site names`, `site name-add --name N [--mode
  serve|redirect]`, `site name-remove`. `www` and other domains either show
  the site or answer 301 to its main domain; the name must point here and
  belong to no other site; a site's Let's Encrypt certificate is extended to
  every name, and a name it cannot cover is taken back. Panel gateway:
  `site:names`, `site:name-add`, `site:name-remove` (owners for their own
  sites); the gateway names its refusals before a job starts: `name_taken`,
  `name_is_primary`, `name_limit`, `name_unknown`. Test `names_e2e`.
- Larena Panel 0.4.2.

## 1.52.1 - 2026-11-07

- Larena Panel 0.4.0: pages render from answers the panel refreshes in the
  background every minute, the overview asks its reads as one batch, and
  available updates show in the alert bar and on the overview.
- Panel jobs: a job that ended between the gateway's two looks (exit code,
  then systemd) was reported `failed` although it succeeded; the gateway
  looks at the exit code again before saying so, and a systemd answer it
  cannot read means "running", not "failed".
- Removing an SFTP account, a site account or an owner waits until the
  user's processes have exited before unmounting and deleting the user (up
  to 5 s), and the jail unmount retries; an SFTP session still closing made
  the removal fail now and then.
- `cmd | grep -q` under pipefail failed when grep stopped reading early and
  the writer got SIGPIPE; every such check in the toolkit and the panel tests
  now lets grep read to the end.
- Panel tests print the job state and the last log lines when a job check
  fails.

## 1.52.0 - 2026-11-07

- Panel gateway: a `batch` request answers up to 12 reads in one call, four
  at a time, each checked, scoped and logged as if it came alone. Five reads
  of the overview: 4.3 s one by one, 2.6 s as a batch on a 2-CPU server.

## 1.51.7 - 2026-11-07

- Larena Panel 0.3.2: after sign-in the administrator lands on the server
  overview (the sign-in went to the sites before); "Overview" is the first
  menu row.

## 1.51.6 - 2026-11-07

- `panel domain` prepares the certificate check folder before asking Let's
  Encrypt: a panel with releases serves `current/public`, and the ACME
  location's `<root>/public` did not exist, so no certificate was issued.

## 1.51.5 - 2026-11-07

- A panel domain with a certificate also answers on the panel port with
  that certificate: `https://<domain>:8500` has no browser warning, while the
  address by IP keeps the self-signed one.

## 1.51.4 - 2026-11-06

- `site deploy` and `panel update` no longer refuse a release for a PHP
  extension that is installed: the check read `php -m` through `grep -q`,
  which under pipefail failed now and then when php got SIGPIPE. The same
  pattern is fixed in the database, redis and OPcache checks.

## 1.51.3 - 2026-11-06

- Larena Panel 0.3.1: after sign-in the server overview opens first, with
  recommended actions (do now / not done / done, one click each through
  plan and confirm); the panel address screen (domain, port, address by IP).

## 1.51.2 - 2026-11-06

Found by installing on a fresh cloud server (Ubuntu 24.04, 2 CPU, 2 GB):

- A database server the bootstrap installs listens on 127.0.0.1 only
  (`/etc/mysql/conf.d/99-simai-network.cnf`); Percona listened on every
  address. An existing database server is not touched.
- `install.sh --with-panel` turns on the firewall (SSH, HTTP, HTTPS and the
  panel port; `--no-firewall` leaves it alone), and `self firewall-ensure`
  keeps the panel port open, so the security center's fix no longer locks
  the panel out.
- `install.sh` installs curl when it is missing (minimal images; `wget -qO-
  … | sudo bash` works).
- Security center: the panel without a domain is not reported as a site
  without HTTPS; it gets a low "attach a domain" note instead.

## 1.51.1 - 2026-11-06

- `install.sh --with-panel` without `--panel-domain`, and `--panel-port`:
  the installer part of 1.51.0, left out of that release. README: the one
  command for a server with the panel.

## 1.51.0 - 2026-11-06

- The panel without a domain: `install.sh --with-panel` and `panel install`
  no longer need one. Every panel answers on `https://<server address>:8500`
  (`--port` / `--panel-port`) with a self-signed certificate whose SHA-256
  the install prints; the port is opened in ufw. The end of the install
  output has the panel's addresses and the one-time sign-in link for each,
  and `install.sh` does not open the menu over it.
- `panel domain --domain D [--email E]`: checks that D points here, gets a
  Let's Encrypt certificate and serves the panel at `https://D`; nothing is
  left when the certificate does not come. `--remove yes` takes it away.
- `panel port --port N` and `panel ip-access --enabled yes|no` are timed
  changes, undone unless confirmed, so a blocked port never locks anyone
  out. `panel address` (`simai-panel-address/1`) says where the panel
  answers. Gateway: `panel:address`, `panel:port`, `panel:ip-access`,
  `panel:domain`, administrator only.

## 1.50.0 - 2026-11-06

- Load history for provider-style charts: every point of
  `self metrics-history` also has `cpu_percent`, `net_rx_bytes_per_s`,
  `net_tx_bytes_per_s`, `disk_read_bytes_per_s` and `disk_write_bytes_per_s`
  (averages over the step: physical interfaces, whole physical disks), and
  the answer has `host` with the link speed and the kind of the system disk
  (`nvme`, `ssd`, `hdd`, `virtual`). New periods: `hour` (1-minute points,
  from a light per-minute cron sample) and `6h` (5-minute points). Additive:
  older points answer `null` for the new fields. Panel fixtures: set 26 with
  `self-metrics-history.hour` and `.week`.

## 1.49.2 - 2026-11-06

- Update checks run by themselves: the five-minute `self status-refresh`
  checks the update channel every 6 hours (mode `check`, the default; `self
  auto-update-disable` turns it off), so `self auto-update-status` and the
  panel's update offer have a fresh remote version without anyone running a
  command. The check gives up after 10 seconds and keeps only a version.

## 1.49.1 - 2026-11-06

- SIMAI Guard link: while the ClamAV daemon runs, Bitrix sites get
  `SIMAI_GUARD_CLAMAV_SOCKET` in their PHP-FPM pool and cron file, so the
  `simai.guard` module checks files with the server's antivirus without
  setup; `clamd.conf` gets `AlertExceedsMax yes`. Kept by the hourly
  refresh and `security scan`, removed when the daemon stops.

## 1.49.0 - 2026-11-06

- MCP: AI assistants (Claude, Codex, Cursor...) manage the server over SSH,
  through the panel gateway with its roles, checks and audit log.
  `mcp enable`, `mcp key-add --pubkey-file K --owner O | --admin yes`,
  `mcp key-remove`, `mcp status` (ready lines for clients), `mcp disable`.
- Tools: `simai_overview` (who you are, what you may call), `simai_read`,
  `simai_plan` (a plan and a one-time token), `simai_confirm` (runs exactly
  that plan), `simai_job`. The role comes from the key's forced command;
  code running as an owner cannot reach it; MCP keys are not managed over
  MCP.
- Panel gateway: `mcp:status`, `mcp:enable`, `mcp:disable`, `mcp:key-add`,
  `mcp:key-remove` (administrators). An action that needs no confirmation
  now answers a preview plan instead of `plan_failed`.

## 1.48.0 - 2026-11-06

- Country blocking. `security geo --mode deny|allow --countries CN,KP`
  drops connections from the listed countries, or from everyone else, in
  the kernel (nftables, before ufw), on web ports or every port. This
  server, private networks and the administrator's own address are never
  dropped; `allow` and every-port rules are undone unless confirmed, so a
  mistake cannot lock anyone out. Rules survive reboots.
- The country data is DB-IP Lite (CC BY 4.0), downloaded on first use and
  refreshed monthly; `security geo-status`, `geo-update`, `geo-lookup --ip`.
- Panel gateway: `security:geo`, `security:geo-status`,
  `security:geo-update`, `security:geo-lookup` (administrators).

## 1.47.0 - 2026-11-06

- Protection from floods and attack scanners. `security web-protect` limits
  requests per address on all sites and the panel (bursts pass; this
  server's own addresses never limited) and slows known scanners to 6
  requests a minute; Fail2ban then bans addresses that keep hitting the
  limit or probe for admin pages.
- Protection levels: `security level --set basic|enhanced|strict` turns on a
  bundle (firewall, daily security updates, Fail2ban; web limits, ClamAV and
  SSH keys only from `enhanced`; tighter limits and longer bans in
  `strict`), showing the steps first. `security status` shows the level.
- Panel gateway: `security:web-protect`, `security:level` (administrators).

## 1.46.0 - 2026-11-06

- Malware check of site files. `security files-scan` looks for web shells and
  backdoors with simai-env's own signatures (code run from encoded strings,
  commands from request input, known shell kits, PHP in upload folders) and
  with ClamAV when it is installed; all sites are checked every night at the
  lowest priority. Suspicious files are a critical problem in `security
  status` and open an alert; `security files` lists them.
- Quarantine: `security quarantine` moves a file out of the site (root only),
  `security quarantine-list` and `security quarantine-restore` put it back
  with its owner and mode.
- `security fix --check antivirus` installs ClamAV with daily signature
  updates (its daemon only with 4 GB of memory or more).
- Panel gateway: `security:files-scan`, `security:files`,
  `security:quarantine`, `security:quarantine-list`,
  `security:quarantine-restore` (administrators).

## 1.45.1 - 2026-11-06

- `security status`: one kind of problem counts once at its worst in the
  score, plus a point for each further site with it (up to 5), so a server
  with many sites is not scored near zero for one missing setting.

## 1.45.0 - 2026-11-06

- Security center. `security status` checks the server and its sites by
  itself and gives a score with the problems, most serious first: waiting
  security updates, automatic updates, a pending restart, SSH passwords and
  root login, the firewall, Fail2ban, databases and caches open to the
  network, the panel open to everybody, PHP without security support,
  sites without HTTPS, expiring certificates, sites without a daily backup
  or a checked one, no copies outside the server, known vulnerabilities in
  the sites' Composer and npm packages (OSV) and an old WordPress. Each
  problem carries the one-click fix (a panel command) or what to do.
- `security scan` asks the vulnerability databases now; otherwise once a day
  from the status refresh. Only package names and versions leave the
  server; `SIMAI_SECURITY_ONLINE=no` turns it off.
- `security fix --check auto_updates|fail2ban|ssh_password`; SSH keys-only is
  refused while no key is set.
- Serious problems open `security_risk` alerts. Panel gateway:
  `security:status`, `security:scan`, `security:fix`, `self:firewall-ensure`
  (administrators).

## 1.44.0 - 2026-11-06

- Off-site backups to S3. `backup storage-add` registers an S3 or
  S3-compatible storage (AWS, Yandex Object Storage, Selectel, VK Cloud,
  Cloudflare R2, Backblaze B2, MinIO); the keys are read from files, checked
  with a write, read and delete before they are saved, kept root-only and
  never shown. Every data backup, manual or scheduled, is then uploaded to
  the default storage, which keeps the newest backups of each site
  (`--keep`, default 30). A failed upload keeps the local backup and opens a
  `backup_offsite_failed` alert; `site describe` shows `last_offsite`.
- `backup storage-list`, `storage-test`, `storage-copies`, `storage-remove`,
  and `storage-fetch`, which downloads a copy with its checksums checked so
  `backup data-restore` can restore it, also on a new server. `backup data
  --storage NAME|none` picks the storage for one backup.
- Panel gateway: `backup:storage-*` for administrators; the keys show as
  `(stored)` and are never kept in job records.

## 1.43.2 - 2026-11-06

- Faster panel reads. The slow apt queries behind `software list` and `php
  list` (`apt-get -s upgrade`, `apt-cache policy`, `apt-cache pkgnames`)
  are kept in `/var/lib/simai-env/cache/apt` until the package state
  changes (dpkg status, package lists, apt sources), so they are never
  stale; the cache is refilled after package changes made by simai-env and
  every five minutes by `self status-refresh`. On the stand both lists
  answer in about 0.2 s instead of 2.3-2.6 s.
- `self update-plan --target env` keeps the update channel's answer for 10
  minutes (about 0.2 s instead of 2.2 s); `software refresh` and `self
  update` ask again.

## 1.43.1 - 2026-11-05

- `software list`: the `php` row shows the installed PHP versions, and
  `php_extensions` names the extension of every PHP-FPM version
  (`php8.3-redis`), which `software install` and `software remove` act on.

## 1.43.0 - 2026-11-05

- Server programs as a catalogue. `software list` lists 17 programs (web
  server, Apache, Certbot, Fail2ban, MySQL, PostgreSQL, Redis, Memcached,
  PHP, Node.js, Composer, Git, ImageMagick, jpegoptim, OptiPNG, FFmpeg,
  Supervisor) with a title, purpose, group, state and the actions allowed,
  and the reason when one is not (`required_by_env`, `used_by_sites` with
  the sites, `has_certificates`, ...).
- `software install` installs every program from the catalogue (with its
  PHP extension for every PHP-FPM version) and updates an installed one.
- New `software remove`: `apt-get remove`, configuration and data stay;
  refused while sites need the program and when apt would take a package
  the server needs.
- Panel gateway: `software:remove`; the plans of `software:install` and
  `software:remove` carry the program's catalogue row.
- Recorded panel answers: set 20.

## 1.42.1 - 2026-11-05

- `self update-plan` answers codes next to its texts, so the panel can
  show them in the reader's language: `backup_item {kind, path}`,
  `restart_items [{kind, target}]`, `rollback_kind`.
- For a panel installed from its own archive, `self update-plan --target
  panel` compares with the version the build declares in
  `panel-build.json`, so an older pinned build is no longer offered as an
  update.
- Recorded panel answers: set 19.

## 1.42.0 - 2026-11-05

- Apache mode for PHP sites that rely on `.htaccess`. New `site apache
  --domain D --enable yes|no`: nginx stays in front (HTTPS, access rules,
  own directives) and passes the site to Apache on `127.0.0.1:8088`, which
  reads `.htaccess` and runs PHP through the site's own PHP-FPM pool.
  Apache is installed on first use and never listens outside the host. If
  Apache rejects the configuration or the site stops answering, everything
  is put back. `site set-php`, HTTPS changes and site removal keep both
  servers in step. `site describe` shows `web_server`; `software list`
  shows Apache.
- Panel gateway: `site:apache`, administrator only.
- Tests: `apache_e2e`.
- Recorded panel answers: set 18.

## 1.41.0 - 2026-11-05

- A site's own nginx directives. New `site nginx-custom --domain D
  --content-file F [--window S]`: included at server level from
  `/etc/nginx/simai-custom/<project>.conf`; applied only when `nginx -t`
  accepts them and the site still answers, and undone after the window
  unless `change confirm` keeps them. `site nginx-custom-show` shows them.
  New sites include the file; older ones get the include on first use.
  Removing a site removes its directives.
- Panel gateway: `site:nginx-custom`, `site:nginx-custom-show`,
  administrator only.
- The local stand: `stand.sh up` starts a stopped stand instead of
  recreating it, so the panel and its state survive.
- Tests: `nginx_custom_e2e`.
- Recorded panel answers: set 17.

## 1.40.0 - 2026-11-05

- File manager, part 2. New `file upload` (any file up to 1 GiB, checked
  against its sha256, never replacing a file unless asked), `file archive`
  (`.zip`, `.tar.gz`, `.tgz`, `.tar`; links stored, never followed) and
  `file extract` (files and directories only; an entry leading outside the
  destination refuses the archive; limits on entries and size; no overwrite
  unless asked). All run as the site user inside the site directory.
- Panel gateway: `file:upload` carries the file after the request line like
  `site:deploy`; `file:archive`, `file:extract`.
- Tests: `file_e2e` covers uploads, archives and extraction.
- Recorded panel answers: set 16.

## 1.39.0 - 2026-11-04

- File manager. New `file list|stat|read|cat|write|mkdir|rename|remove
  --domain D --path P`: inside the site directory, as the site user, never
  following links; `write` is atomic and takes `--expect-sha256` to refuse
  overwriting a file changed since it was read.
- Panel gateway: `file:list`, `file:stat`, `file:read`, `file:write`,
  `file:mkdir`, `file:rename`, `file:remove`, for owners on their own sites;
  `file:download` streams the bytes after the answer line (up to 1 GiB).
- Tests: `file_e2e`.
- Recorded panel answers: set 15.

## 1.38.0 - 2026-11-04

- Server software. New `software list`: nginx, the MySQL server, PostgreSQL,
  Redis, Node.js and certbot with installed and candidate versions, and the
  waiting system updates with security ones, kept-back packages and whether a
  reboot is pending (`--output json`, `simai-software/1`).
- New `software refresh` (the apt index) and `software update
  [--security-only yes]`: upgrades installed packages only, keeps changed
  configuration files, tests nginx and PHP-FPM and asks every site before
  and after; a site that stops answering fails the command with its name.
- New `software install --name node|redis|postgresql [--version V]`. Node.js
  comes from the pinned NodeSource repository; a major change is refused
  while node sites exist.
- Panel gateway: `software:list`, `software:refresh`, `software:update`,
  `software:install`, administrator only.
- Tests: `software_e2e`.
- Recorded panel answers: set 14.

## 1.37.0 - 2026-11-04

- PHP as software of the host. `php list` shows the sites on each version,
  waiting package updates and the versions apt can install (`--output json`,
  `simai-php/1`).
- New `php remove --php X`: only a version no site uses, and never the system
  version or the one behind the `php` command.
- New `php extension --php X --name N --enabled yes|no`: turns an extension
  on or off for PHP-FPM, installs its package when needed, puts the previous
  state back when PHP-FPM rejects the change.
- New `php update --php X`: package fixes within the version; PHP-FPM is
  tested and restarted, and the sites on that version are asked before and
  after.
- Panel gateway: `php:list`, `php:install`, `php:remove`, `php:extension`,
  `php:update`, administrator only.
- Tests: `php_e2e`; `host_e2e` no longer depends on the cases before it.
- Recorded panel answers: set 13.

## 1.36.0 - 2026-11-03

- `ssl letsencrypt --challenge dns`: a certificate through a DNS TXT record,
  also for a single domain, so it can be issued before the domain points at
  the server. Wildcard certificates keep using DNS.
- New `ssl dns-credentials --provider cloudflare --token-file F` stores the
  Cloudflare API token once (`/etc/simai-env/dns/cloudflare.ini`, root 0600);
  DNS challenges and renewals use it. `ssl dns-status` shows whether it is
  set, never the token (`simai-ssl-dns/1`).
- Renewal of a non-wildcard DNS certificate keeps the DNS challenge.
- Panel gateway: `ssl:dns-credentials` (administrator only, the token is a
  secret), `ssl:dns-status`; `ssl:letsencrypt` takes `challenge` and
  `wildcard`.
- Recorded panel answers: set 12.

## 1.35.0 - 2026-11-03

- New `firewall status`, `firewall rule-add`, `firewall rule-remove`,
  `firewall block`, `firewall unblock` (ufw) and `panel access --allow` (only
  these addresses open the panel). Every change is timed: unless `change
  confirm --id` comes within the window (default 120 s), the server puts the
  previous rules back by itself; a reboot does not keep an unconfirmed change.
  SSH, HTTP and HTTPS cannot be closed (`simai-firewall/1`, `simai-change/1`).
- Address blocks can end by themselves (`--ttl`).
- Every site's nginx file includes `/etc/nginx/simai-access/<project>.conf`
  (absent unless panel access sets it).
- Panel gateway: `firewall:*`, `panel:access` (a list or a comma list),
  `change:confirm`, `change:status`, administrator only. `job:status` carries
  `result` (`{change_id, kind, expires_at}` for timed changes).
- Docs: `cron:job-runs` fields are `started_at` and `finished_at`.
- Recorded panel answers: set 11.

- Container cases with node sites (`node_e2e`, `profile_e2e`, `app_e2e`) pass
  on Ubuntu 22.04: where the distribution ships Node.js older than 18, they
  install Node.js from the pinned NodeSource repository as bootstrap does.

## 1.34.0 - 2026-11-02

- New site cron jobs: `cron list`, `cron job-add --domain D --schedule
  '*/5 * * * *' --command '...'`, `cron job-remove`, `cron job-enable`,
  `cron job-disable` (by `--id`) and `cron job-runs --id ID` (last runs with
  exit code and output tail). Jobs run as the site user in the site
  directory, never overlap, and keep their last 50 runs
  (`simai-cron-jobs/1`, `simai-cron-runs/1`).
- `site remove` removes the site's jobs and run records; `site isolate`
  moves the jobs to the new user.
- Panel gateway: `cron:list`, `cron:job-add`, `cron:job-remove`,
  `cron:job-enable`, `cron:job-disable`, `cron:job-runs`, for owners on their
  own sites; an unknown job id is refused (`unknown_cron_job`).
- Fix: `access remove` left the account's access entries on the site
  directories. The next account created with the same uid (often a new site
  user) could read and write every site. Removal now drops them, and a new
  site user, owner or SFTP account drops entries left by older versions.
- Recorded panel answers: set 10.

## 1.33.0 - 2026-11-02

- New `service list`, `service restart`, `service reload`, `service log` for
  nginx, PHP-FPM, MySQL/MariaDB, PostgreSQL, Redis and cron. nginx and
  PHP-FPM test their configuration first; a failed restart prints the
  unit's last journal lines.
- New `self profiles`: the enabled site profiles with the `site add`
  arguments, values and defaults of each (`simai-site-profiles/1`).
- New profile `proxy`: `site add --profile proxy --upstream-port P
  [--upstream-path /app/] [--websockets yes]` proxies a domain to a service
  on 127.0.0.1.
- Panel gateway: `service:*` (administrator only), `self:profiles`, and
  `site:add` with profiles `proxy` and `bitrix` (`bitrix-files`).
- Larena Panel 0.3.0 is the pinned build: `panel install` installs it, and
  `self update --target panel` moves 0.2.0 panels to it.
- Recorded panel answers: set 9.

## 1.32.0 - 2026-11-02

- `self update --check-sites yes` notes which sites answer, updates, and
  asks them again; if a site that answered stops, the previous toolkit comes
  back from the pre-update archive and the command fails. `self update
  --target panel` updates the panel build (`panel update`).
- New: `self update-plan [--target env|panel]`: installed and available
  version, release notes in between, backup, restarts, checked sites,
  rollback (`simai-update-plan/1`).
- Panel gateway: `self:update-plan {target}` and `self:update {target}`,
  administrator only. The update plan carries the update details; the job
  always checks the sites and cannot be cancelled midway
  (`not_cancellable`).
- Recorded panel answers: set 8.

## 1.31.0 - 2026-11-01

- Server watch: the five-minute `self status-refresh` also keeps an alert
  list (disk 90%, certificates under 14 days or a failed renewal, a site or
  the panel not answering or answering 5xx twice in a row, no backup in 48
  hours, failed backups and backup checks) and a 31-day load history, so both
  work while the panel is down. New and resolved alerts go to a webhook or a
  Telegram chat.
- New: `self alerts`, `self alerts-ack`, `self alerts-channel`, `self
  alerts-test`, `self metrics-history`. Every backup records its result for
  the watch.
- Panel gateway: the same five commands; `self:alerts` per owner,
  `self:alerts-channel`, `self:alerts-test` and `self:metrics-history`
  administrator only. Secret arguments (the Telegram token) are not kept in
  plans or job records.
- Recorded panel answers: set 7. Fixed: set 6 pinned `args.backup` of every
  command, so `plan.site-add-no-backup.json` showed a backup name instead of
  `no`.

## 1.30.0 - 2026-11-01

- Panel gateway, stage 10: a site's SFTP accounts, key only:
  `access:list`, `access:create-project {domain, login, pubkey}`,
  `access:add-key`, `access:disable`, `access:enable`, `access:remove`. The
  gateway takes the site from the account and checks the owner; global
  accounts and passwords stay with the administrator.
- `access create-project --pubkey-file` creates an account with no password;
  `access enable` keeps such an account key-only. `access list` answers JSON.
  Files uploaded by a project account are granted to the user the site runs
  as; an isolated site no longer grants the shared account.
- `backup data-schedule --verify yes` checks the newest copy after each
  scheduled backup. Checks by name are kept as the site's `last_verify` in
  `self describe` and `site describe`. `backup data-verify` takes `--backup
  latest` and `--restore-test auto`.
- `site add --backup yes|no`, default yes: a new site gets the daily data
  backup. `site remove` drops the site's backup schedule (backups stay).
- Certificate renewals: `ssl renew-due`, run by `/etc/cron.d/simai-certbot`,
  renews one certificate at a time and records failures; a certbot deploy
  hook records successes. `site describe` shows `certificate.last_renew`.
  `self migrate` moves older hosts to the new cron and hook.
- `panel status` shows whether the panel's scheduler entry is installed.
- Recorded panel answers: set 6.

## 1.29.0 - 2026-11-01

- New: `site set-profile --domain D --profile node` turns a deployed static
  site into a node site (static root plus a service) without a new release:
  a port in `service.env`, the vhost from `nginx-node.conf` with the same
  certificate, redirects and path rules, `public/` as the ACME directory
  node sites keep. `current` and every release stay; until a release brings
  `node.start`, nginx serves `current` the way the static profile does, with
  one reload and no gap. Plan unless `--confirm yes`; a busy port or a
  failing `nginx -t`/reload restores the previous vhost, routes, port record
  and symlink. `--profile static` switches back while `current` is a static
  release.
- `site deploy-rollback` to a static release of such a site serves it again
  and stops the service; a failed first node release returns to the static
  release instead of a proxy to a stopped service.
- New container case `profile_e2e`.

## 1.28.0 - 2026-11-01

- Panel gateway, stage 9: `backup:data-restore`, `backup:data-verify` and
  `backup:data-schedule` by backup name; `php:extensions`,
  `site:php-ini-list|set|unset` with an allowlist of keys and values;
  `self:metrics` (administrator only); `db:list`; `site:db-rotate`;
  `logs:nginx` with `match`. `self:describe` lists the commands the panel
  user may call (`gate.commands`).
- `backup data-restore` takes `--backup NAME`, `--db` and `--files`; before
  replacing the database it takes an ordinary backup of the current one
  instead of a separate `pre-restore-*.sql.gz` dump, so it can be restored
  back the same way. `backup data-verify` takes `--domain` with `--backup`.
- `backup data` without `--keep` keeps as many backups as the site's
  schedule does (7 without a schedule), and never writes into an existing
  backup made in the same second.
- New: `self metrics`, `php extensions --php V`. `db list`, `site
  php-ini-list` and `logs nginx` answer JSON with `--output json`.
- `site db-rotate` keeps the owner and mode of the site's `.env`, rebuilds a
  cached Laravel config and restarts the workers, so the site keeps working
  with the new password.
- Recorded panel answers: set 5.

## 1.27.0 - 2026-11-01

- Each site in `self describe` and `site describe` shows whether it answers
  (`answers`: HTTP status of its health path, checked through nginx), its disk
  use (`disk`) and its newest data backup (`last_backup`); owners show their
  sites' disk use and whether they are blocked. `self status-refresh` measures
  answers and disk; cron runs it every five minutes, installed by
  `self migrate` and `panel install`.
- `owner block --name N` and `owner unblock`: the owner's SSH and SFTP access
  stops (the account expires, open sessions end) and panel requests made as
  the owner are refused; the sites keep serving. Also in the panel gateway,
  administrator only.
- Recorded panel answers: set 4, with plans for `site:set-php`,
  `owner:create`, `owner:block` and `site:add` with the laravel profile.

## 1.26.1 - 2026-10-31

- `panel install` enables the laravel profile: `install.sh` leaves only the
  core profiles enabled, so on a new server the panel build was refused.
- `install.sh` uses MySQL by default on Ubuntu 26.04, where Percona publishes
  no server packages; the installer failed there without `SIMAI_INSTALL_DB`.

## 1.26.0 - 2026-10-31

- `panel install --domain D` installs the published Larena Panel: the version
  and sha256 pinned in `admin/panel-release.env` (0.2.0), checked before
  unpacking. `--version V --sha256 S` chooses another release.
  `--placeholder yes` installs the placeholder, which used to be the default.
- `panel update` without a source moves to the pinned version; it does nothing
  at that version and never steps back without `--version`. `panel status`
  shows the installed and the pinned version.
- `install.sh --with-panel --panel-domain D [--panel-email E]` installs the
  panel with the server, like the `SIMAI_INSTALL_PANEL_*` variables, which now
  also get the published build instead of the placeholder.

## 1.25.0 - 2026-10-30

- The panel build is installed through `site adopt`, so it gets the
  requirements of its manifest and `composer.json`, its `.env` (production
  mode, `APP_URL`, database values), `APP_KEY`, migrations, workers and the
  scheduler, and then a release to roll back to. A build that does not answer
  its health path is not installed: nothing is left behind.
- `panel update --archive F --sha256 S` (or `--git/--ref`) updates the panel
  build: a data backup first, then a deploy that migrates before the switch,
  and a rollback when the new release does not answer. `.env`, the database
  and `storage/` survive.
- New site databases grant `REFERENCES`: without it MySQL refuses the foreign
  keys of Laravel migrations (error 1142). Existing grants are not changed.
- `site adopt` treats the manifest's PHP as the minimum it is: on an Ubuntu
  release that ondrej/php does not cover yet (26.04) it uses that release's
  own PHP when it is new enough, instead of failing.
- The panel is called Larena Panel in simai-env texts; the `panel` command is
  unchanged.

## 1.24.0 - 2026-10-29

- Static sites send `Access-Control-Allow-Origin: *` on fonts (`woff`,
  `woff2`, `ttf`, `otf`, `eot`), keeping nosniff and caching: icon fonts load
  inside sandboxed example frames (origin `null`), as on GitHub Pages. Other
  files stay same-origin. `self migrate` (run by `self update`) adds the
  font location to existing static sites.

## 1.23.1 - 2026-10-29

- `install.sh` change of 1.23.0 that was left out of its release:
  `SIMAI_INSTALL_PANEL_DOMAIN` (and `SIMAI_INSTALL_PANEL_EMAIL`) install
  SIMAI ENV Panel with the server.

## 1.23.0 - 2026-10-29

- `panel install --domain D` installs SIMAI ENV Panel as its own isolated
  site whose account may call the gateway: a placeholder that proves the
  path until the Larena build exists, or the build from `--git/--ref` or
  `--archive/--sha256` (a Laravel site with a database), which replaces the
  placeholder. A one-time first sign-in link is printed once and kept out of
  the logs; `panel setup-link` replaces it. `panel status`, and
  `panel remove`, which leaves every other site alone.
- `install.sh` installs the panel right away with
  `SIMAI_INSTALL_PANEL_DOMAIN` (and `SIMAI_INSTALL_PANEL_EMAIL` for a
  certificate).

## 1.22.0 - 2026-10-29

- Panel gateway, stages 3–4: deploys from a git ref or from a release
  archive sent after the request line (size and sha256 checked, removed
  after the job); creating and removing sites, databases, path redirects,
  the Laravel scheduler entry and certificates; owners with SSH keys sent as
  text. Owners create sites only for themselves and cannot manage owners.

## 1.21.0 - 2026-10-29

- Panel gateway, stage 2: actions answer a plan, and with `confirm` start a
  job (a transient systemd unit) followed by `job:status`, `job:log` with a
  cursor, `job:cancel` and `job:list`; owners see only their own jobs.
  Actions: `ssl letsencrypt`, `ssl renew`, `site deploy-rollback`,
  `backup data`, `queue restart`, `site service-restart`.
- `site describe` and `self describe` show the certificate nginx serves
  (names, issuer, expiry, days left, auto-renew); `site describe` lists the
  site's data backups and their schedule. `logs nginx --output json` answers
  the last lines as data.

## 1.20.0 - 2026-10-28

- Panel gateway, stage 1 (read-only): `panel gate-enable` lets the
  `simai-panel` account run one program as root, without arguments, that
  takes one JSON request on stdin (`self describe`, `self commands`,
  `site describe`, `site doctor`) and answers in JSON; owners see only their
  own sites. `--pubkey-file` opens the same gateway to an SSH key as a forced
  command. `panel gate-disable` and `panel gate-status`.
- `testing/stand/stand.sh`: a long-lived local container with demo sites
  and the gateway, and recorded gateway answers in `testing/fixtures/panel/`
  for developing SIMAI ENV Panel.

## 1.19.0 - 2026-10-28

- Whole-domain redirect sites take `--redirect-path keep|drop`: `drop` sends
  every request to the target's root page, for retired sites whose pages have
  no counterpart on the new one. `keep` stays the default; existing redirect
  sites keep their path on re-render. `site redirect-list` shows the mode.

## 1.18.2 - 2026-10-21

- Node sites with a static root send `charset=utf-8` with text answers, as
  the static profile does; `self migrate` renders the routes of such sites
  again from their current release.

## 1.18.1 - 2026-10-21

- `deny` patterns of node sites with a static root run at server level, so
  they also cover paths inside prefix locations (`/simai/.htaccess` was
  served in 1.18.0, because regex locations do not apply under `^~`); hidden
  files are always denied there, except ACME challenges.

## 1.18.0 - 2026-10-21

- Node sites with a static root: `.simai/app.json` `static` makes nginx serve
  the release and send only `routes` to the service, with named header sets
  per path (allowlisted names, validated values), a CORS/CORP pair, cache
  rules by query argument or URI pattern, deny patterns, `default_type`,
  `gzip_types` and a release header. Routes are rendered by
  `lib/app_routes.py` into an included file on every deploy and rollback; a
  release whose routes nginx rejects is not switched. Plain node sites get a
  proxy-only routes file.
- Manifest `port_env`/`host_env` give the service port and host under the
  names the application reads (`API_PORT`); `env` values expand `{port}`,
  `{state}` and `{root}`; new manifest keys are added on each deploy.
- `site paths-allow` serves only the listed paths of a site (ACME always
  passes); kept across re-renders.

## 1.17.4 - 2026-10-21

- Node services get `SIMAI_STATE_DIR=<root>/shared/state`, a persistent
  directory outside releases owned by the site user; a manifest entry
  `"shared": ["state"]` links the same directory into each release.

## 1.17.3 - 2026-10-20

- Static sites send `charset=utf-8` with text answers (HTML, CSS, JS, JSON,
  SVG, XML, text), as GitHub Pages does. `self migrate` adds it to static
  sites rendered by 1.17.0-1.17.2, once, with nginx -t and a backup.

## 1.17.2 - 2026-10-20

- Path redirects (`site redirect-add`) keep the query string unless the
  target sets its own (`/?utm_source=x` -> `/ru/?utm_source=x`).

## 1.17.1 - 2026-10-20

- Deployed releases are readable by nginx on shared-account hosts
  (`SIMAI_SITE_ISOLATION=no`): the site user extracted files with its own
  primary group and umask, so a static site deployed through the gate
  answered 403. After fetching, the release gets the site's web group and
  group read/traverse permissions. `static_e2e` deploys an artifact with
  owner-only modes to a shared-account site.

## 1.17.0 - 2026-10-20

- Static sites deploy from CI artifacts: `site deploy --archive F --sha256 S`
  works for profile static. `<root>/public` becomes a symlink to `current`,
  so nginx and the ACME webroot never change; the health path from the
  artifact's `.simai/app.json` is requested through nginx after the switch,
  and a failing release returns to the previous one (kept as `-failed`).
- The static template behaves like GitHub Pages: `/dir` -> `/dir/`,
  `$uri.html`, `404.html` as the error page, `200.html` as the single-page
  app fallback (the previous `/index.html` fallback is replaced), HTML
  `no-cache` and other files one hour, gzip for text types.
- Per-site CI deploy keys: `site deploy-key-add/list/remove`. Keys log in as
  `simai-deploy`; a forced command runs the deploy gate through one sudo rule
  and accepts only `deploy-artifact <sha256>`, `deploy-git <commit>`,
  `status` and `rollback` for that site. Guide: `docs/operations/ci-deploy.md`.
- Redirects: `site redirect-add/remove/list` for exact paths (kept across
  re-renders such as `ssl install`) and the `redirect` profile for whole
  domains (path and query kept, ACME still answered).
- Release archives may not contain symbolic links leaving the release, and
  are limited in size (`SIMAI_DEPLOY_MAX_ARCHIVE_MB`, default 1024 MB packed,
  four times that unpacked).
- Fixed: `site deploy` silenced its own stderr after taking the deploy lock
  (`exec 7>file 2>/dev/null`), so errors and progress never reached the
  console; the errexit lint now rejects that pattern. Two deploys within one
  second no longer share a release directory.

## 1.16.3 - 2026-10-20

- HTTPS sites serve HTTP/2. The listener follows the installed nginx:
  `listen 443 ssl http2;` before 1.25.1 (Ubuntu 22.04, 24.04), `http2 on;`
  from 1.25.1 (Ubuntu 26.04), where the listen parameter is deprecated.
  `ssl letsencrypt` and `ssl install` render it; `ssl renew` and
  `self migrate` upgrade configs written by earlier releases in place
  (`nginx -t`, previous file restored on failure).
- Every site template sends `X-Content-Type-Options: nosniff`, also from the
  Bitrix static-file location, whose own `Cache-Control` header would
  otherwise drop the server-level one. `self migrate` adds it to existing
  sites.
- `node_e2e` waits for nginx to finish reloading before its HTTPS checks.

## 1.16.2 - 2026-10-20

- Let's Encrypt renewals reload nginx whichever path renews: certbot's own
  `certbot.timer` renewed without a reload, so nginx could keep serving the
  old certificate. A deploy hook in `/etc/letsencrypt/renewal-hooks/deploy/`
  is installed with every certificate and by `self migrate` on existing hosts.

## 1.16.1 - 2026-10-20

- `ssl install`, `ssl letsencrypt`, `ssl renew` and `ssl remove` work on node
  sites: the nginx template id `node` is known and every re-render keeps the
  site's service port. `node_e2e` covers TLS (HTTPS to the service,
  `X-Forwarded-Proto: https`, HTTP redirect).
- The custom certificate bundle no longer duplicates intermediates when the
  certificate is already a fullchain or a chain from an earlier attempt is
  still stored.

## 1.16.0 - 2026-10-20

- Ubuntu 26.04 LTS is supported. PHP comes from the Ubuntu repository (8.5)
  while the ondrej/php PPA has no packages for the release; other versions are
  refused with a clear message instead of a failed PPA. PostgreSQL 18 is the
  native version. CI and the container suite run on 26.04.
- `bootstrap --php none --mysql none` (and `SIMAI_INSTALL_PHP` /
  `SIMAI_INSTALL_DB` for `install.sh`) prepare hosts without PHP or MySQL.
  The default PHP follows the release.
- Profile `node`: long-running services behind nginx. `site add` allocates a
  local port; `site deploy` builds with yarn/npm (plus a Python venv from the
  manifest) as the site user, runs `simai-app-<project>.service` from
  `current` with restart on failure and on boot, checks `health.path` and
  returns to the previous release when it fails. `site service-restart`.
  Manifest fields `node`, `python`, `shared`, `health`; `site describe`
  reports the service.
- `self swap-ensure`, `self firewall-ensure` (SSH port detected and verified
  before the policy is enabled; the plan lists services that would become
  unreachable; `--allow port/proto@source`), `self firewall-disable`.
- `self settings` and `self setting-set` change allowlisted keys of
  `/etc/simai-env.conf` (`SIMAI_SITE_ISOLATION=no` for one shared site
  account, `SIMAI_LOCK_WAIT`, `SIMAI_BACKUP_OFFSITE`) instead of hand edits.
- Registry flag `plan:handler`: `site deploy`, `deploy-rollback` and the new
  host commands show their detailed plan without `--confirm yes` again.
- `site remove` no longer keeps site metadata of deployed sites because of the
  deploy lock file.
- PHP 8.5 builds OPcache into the core: no `php8.5-opcache` package is
  requested. Bootstrap installs `iproute2`; apt waits for the dpkg lock held by
  unattended-upgrades after the first boot.
- Handlers that start `simai-admin.sh` again now dispatch: the worker no
  longer passes `SIMAI_SOURCE_ONLY` to child processes. Since 1.15.0 the
  `self migrate` that `self update` runs did nothing; run
  `simai-admin.sh self migrate --confirm yes` once after updating to 1.16.0
  if the host was updated by 1.15.x.
- A confirmed deploy of a service site installs the apt packages its manifest
  declares (and `python3-venv` for Python requirements): service sites have no
  `site adopt` step. The deploy source is recorded on one line again.
- OS assessment for future support: `docs/development/os-support.md`
  (Debian 12/13 next; RHEL family not close).

- `self update` no longer requires `update.sh` to be executable; it already
  runs a private executable copy. After the update it continues from the new
  toolkit directory, so `self migrate` no longer starts from a deleted one.

## 1.15.0 - 2026-10-19

- Mutating CLI commands preview unless `--confirm yes` is supplied; `--dry-run`
  and `--dry_run` override confirmation. Review scripts/cron on update.
- Handlers execute in an independent fail-fast Bash interpreter. Site mutations
  share a protected lock; host mutations exclude concurrent site mutations.
- `--output json` returns a secret-free `simai-command-result/1` envelope.
  Command discovery includes effects, authorization, confirmation and verification;
  `self ai-catalog` generates the read-only AI First 1.0.0 pilot.
- Bitrix nginx/PHP/FPM request budget is 300 seconds in every performance mode.
  Managed pool writes remove duplicate keys; `site config-normalize` repairs
  existing pools explicitly while preserving site overrides.
- Observer status reads the existing snapshot by default; explicit refreshes
  require confirmation. Newly generated observer/backup/scheduler cron includes it.
- Version and auto-update status read cached state unless `--refresh yes` is
  explicitly requested and confirmed.
- Site diagnostics now handles expected probe failures explicitly under strict
  execution and provides named checks/counts in JSON without raw config values.
- First adoption starts new application workers without an immediate redundant
  queue restart; existing workers still restart gracefully. Worker start/reload
  failures propagate instead of being reported as successful adoption.
- Host migration preserves existing managed cron jobs by adding confirmation
  atomically after a verified private recovery copy.
- `db network-plan` inspects exposure and prepares restriction/rollback.
- Keep the admin entrypoint executable in source-based toolkit bundles.
- Container tests freeze code and preserve case logs and execution receipts.
  Static coverage no longer labels textual references as runtime proof.
- `self migrate` no longer requires `--confirm`: hosts on 1.14.x run it
  through the old `self update` handler without the flag, which left managed
  cron unconfirmed so scheduled backups, observer snapshots and further
  auto-updates silently did nothing. `upgrade_e2e` covers this path.
- The scheduler takes the host lock only when a job is due; commands without a
  terminal wait for a held lock (`SIMAI_LOCK_WAIT`, default 600 s) instead of
  failing as busy.
- Fixed strict-mode aborts in `self perf-status`, `laravel status`/`perf-*`,
  `bitrix status`/`cron-status`, `wp status`, `db status` and `site doctor`;
  `scripts/ci/errexit_lint.py` now blocks these patterns in CI.
- `install.sh` confirms the initial `profile init`; `site set-php` takes the
  host lock because it may install PHP; `db network-localize` checks the
  effective bind address and site `DB_HOST` values before restarting MySQL;
  rollback traps continue after a failed step; `--dry-run` reaches handlers
  that print their own detailed plan.
- `testing/run-regression.sh` confirms its mutating calls; container snapshots
  no longer fail on macOS pipes. `db network-*` and `site config-normalize`
  are documented.

## 1.14.0 - 2026-09-22

### Added
- PostgreSQL as a site database engine: `db pgsql-install` (Ubuntu or signed
  PGDG), `site add --db-engine pgsql` for generic and Laravel sites, and
  engine-aware `site db-*`, doctor, healthcheck and `backup data` (`pg_dump`).
  Site roles own only their database; `PUBLIC` cannot connect.
- Application manifest `.simai/app.json` (schema `simai-app/1`) plus
  `composer.json` requirements: PHP version, extensions, OS packages,
  executables, database engine, env values, scheduler, migrations, workers,
  frame ancestors. Validated by `lib/app_manifest.py`.
- `site adopt` attaches an existing application without scaffolding and
  reconciles it on later runs; `site deploy`, `deploy-rollback`,
  `deploy-status` provide release deployments with an atomic switch,
  migrations before the switch and graceful `queue:restart`.
- Workers declared by the application get their own systemd units with stop
  timeouts, instance counts, `NoNewPrivileges` and `PrivateTmp`.
- `site frame-policy --mode origins:<list>` sends
  `frame-ancestors 'self' <origins>` instead of allowing every site.
- AI-first discovery: `self describe`, `site describe`, `self commands` print
  JSON without secrets; `AGENTS.md` is the agent guide and `self migrate`
  links it as `/root/AGENTS.md`.

### Fixed
- Laravel env preparation no longer forces `DB_CONNECTION=mysql` or resets an
  application's cache, session and queue drivers.
- Sites get the PHP PDO driver of their database engine for their PHP
  version, including PHP versions installed after the database server.
- `site remove` cleans `app.env` and `deploy.env` site state.
- The healthcheck no longer returns database driver error text.

## 1.13.0 - 2026-09-22

### Added
- Owners (`owner create|add-key|list|remove`): accounts that run several sites,
  like users in hosting panels. `site add --owner` and
  `site isolate --owner` assign sites; developers deploy over SSH as the
  owner with keys kept in root-owned `/etc/ssh/simai-owner-keys/`, so PHP
  cannot add keys. `site info` shows which user a site runs as.
- `self migrate` applies idempotent host migrations and runs after every
  `self update`: restores `/home` ownership, installs logrotate, upgrades the
  catch-all to port 443 (with `nginx -t` rollback), and moves observer storage
  from `/home/simai/runtime-observer` to `/var/lib`, resetting its git config,
  hooks and attribute files. It warns about pools still on the shared user and about
  directories under the shared home that site users can read.
- Per-site Unix users: every new site runs PHP-FPM, cron and queue workers as
  its own `site-<slug>` user with `0750` project roots, so one compromised
  site can no longer read or change another. `site isolate` migrates existing
  sites (with rollback), `site remove` deletes the user with the files, SFTP
  ACLs follow the site user, and opcache validates permissions.
  `SIMAI_SITE_ISOLATION=no` keeps the old shared-user mode for new sites.
- `backup data`, `data-verify`, `data-schedule` and `data-restore` back up the
  site database and files with retention, checksums, a scratch-database
  restore test, optional `age` encryption and rsync-over-SSH off-site copies.
  Restore takes a safety dump first and stages files for review.
- Managed sites now support persistent `same-origin` and `any` iframe policies
  through `site add --frame-policy` and `site frame-policy`; SSL regeneration
  preserves the selected policy.
- `SIMAI_STRICT_HANDLERS=1` runs command handlers with errexit, so a failing
  step aborts the command instead of continuing silently. Off by default until
  the live regression suite passes with it enabled.

### Security
- Runtime observer storage moved to root-owned
  `/var/lib/simai-env/runtime-observer`; the observer refuses storage writable
  by non-root users, parses session state instead of sourcing it, and disables
  Git hooks and fsmonitor. Existing `/home/simai/runtime-observer` storage must
  be moved (see `docs/commands/runtime-observer.md`).
- `access remove` stops the user's sessions, fails if the project bind mount
  cannot be detached, and never removes a jail that still contains a mount.
- Project `.env` updates no longer follow symbolic links, so a site user can
  no longer redirect `chmod`/`chown` or reads to system files.
- `ensure_user` no longer hands `/home` to the site user and restores
  `root:root 0755` on servers affected by earlier releases.

- Nginx templates deny hidden files at any depth and `*.sql`, `*.log`, `*.bak`
  style dumps; WordPress no longer executes PHP from `wp-content/uploads`;
  Bitrix denies `/bitrix/backup`, `/bitrix/*_cache`, `/bitrix/tmp`,
  `/local/php_interface` and `/local/logs`.
- The catch-all now also answers port 443 (`ssl_reject_handshake` on nginx
  1.19.4+, a self-signed certificate on Ubuntu 22.04), so unknown Host headers
  never reach the first TLS site. It is upgraded on the next site change.
- `site add` refuses project slugs already used by another site's PHP pool or
  cron file, validates `--wildcard-domain`, and keeps project paths inside
  `WWW_ROOT`, `/var/www` or `/srv` unless `SIMAI_ALLOW_EXTERNAL_SITE_PATH=1`.
- `access disable` expires the account and closes sessions, so SSH keys stop
  working too; `access enable` clears the expiry.
- `cron add --user` only accepts the site user or regular users;
  `bitrix cache-clear` deletes as the site user.
- Node.js comes from the NodeSource apt repository with a fingerprint-pinned
  key instead of a piped setup script; `--node-version` is validated.
- Installer and updater resolve the target commit through the GitHub API when
  git is missing; `install.sh` refuses unresolved refs unless
  `SIMAI_INSTALL_ALLOW_UNRESOLVED_REF=yes`; `update.sh` downloads exactly the
  resolved commit.

### Changed
- `testing/run-regression.sh` has a `features` mode (owners, isolation, data
  backups, host migrations, 443 catch-all) that `full` includes, and reuses
  one SSH connection for the whole run.
- Default Node.js major version is 22 (Node 20 is end-of-life).
- `site db-rotate` updates the project `.env` in CLI mode too and is blocked
  for Bitrix and WordPress, whose PHP config files it does not rewrite.
- Let's Encrypt certificates always use the domain as the certbot lineage name.
- simai logs rotate weekly via `/etc/logrotate.d/simai-env`; pre-update
  backups keep the ten most recent archives.

### Fixed
- Bitrix sites no longer lose `short_open_tag` (and the rest of the Bitrix PHP
  baseline) after `site php-ini-set` / `site fix`: the baseline is written to
  the profile ini block that those commands preserve. Bitrix CLI gets
  `short_open_tag` from `/etc/php/<ver>/cli/conf.d/99-simai-bitrix.ini`
  instead of a hand-edited `php.ini`. `self migrate` converts existing pools
  and adds `-d short_open_tag=1` to old Bitrix cron lines.
- `/etc/simai-env.conf` is replaced atomically and no longer gains a blank line
  on every write.
- Generated database passwords are 32 characters again; the previous
  generator produced 4–10 characters.
- `backup export` fails and removes the partial archive when staging, manifest
  or packaging fails instead of reporting success.
- CI command coverage check no longer hard-codes the command count.

## 1.12.78 - 2026-08-03

### Changed
- Bitrix restore preparation now waits for an uploaded archive and validates
  every volume before printing the browser wizard URL.
- New Bitrix sites prepared for restore now direct the operator to upload all
  volumes and rerun `restore-ready` instead of opening `restore.php`
  immediately.

### Fixed
- Missing, empty, truncated, or corrupt Bitrix backup volumes now fail closed
  with the first bad filename instead of allowing the upstream restore wizard
  to report success after extracting only a partial archive.

## 1.12.77 - 2026-08-03

### Changed
- The final `site add` menu confirmation now names the domain and explains that
  the default-safe `no` choice exits without creating files or configuration.

### Fixed
- `site add` cancellation messages now identify the wizard step and domain in
  `/var/log/simai-admin.log` instead of recording only a generic `Cancelled.`.
- Bitrix archive restore preparation no longer creates a premature
  `bitrix/php_interface/dbconn.php`. Modern UTF-8 archives can now start on the
  supported PHP 8 baseline without an obsolete `mbstring.func_overload=2`
  requirement, while fresh installer preseed behavior remains unchanged.

## 1.12.76 - 2026-07-11

### Fixed
- Export the repository-local `ADMIN_DIR` in the Linux registry dispatch
  harness so command modules load consistently in GitHub Actions on Ubuntu
  22.04 and 24.04.

## 1.12.75 - 2026-07-11

### Changed
- Advanced Sites, System and Bitrix operations are grouped into focused
  submenus while routine shortcut numbers remain stable.
- Menu labels now distinguish status views, plans and mutating actions.
- Whiptail geometry and key/value output adapt to smaller terminal sizes, and
  long non-TTY operations emit periodic progress heartbeats.
- Root help is generated from the command registry and supports
  `simai-admin.sh help <section>`.

### Fixed
- Access results now render every promised non-secret next step.
- Pre-command menu cancellation reports `command_exit=not_started` instead of
  a misleading process exit code.
- Unexpected positional CLI arguments fail closed and name the rejected token.
- Registry-derived coverage classifies all 131 commands and the Linux dispatch
  harness proves every registered route rejects unknown options before handler
  execution.
All notable changes to this project will be documented in this file.

## [1.12.74] - 2026-07-11
### Fixed
- Made menu Enter/EOF/Escape handling safe under `set -e` and kept invalid input recoverable.
- Standardized default-no commit points for managed-state menu operations and fixed project-access login creation.
- Moved Create site host/profile writes after final confirmation and added owned-resource rollback for failed apply stages.
- Made regression smoke read-only by default and made full cleanup exhaustive across site, DB/user, pool, cron/queue, archive, temporary and failed-config residue.
- Reconciled CLI validation examples, operator documentation and Docara mirrors with the current contracts and authorized `*.env.sf8.ru` test zone.

### Changed
- The version/status banner distinguishes a local candidate newer than the configured update channel instead of reporting it as up to date.

## [1.12.73] - 2026-07-11
### Changed
- `site add --profile bitrix` no longer downloads public Bitrix helper scripts by default; the safe default is `--bitrix-files none`.
- Added `--bitrix-files none|setup|restore` to choose whether site creation prepares no public helper, `bitrixsetup.php`, or `restore.php`.
- Interactive Bitrix site creation now asks which helper files to prepare, defaulting to `none`.
- The scripts-only install example now passes `SIMAI_INSTALL_MODE=scripts` into the privileged installer process, and unsupported mode values fail early.
- Self-update now requires a backup, activates an exact staged tree, runs strict smoke checks, and automatically rolls back a failed activation.
- Full site removal now cleans `db.env`, `perf.env`, and an empty metadata directory only after the requested DB resources are removed successfully; partial failures return non-zero.
- Docara development dependencies no longer include deprecated `docsearch.js`; BrowserSync and audited transitive dependencies were updated, with Node 20-compatible Webpack pinned.
- Composer dependencies were updated to advisory-free Symfony patch releases while locking dependency resolution to the supported PHP 8.2 platform.

## [1.12.72] - 2026-05-04
### Added
- Added `self admin-mode-status` to show the current administration model: simple root key-only, hardened sudo-admin, password-login-enabled, or custom.
- Added user documentation for the admin access model, including root key-only owner workflows, optional `simai-admin`, runtime-only `simai`, Access users, and Transmit/WinSCP implications.

### Changed
- `self status` now reports the detected admin access mode and links to the admin access status command.
- Clarified in security docs that root key-only is an acceptable simple administration path, while `simai-admin` remains an optional hardened path and `simai` must not receive sudo.

## [1.12.71] - 2026-05-04
### Added
- Added `self ssh-hardening-ensure` to apply the recommended operational-safe SSH profile: root key-only break-glass access, no password or keyboard-interactive login, public-key auth enabled, and `sshd -t` validation before reload.
- Added `self ssh-hardening-doctor` as a read-only check for the operational-safe SSH profile and fail2ban state.

### Changed
- Documented the security posture decision: prefer operational-safe hardening over maximum lock-down so normal environment operations remain reliable.

## [1.12.70] - 2026-05-04
### Changed
- Managed PHP bootstrap/install baselines now include `php<version>-redis`, matching Laravel's recommended Redis extension check.
- CI smoke checks now assert that the PHP Redis extension package remains included in bootstrap and PHP install helpers.

## [1.12.69] - 2026-05-04
### Added
- Added `self sudo-admin-ensure` to create or repair a managed non-root sudo operator account with SSH keys and validated sudoers.
- Added `self sudo-admin-doctor` as a read-only readiness check for the non-root sudo operator account.

### Changed
- CI smoke checks now assert that the sudo admin workflow remains wired and validates sudoers before use.

## [1.12.68] - 2026-05-04
### Changed
- Bootstrap now installs `fail2ban` and writes a managed `/etc/fail2ban/jail.d/simai-sshd.local` SSH jail baseline.
- `self status` now reports `fail2ban` service state and managed SSH jail presence.
- CI smoke checks now assert the fail2ban SSH baseline remains wired.

## [1.12.67] - 2026-05-04
### Fixed
- `self update` now runs `update.sh` from a temporary snapshot so the updater is not overwritten while it is still executing.
- `update.sh` now restores executable mode on the installed `update.sh` after applying an update.

## [1.12.66] - 2026-05-04
### Added
- Added `self supply-chain-doctor` as a read-only check for update ref syntax, repo allowlist state, SHA resolution, custom-repo/unresolved-ref escape hatches, and archive validation helpers.

### Changed
- Hardened `update.sh` to refuse non-official update repositories by default, require ref-to-SHA resolution unless explicitly overridden, and validate archive paths/types before extraction.
- Hardened `install.sh` with the same default official-repo guard and archive validation, while preserving an explicit `SIMAI_INSTALL_ALLOW_CUSTOM_REPO=yes` escape hatch for trusted GitHub forks.
- CI smoke checks now assert installer/update supply-chain guardrails remain wired.

## [1.12.65] - 2026-05-04
### Changed
- Hardened `site remove --remove-files yes` so project file deletion is allowed only for real directories under the managed web root, rejects symlink roots, and uses `rm --one-file-system`.
- Hardened Cloudflare DNS credentials handling for wildcard SSL: credentials must be regular files and are enforced as `root:root` with `0600` permissions before Certbot runs.
- New PHP-FPM pools now include baseline hardening directives: `listen.mode = 0660`, `clear_env = yes`, and `security.limit_extensions = .php`.
- CI smoke checks now assert site removal, SSL credentials, PHP-FPM hardening, and nginx dotfile-deny invariants.

## [1.12.64] - 2026-05-04
### Added
- Added `access doctor` as a read-only security baseline check for managed SFTP access, sshd snippet restrictions, metadata permissions, nologin shells, project chroot ownership, and bind mount state.

### Changed
- Hardened backup import archive validation to allow only expected config-bundle paths and reject symlink, hardlink, device, absolute, traversal, and unexpected tar entries.
- Backup import now skips unexpected queue unit names instead of importing arbitrary `.service` files from the archive.
- CI smoke checks now assert that access and backup security hardening remains wired.

## [1.12.63] - 2026-05-04
### Added
- `site doctor` now reports world-writable files/directories under the project root as filesystem failures.
- `site doctor` now reports public MySQL listeners on `3306/33060` as database exposure warnings.

### Changed
- CI smoke checks now assert that these security baseline checks remain wired into `site doctor`.

## [1.12.62] - 2026-05-04
### Fixed
- Fixed Bitrix ownership command ShellCheck warnings by avoiding a counter name collision with an earlier `failed` array.
- Updated ShellCheck CI file discovery to skip vendored `node_modules` and `vendor` trees.

## [1.12.61] - 2026-05-03
### Changed
- Added a Bitrix troubleshooting index by symptom and reshaped the Bitrix user README into a navigation map for first launch, common operations, and diagnostics.

## [1.12.60] - 2026-05-03
### Changed
- Expanded the Bitrix ownership user guide with root-owned file symptoms, restore/module/cache/upload scenarios, repair behavior, project access guidance, and handoff checks.

## [1.12.59] - 2026-05-03
### Changed
- Expanded the Bitrix nginx routing and uploads user guides with SEF fallback, host variable, wildcard host, upload body limit, HTTP 413, verification, repair, and handoff guidance.

## [1.12.58] - 2026-05-03
### Changed
- Expanded the Bitrix SSL user guide with standard vs wildcard certificate decisions, DNS prerequisites, Cloudflare token setup, manual DNS challenge limitations, renewal notes, and handoff checks.

## [1.12.57] - 2026-05-03
### Changed
- Expanded the Bitrix agents-on-cron user guide with menu and CLI flows, status-field explanations, restore/PHP-switch follow-up checks, and troubleshooting for scheduler readiness.

## [1.12.56] - 2026-05-03
### Changed
- Expanded the Bitrix user documentation for the first-launch path: site creation, fresh install vs restore, database choices, diagnostics, and the initial handoff checklist.

## [1.12.55] - 2026-05-03
### Changed
- Reorganized user profile documentation into profile-specific folders under `docs/user/`, with Bitrix split into focused guides for creation, install/restore, cron agents, ownership, nginx routing, uploads, SSL, database, and diagnostics.

## [1.12.44] - 2026-04-22
### Added
- Wildcard Let's Encrypt now supports `--dns-provider manual` in addition to Cloudflare, using an interactive Certbot DNS challenge that prints the TXT records to add manually.

### Changed
- Wildcard SSL preflight now explains whether TXT verification is automatic (Cloudflare API) or manual.
- Renewal now blocks with a clear instruction when a wildcard certificate was issued through manual DNS challenge, because it cannot auto-renew.

## [1.12.43] - 2026-04-22
### Fixed
- Bitrix nginx template now explicitly forwards `SERVER_NAME`, `HTTP_HOST`, `REQUEST_SCHEME`, `SERVER_PORT`, and `HTTPS` to PHP-FPM so legacy Bitrix code relying on Apache-like `$_SERVER` keys can build URLs consistently under nginx.

## [1.12.42] - 2026-04-14
### Changed
- Moved `Access` to position 5 in the root menu, directly after `Database`.
- PHP install selection now discovers installable versions dynamically from current apt metadata instead of using a hardcoded list.
- Profile PHP compatibility can now be defined with dynamic min/max version bounds, reducing manual updates when new PHP versions appear.

## [1.12.41] - 2026-04-13
### Added
- Added the `Access` menu section for managed SFTP-only access: list, show, create project/global access, add SSH key, enable/disable, and reset password.
- Added optional project access creation during `site add`, so a site can be created together with delegated file access.
- Wired access documentation into the main admin docs and menu guide.

## [1.12.40] - 2026-04-13
### Fixed
- `SSL -> Issue Let's Encrypt` in menu mode now shows a wildcard preflight screen before Certbot runs: required `A` records, a plain-language note that TXT verification is automatic through Cloudflare API, and `PASS/WARN/FAIL` checks for wildcard host mode, DNS resolution, plugin availability, and credentials file presence.

## [1.12.39] - 2026-04-13
### Fixed
- `SSL -> Issue Let's Encrypt` in menu mode now loads site metadata immediately after domain selection, preventing the wildcard certificate scope prompt from crashing with `host_mode: unbound variable`.

## [1.12.38] - 2026-03-31
### Fixed
- The menu version banner now always shows the current local `VERSION` file instead of reusing a stale cached `local_version` from auto-update state.

## [1.12.37] - 2026-03-31
### Fixed
- Pre-command cancellations in menu-required prompts no longer render a duplicate second `Result/Status` block; they now show a single `CANCELLED` summary and return cleanly to the menu.

## [1.12.36] - 2026-03-31
### Fixed
- Text prompts in menu mode now treat `0`, `cancel`, `back`, and `q` as a real cancellation instead of submitting those strings as field values.
- Backup archive pickers now hide manual platform sync archives (`simai-env-manualsync-*`) in addition to pre-update archives, so inspect/import menus only show site-settings backups.

## [1.12.35] - 2026-03-31
### Fixed
- Cancelling a menu-required argument before the command starts now stays inside the menu flow and shows `CANCELLED` instead of bubbling exit code `89` out of the whole menu session.

## [1.12.34] - 2026-03-31
### Fixed
- `Profiles -> Sites using one profile` now uses the profile picker in menu-required prompts instead of falling back to a raw `id:` prompt.
- `SSL` menu handlers now preserve `CANCELLED` from domain selection more robustly by capturing helper exit codes without relying on negation-sensitive return patterns.

## [1.12.33] - 2026-03-31
### Fixed
- Preserved non-zero helper return codes such as `CANCELLED` in several `SSL` and Bitrix handlers by removing `if ! helper; then return $?; fi` patterns that collapsed the original status.

## [1.12.32] - 2026-03-31
### Changed
- `SSL` menu wizards now propagate cancellation correctly for intermediate prompts such as email, redirect/HSTS toggles, and required custom-certificate file paths, instead of silently defaulting or failing later on empty required values.

## [1.12.31] - 2026-03-31
### Changed
- `Profiles` menu actions now use a real profile picker in menu mode instead of relying on raw `id` input for enable/disable and profile-specific usage lookups.

## [1.12.30] - 2026-03-31
### Changed
- `site php-ini set` and `site php-ini unset` now treat `No` in the menu `Apply and reload php-fpm now?` prompt as `CANCELLED`, matching the stricter semantics already used in other apply-only flows.

## [1.12.29] - 2026-03-31
### Changed
- Added a concise live-server regression checklist under `source/` so the cross-profile validation stage can be executed as a pass/fail runbook instead of an informal plan.

## [1.12.28] - 2026-03-31
### Changed
- `Disable HTTPS` in the menu now asks for an explicit final confirmation and returns `CANCELLED` when the operator declines, instead of applying the removal immediately after site selection.

## [1.12.27] - 2026-03-31
### Changed
- Added a structured cross-profile regression and fix plan under `source/` to guide the next validation stage after the tester feedback.
- Advanced destructive/apply-only menu flows now treat an explicit `No` as `CANCELLED` where the action itself is the whole purpose of the command: site DB drop, site PHP INI apply, and site removal after plan preview.

## [1.12.26] - 2026-03-31
### Changed
- `SSL` menu flows now treat cancellation consistently: domain selection, wildcard DNS prompts, and certificate scope prompts stop with `CANCELLED` instead of falling through as a silent success.
- `site drift` and Bitrix PHP baseline sync now propagate menu cancellation correctly instead of continuing as if the user had completed the selection.

## [1.12.25] - 2026-03-31
### Changed
- `Backup / Migrate` archive pickers in the menu now exclude incompatible platform pre-update archives, and `backup inspect/import` explain more clearly when a file is not a site settings bundle.
- `Select site activity` now includes short human-readable guidance for `standard`, `high-traffic`, and `rarely-used`.
- `Profiles -> List profiles` now uses a wider title column so long profile names are cut less aggressively.
- `Diagnostics` numbering is now consistent in regular mode: `Platform status` is shown as the third item instead of skipping from `2` to `4`.

## [1.12.24] - 2026-03-31
### Changed
- `site add` is now stricter and safer: it refuses to create a new site over an already configured domain and the regular menu wizard no longer attaches new profiles to non-empty project directories.
- Profile-aware database setup in `site add` now uses clearer menu branches (`create managed DB now` vs `continue without DB setup`) instead of a misleading bare yes/no question.
- `Database` menu wording is now more explicit about managed site DB actions, including writing DB credentials to the project `.env`.
- `site db-create` now shows whether the database, user, and grants already existed before applying the managed setup, so reuse vs create is visible.
- `site db-rotate` can now update the project `.env` immediately after rotating the password in menu mode.

## [1.12.23] - 2026-03-30
### Changed
- Menu-driven command cancellation now uses a dedicated `CANCELLED` outcome instead of leaking warning text into selected values or showing false `SUCCESS` results.
- Command logs now print to `stderr`, which prevents `select`/`prompt` helpers from capturing log lines as fake domains, paths, or other argument values.
- `site add` now always prompts for a new domain in menu mode instead of forcing a choice from existing sites, and menu-driven site/domain selectors propagate cancellation correctly.
- `php install` and `php reload` menu flows now handle cancellation correctly and no longer prompt with a raw free-form `php:` field before showing the PHP version selector.

## [1.12.22] - 2026-03-24
### Changed
- `apply-safe` automatic updates are now active in the interactive menu: updates are applied only at safe menu points and never inside prompt chains or running commands.
- The menu now tracks its current section and restores the same section after a safe auto-update restart.
- Manual `System -> Update simai-env` also restores the current section after the menu reloads.

## [1.12.21] - 2026-03-24
### Changed
- Added automatic update check state with cached local/remote version info stored under `/var/lib/simai-env/update/`.
- The menu banner now uses cached update state and refreshes it only when the configured interval is due, instead of doing a live network check on every redraw.
- Added `self auto-update-status`, `self auto-update-run-check`, `self auto-update-enable-check`, `self auto-update-enable-apply`, and `self auto-update-disable`.
- The `System` menu now exposes automatic update status and a manual `Check for updates now` action; Advanced mode adds explicit controls for update-check modes.

## [1.12.20] - 2026-03-23
### Changed
- Wildcard-host site creation summary now prints the DNS `A` records the user needs to create for the main domain and wildcard hostname.
- `site info` for wildcard-host sites now repeats the DNS records and shows the next wildcard HTTPS command to run with Cloudflare DNS challenge.
- Site/menu docs were updated so the wildcard flow explains both DNS preparation and the later wildcard certificate step.

## [1.12.19] - 2026-03-23
### Changed
- `ssl letsencrypt` now supports wildcard certificates for wildcard-host sites through DNS challenge with the Certbot Cloudflare plugin.
- Wildcard certificate settings are stored per site in `/etc/simai-env/sites/<domain>/ssl.env` and reused by `ssl renew`.
- Menu/docs now explain wildcard HTTPS separately from wildcard host mode.

## [1.12.18] - 2026-03-23
### Changed
- `site add` now supports `--host-mode standard|wildcard`, and menu mode can create one site that serves the main domain plus all first-level subdomains.
- Nginx metadata, site info, and site list now store and show the site host mode and wildcard hostname.
- SSL config regeneration preserves wildcard host mode metadata instead of reverting such sites back to a single-host nginx config.

## [1.12.17] - 2026-03-23
### Changed
- `Logs` menu labels are now more user-facing: `Platform log`, `Setup log`, `Command audit log`, `Website access log`, `Website error log`, and `Certificate log`.
- `Backup / Migrate` menu labels are now more user-facing: `Export site settings`, `Review archive`, `Preview import`, and `Import archive now`.
- Logs/backup/admin docs were updated to match the final menu wording.

## [1.12.16] - 2026-03-23
### Changed
- `Profiles` menu labels are now more user-facing: `Profile usage summary`, `Sites using one profile`, `Check profiles`, `Turn profile on`, `Turn profile off`, and `Initialize profile list`.
- Advanced `Sites` menu labels for per-site automatic optimization are now more explicit and easier to understand.

## [1.12.15] - 2026-03-23
### Changed
- `Database` menu labels are now more user-facing: `Database server status`, `Create database for site`, `Write site database settings`, `Rotate database password`, and `Remove database for site`.
- `Diagnostics` menu labels are now more user-facing: `Site health check`, `Configuration check`, and `Repair configuration`.
- Database/Diagnostics guide and admin docs were updated to match the new menu wording.

## [1.12.14] - 2026-03-23
### Changed
- `SSL` menu labels are now more user-facing: `List certificates`, `Certificate status`, and `Disable HTTPS`.
- `System` menu labels are now more user-facing: `Platform status`, `Optimization plan`, `Repair platform`, and `Automation scheduler status`.
- SSL/System docs were updated to match the new menu wording.

## [1.12.13] - 2026-03-23
### Changed
- `Applications` now opens into separate `Laravel`, `WordPress`, and `Bitrix` submenus instead of showing one long mixed action list.
- Laravel, WordPress, and Bitrix menu/docs references were updated to match the new submenu structure.

## [1.12.12] - 2026-03-23
### Changed
- `Sites -> Create site` no longer asks a separate technical `.env` export question in menu mode for required-DB profiles; DB credentials are exported by default and summarized clearly.
- Site creation summary now prints profile-aware `Next steps`, making the expected follow-up flow visible for generic, Laravel, WordPress, Bitrix, and static sites.
- The shared `Applications` menu now labels Laravel-specific daily actions explicitly (`Laravel cache clear`, `Laravel scheduler ...`, `Laravel worker ...`) instead of generic wording.

## [1.12.11] - 2026-03-23
### Changed
- The shared daily application/CMS menu section is now labeled `Applications` instead of `Laravel`, matching its real purpose for Laravel, WordPress, and Bitrix operations.
- Menu guide and command docs were updated to reference the new `Applications` label consistently.

## [1.12.10] - 2026-03-23
### Changed
- `site add` in menu mode now asks explicitly whether to issue Let's Encrypt after site creation and prompts for an email when needed, instead of silently relying on a hidden SSL default.
- The regular shared CMS/application menu no longer shows duplicated WordPress items before the Laravel actions.
- Menu and command docs were updated to match the new `site add` behavior: installed-compatible PHP only, then explicit SSL choice, then DB prompts.

## [1.12.9] - 2026-03-23
### Fixed
- After `self update` from the interactive menu, the menu now restarts as a fresh process (`exec`) so newly updated command code is actually loaded immediately instead of continuing inside the old Bash process with stale functions.

## [1.12.8] - 2026-03-23
### Fixed
- PHP version discovery now filters `/etc/php/*` through the real installation check instead of assuming every config directory is an installed runtime, so menu flows no longer advertise phantom PHP versions left behind by stray config directories.

## [1.12.7] - 2026-03-23
### Fixed
- Menu-mode PHP selection during `site add` now shows only installed PHP versions compatible with the selected profile instead of advertising not-yet-installed versions as ordinary choices.

## [1.12.6] - 2026-03-22
### Fixed
- Menu-mode `self update` now treats the post-update reload code as a successful internal reload instead of a failed command, and refreshes the current menu session in-place without triggering the old nested restart/depth-limit path.

## [1.12.5] - 2026-03-22
### Fixed
- `site add` menu flow now selects PHP before creating the project directory, avoiding half-created site roots when the operator changes their mind during PHP selection.
- If a chosen PHP version is not installed and the operator declines installation, the menu now returns to PHP selection instead of failing the entire `site add` flow immediately.

## [1.12.4] - 2026-03-22
### Changed
- Fresh-install `site add` now defaults to enabling all bundled profiles inline, so ordinary menu users get Bitrix, WordPress, and Laravel in the profile list without an extra detour. The redundant explicit `cancel` option was also removed; cancellation remains available through the shared `[0] Cancel` path.

## [1.12.3] - 2026-03-21
### Changed
- `site add` in menu mode can now enable all bundled profiles inline before profile selection, so operators do not need to leave the flow and run `profile init --mode all --force yes` separately just to create a Bitrix, WordPress, or Laravel site.

## [1.12.2] - 2026-03-21
### Fixed
- Text-mode selection lists now support an explicit cancel path (`0`, `cancel`, `back`, `q`) instead of trapping users inside menu prompts with no visible way out.
- `site add` now explains why Bitrix, WordPress, or Laravel may be missing from the profile list on fresh installs and points operators to `profile init --mode all --force yes` before selection.

## [1.12.1] - 2026-03-21
### Fixed
- Menu command execution now streams live output instead of hiding it in a temporary buffer until completion, so interactive handlers such as `site add` no longer appear to hang after the first prompt when they ask follow-up questions.

## [1.12.0] - 2026-03-21
### Added
- Completed a clean-server production validation pass across `generic`, `wordpress`, `laravel`, and `bitrix` lifecycle flows, including real browser installs for WordPress and Bitrix.
### Fixed
- Fresh bootstrap now includes `php${PHP_VERSION}-bcmath` in the default PHP stack so newly provisioned Laravel sites do not fail doctor checks for a missing required extension on clean servers.
- Bitrix required PHP pool baseline now lives in the site-managed INI block, and `bitrix php-baseline-sync` re-applies the full required runtime set (`max_execution_time`, `max_input_time`, `post_max_size`, `upload_max_filesize`) instead of only a partial subset.
### Changed
- First-run guidance now makes the default profile allowlist (`static`, `generic`, `alias`) and default PHP bootstrap version (`8.2`) explicit in both CLI hints and operator documentation.

## [1.11.87] - 2026-03-21
### Fixed
- Fresh bootstrap now includes `php${PHP_VERSION}-bcmath` in the default PHP stack so newly provisioned Laravel sites do not fail doctor checks for a missing required extension on clean servers.

## [1.11.88] - 2026-03-21
### Fixed
- Bitrix required PHP pool baseline now lives in the site-managed INI block, and `bitrix php-baseline-sync` re-applies the full required runtime set (`max_execution_time`, `max_input_time`, `post_max_size`, `upload_max_filesize`) instead of only a partial subset.

## [1.11.86] - 2026-03-21
### Changed
- Continued consolidating the command presentation layer by introducing shared UI helpers for `Result` tables and result messages and wiring the main daily-ops commands to them (`self`, `site runtime`, `cron`, `site perf`, `ssl`, `wordpress`, `bitrix`).

## [1.11.85] - 2026-03-21
### Changed
- Started consolidating the command presentation layer by introducing shared UI helpers for `Result` and `Next steps` blocks and wiring the first daily-ops commands to them (`self`, `site runtime`, `cron`, `site perf`, `ssl`, `wordpress`, `bitrix`).

## [1.11.84] - 2026-03-21
### Changed
- Removed the unused legacy compatibility helper `ensure_project_cron()` after confirming there are no in-repo callers and all active flows use `ensure_project_cron_entries()`.
- Ignored local Playwright and `output/` artifact directories so browser-test leftovers do not pollute working trees or accidental releases.

## [1.11.83] - 2026-03-21
### Fixed
- PHP healthcheck now returns success for sites without configured database credentials instead of treating an unchecked DB probe as a hard failure.

## [1.11.82] - 2026-03-21
### Fixed
- Bootstrap no longer performs a recursive ownership reset on the entire sites root during the base-directory step, avoiding long hangs on servers with many existing projects.

## [1.11.81] - 2026-03-21
### Added
- Added a dedicated production-readiness checklist documenting the platform gate, acceptance matrix, and reporting format for moving `simai-env` toward production rollout.
### Changed
- Documentation navigation now links the production-readiness guide from the main docs index and admin overview.

## [1.11.80] - 2026-03-21
### Added
- Added a read-only scheduler job `site-review` plus `self site-review-status` to highlight unfinished sites, stale setup candidates, and good pause candidates without changing live sites.
### Changed
- Advanced `System` menu and scheduler documentation now expose the new `site-review` job alongside the existing scheduler tools.

## [1.11.79] - 2026-03-21
### Changed
- Admin overview now reflects the current shared scheduler surface, including both `auto-optimize` and `health-review` job controls.

## [1.11.78] - 2026-03-21
### Changed
- Clarified in the user guide and command docs that the current `Laravel` menu section is the shared daily-ops area for Laravel, WordPress, and Bitrix actions.

## [1.11.77] - 2026-03-21
### Changed
- Reworked the remaining everyday command docs (`php`, `logs`, `backup`, `profile`) into the same simple, command-first format as the newer documentation.
- Daily ops quickstart now points menu-first users to the dedicated menu guide.

## [1.11.76] - 2026-03-21
### Changed
- Command reference coverage now matches more of the everyday menu surface, including `db status`, `db list`, `ssl list`, `ssl status`, and `site info`.

## [1.11.75] - 2026-03-21
### Added
- Added a menu-first user guide covering the everyday interactive workflow for ordinary users.
- Added a dedicated `self` command reference for system status, updates, scheduler, automation, and optimization commands.
### Changed
- Documentation navigation now links the new user guide and system command reference from the main docs index and admin overview.

## [1.11.74] - 2026-03-21
### Added
- Added a read-only scheduler job `health-review` plus `self health-review-status` so the shared automation layer can produce recurring platform/site review summaries without changing live sites.
### Fixed
- Scheduler-driven commands no longer fail on missing `USER` in non-interactive cron runs.
### Changed
- Advanced `System` menu now exposes `Health review` alongside the existing scheduler status screen.

## [1.11.73] - 2026-03-21
### Fixed
- Laravel app bootstrap now runs Composer from an accessible working directory for the site user instead of inheriting the root-only admin cwd.
- Managed `.env` updates now handle URL-like values safely, avoiding broken substitutions for keys such as `APP_URL`.
- Laravel lifecycle baseline now forces file-backed cache/session drivers and sync queue by default so fresh apps boot cleanly before optional migrations/queue setup.

## [1.11.72] - 2026-03-21
### Added
- Added Laravel lifecycle commands `laravel status`, `laravel app-ready`, and `laravel finalize` so fresh Laravel sites can move from SIMAI placeholder scaffold to a real application and post-bootstrap baseline.
- Added a dedicated Laravel production runbook for the new scaffold -> bootstrap -> finalize flow.
### Changed
- Laravel optimization status now also reports lifecycle state (`Database state`, `Web state`, `Setup stage`, `.env`, `APP_KEY`) instead of only cache/worker signals.
- The regular CMS/Laravel menu now exposes `Laravel status`, `Laravel prepare app`, and `Laravel complete setup`, while Advanced adds `Laravel optimization`.
### Fixed
- `site doctor` now performs Laravel-specific app checks instead of reporting a profile-level `SKIP`, so placeholder apps and missing `APP_KEY` are surfaced clearly.

## [1.11.71] - 2026-03-21
### Fixed
- WordPress lifecycle database probe now reports `empty`/`schema` correctly before web install instead of falling back to `unknown` on missing core tables.

## [1.11.70] - 2026-03-21
### Added
- Added WordPress lifecycle commands `wp installer-ready` and `wp finalize` so fresh WordPress sites can move from scaffold to real browser install and post-install baseline.
### Changed
- WordPress status and optimization screens now show lifecycle state (`Database state`, `Web state`, `Install stage`) and give install-aware next steps.
- Regular CMS menu now includes `WordPress complete setup`, while Advanced adds `WordPress installer ready`.
- `self bootstrap` now installs `wp-cli` baseline best-effort for future WordPress operations.
### Fixed
- WordPress cron diagnostics now detect `DISABLE_WP_CRON=true` correctly instead of reporting a false warning from valid `wp-config.php` files.

## [1.11.69] - 2026-03-21
### Fixed
- Bitrix lifecycle detection now uses site database readiness in addition to web probes, so fresh installs can transition to `installed` correctly before running `bitrix finalize`.
### Changed
- Bitrix status and optimization screens now show `Database state` alongside web lifecycle state for clearer post-install diagnostics.

## [1.11.68] - 2026-03-20
### Added
- Added `bitrix finalize` as a single post-install lifecycle step for Bitrix sites (PHP baseline, agents sync, optional Let's Encrypt).
### Changed
- Bitrix status and optimization screens now probe the real web state (`installer` vs `installed`) and show lifecycle-aware next steps and installer URLs.
- The regular CMS menu now includes `Bitrix complete setup` for the common post-install path.

## [1.11.67] - 2026-03-20
### Fixed
- Final UX consistency fixes for this phase: `site remove` now reports apply mode correctly, and Bitrix agents status now uses scheduler wording consistently.

## [1.11.66] - 2026-03-20
### Changed
- `site availability` and `db list` now use more consistent everyday labels and structured output, keeping scheduler/worker terminology aligned across daily status screens.

## [1.11.65] - 2026-03-20
### Changed
- `site info`, `ssl status`, and backup archive errors now use more consistent everyday wording and give clearer follow-up actions for ordinary users.

## [1.11.64] - 2026-03-20
### Changed
- Laravel worker and scheduler flows now show clearer next-step guidance, so everyday status screens lead directly to the most common follow-up actions.

## [1.11.63] - 2026-03-20
### Changed
- Daily Laravel, WordPress, and Bitrix status flows now use clearer scheduler/worker wording in command output, reducing raw cron/systemd terminology for ordinary users.

## [1.11.62] - 2026-03-20
### Changed
- The regular Laravel/CMS tools menu now focuses on everyday actions and simple optimization status, while WordPress and Bitrix maintenance operations remain in Advanced mode.

## [1.11.61] - 2026-03-20
### Changed
- The regular Laravel and System menus now use clearer user-facing labels such as `Enable scheduler`, `Optimization status`, and `Optimization recommendations`, while keeping low-level controls in Advanced mode.

## [1.11.60] - 2026-03-20
### Changed
- Optimization status screens now use clearer everyday labels such as `Server optimization status`, `Optimization mode`, `Active preset`, and `Default site settings`.

## [1.11.59] - 2026-03-20
### Changed
- Laravel, WordPress, Bitrix, and System optimization commands now use more user-facing wording such as `optimization`, `Apply ... optimization`, and `Review ... status` instead of lower-level performance terminology in everyday flows.

## [1.11.58] - 2026-03-20
### Changed
- Daily site and system UX now uses more user-facing labels such as `Activity & optimization`, `Site availability`, `Pause site`, and `Server optimization plan`, while keeping low-level controls in Advanced/CLI.

## [1.11.57] - 2026-03-20
### Changed
- Site-related menu and status output now use more user-facing wording such as `activity`, `optimization`, and `pause/resume`, reducing low-level terminology in everyday workflows.

## [1.11.56] - 2026-03-20
### Changed
- `site info`, `site usage-status`, `site auto-optimize-status`, and `site perf-status` now show a simple optimization posture plus a plain-language recommendation, making the performance layer easier to understand for non-technical users.

## [1.11.55] - 2026-03-20
### Fixed
- Update channel now resolves the target branch/tag to a concrete commit SHA before downloading archives or checking remote version, avoiding stale GitHub branch-cache results on long-lived servers.

## [1.11.54] - 2026-03-20
### Added
- Added per-site automatic optimization overrides with `site auto-optimize-status`, `site auto-optimize-enable`, `site auto-optimize-disable`, and `site auto-optimize-reset`.
### Changed
- Usage-aware `auto` rebalance now skips sites that explicitly disable automatic optimization, and the Sites menu exposes those overrides in Advanced mode.

## [1.11.53] - 2026-03-20
### Added
- Added simple `self auto-optimize-status`, `self auto-optimize-enable`, and `self auto-optimize-disable` commands so ordinary users can manage automatic optimization without dealing with scheduler internals.
### Changed
- System menu now exposes automatic optimization as a simple global toggle, while scheduler diagnostics remain in Advanced mode.

## [1.11.52] - 2026-03-20
### Fixed
- Scheduler config persistence now keeps the new usage-aware `auto` rebalance default instead of falling back to the older `safe` default.

## [1.11.51] - 2026-03-20
### Changed
- `self perf-plan`, `self perf-rebalance --mode auto`, and the scheduler `auto_optimize` job now honor the user-facing site usage class so high-traffic sites are reduced more conservatively while rarely used sites are parked first.

## [1.11.50] - 2026-03-20
### Added
- Added a simple user-facing site usage layer (`standard`, `high-traffic`, `rarely-used`) with `site usage-status` / `site usage-set`, plus automatic usage selection during `site add`.
### Changed
- `site list`, `site info`, and `site perf-status` now expose site usage intent so ordinary users can reason about runtime posture without low-level FPM details.

## [1.11.49] - 2026-03-20
### Added
- Added a shared internal scheduler (`self scheduler`) with one managed cron entry installed during bootstrap, plus status/enable/disable/run commands for future background jobs.
### Changed
- Automatic optimization is now modeled as a scheduler job (`auto_optimize`) with central policy config, interval, cooldown, and safe assist/observe/manual modes.

## [1.11.48] - 2026-03-20
### Changed
- Interactive menu now exposes site runtime actions and system-level performance planning/rebalance commands.

## [1.11.47] - 2026-03-19
### Fixed
- `site runtime-suspend` no longer emits awk regex warnings while inserting the managed nginx `503` runtime block.

## [1.11.46] - 2026-03-19
### Added
- Added reversible site runtime management: `site runtime-status`, `site runtime-suspend`, and `site runtime-resume`.
### Changed
- `site list`, `site info`, and `site perf-status` now expose runtime state so parked/suspended sites are visible in normal operations.

## [1.11.45] - 2026-03-19
### Added
- Added `self perf-plan` to highlight the heaviest PHP-FPM pools and suggest site-level `perf-tune --mode safe` actions when server-wide FPM children are oversubscribed.
- Added `self perf-rebalance --limit <n> --confirm yes` for controlled batch reduction of the heaviest PHP-FPM pools on oversubscribed servers.
### Changed
- `self perf-plan` now reports both `safe` and `parked` server-wide FPM floors, and `site perf-tune` / `self perf-rebalance` now support a `parked` mode for rarely used sites.

## [1.11.43] - 2026-03-19
### Changed
- `self perf-status` now estimates a safe global FPM child budget and flags oversubscription risk on small servers.
- `site perf-status` now includes server memory availability and global FPM oversubscription context for each site.

## [1.11.42] - 2026-03-19
### Changed
- `self perf-status` now reports live observability signals for nginx/MySQL/Redis/FPM pressure instead of baseline values only.
- `site perf-status` now reports per-pool socket/service state, pool share, and error-log path for faster site-level diagnosis.

## [1.11.41] - 2026-03-19
### Fixed
- Bitrix performance staging now derives `installer` vs `post-install` from effective runtime readiness (`agents-ready`) instead of trusting `SHORT_INSTALL` alone, avoiding false installer classification on already configured sites.

## [1.11.40] - 2026-03-19
### Added
- Added `bitrix perf-status` and `bitrix perf-apply` for Bitrix-specific performance/runtime readiness (site governance, PHP baseline, installer-aware agents/cache orchestration).

## [1.11.39] - 2026-03-19
### Fixed
- `laravel perf-apply` no longer restarts placeholder queue units, avoiding misleading auto-restart loops on bootstrap sites.
- WordPress performance commands now distinguish placeholder `wp-config.php` bootstrap files from real configs, so `DISABLE_WP_CRON` reporting/apply is no longer misleading on non-installed sites.

## [1.11.38] - 2026-03-19
### Added
- Added `laravel perf-status` and `laravel perf-apply` for profile-aware Laravel performance tuning (site governance, cron, artisan cache warmup, queue restart).
- Added `wp perf-status` and `wp perf-apply` for WordPress performance tuning (site governance, managed cron, `DISABLE_WP_CRON`, cache/runtime readiness).
### Fixed
- `cache clear` now uses safe `require_args ... || return 1` access for `domain` under `set -u`.

## [1.11.37] - 2026-03-19
### Added
- Added `site perf-status --domain <domain>` for per-site PHP-FPM governance, memory risk, and cron/queue footprint inspection.
- Added `site perf-tune --domain <domain> --mode safe|balanced|aggressive --confirm yes` to apply a managed per-site PHP-FPM governance block.

## [1.11.36] - 2026-03-19
### Fixed
- `self perf-apply` no longer emits a duplicate `gzip` directive in nginx performance snippets.
- `self perf-apply` now writes managed `/etc/simai-env.conf` performance defaults only after baseline config changes succeed, avoiding partial apply drift.

## [1.11.35] - 2026-03-19
### Added
- Added `self perf-status` and `self perf-apply --preset small|medium|large` for a managed server-side performance baseline.
### Changed
- Future PHP-FPM pools created by `site add` and bootstrap now inherit managed FPM defaults from `/etc/simai-env.conf` when a performance preset has been applied.
- Managed performance baseline now writes OPcache snippets for installed PHP-FPM versions, nginx/http tuning, MySQL baseline tuning, and Redis maxmemory policy (when Redis is installed).

## [1.11.34] - 2026-03-19
### Changed
- Bitrix profile now treats upload/time limits as baseline runtime requirements (`post_max_size`, `upload_max_filesize`, `max_execution_time`, `max_input_time`) so fresh installs are checker-safe by default.
- `site add` now supports optional post-create Let's Encrypt issuance via `--ssl ask|yes|no` and central `/etc/simai-env.conf` defaults (`SIMAI_SSL_*`).

## [1.11.33] - 2026-03-19
### Changed
- `bitrix installer-ready` now unpacks the selected Site Management distro into docroot by default, exposing the regular web installer at `/` instead of relying on `bitrixsetup.php` alone.

## [1.11.32] - 2026-03-19
### Added
- `bitrix installer-ready` now supports archive-based Site Management setup with edition-aware `.tar.gz` downloads (`start`, `standard`, `small-business`, `business`).
### Changed
- Bitrix status now reports local distro archives and points installer next steps to `bitrixsetup.php?test=1`.

## [1.11.31] - 2026-03-19
### Changed
- Bitrix installer/status output now uses `http://` before SSL is enabled, avoiding misleading fresh-site `https://.../bitrixsetup.php` checks.
### Fixed
- Bitrix setup script detection now distinguishes a Site Management installer from a generic Bitrix24 loader, so fresh-site readiness no longer reports false-positive `ready` status.

## [1.11.30] - 2026-03-19
### Fixed
- `site add` runtime now defines `SIMAI_HOME` consistently inside site utility helpers, avoiding `unbound variable` failures during user/home preparation on fresh site creation.

## [1.11.29] - 2026-03-19
### Fixed
- `site add` and bootstrap no longer reset ownership recursively on the entire SIMAI home directory, avoiding long hangs on servers with existing site data.

## [1.11.28] - 2026-03-19
### Changed
- Bitrix production docs now define a stricter post-install workflow: `site add` -> `installer-ready` -> web install -> `php-baseline-sync` -> `agents-sync` -> TLS -> final checker/perfmon acceptance.

## [1.11.27] - 2026-03-19
### Fixed
- SSL metadata checks now understand normalized site metadata values like `letsencrypt` and `custom`, avoiding false `Metadata drift` warnings in `site doctor`.

## [1.11.26] - 2026-03-19
### Fixed
- `site doctor` and `site fix` now evaluate PHP INI against the effective PHP-FPM pool config when available, avoiding false Bitrix runtime warnings caused by CLI `php.ini`.

## [1.11.25] - 2026-03-19
### Fixed
- Bitrix DB preseed now initializes MySQL connection collation more explicitly with `SET NAMES utf8mb4 COLLATE utf8mb4_unicode_ci`, preventing MySQL 8 `utf8mb4_0900_ai_ci` connection mismatch on fresh installs.

## [1.11.24] - 2026-03-19
### Fixed
- Bitrix DB/user creation now grants `SESSION_VARIABLES_ADMIN` (best effort) so MySQL 8 session compatibility settings can be applied on fresh installs.
- Bitrix DB preseed now also creates `bitrix/php_interface/after_connect_d7.php` with MySQL session compatibility commands:
  - `SET SESSION sql_mode=''`
  - `SET SESSION innodb_strict_mode=0`
  - `SET SESSION collation_connection='utf8mb4_unicode_ci'`

## [1.11.23] - 2026-03-19
### Changed
- Bitrix nginx template is now closer to default Bitrix `.htaccess` behavior on fresh installs:
  - `try_files ... /bitrix/urlrewrite.php?$args`
  - `error_page 404 /404.php`
  - `autoindex off`
  - 3-day cache headers for common static assets (`css`, `js`, `gif`, `png`, `jpg`, `jpeg`)
### Fixed
- Bitrix PHP locations now forward auth context more explicitly for checker and 1C integration compatibility:
  - `HTTP_AUTHORIZATION`
  - `REMOTE_USER`
  - `REDIRECT_REMOTE_USER`

## [1.11.22] - 2026-03-19
### Fixed
- Bitrix nginx template now explicitly forwards `Authorization` to PHP-FPM via `fastcgi_param HTTP_AUTHORIZATION $http_authorization`.
- This makes HTTP auth behavior deterministic for Bitrix/1C integrations on nginx+php-fpm instead of relying on distro-specific fastcgi defaults.

## [1.11.21] - 2026-03-19
### Fixed
- Bitrix DB preseed no longer writes `BX_CRONTAB_SUPPORT` into `dbconn.php` during initial install.
- Agents-over-cron mode is now enabled only via explicit `bitrix agents-sync --apply yes`, which keeps fresh installs compatible with Bitrix checker until cron mode is intentionally switched on.

## [1.11.20] - 2026-03-15
### Changed
- Bitrix cron baseline now uses `* * * * *` for `public/bitrix/modules/main/tools/cron_events.php`.
- Bitrix DB preseed now writes `BX_CRONTAB_SUPPORT` in guarded form (`if (!defined(...))`), matching cron-enable workflow safety.
### Fixed
- Bitrix DB preseed now sets MySQL session compatibility defaults in `.settings.php`:
  - `SET sql_mode=''`
  - `SET collation_connection='utf8mb4_unicode_ci'`
- Bootstrap now installs/enables local postfix (`Local only`) so PHP mail transport works out-of-the-box for checker mail tests.

## [1.11.19] - 2026-03-15
### Fixed
- Bitrix nginx template now sets `client_max_body_size 64m` to avoid `413 Request Entity Too Large` during site checker large upload test (`check_upload_big`).

## [1.11.18] - 2026-03-15
### Fixed
- Bitrix preseed no longer writes `BX_CRONTAB` into `dbconn.php` (web checker-compatible behavior).
- `bitrix agents-sync` now normalizes cron constants to web-safe mode:
  - removes `BX_CRONTAB` from `dbconn.php`
  - keeps `BX_CRONTAB_SUPPORT=true`
- Updated agents readiness logic to rely on cron markers + `BX_CRONTAB_SUPPORT`.

## [1.11.17] - 2026-03-15
### Fixed
- Bitrix DB preseed now also writes default file/dir permission constants in `dbconn.php`:
  - `BX_FILE_PERMISSIONS=0644`
  - `BX_DIR_PERMISSIONS=0755`
- This prevents `site_checker` runtime errors on cache/FS checks when these constants are missing.

## [1.11.16] - 2026-03-15
### Added
- Added `bitrix installer-ready` command to prepare installer flow in one step:
  - DB preseed generation (`.settings.php`, `dbconn.php`)
  - best-effort download of `bitrixsetup.php`
- Added `Bitrix installer ready` item in interactive menu (`Laravel` section).
### Changed
- `site add` for `bitrix` profile now also downloads `bitrixsetup.php` (best effort) after DB preseed generation.
- `bitrix status` now reports `bitrixsetup.php` presence/path.

## [1.11.15] - 2026-03-15
### Changed
- Bitrix profile now enables `SHORT_INSTALL` by default in generated DB preseed (`dbconn.php`) to simplify installer flow.
- `bitrix db-preseed` now supports `--short-install yes|no` and reports selected mode in output.
### Added
- `bitrix status` now shows `SHORT_INSTALL` state from `dbconn.php` (best effort).

## [1.11.14] - 2026-03-15
### Fixed
- Improved `bitrix php-baseline-sync` to enforce critical FPM runtime keys after `site fix`:
  - `memory_limit=512M`
  - `opcache.validate_timestamps=1`
  - `opcache.revalidate_freq=0`
- This ensures Bitrix installer/runtime checks are consistent even when CLI defaults differ from FPM pool values.

## [1.11.13] - 2026-03-15
### Added
- Added `bitrix php-baseline-sync` command:
  - single site: `--domain <domain>`
  - bulk mode: `--all yes --confirm yes`
- Added menu action `Bitrix PHP baseline sync (all)` in advanced mode.

## [1.11.12] - 2026-03-15
### Fixed
- Fixed PHP INI writer behavior for numeric values (`0`/`1`) in pool overrides:
  - `site fix` now writes numeric settings as `php_admin_value` (not `php_admin_flag`).
  - site-level INI overrides now keep numeric values as `php_admin_value`.
- This prevents incorrect flag rendering for keys like `opcache.revalidate_freq`.

## [1.11.11] - 2026-03-15
### Added
- Added `Bitrix DB preseed` action to interactive menu (`Laravel` section) for quick generation of Bitrix DB config files from `db.env`.
### Changed
- Updated Bitrix profile recommendation: `opcache.revalidate_freq=0`.
- New Bitrix PHP-FPM pools now include baseline overrides for installer/runtime compatibility:
  - `short_open_tag=on`
  - `memory_limit=512M`
  - `opcache.validate_timestamps=1`
  - `opcache.revalidate_freq=0`

## [1.11.10] - 2026-03-15
### Added
- Added `bitrix db-preseed --domain <domain> [--overwrite yes]` to generate valid Bitrix DB config files (`bitrix/.settings.php`, `bitrix/php_interface/dbconn.php`) from site `db.env`.
### Changed
- `site add` now auto-generates Bitrix DB preseed files for `bitrix` profile sites when `db.env` is available.
### Fixed
- Hardened Bitrix DB preseed generation with safe PHP string escaping and syntax validation before write.

## [1.11.9] - 2026-03-15
### Fixed
- Improved `site doctor` SSL checks to use actual nginx TLS directives/cert files in addition to metadata.
- Added SSL metadata drift warnings when nginx and metadata disagree (`ssl=on/off` mismatch).

## [1.11.8] - 2026-03-15
### Fixed
- Fixed `site doctor` INI comparison for values with uppercase size suffixes (`8M`, `4096K`) to avoid arithmetic parser warnings.
- Reduced cron refresh noise by using restart flow instead of reload for `cron` service updates.
- Bitrix profile PHP-FPM pool now enables `short_open_tag` by default, so `bitrixsetup.php` works out-of-the-box.

## [1.11.7] - 2026-03-15
### Changed
- Switched interactive menu to stable text backend by default (no auto whiptail).
- Simplified command result flow in menu: plain console result/status + explicit Enter pause.
- Kept `whiptail` as optional backend via explicit selection/env for users who prefer TUI.

## [1.11.6] - 2026-03-15
### Added
- Added dedicated WordPress production runbook with end-to-end flow:
  - provisioning
  - cron baseline
  - TLS go-live
  - daily checks
  - incident fast path
  (`docs/operations/wordpress-production-runbook.md`)
### Changed
- Linked WordPress production runbook from top-level docs entrypoints and profile matrix.

## [1.11.5] - 2026-03-15
### Changed
- Improved interactive menu UX:
  - command execution now opens a dedicated result screen (output + status) before returning to menu.
  - added keyboard usage hints for menu navigation (`Enter/Tab/Esc` for whiptail).
  - added runtime backend toggle in `System` section (`text` <-> `whiptail`).
- Added calmer default `whiptail` color theme to reduce overly bright background behavior.

## [1.11.4] - 2026-03-14
### Added
- Added dedicated WordPress production runbook with end-to-end flow:
  - provisioning
  - cron baseline
  - TLS go-live
  - daily checks
  - incident fast path
  (`docs/operations/wordpress-production-runbook.md`)
### Changed
- Linked WordPress production runbook from top-level docs entrypoints and profile matrix.

## [1.11.3] - 2026-03-14
### Added
- Added dedicated Bitrix production runbook with end-to-end flow:
  - provisioning
  - agents-over-cron baseline
  - TLS go-live
  - daily checks
  - incident fast path
  (`docs/operations/bitrix-production-runbook.md`)
### Changed
- Linked Bitrix production runbook from top-level docs entrypoints and profile matrix.

## [1.11.2] - 2026-03-14
### Fixed
- Fixed error-code propagation in `bitrix agents-status` and `bitrix agents-sync` (profile-mismatch now returns non-zero as expected).

## [1.11.1] - 2026-03-14
### Fixed
- Fixed Bitrix profile syntax for `PROFILE_PHP_INI_RECOMMENDED` to keep `profile validate` compatible (single-line declarative assignment).

## [1.11.0] - 2026-03-14
### Added
- Added Bitrix agents baseline commands:
  - `bitrix agents-status`
  - `bitrix agents-sync` (plan/apply)
- Wired Bitrix agents commands into interactive menu (`Laravel` section), including advanced apply action.
### Changed
- Updated Bitrix profile runtime policy:
  - allowed PHP versions are now `8.2/8.3/8.4` (removed `8.1`).
  - added recommended PHP INI baseline for Bitrix production workloads.
- Extended regression coverage with Bitrix agents checks (`core` + profile-mismatch negative).
- Expanded Bitrix command docs with agents-over-cron workflow and safeguards.

## [1.10.7] - 2026-03-14
### Added
- Added profile operations matrix for daily use (`docs/operations/profile-ops-matrix.md`) covering `generic`, `laravel`, `wordpress`, `bitrix`, `static`, and `alias`.
### Changed
- Linked the new profile matrix from `README.md`, `docs/README.md`, `docs/admin.md`, and daily quickstart.

## [1.10.6] - 2026-03-14
### Changed
- Added fast post-update smoke checks to `self update` (script executability + shell syntax sanity).
- Added strict mode for post-update smoke via `SIMAI_UPDATE_SMOKE_STRICT=yes`.
- Regression sync-update step now uses strict smoke mode to fail fast on broken updates.

## [1.10.5] - 2026-03-14
### Changed
- Improved WordPress and Bitrix status UX with richer daily diagnostics:
  - cron managed/domain/slug marker checks in `status` and `cron-status`.
  - WordPress status now reports CLI readiness and best-effort Home URL.
  - Bitrix status now reports `dbconn.php` presence and best-effort `BX_CRONTAB` mode.
### Fixed
- Added regression negatives for profile-mismatch guards (`wp status` on non-wordpress profile, `bitrix status` on non-bitrix profile).

## [1.10.4] - 2026-03-14
### Fixed
- Updated menu regression selector for `Sites -> Remove site` after menu key cleanup.

## [1.10.3] - 2026-03-14
### Changed
- Polished interactive menu UX by hiding unfinished actions and keeping only implemented daily-use paths in Sites/PHP/Database/Logs.
- Added compact operator quickstart for daily routines and release gating (`docs/operations/daily-ops-quickstart.md`).
- Linked quickstart from top-level documentation entrypoints.

## [1.10.2] - 2026-03-14
### Added
- Added mandatory release gate runner `testing/release-gate.sh` (shell syntax checks + `testing/run-regression.sh full`).
### Changed
- Hardened update channel handling:
  - `self version` and menu banner now resolve remote version by configured update ref (`SIMAI_UPDATE_REF`/`SIMAI_UPDATE_BRANCH`).
  - `update.sh` now supports update ref/branch from `/etc/simai-env.conf` and validates ref format.
- `testing/run-regression.sh` now syncs test host with `self update` before checks (`TEST_SYNC_UPDATE=yes` by default).
- Extended negative regression with backup import apply guards for profile incompatibility.
### Fixed
- Added best-effort pre-update backup creation in `update.sh` with explicit rollback hint.

## [1.10.1] - 2026-03-14
### Changed
- Polished `backup import` plan with profile-compatibility summary (known/enabled/requires PHP/supports cron/supports queue).
- Made backup apply profile-aware: cron and queue unit restore now respects local profile contract.
- Extended core regression flow with `backup inspect` and `backup import --apply no`.
### Fixed
- Prevented backup apply on incompatible profile state (unknown/disabled profile, or PHP-required profile with `php=none` in manifest).

## [1.10.0] - 2026-03-14
### Added
- Added Bitrix daily-ops command group `bitrix`:
  - `bitrix status`
  - `bitrix cron-status`
  - `bitrix cron-sync`
  - `bitrix cache-clear`
- Added Bitrix command reference: `docs/commands/bitrix.md`.
### Changed
- Wired Bitrix daily-ops commands into interactive menu for operational access.
- Extended core regression flow with disposable Bitrix profile lifecycle checks (`bitrix status/cron-status/cron-sync`).

## [1.9.0] - 2026-03-14
### Added
- Added WordPress daily-ops command group `wp`:
  - `wp status`
  - `wp cron-status`
  - `wp cron-sync`
  - `wp cache-clear`
- Added WordPress command reference: `docs/commands/wp.md`.
### Changed
- Wired WordPress daily-ops commands into interactive menu (Laravel section) for operational access.
- Extended core regression flow with disposable WordPress profile lifecycle checks (`wp status/cron-status/cron-sync`).

## [1.8.19] - 2026-03-14
### Fixed
- Fixed `site doctor` progress counter after adding profile-specific application checks (`11/11` instead of `11/10`).

## [1.8.18] - 2026-03-14
### Changed
- Extended `site doctor` with profile-aware application checks for WordPress/Bitrix (cron mode/config presence, core entrypoint checks with scaffold-safe SKIP behavior).
### Added
- Added broken manual certificate path check to `negative/full` regression scenarios.

## [1.8.17] - 2026-03-14
### Added
- Added operator runbook for daily operations and incident handling: `docs/operations/runbook.md`.
### Changed
- Documented non-interactive usage contract in `docs/admin.md` (exit codes, output channels, color control, menu backend switches).
- Updated documentation entrypoints to include the operations runbook.

## [1.8.16] - 2026-03-14
### Changed
- Unified lifecycle output blocks for `ssl letsencrypt/install/remove` and `backup export/inspect/import` using structured `Header -> Result/Plan -> Next steps` sections.
### Added
- Added `negative` regression mode for expected-failure scenarios (missing domain/file), and included it in `full` regression runs.

## [1.8.15] - 2026-03-14
### Changed
- Unified overview command UX for daily operations: `site info`, `ssl list`, `db status`, and `db list` now use structured `Header -> Result -> Next steps` output blocks.

## [1.8.14] - 2026-03-14
### Fixed
- Fixed `whiptail` backend activation in menu selections/prompts when values are captured via command substitution (switched TTY checks to `/dev/tty` availability).
### Added
- Added `backend` regression mode to probe `SIMAI_MENU_BACKEND=whiptail` activation and detect unintended text fallback.
### Changed
- Included backend probe in `testing/run-regression.sh full` and documented the new mode in testing guide.

## [1.8.13] - 2026-03-14
### Changed
- Polished interactive menu UX: invalid selections now use unified warning output and the menu header now shows active backend (`text`/`whiptail`).
### Added
- Extended automated menu regression checks with `backup inspect` cancel-flow coverage in `testing/run-regression.sh menu/full`.

## [1.8.12] - 2026-03-14
### Added
- Added dedicated `menu` and `full` modes to `testing/run-regression.sh` for automated interactive menu cancel-flow checks.
### Changed
- Updated test documentation with new regression modes and usage examples.
### Fixed
- Hardened menu regression matcher (`grep -Fq --`) to correctly validate expected lines that start with dashes.

## [1.8.11] - 2026-03-14
### Changed
- Migrated all remaining submenus (PHP/Database/Diagnostics/Logs/Backup/Laravel/Profiles/System) to the unified menu adapter.
- Standardized selection flow across text and optional `whiptail` backends while preserving existing command behavior and safety semantics.

## [1.8.10] - 2026-03-14
### Fixed
- Fixed text-menu regression in the new menu adapter: menu rendering now writes to stderr so captured menu choices remain valid.

## [1.8.9] - 2026-03-14
### Changed
- Added unified menu choice adapter in `admin/menu.sh` with automatic `whiptail` or text rendering.
- Migrated main menu, `Sites`, and `SSL` submenu selection flow to the new adapter while keeping command behavior unchanged.

## [1.8.8] - 2026-03-14
### Added
- Added reusable UI helper layer in `lib/ui.sh` (`ui_header`, `ui_section`, `ui_step`, `ui_kv`, `ui_info/success/warn/error`) for consistent CLI rendering.
### Changed
- Added optional `whiptail` backend support for interactive selections and prompts in menu mode, with automatic fallback to text backend.
- Updated `self status`, `self platform-status`, and `ssl status` to render structured header/result/next-steps blocks using the new UI helpers.

## [1.8.7] - 2026-03-14
### Fixed
- Polished SSL menu cancel flow (`ssl status/remove/install/letsencrypt`): cancelled domain selection now exits cleanly without fallback manual prompts.
- `site info` now treats an empty site list in menu mode as a non-error result (`No sites found`) to avoid false command-failed noise.

## [1.8.6] - 2026-03-14
### Changed
- Improved interactive required-argument UX in menu flows: `domain` is now selected from existing sites and backup `file` is selected from discovered archives.
### Fixed
- `site remove` now handles menu cancel paths safely (including empty site list and cancelled domain selection) without surfacing missing required-argument errors.

## [1.8.5] - 2026-03-14
### Changed
- Improved `site drift` cron checks to validate profile-specific cron entries (Laravel, WordPress, Bitrix).
- Updated release process to include executable regression gates (`testing/run-regression.sh smoke|core`).
### Fixed
- Reduced `site doctor` noise for WordPress and Bitrix profiles by tightening extension expectation defaults.

## [1.8.4] - 2026-03-14
### Added
- Added `wordpress` and `bitrix` profile MVPs with dedicated nginx templates for daily-use site lifecycle operations.
- Added executable regression runner (`testing/run-regression.sh`) and Q1 delivery roadmap (`docs/development/roadmap-2026-q1.md`).
### Changed
- Generalized nginx template id handling so new profile templates work without hardcoded template whitelists.
- Improved profile lifecycle setup by creating declared writable paths during `site add`.
- Made cron checks and cron rendering profile-aware for Laravel, WordPress, and Bitrix.
### Fixed
- Normalized PHP module detection in doctor checks to avoid false `opcache` missing reports.

## [1.8.3] - 2026-03-14
### Fixed
- Stopped exposing generated DB passwords in `site db-create` output.
- Silenced MySQL root detection probe noise in admin logs.

## [1.8.2] - 2026-03-14
### Fixed
- Hardened site lifecycle flows: alias targets can no longer be removed while dependent alias sites still exist.
- Polished status output and accuracy across `site info`, `ssl status`, `self platform-status`, `site doctor`, and `site drift`.
- Improved SSL cleanup behavior for custom certificates and restored proper CLI handling for `ssl status --domain`.
- Refined profile validation to avoid false PHP warnings for non-PHP profiles with empty declarative arrays.

## [1.8.1] - 2026-01-20
### Fixed
- SSL status output formatting and nginx-cert detection.
- Cancel is not treated as error in menu flows.
- Platform-status disk free shows /var/lib/mysql when available.

## [1.8.0] - 2026-01-20
### Added
- SSL status now shows SAN and nginx-config certificate paths (when available).
- Added diagnostics command `self platform-status` with disk/inodes/memory and nginx config test.
### Changed
- Diagnostics "Platform status" now uses `self platform-status`, while System "System status" remains `self status`.
### Fixed
- Improved robustness of SSL status output (best-effort, no crashes when data missing).

## [1.7.17] - 2026-01-20
### Changed
- Enhanced site info card with nginx healthcheck/logs/SSL flags and cron/worker status.
- SSL list now shows days remaining plus redirect and HSTS status.
- Self status includes component versions and certbot timer state; db status adds socket/port/datadir/disk info.

## [1.7.16] - 2026-01-19
### Changed
- Wired menu items to site info/ssl list/db status+list/drift apply/platform status.
- Let's Encrypt staging is now shown as LE-stg in site and SSL summaries.
### Added
- `site info`, `ssl list`, `db status`, `db list`, and `self status` commands.
### Test
- `sudo /root/simai-env/simai-admin.sh menu`
- Sites -> list (SSL shows LE-stg for staging)
- Sites -> info (select domain)
- SSL -> list
- SSL -> status (Issuer + Staging shown)
- Database -> MySQL status
- Database -> List databases
- Database -> Create DB + user / Rotate / Write creds
- Diagnostics -> Drift apply (ADV on)
- System -> System status

## [1.7.15] - 2026-01-19
### Changed
- Reworked simai-admin menu structure (Sites/SSL/PHP/Database/Diagnostics/Logs/Backup/Laravel/Profiles/System).
### Fixed
- Menu no longer exits to shell on command failures; required arguments are prompted interactively.
- Advanced toggle moved into System section.

## [1.7.14] - 2026-01-19
### Changed
- Let's Encrypt staging mode is now available only in Advanced mode.
### Fixed
- Prevented enabling HSTS with staging certificates (forced off) and added warnings to avoid browser trust confusion.

## [1.7.13] - 2026-01-19
### Fixed
- Fixed `ssl remove` in interactive menu: selected domain is now used correctly (no missing --domain error).

## [1.7.12] - 2026-01-19
### Fixed
- Interactive menu no longer exits on failed commands; required options are prompted in menu before execution.

## [1.7.11] - 2026-01-11
### Fixed
- Restored access to self update, cache, and php install commands in the new interactive menu via a dedicated Tools section.

## [1.7.10] - 2026-01-11
### Changed
- Reworked admin interactive menu structure for usability: separated Sites lifecycle, SSL, Diagnose, Maintenance, Logs, Backup/Migrate, Workers, Scheduler, Profiles, and Advanced Tools with an Advanced toggle in the main menu.

## [1.7.9] - 2026-01-11
### Fixed
- Self update no longer drops to shell: menu restart uses a fresh process with safe fallback and respects non-zero handler exits.
- run_command no longer leaks errexit state; the interactive menu stays alive on command errors.

## [1.7.8] - 2026-01-11
### Fixed
- Self update no longer drops users to shell: menu restarts via a fresh process with safe fallback and depth guard.

## [1.7.7] - 2026-01-11
### Fixed
- Fixed nginx config generation with simai metadata: ensured newline separation so `server {` cannot be commented out.
- `site add` now fails when nginx config test fails (no false success), preventing empty site lists after failed adds.
- Hardened admin menu input handling: menu switches to TTY when needed and empty section choice no longer exits unexpectedly (including after self update).

## [1.7.6] - 2026-01-11
### Improved
- Menu now hides advanced/legacy commands by default; a toggle shows advanced items. Legacy DB commands remain available via CLI but are hidden from the menu.

## [1.7.5] - 2026-01-11
### Fixed
- Prevented /etc/os-release from overwriting installer/update variables; installers now use REPO_BRANCH and read os-release in a subshell.

## [1.7.4] - 2026-01-11
### Fixed
- Fixed admin CLI crash under `set -u` when registering commands without optional args; installer now retains profile init/menu flow without set -u failures.

## [1.7.3] - 2026-01-11
### Fixed
- Fixed stdin installer failure caused by legacy platform-based OS checks overriding the self-contained /etc/os-release validation.

## [1.7.2] - 2026-01-11
### Fixed
- install.sh now works when run via stdin (`curl | bash`), performs self-contained OS checks, and no longer depends on local platform files before download.

## [1.7.1] - 2026-01-11
### Fixed
- Backup manifest is now valid JSON (enabled boolean) and import robustly handles empty `public_dir`.
- Hardened archive extraction against path traversal and improved rollback (including sites-enabled symlink) on reload failures.

## [1.7.0] - 2026-01-09
### Added
- Config-only backup/migrate commands: backup export/inspect/import for nginx/php-fpm/cron/queue configs with safe defaults and rollback.
### Security
- Backups exclude secrets (no SSL private keys, no .env contents); cron import only for SIMAI-managed files.

## [1.6.1] - 2026-01-09
### Fixed
- Removed direct systemctl usage from cron service checks by routing unit detection through the OS adapter.

## [1.6.0] - 2026-01-09
### Added
- OS adapter layer (Ubuntu implementation) for package manager and service manager actions.
### Changed
- simai-env.sh and admin commands now use OS adapter wrappers for apt and service operations (no behavior change).

## [1.5.3] - 2026-01-08
### Fixed
- Fully preserved empty `public_dir` semantics (""/"." -> project root) across metadata reading, SSL, alias, and doctor; removed implicit `public` fallbacks.
- Hardened public_dir/template validation in nginx generation and added CI guards against regressions.

## [1.5.2] - 2026-01-08
### Fixed
- Preserved empty public dir semantics (\"\"/\".\" -> docroot=project root) across nginx generation, SSL, and doctor; hardened template/public_dir validation.
- create_nginx_site now rejects unknown template ids/public_dir before writing configs.
### Added
- CI smoke checks for `{{DOC_ROOT}}` in nginx templates and metadata v2 marker.

## [1.5.1] - 2026-01-08
### Fixed
- Corrected create_nginx_site argument order so simai-nginx-template/public_dir are stored properly in metadata; SSL regenerate/remove now preserves public_dir.
- Split site drift checks from contract doctor to remove command collision (doctor = read-only profile diagnostics; drift = metadata/cron drift with optional fixes).

## [1.5.0] - 2026-01-08
### Added
- Profile-driven DOCROOT via `PROFILE_PUBLIC_DIR` (including empty/"." for project root) and new nginx placeholders `{{DOC_ROOT}}`/`{{ACME_ROOT}}`; nginx metadata now records `simai-public-dir` (meta v2).
### Fixed
- SSL certbot webroot and healthcheck placement now follow the profile docroot instead of assuming `/public`.
- Site doctor validates docroot using profile/metadata and reports mismatches safely.

## [1.4.6] - 2026-01-08
### Fixed
- Fixed `site_nginx_metadata_parse` to reliably populate associative array outputs, enabling strict metadata-based commands (e.g., cron add/remove) to work correctly.
- Improved cron command guidance when nginx site metadata is missing or incomplete (diagnostics + manual metadata restore).

## [1.4.5] - 2026-01-08
### Fixed
- Made `cron add/remove` strict: require complete nginx site metadata (slug/profile/root/php) and never guess values.
- Cron removal now verifies SIMAI-managed headers (slug/domain) before deleting `/etc/cron.d/<slug>`.

## [1.4.4] - 2026-01-07
### Fixed
- Made cron detection and migration use site metadata slug as the source of truth.
- Updated `cron add` to generate `/etc/cron.d/<slug>` via the canonical renderer with real domain headers; removed misleading project-as-domain headers.

## [1.4.3] - 2026-01-07
### Fixed
- Fixed legacy crontab marker detection by using POSIX whitespace classes in regex, ensuring marked blocks are found reliably.
- Made doctor cron migration safer by requiring complete metadata before creating cron.d or removing legacy entries (no fallback guessing).

## [1.4.2] - 2026-01-07
### Fixed
- Made legacy crontab cleanup safe: only removes clearly delimited SIMAI-managed BEGIN/END blocks and never deletes unrelated entries.
- Unified legacy cron detect/remove helpers reused by doctor and site removal; unmarked legacy lines now warn without changes.
- Aligned doctor documentation with actual safe behavior; installer cron cleanup now targets the correct `/etc/cron.d/<slug>` file.

## [1.4.1] - 2026-01-06
### Fixed
- Fixed runtime errors in cron helpers and nginx metadata rendering used by installer/admin.
- Unified site cron management to `/etc/cron.d` and removed conflicting legacy cron updates.
- Stabilized alias metadata and SSL regeneration to use correct templates/socket projects.
- Made site doctor metadata repairs safe (no guessing) by relying only on reliable config extraction.

## [1.4.0] - 2026-01-06
### Added
- Standardized Nginx site metadata (`# simai-*`) as the single source of truth; doctor can upsert when missing.
- Unified site cron management via `/etc/cron.d/<slug>` with doctor planning/migration from legacy crontab blocks.
### Changed
- Site lifecycle (add/set-php/ssl/install/remove) now writes canonical metadata headers and manages cron via cron.d; doctor reports/fixes metadata/cron drift safely.

## [1.3.5] - 2026-01-06
### Changed
- Renamed menu item “Self bootstrap” to “Repair Environment …” for clarity.
### Fixed
- Self update no longer drops the user into a shell; menu reload is now safe with fallback on failure.

## [1.3.4] - 2026-01-06
### Fixed
- Ensured install/update scripts refuse to run on unsupported OS (including Ubuntu 20.04) before any changes are made.
- Updated repository documentation and instructions to reflect supported OS: Ubuntu 22.04/24.04.

## [1.3.3] - 2026-01-06
### Changed
- Dropped Ubuntu 20.04 support. Supported OS: Ubuntu 22.04/24.04. Installation and maintenance commands now refuse to run on Ubuntu 20.04.

## [1.3.2] - 2026-01-06
### Fixed
- Resolved ShellCheck warnings across scripts (quoting, safe expansions, robust helpers) without altering runtime behavior.
- Made ShellCheck warning-level checks blocking in CI to prevent regressions.

## [1.3.1] - 2026-01-06
### Fixed
- Unified Laravel queue systemd unit naming/paths across site and queue commands (use shared helpers).
- Made `cache clear` use strict php-cli resolution to prevent running artisan with an unexpected PHP version.

## [1.3.0] - 2026-01-05
### Added
- Implemented queue management commands (status/restart) for Laravel sites via systemd units.
- Implemented cache command for Laravel sites (artisan-based), with safe profile checks and clear guidance for non-Laravel profiles.
### Fixed
- Replaced queue/cache stubs with functional implementations and improved operator UX.

## [1.2.1] - 2026-01-05
### Fixed
- Backup import is now strictly non-interactive: blocks PHP-required sites if PHP version is missing in backup metadata.
- Backup inspect/import now report SSL presence from backup metadata (manual setup required).
- Backup import plan notes now distinguish DB required vs optional; profile enabling is deduplicated.

## [1.2.0] - 2026-01-05
### Added
- Backup import/inspect commands: plan/apply config-only bundles without touching DB/secrets/SSL; import skips existing sites, auto-enables needed profiles, and respects alias/target order.
### Changed
- `site add`: alias target can be set non-interactively with `--target-domain`; required markers are rechecked after bootstrap for new/empty dirs; required-DB profiles can be created without DB only via `--skip-db-required yes` (for migrations).

## [1.1.6] - 2026-01-05
### Fixed
- Prevented MySQL root password exposure via process argv by removing mysql `-p<pass>` usage; root credentials are now supplied via safe environment during detection and execution.

## [1.1.5] - 2026-01-04
### Fixed
- Eliminated mysql `-e` usage with credentials in `simai-env.sh` by piping SQL via stdin to avoid password exposure in argv.
- `site remove` DB teardown now handles drop-db/drop-user independently, and `site_db_apply_drop` skips empty names and drops localhost/127.0.0.1 (and legacy `%`) variants safely.
- Shared DB drop helper hardened to avoid partial drops when inputs are missing.

## [1.1.4] - 2026-01-04
### Fixed
- Prevented DB password exposure by switching all MySQL calls to stdin execution and unifying DB lifecycle via db.env for site add/remove.
- `site add`/`remove` now use db.env for create/drop and export creds idempotently to project `.env` when requested.
- Doctor and docs updated to reflect db.env source of truth and safe exports.

## [1.1.3] - 2026-01-03
### Fixed
- DB env helpers moved to shared libs (no cross-command sourcing dependency).
- Clarified sites config directory helper (no longer overloaded as "php ini dir").
- Legacy `db` commands no longer expose passwords via process arguments.

## [1.1.2] - 2026-01-03
### Added
- `site db-export`: safely writes DB credentials from `/etc/simai-env/sites/<domain>/db.env` into project `.env` (idempotent, no password logging).

## [1.1.1] - 2026-01-03
### Fixed
- `site db-create`: uses profile privilege variable `PROFILE_DB_REQUIRED_PRIVILEGES` (profile-aware privileges now work).
- DB operations now check MySQL command results and rollback on failures to avoid partial states.
- DB user passwords are no longer exposed in process arguments (SQL sent via stdin, not mysql -e).

## [1.1.0] - 2026-01-03
### Added
- Per-site database management: `site db status/create/drop/rotate`, with dry-run, safe credential storage, and profile-aware defaults (charset/collation/privileges).

## [1.0.3] - 2026-01-03
### Fixed
- Per-site PHP ini apply: validates and deduplicates overrides read from `/etc/simai-env/sites/<domain>/php.ini` and avoids unnecessary pool rewrites/reloads when no changes are required.

## [1.0.2] - 2026-01-03
### Fixed
- Per-site PHP ini apply: `simai-site-ini-*` block now writes real newlines (not literal '\n'), allowing php-fpm config tests to pass.
- `site php-ini-*` menu: selected domain is properly stored in parsed args to avoid false "Missing required options".

## [1.0.1] - 2026-01-03
### Added
- Per-site PHP ini overrides: stored in `/etc/simai-env/sites/<domain>/php.ini` and applied to pools via managed `simai-site-ini-*` blocks (profile block remains higher priority).
### Changed
- `site set-php` reapplies stored per-site PHP ini overrides when creating a new pool.

## [1.0.0] - 2026-01-03
### Milestone
- Stable profile-driven environment and admin CLI: site lifecycle (`site add/remove/set-php/doctor/fix`), safe removals (`site remove --dry-run`), PHP management (`php install`), and profile activation controls (enable/disable/init, allowlist defaults on fresh install/repair).

## [0.9.9] - 2026-01-03
### Changed
- Core profiles reduced to `static`, `generic`, `alias` (Laravel is no longer enabled/protected by default; enable it explicitly when needed).

## [0.9.8] - 2026-01-03
### Added
- Interactive PHP selection in `site add` / `site set-php` now offers supported versions (8.1–8.4) and can install missing versions on-the-fly in menu mode with user confirmation.
### Documentation
- Updated site/php command docs to reflect interactive install prompts.

## [0.9.7] - 2026-01-03
### Added
- Fresh install/repair now initializes profile activation allowlist with core profiles only when no simai-managed sites exist.
### Fixed
- No behavior change on updates: if allowlist exists or sites exist, activation remains unchanged.

## [0.9.6] - 2026-01-03
### Fixed
- Profile commands: corrected required/optional option registration so interactive menu prompts for needed parameters.
- `site add` menu: default profile selection now always chooses an enabled profile (no fallback to disabled generic).

## [0.9.5] - 2026-01-03
### Added
- Profile activation management: list/enable/disable/init/used-by, with a safe allowlist at `/etc/simai-env/profiles.enabled`.
- `site add` now shows only enabled profiles (legacy mode: all profiles enabled if no allowlist exists).

## [0.9.4] - 2026-01-03
### Fixed
- Fixed a bash syntax error in `admin/lib/profile_apply.sh` that prevented `simai-admin.sh` from running.

## [0.9.3] - 2026-01-03
### Fixed
- `profile validate`: correctly reads and validates `PROFILE_PUBLIC_DIR`.
- `validate_profile_file`: allows `<`/`>` inside quoted values while still blocking redirections and command separators outside quotes.

## [0.9.2] - 2026-01-03
### Fixed
- `profile validate`: hardened safety (no executable constructs), correct nginx template resolution under `templates/`, and alias template exception.
### Documentation
- Aligned profile how-to with template filename contract.

## [0.9.1] - 2026-01-03
### Added
- `profile validate` command to lint and verify profile files (required fields, allowed values, template presence).
### Documentation
- Added a step-by-step guide for creating profiles.

## [0.9.0] - 2026-01-03
### Milestone
- Profile-driven site lifecycle is now stable: `site add/remove/set-php/doctor/fix`, plus safe `site remove --dry-run` and `php install`.

## [0.8.24] - 2026-01-02
### Fixed
- `php install` no longer adds ondrej/php repo or runs apt operations in CLI without `--confirm yes` when installation is needed.
- `php install` skips repo ensuring when no packages are missing (already installed path).
- CHANGELOG restored to reverse chronological order.

## [0.8.23] - 2026-01-02
### Fixed
- `php install` now always runs php-fpm<ver> -t using the real binary path and fails when php-fpm is missing.
- `php install` no longer hides systemctl start failures and supports partial installs by adding missing packages.

## [0.8.22] - 2026-01-02
### Added
- `php install` command to install a PHP version (FPM/CLI + base extensions) with safe confirmation and post-install checks.
### Documentation
- Added `docs/commands/php.md` describing PHP management commands.

## [0.8.21] - 2026-01-02
### Added
- `site remove --dry-run yes` to preview removal actions without making changes (plan-only).
### Changed
- Menu removal flow now defaults to showing a plan first and then asks whether to proceed.

## [0.8.20] - 2026-01-02
### Fixed
- `site fix` no longer hides apt/php-fpm reload failures; long operations show progress and failures abort correctly.
- PHP-FPM pool ini block updates are now atomic and restore on test failure.
### Improved
- Added a consistent `site fix` summary (plan vs apply results).

## [0.8.19] - 2026-01-02
### Added
- `site fix` command (plan-by-default) to install missing PHP extensions and apply profile-required PHP INI overrides via a managed pool block.
### Changed
- Documentation extended with `site fix` and profile fields usage for fixer.

## [0.8.18] - 2026-01-02
### Fixed
- `site set-php` now correctly refreshes cron and updates queue unit for profiles that support them (supports flags loaded after profile load).
- CHANGELOG restored to reverse chronological order.
### Improved
- `site remove` summary reports files as skipped for alias profiles.

## [0.8.17] - 2026-01-02
### Fixed
- `site remove` no longer allows file/DB destructive operations for alias profiles (prevents accidental target deletion).
- `site set-php` refreshes cron (and updates queue unit when present) for profiles that support them.
### Improved
- Removed duplicate progress step counters in CLI output.
- Synced command option lists with actual handlers.

## [0.8.16] - 2026-01-02
### Changed
- `site set-php` is now profile-driven (respects requires_php, allowed versions, and allow_php_switch).
- `site remove` is now profile-driven (skips irrelevant prompts/actions for static/alias; safer removal flow).

## [0.8.15] - 2026-01-02
### Fixed
- `site doctor` now uses a safe fallback slug for derived paths when metadata slug is invalid, reducing noisy false negatives.
- Healthcheck location detection is now exact for nginx/php modes.
### Improved
- Extension install hints now include php reload command.

## [0.8.14] - 2026-01-02
### Fixed
- `site doctor` writable paths are now checked as SIMAI_USER (correct under root).
- Fixed numeric ini comparisons in doctor; added forbidden ini checks.
- Healthcheck validation now enforces local-only allow/deny for php/nginx modes.
### Changed
- Alias `--include-target` performs a partial target inspection without recursion.
- Updated profile spec docs with doctor-related fields.

## [0.8.13] - 2026-01-02
### Added
- New read-only `site doctor` command to diagnose a site against its profile contract (fs/nginx/php/cron/ssl/db) with PASS/WARN/FAIL reporting.
### Changed
- Hardened validations leveraged by doctor: strict project slug/path checks and safer cron/db handling are reused across diagnostics.

## [0.8.12] - 2026-01-02
### Changed
- Hardened site creation/removal with project slug validation, stricter path validation, and DB name/user checks; cron paths are safely escaped.
- Profile-driven healthcheck mode added (php vs nginx); static now uses nginx-served `/healthcheck` and summaries/docs reflect it.
- `.env` files now enforce chmod 640 after generation; installer/admin validation rejects unsafe slugs/paths before applying changes.

## [0.8.11] - 2026-01-02
### Changed
- site add now applies profile contracts (nginx template, markers, bootstrap, PHP/DB/healthcheck/cron) via the registry instead of hardcoded branches.
- Added profile fields for nginx template and required markers across docs/specs and profile definitions.
- simai-env.sh help clarifies the `<project-root>` placeholder.

## [0.8.10] - 2026-01-02
### Changed
- Unified placeholders across docs, GitHub instructions, and simai-env.sh help to use `<domain>/<project-root>/<project-slug>`; webroot explicitly `<project-root>/public`.
- Hardened profile file validation (allows arrays, blocks unsafe expansions/substitutions); profile restrictions documented.
- Documentation now consistently reflects slug-based IDs (pool/cron/unit/socket/log) and correct static healthcheck description.

## [0.8.9] - 2026-01-02
### Added
- Hardened profile registry validation and documentation; added architecture/development docs for templates/metadata and consistent path model.
### Changed
- Menu profile ordering uses the registry (generic, laravel, static, alias first); static site summary shows healthcheck disabled.
## [0.8.8] - 2026-01-02
### Added
- Architecture documentation section (`docs/architecture/*`, `docs/development/*`, `docs/README.md`) capturing profiles, lifecycle, security, logging, and release process.
- Declarative profile registry (`profiles/*.profile.sh`) with loader helpers.
### Changed
- Menu profile selection and CLI validation now use the profile registry (fallback to defaults only if registry is empty).

## [0.8.7] - 2025-12-31
### Changed
- site remove is now profile-aware: static/alias sites no longer prompt for DB/user drops, and CLI rejects DB drop flags for those profiles; summaries show DB actions as skipped for static/alias.

## [0.8.6] - 2025-12-31
### Changed
- db drop no longer assumes user=db_name; requires explicit --user in non-interactive mode, with interactive prompt fallback.
- Added README note about quoting passwords containing `!` to avoid bash history expansion.

## [0.8.5] - 2025-12-31
### Added
- DB commands (create/drop/set-pass) implemented with safe MySQL root detection, validation, and progress steps.

## [0.8.4] - 2025-12-31
### Added
- Installer prints a retro “SIMAI ENV” banner at startup (interactive terminals only, with safe fallback for narrow/non-UTF-8 environments).

## [0.8.3] - 2025-12-30
### Changed
- self bootstrap menu label now reads “Repair Environment …” to clarify it repairs/installs the base stack without touching sites.
### Fixed
- self update no longer drops the user to shell; menu restart is safe and stays open if restart fails.

## [0.8.2] - 2025-12-30
### Fixed
- Site list output is responsive to terminal width, truncates safely, and avoids wrapping on narrow displays.
- Site remove prompts now respect static profile (no DB prompts) and skip PHP/cron/queue removal for static/alias sites with summaries showing none/n/a.

## [0.8.1] - 2025-12-30
### Added/Changed
- Added OS compatibility preflight with clear TTY status output (legacy support at the time: Ubuntu 20.04/22.04/24.04), shared via platform helpers and used before bootstrap/update/install.
### Improved
- Colored OS status goes only to TTY; logs remain clean of ANSI codes.

## [0.8.0] - 2025-12-30
### Added/Changed
- Admin CLI now has a unified spinner/timing `run_long` helper for long-running commands; SSL/certbot operations use it with progress steps.
- Copilot instructions enforce run_long + progress steps for long operations to avoid silent waits.
### Fixed
- Nginx SSL redirect/HSTS insertion now emits valid directives without stray escapes.

## [0.7.30] - 2025-12-30
### Fixed
- Fixed bootstrap/install failure where run_long could not execute commands prefixed with env assignments (e.g., DEBIAN_FRONTEND=noninteractive).

## [0.7.29] - 2025-12-30
### Improved
- Bootstrap and installer long-running steps now show a spinner with elapsed time on interactive terminals while logging to /var/log/simai-env.log, preventing “silent freeze” during apt installs.

## [0.7.28] - 2025-12-30
### Fixed
- Installer defaults now run bootstrap (packages/services) unless explicitly skipped; scripts-only no longer the default.
- Installer can auto-open the admin menu even when invoked via `curl | sudo bash` by using /dev/tty and avoids sudo inside bootstrap calls.

## [0.7.27] - 2025-12-30
### Added/Changed
- Installer now runs a full bootstrap (packages/services) by default and can launch the admin menu; opt out via SIMAI_INSTALL_MODE=scripts or SIMAI_INSTALL_NO_BOOTSTRAP=1.
- README quick start simplified; scripts-only install documented.
### Improved
- Bootstrap call is non-interactive with clear progress; no sites are created during install.

## [0.7.25] - 2025-12-30
### Added/Changed
- Bootstrap mode installs the base stack without creating sites; admin menu runs a preflight and can trigger bootstrap on fresh servers.
- README simplified to two commands (install + menu); advanced installer details moved to docs/advanced-installer.md.
### Improved
- User-facing examples avoid reserved RFC 2606 domains; help text references are generic.

## [0.7.24] - 2025-12-30
### Fixed
- SSL nginx patch now inserts directives in the server block (no more placement inside location blocks causing invalid configs).
- On nginx -t failures during SSL apply, a tail of the nginx error output is shown for easier diagnostics.
### Improved
- SSL nginx apply remains transactional: failed applies save the generated file for debugging, restore the prior config, and avoid nginx reload.

## [0.7.23] - 2025-12-30
### Fixed
- Robust SSL nginx config injection: safer perl patching with no shell expansion issues for certificate/key paths.
- ssl letsencrypt/install stop on nginx apply failures and no longer print success when apply fails.
### Improved
- Transactional nginx apply restores the previous config on failure to keep nginx valid.

## [0.7.22] - 2025-12-29
### Fixed
- ssl letsencrypt now reaches certbot for static sites; helpers return success explicitly to avoid false exits under `set -e`.
- read_site_metadata and ssl_site_context avoid non-zero returns on normal paths.
### Improved
- Added step-based progress output for SSL issue/install/renew flows to make long operations transparent.
- Menu/self-update stability: sandboxed handlers now signal menu reload via a dedicated return code without terminating the menu loop.

## [0.7.21] - 2025-12-29
### Fixed
- Menu no longer exits when handlers call exit; handlers are sandboxed and errors are reported with exit codes.
- require_args and create_nginx_site now return errors instead of exiting, preserving menu flow.
- SSL status/remove honor reserved-domain allow policy without re-blocking.

## [0.7.20] - 2025-12-29
### Fixed
- Site add menu no longer prompts for path style; default directory uses the domain with dots unless overridden via CLI/config.
- Menu now survives handler exits (handlers run in subshell); failures report exit codes instead of terminating the menu.
- SSL status/remove respect the reserved-domain allow policy.

## [0.7.19] - 2025-12-29
### Fixed
- Site add (menu) no longer prompts for path style; default directory uses the domain with dots when --path is not provided, while CLI path-style overrides remain available.

## [0.7.18] - 2025-12-29
### Fixed
- Reserved-domain guard now blocks creation unless ALLOW_RESERVED_DOMAIN=yes but allows cleanup/status operations without misleading prompts.

## [0.7.17] - 2025-12-29
### Added
- Static site profile (nginx-only) with placeholder index and local healthcheck; appears first in profile menu, skips PHP/DB prompts, and aliases inherit static template when targeting static sites.

### Fixed
- SSL apply respects static template selection; set-php refuses static sites.

## [0.7.16] - 2025-12-29
### Changed
- Default site directory naming now uses the domain (`/home/simai/www/<domain>`); slug paths remain available via `--path-style slug` and slug stays the ID for pools/cron/queue/socket names.
- Safeguard reuses existing slug/domain directories (with warnings) to avoid duplicate paths when switching styles.

## [0.7.15] - 2025-12-29
### Added
- Site add supports domain-based default path style via `--path-style domain` or `SIMAI_DEFAULT_PATH_STYLE=domain` in `/etc/simai-env.conf`; slug remains default for IDs/pools/cron.

## [0.7.14] - 2025-12-29
### Fixed/Docs
- Removed misleading example.com/myapp install hints; usage/examples now use placeholders and note installer does not create sites.
- Added reserved-domain guard for example.com/.net/.org with explicit opt-in.

## [0.7.13] - 2025-12-29
### Added
- `backup export` command (config-only bundle) with optional nginx references and menu entry under Backup / Migrate.

### Fixed
- More reliable insertion of `# simai-php` metadata during nginx socket patching.
- `php list` table widened for longer FPM statuses.

## [1.12.47] - 2026-04-24
### Added
- Added `bitrix restore-ready` and `Applications -> Bitrix -> Bitrix restore from backup` to prepare Bitrix restore flows with `restore.php`, DB preseed, and restore-friendly writable directories.

## [1.12.46] - 2026-04-24
### Fixed
- Bitrix DB preseed now normalizes ownership and permissions for `public/bitrix/php_interface`, so `restore.php` can create `dbconn.restore.php` during backup restore flows.

## [1.12.45] - 2026-04-22
### Fixed
- Bitrix nginx template now builds FastCGI params explicitly instead of inheriting `SERVER_NAME $server_name` from system `fastcgi.conf`, so wildcard and subdomain requests reach PHP with the actual host in `$_SERVER['SERVER_NAME']`.

## [0.7.12] - 2025-12-29
### Fixed
- Robust insertion of `# simai-php` metadata when patching nginx sockets during PHP switches.
- `php list` table accommodates longer FPM status values.

## [0.7.11] - 2025-12-29
### Fixed
- `php list` now shows a bordered table with FPM status and pool counts.
- `site set-php` preserves SSL/custom nginx config by patching sockets in-place, recreates pools, and refreshes cron/queue for Laravel.

## [0.7.10] - 2025-12-29
### Fixed
- Ensure cron is installed/started during simai-env installs and improve cron removal UX (project-name or path).
- Added cron command documentation and clearer cron service handling in admin helpers.

### Security
- Admin cron helpers warn when cron is missing/inactive to prevent silent scheduler failures.

## [0.7.9] - 2025-12-29
### Fixed
- Standardized Laravel scheduler to `/etc/cron.d/<project>` and implemented cron add/remove commands.

### Security/Docs
- Healthcheck output/docs now clarify `/healthcheck.php` is localhost-only by default.

## [0.7.8] - 2025-12-29
### Security
- Lock down `/healthcheck.php` to localhost-only access by default in nginx templates.

### Docs
- Clarify when `--confirm yes` is required for `site remove` and `ssl remove`, with examples.

## [0.7.7] - 2025-12-29
### Fixed
- Site removal now only requires confirmation when destructive flags are set, while safe removals proceed without extra prompts.
- SSL removal only asks for confirmation when certificates are being deleted (`delete-cert=yes`), avoiding unnecessary blocks.
- Nginx configs are backed up before regeneration across admin and simai-env with a consistent `.bak.<timestamp>` naming scheme.

### Security
- MySQL user creation no longer drops existing `@%` accounts automatically and continues to create local-only users by default.
- Confirmation gating now targets destructive actions only, reducing unintended stoppages while keeping dangerous operations explicit.
