# site commands

Run with `sudo /root/simai-env/simai-admin.sh site <command> [options]` or via menu.

## add
Create nginx vhost and project root for an existing path.

Options:
- `--domain` (required)
- `--project-name` (optional; derived from domain if missing)
- `--path` (optional; default uses path style under `/home/simai/www/`)
- `--path-style` (`slug`|`domain`) controls default path when `--path` is not set. Default is `domain` (e.g., `/home/simai/www/your-domain.tld`). Use `--path-style slug` to restore legacy slug paths or set `/etc/simai-env.conf` with `SIMAI_DEFAULT_PATH_STYLE=domain|slug`. Menu does not prompt for path style; domain-based default is used unless overridden via CLI/config.
- `--profile` selects site type; profiles are defined declaratively in `profiles/*.profile.sh`. Bundled: `generic`, `laravel`, `static`, `alias`, `wordpress`, `bitrix`, `node`, `redirect`, `proxy` (default `generic`); `self profiles` lists the enabled ones with their arguments.
- `--host-mode standard|wildcard` controls whether the site serves only the main domain or the main domain plus all first-level subdomains. Default is `standard`.
- `--wildcard-domain` (optional) overrides the wildcard hostname stored in metadata for `--host-mode wildcard`. Default is `*.your-domain.tld`.
- `--frame-policy same-origin|any` controls whether browsers may embed the site in an iframe. The safe default is `same-origin`; use `any` only for a dedicated embedded application endpoint.
- `--usage` selects a user-facing activity class: `standard` (default), `high-traffic`, or `rarely-used`. simai-env maps this to the internal performance mode automatically.
- `--target-domain` (alias only) set target non-interactively; required in CLI for alias when not in menu.
- `--php` (optional; choose from installed if omitted; in menu the selector shows only installed versions that are compatible with the chosen profile)
- SSL (optional): `--ssl=ask|yes|no`, `--ssl-email`, `--ssl-redirect=yes|no`, `--ssl-hsts=yes|no`, `--ssl-staging=yes|no`
- DB (optional): `--create-db=yes|no` (alias: `--db=yes|no`), `--db-name`, `--db-user`, `--db-pass` (defaults from project; password generated), `--db-export=yes|no` (export to project `.env`; default yes for required DB profiles, no otherwise), `--skip-db-required=yes|no` (default `no`; allow required-DB profiles to be created without DB — for migration only, emits warning)
- Access (optional): `--access-create=yes|no`, `--access-login`, `--access-password` (create project-scoped SFTP access after site creation; menu prompts when omitted)
- Backups: `--backup yes|no` (default `yes`): a new site gets the daily data backup with the `backup data-schedule` defaults (03:30, keep 7); redirect, proxy and alias sites never do. `site remove` drops the schedule and keeps the backups already taken.
- Reverse proxy (profile `proxy`): `--upstream-port P` (required; a service on 127.0.0.1, never 80 or 443), `--upstream-path /` (the path requests are passed to), `--websockets yes|no` (default `no`; `yes` passes WebSocket upgrades and keeps them open for an hour). Nothing outside the host is reachable. Settings live in `/etc/simai-env/sites/<domain>/proxy.env`; certificates still renew over http-01 in front of the service. Proxy sites get no daily backup (they hold no data). Enable the profile first: `profile enable --id proxy`.
- Bitrix helper files (Bitrix profile only): `--bitrix-files=none|setup|restore`. Default is `none` so new Bitrix sites do not expose public installer/restore scripts until the operator chooses the required flow.

Behavior:
- Generic uses placeholder and profile-driven docroot (`PROFILE_PUBLIC_DIR`, default `public`); Laravel requires `artisan`. Static is nginx-only (no PHP/DB) with `index.html` placeholder under docroot and nginx-served `/healthcheck` (local-only). Alias points the domain to an existing site (reuses its root, no DB/pool creation).
- Creates PHP-FPM pool and nginx vhost for non-static profiles; installs `healthcheck.php` into the profile docroot when the profile healthcheck mode is `php`.
- `--host-mode wildcard` makes nginx serve both the main domain and all first-level subdomains by writing `server_name <domain> *.domain` and storing the host mode in metadata.
- When a wildcard-host site is created, the summary now prints the DNS records the user needs to create:
  - `<domain> -> A -> <server-ip>`
  - `*.domain -> A -> <server-ip>`
- The same summary and `site info` also print the next wildcard HTTPS step for the currently supported DNS provider flow (Cloudflare DNS challenge).
- If `create-db=yes` (or `db=yes`), creates or reuses the managed DB/user for the site and stores creds in `/etc/simai-env/sites/<domain>/db.env` (0640 root:root); for `generic`, exports to `<project>/.env` idempotently; for required DB profiles, `.env` export stays enabled by default and menu no longer asks a separate technical question about it. In menu mode, DB setup now offers a clearer branch between creating a managed DB now and continuing without DB setup. Required-DB profiles can still be created without DB only when `--skip-db-required yes` is supplied in CLI (intended for migration); create DB later via `site db-create`.
- For Bitrix profile, `site add` asks in menu mode whether to prepare public helper files:
  - `none`: create only infrastructure; no `bitrixsetup.php` or `restore.php` is added.
  - `setup`: download current `bitrixsetup.php` from the official Bitrix URL and write DB preseed files when managed DB credentials exist.
  - `restore`: download current `restore.php` from the official Bitrix URLs, prepare restore-writable paths, and write `.settings.php` plus connection initialization from managed DB credentials without creating a premature `dbconn.php`. The archive restores its own `dbconn.php`; this avoids legacy `mbstring.func_overload` checks on PHP 8. After uploading every archive volume, run `bitrix restore-ready` again; the browser URL is shown only after the archive passes integrity validation.
  CLI default is `none`. Use `bitrix installer-ready` or `bitrix restore-ready` later if the choice changes.
  A large archive goes over SFTP into the site directory and is brought in by `bitrix restore-ready --source <path>` (see `docs/commands/bitrix.md`).
- Resources (1.56.0): the plan and the handler compare the server's memory with the profile's need. Below `PROFILE_MIN_RAM_MB` the site is refused (`not_enough_ram`), below `PROFILE_RECOMMENDED_RAM_MB` the plan warns (`ram_below_recommended`). Needs: `bitrix` 1536 / 4096 MB, `laravel`, `wordpress` and `node` 512 / 1024 MB, `generic` 256 / 512 MB, the others none. The JSON plan (`--output json` without `--confirm`) carries `data.resources` `{disk_free_bytes, needed_bytes, ram_mb, ram_min_mb, ram_recommended_mb, ok, refusal, warnings[{code, message}]}` (free disk where sites live; `needed_bytes` is 0 for a new site) and `data.refusal`; a refused plan is `failed` with the same data.
- If `--ssl=yes`, `site add` issues a Let's Encrypt certificate after the site is created. SSL issuance is best-effort: site creation still succeeds if cert issuance fails. In menu mode, when `--ssl` is not supplied explicitly, the site creation flow now asks whether to issue Let's Encrypt and requests an email if needed. In non-menu CLI, `--ssl=ask` behaves as `no`.
- After creation, the summary prints profile-aware `Next steps` so the user can move directly to the expected installer or finalize flow.
- After creation, simai-env automatically stores the selected activity class in `/etc/simai-env/sites/<domain>/perf.env` and applies the mapped site-level performance mode:
  - `standard` -> `balanced`
  - `high-traffic` -> `aggressive`
  - `rarely-used` -> `parked`
- Central SSL defaults can be defined in `/etc/simai-env.conf`:
  - `SIMAI_SSL_AUTO_ISSUE_ON_CREATE=ask|yes|no`
  - `SIMAI_SSL_LE_EMAIL_DEFAULT=<email>`
  - `SIMAI_SSL_REDIRECT_DEFAULT=yes|no`
  - `SIMAI_SSL_HSTS_DEFAULT=yes|no`
  - `SIMAI_SSL_STAGING_DEFAULT=yes|no`
  Example:
  ```bash
  SIMAI_SSL_AUTO_ISSUE_ON_CREATE=ask
  SIMAI_SSL_LE_EMAIL_DEFAULT=ops@example.com
  SIMAI_SSL_REDIRECT_DEFAULT=yes
  SIMAI_SSL_HSTS_DEFAULT=no
  SIMAI_SSL_STAGING_DEFAULT=no
  ```
 - For static profile, `--php` and DB flags are ignored (with warnings); no PHP-FPM pool or cron is created.
- Project ID (slug) is still used for pools/cron/queue/sockets/logs even if the path style uses the domain.
- `site info` and `site list` show the site host mode and wildcard hostname when enabled.
- `site info` for wildcard-host sites also shows:
  - the DNS records to create
  - the wildcard HTTPS command to run after DNS is ready
- If the target domain already exists as a configured site, `site add` now refuses to continue instead of silently reattaching or downgrading the site profile.
- Menu-based `site add` now expects a new empty project directory. Reusing a non-empty path requires an explicit CLI `--path` flow and is refused in the regular menu wizard.
- The menu wizard collects DB, access, SSL, runtime, and target choices before the first filesystem/service change, then shows a final creation plan with a default-safe `no` confirmation. The final prompt names the domain and explains that `yes` creates the site while `no` exits without creating files or configuration.
- Cancelling a `site add` wizard step returns `CANCELLED` (exit `89`) and writes the exact step and domain to `/var/log/simai-admin.log`; cancellations before final confirmation do not apply site changes.
- If an apply-stage failure occurs after confirmation, site creation rolls back only resources created by that invocation; pre-existing pools, paths, databases, users and access entries are not treated as owned cleanup targets.
- Required markers: if the directory is newly created or empty, missing markers do not block immediately; bootstrap files are applied first, then markers are rechecked. On non-empty directories without markers, the command now errors instead of falling back to `generic`.
- `/healthcheck.php` is localhost-only by default for php-mode profiles; test with `curl -i -H "Host: <domain>" http://127.0.0.1/healthcheck.php`. Static uses nginx-mode healthcheck at `/healthcheck` (local-only).
- Web root is profile-driven (`PROFILE_PUBLIC_DIR`, empty/"." means project root).

Examples:
- Create without TLS: `simai-admin.sh site add --domain example.com --profile generic --php 8.3`
- Create and issue TLS immediately: `simai-admin.sh site add --domain example.com --profile generic --php 8.3 --ssl yes --ssl-email ops@example.com`
- Create one site for domain plus subdomains: `simai-admin.sh site add --domain obr.site --profile generic --host-mode wildcard`
- Create a dedicated iframe application endpoint: `simai-admin.sh site add --domain app.example.com --profile laravel --frame-policy any`
- Create Bitrix infrastructure only: `simai-admin.sh site add --domain example.com --profile bitrix --php 8.3 --create-db yes`
- Create Bitrix and prepare fresh installer helper: `simai-admin.sh site add --domain example.com --profile bitrix --php 8.3 --create-db yes --bitrix-files setup`
- Create Bitrix and prepare restore helper: `simai-admin.sh site add --domain example.com --profile bitrix --php 8.3 --create-db yes --bitrix-files restore`

## adopt
Attach an existing application directory as a site without scaffolding.
Requirements come from `composer.json` and `.simai/app.json`
(`docs/architecture/app-manifest.md`).

```bash
sudo /root/simai-env/simai-admin.sh site adopt --domain app.example.com --path /home/simai/www/app.example.com
sudo /root/simai-env/simai-admin.sh site adopt --domain app.example.com --path /home/simai/www/app.example.com --confirm yes
```

Apply installs the required PHP version, extensions and packages (and
PostgreSQL when declared), creates `.env` from `.env.example` only when it is
missing, sets manifest `env` defaults only where unset, runs
`composer install --no-dev` as the site user, generates `APP_KEY` once, runs
migrations when requested (`--migrate yes` or `"migrate": true`) and writes
the declared workers and scheduler. Options: `--profile`, `--php`, `--owner`,
`--db-engine`, `--create-db`, `--migrate`, `--build yes|no|auto`,
`--pgdg yes`. Running adopt again on the same domain reconciles.

## deploy
Deploy a release with an atomic switch.

```bash
sudo /root/simai-env/simai-admin.sh site deploy --domain D --git https://github.com/org/app.git --ref v1.4.0 --confirm yes
sudo /root/simai-env/simai-admin.sh site deploy --domain D --archive /root/app-1.4.0.tar.gz --sha256 <sum> --confirm yes
sudo /root/simai-env/simai-admin.sh site deploy --domain D --from /root/build/app --confirm yes
sudo /root/simai-env/simai-admin.sh site deploy-rollback --domain D --confirm yes
sudo /root/simai-env/simai-admin.sh site deploy-status --domain D
```

Layout: shared `.env` and `storage/` stay in the site root; code lives in
`releases/<id>`; `current` points at the live release and nginx serves
`current/<public>`. The first deploy keeps the adopted code as
`releases/<id>-initial`. Each deploy fetches as the site user, runs
`composer install --no-dev`, migrates before the switch, switches `current`,
reloads PHP-FPM and runs `artisan queue:restart`. A failed build never touches
the live release. `--keep` (default 5) limits stored releases. Rollback
switches code only; database migrations are not reverted.

Without `--confirm yes`, `deploy` and `deploy-rollback` print their detailed
plan and change nothing.

### Static sites from CI artifacts

```bash
sudo /root/simai-env/simai-admin.sh site deploy --domain D --archive site.tgz --sha256 <sum> --confirm yes
sudo /root/simai-env/simai-admin.sh site deploy-key-add --domain D --pubkey-file ci.pub --confirm yes
sudo /root/simai-env/simai-admin.sh site redirect-add --domain D --from / --to /ru/ --code 302 --confirm yes
```

The artifact is the document root; `<root>/public` points at `current`.
Static sites behave like GitHub Pages (`/dir/`, `name.html`, `404.html`,
`200.html` for single-page apps). Deploy keys, the gate and the workflow
step: `docs/operations/ci-deploy.md`.

A deploy key can also run listed artisan commands and set `.env` names with
one prefix (1.66.0):

```bash
sudo /root/simai-env/simai-admin.sh site deploy-key-allow --key-id ID --artisan app:sync --env-prefix MYAPP_ --confirm yes
```

### Extra names (www, other domains) (1.53.0)

```bash
sudo /root/simai-env/simai-admin.sh site names --domain D
sudo /root/simai-env/simai-admin.sh site name-add --domain D --name www.D --confirm yes
sudo /root/simai-env/simai-admin.sh site name-add --domain D --name shop.example.com --mode serve --confirm yes
sudo /root/simai-env/simai-admin.sh site name-remove --domain D --name www.D --confirm yes
```

- `--mode redirect` (default): the name answers 301 to the main domain,
  keeping the path; the usual choice for `www`. It lives in
  `/etc/nginx/conf.d/simai-site-names-D.conf`, which also serves the site's
  ACME location.
- `--mode serve`: the name shows the site; it joins the site's own
  `server_name` and stays there when nginx is written again (PHP switch,
  certificate).
- The name must point to this server (`--check-dns no` skips the check), must
  not belong to another site or to the panel, and a site has at most 20.
- A site with a Let's Encrypt certificate gets one certificate for all its
  names (`certbot --expand`, renewed with them). Names added before the
  first certificate go into it when `ssl letsencrypt` runs (1.65.5); if one
  of them fails, the main domain is issued alone. If the certificate cannot be
  extended, the new name is taken back and nothing is left of it. Removing a
  name reissues the certificate without it; if that fails the old one stays.
- The list is kept in `/etc/simai-env/sites/D/names.json`. `site names
  --output json` answers `simai-site-names/1`: `{domain, names [{name, kind:
  primary|extra|wildcard, mode: serve|redirect, dns {points_here, addresses},
  https}], certificate {names, issuer, auto_renew, not_after} | null, max,
  suggest}`.

### Serving only some paths

```bash
sudo /root/simai-env/simai-admin.sh site paths-allow --domain runner.example.com --allow /runner.html,/assets/,/distr/ --confirm yes
sudo /root/simai-env/simai-admin.sh site paths-allow --domain runner.example.com --clear yes --confirm yes
```

Exact files and prefixes ending in `/`; every other path answers 404 (ACME
challenges always pass). The list survives certificate changes and other
re-renders.

### Node.js services (profile `node`)

```bash
sudo /root/simai-env/simai-admin.sh profile enable --id node --confirm yes
sudo /root/simai-env/simai-admin.sh site add --domain D --profile node --confirm yes   # optional --app-port 3189
sudo /root/simai-env/simai-admin.sh site deploy --domain D --git https://github.com/org/service.git --ref v1.0.0 --confirm yes
sudo /root/simai-env/simai-admin.sh site service-restart --domain D --confirm yes
journalctl -u simai-app-<project> -n 100
```

The site gets a local port and an nginx proxy; the release describes the
service in `.simai/app.json` (`node.start`, dependencies, Python
requirements, shared paths, health check). Deploy builds as the site user,
runs `simai-app-<project>.service` from `current` (restarted on failure and
on boot) and returns to the previous release when the health check fails.
Details: `docs/architecture/app-manifest.md`.

### From static to node (`set-profile`)

A static site that grows an API keeps its releases and its address:

```bash
sudo /root/simai-env/simai-admin.sh site set-profile --domain D --profile node              # plan only
sudo /root/simai-env/simai-admin.sh site set-profile --domain D --profile node --confirm yes  # optional --app-port 3189
sudo /root/simai-env/simai-admin.sh site deploy --domain D --git URL --ref TAG --confirm yes  # first node release
```

The switch allocates a port (`service.env`, with `STATIC_RELEASES=yes`),
renders the vhost from `nginx-node.conf` with the same certificate, HTTPS
redirect, HSTS, path redirects and path rules, and after one nginx reload
turns `public/` from the symlink to `current` into the directory node sites
keep for ACME challenges. `current`, `releases/` and their files do not
change, and no service runs yet: until a release brings `node.start`, nginx
serves `current` the way the static profile does (`/dir/` → `dir/index.html`,
`/page` → `page.html`, `404.html`, static caching and font CORS). Any failure
(busy port, `nginx -t`, reload) puts back the previous vhost, routes, port
record and symlink.

Requirements: profile `static` with `public/` and the release layout (deploy
the site once with `site deploy`), the `node` profile enabled.

`site deploy-rollback --release <static release>` serves an earlier static
release again and stops the service. While `current` is such a release,
`site set-profile --profile static` switches back: `public/` becomes the
symlink again (only empty directories are removed; a file there stops the
switch), the port, routes and the service unit are removed, releases and
`shared/` stay.

## describe
JSON for people and AI agents: layout, database engine (no secrets), user,
release, workers, logs, validated manifest and ready-to-run commands.

```bash
sudo /root/simai-env/simai-admin.sh site describe --domain D
```

## isolate
Move an existing site from the shared `simai` account to its own Unix user
`site-<slug>`: project files, PHP-FPM pool, cron file, queue unit and SFTP
ACLs. New sites are created isolated automatically.

```bash
sudo /root/simai-env/simai-admin.sh site isolate --domain example.com
sudo /root/simai-env/simai-admin.sh site isolate --domain example.com --confirm yes
```

Without `--confirm yes` only the plan is printed. The command reloads
PHP-FPM, nginx and cron; any failure restores the previous owner, pool, cron
and unit. Alias sites follow their target site. After migrating, run
`site doctor` and open the site. Code that writes outside the project
directory (for example to another site's folder) stops working by design.

Symlinked modules keep working as long as their targets are readable by
others (for example `/home/simai/git/<repo>` with mode `755`). Deploy scripts
that used to write into the project as `simai` must now run as the site user
(`sudo -u site-<slug> ...`) or as root followed by
`chown -R site-<slug>:site-<slug> <project>`.

## transfer
Hand a site to another owner (see `owner create`). A site of an owner runs
as the owner's account, so the transfer moves: the project files (become
`<owner>:<owner>`, closed to others), the PHP-FPM pool, the scheduler cron
file and the site's own cron jobs, queue and app workers, and the SSH/SFTP
view: `/home/<owner>/sites/<domain>` appears and the previous owner's link
goes; the previous owner can no longer read the files. Afterwards the site
looks exactly like one created with `site add --owner <owner>`, and
`site describe` / `self describe` show the new owner.

```bash
sudo /root/simai-env/simai-admin.sh site transfer --domain example.com --owner acme
sudo /root/simai-env/simai-admin.sh site transfer --domain example.com --owner acme --confirm yes
```

Without `--confirm yes` only the plan is printed: from whom to whom and
every item that moves. With it, `backup data` (database and files) is taken
first, then the move runs with `site isolate --owner` (any failure restores
the previous owner, pool, cron and units). The site keeps serving: PHP-FPM
reloads gracefully and the workers restart. The database, its user and
password stay the same; the credentials in the site's `.env` move with the
files. Site SFTP accounts (`access`) keep their access. The site may come
from another owner, its own `site-<slug>` user (which is then removed) or
the shared `simai` account.

Refused: an unknown or blocked owner, the owner the site already belongs
to, alias sites (transfer their target) and the panel's own site.

## frame-policy

Change the embedding policy of an existing managed site. The setting is stored
in nginx metadata and survives SSL regeneration.

- Block cross-origin embedding (default): `simai-admin.sh site frame-policy --domain app.example.com --mode same-origin --confirm yes`
- Allow embedding from any origin: `simai-admin.sh site frame-policy --domain app.example.com --mode any --confirm yes`

`any` removes the legacy `X-Frame-Options: SAMEORIGIN` response header and adds
`Content-Security-Policy: frame-ancestors *`. It should be enabled only on a
dedicated application domain whose own authentication and authorization remain
enabled.

## preview-link
`site preview-link --domain D [--minutes 10-1440] --confirm yes` (1.65.0)
opens the site before its domain points here: `http://<server IP>:<port>/`
on a port of `SIMAI_PREVIEW_PORTS` (default `7700-7799`; set
`SIMAI_PREVIEW_IP` when the address found is not the public one). The link
handed out is `http://<IP>:<port>/.simai-preview/<key>`: it sets a cookie
and sends the visitor to `/`; without it every request is 403. Requests go
to the site's own server block with its Host, over HTTPS when the site has
a certificate; redirects to the domain come back to the link. Calling it
again while open keeps the link and moves the deadline (`renewed`). It
closes at the deadline (a timer; the status refresh after a reboot), with
`preview-link-close`, and with `site remove`. When ufw is active the port is
open only while the link is. Refusals: `site_missing`, `alias`,
`suspended`, `no_address`, `no_nginx`, `no_port`. `--output json` answers
`simai-preview-link/1 {domain, url, address, expires_at, mode: ip_port,
renewed}`; in a panel job the link is in the result once (`preview_url`).
`preview-link-status` and `site describe` (`preview_link`) show
`{url, expires_at, mode}` without the key, or null. The key is in no log:
`/var/log/nginx/simai-preview.access.log` writes the key path as
`/.simai-preview/***` and leaves out the cookie and Referer (1.65.1).

## remove
Remove site resources (profile-driven; no fixes on target data unless confirmed).

Options:
- `--domain`
- `--project-name`
- `--path`
- `--remove-files` (`yes|no`)
- `--drop-db` (`yes|no`, default DB name from project)
- `--drop-db-user` (`yes|no`, default user from project)
- `--db-name`, `--db-user`
- `--dry-run` (`yes|no`, default `no`; when `yes`, plan-only and no confirm needed)
- `--last-backup` (`yes|no`, default `yes`; console only, the panel cannot skip it)

Behavior:
- Last backup (1.64.0): with `--remove-files yes` or `--drop-db yes` the site's
  files and/or database are backed up first into
  `/var/backups/simai/<domain>/<timestamp>/` with `reason=site-remove` and
  `keep_until` (7 days) in `manifest.txt`. It is not pruned by `--keep`, is
  listed by `backup data-list` after the site is gone, and goes after its 7
  days. If it fails, nothing is removed and the error starts with
  `backup_failed`. To restore: add the site again, then `backup data-restore
  --backup <timestamp> --files-live yes` (1.65.0: the files go live into the
  new, empty site).
- Dry-run mode (`--dry-run yes` or menu “Plan only”) prints what *would* be removed and exits without changes (no confirm needed).
- Apply mode removes nginx vhost/symlink (with nginx -t before reload; restores if test fails).
- PHP/cron/queue removal only when the profile requires PHP (alias/static skip automatically; cron removal is profile-gated).
- DB prompts only when `PROFILE_REQUIRES_DB != no`; static/alias skip DB prompts entirely. DB drop flags are errors for such profiles even in dry-run.
- File removal and DB/user drops happen only when explicitly confirmed (defaults to “no” in CLI; menu asks). Uses safe fallback slug for derived paths when metadata is invalid.
- A full successful DB and user drop removes `db.env`; site removal always removes managed `perf.env` and `runtime.env`, then removes the metadata directory when it becomes empty. Partial DB/file/metadata failures return a non-zero status and preserve unresolved metadata for inspection.
- Alias profile: refuses file/DB removal flags and ignores path overrides (manage on the target site instead).

### Destructive operations and `--confirm`
In non-menu mode, `--confirm yes` is required only when any destructive flags are set:
- `--remove-files yes`
- `--drop-db yes`
- `--drop-db-user yes`

Examples:
- Dry-run (plan): `simai-admin.sh site remove --domain <domain> --dry-run yes`
- Dry-run with flags (still plan-only): `simai-admin.sh site remove --domain <domain> --remove-files yes --drop-db yes --dry-run yes`
- Apply destructive removal (confirm required in CLI): `simai-admin.sh site remove --domain <domain> --remove-files yes --confirm yes`

Safety guards:
- Managed file removal is allowed only for real project directories under the configured web root (`/home/simai/www` by default).
- Symlink project roots, resolved paths outside the managed web root, and filesystem-boundary crossings are refused.
- Alias sites do not remove target files; remove or repair the target site explicitly.

## list
List domains from nginx sites-available with profile, PHP version, root/alias target, and brief SSL status (off/LE:YYYY-MM-DD/custom).

## info
Show the main site card for one domain.

Options:
- `--domain` (required outside menu)

Output includes:
- domain, profile, project, slug
- host mode and hostnames
- root/docroot
- nginx enabled state
- nginx conf path
- expected nginx log paths
- healthcheck endpoint
- PHP and socket/pool details
- SSL summary plus redirect/HSTS hints
- scheduler file state
- worker unit state
- activity class and plain-language optimization recommendation

This is the command used by `Sites -> Site info`.

## set-php
Switch site to a different PHP version (profile-driven).

Options:
- `--domain` (required; aliases are not allowed)
- `--php` (target version; menu lets you pick installed versions allowed by the profile and can offer installation of apt-available versions when missing; CLI still requires it installed)
- `--keep-old-pool` (`yes|no`, default `no`; if `no`, removes old PHP-FPM pool)

Behavior:
- Loads the profile from nginx metadata; refuses when `PROFILE_REQUIRES_PHP=no`, `PROFILE_IS_ALIAS=yes`, or `PROFILE_ALLOW_PHP_SWITCH=no`.
- Enforces profile PHP constraints when set: explicit `PROFILE_ALLOWED_PHP_VERSIONS` or dynamic `PROFILE_ALLOWED_PHP_MIN_VERSION` / `PROFILE_ALLOWED_PHP_MAX_VERSION`. The plan (without `--confirm yes`) already refuses a version the profile does not allow, and versions older than 7.4.
- An outdated version (7.4, 8.0; see `docs/commands/php.md`) is allowed where the profile allows it; the plan and the run carry the note "PHP 7.4 is outdated and no longer gets security fixes".
- Recreates PHP-FPM pool for the target version, patches nginx upstream sockets in-place, validates with `nginx -t`, then reloads nginx/php-fpm. Socket/pool naming uses a safe fallback slug when metadata is invalid.
- Laravel/queue profiles keep their cron/unit wiring; `--keep-old-pool=yes` preserves the previous pool, otherwise it is removed.

## perf-status
Show per-site runtime governance and PHP-FPM pool footprint.

Options:
- `--domain` (required outside menu)

Output includes:
- activity class and its mapped governance baseline
- human-readable optimization posture (`automatic`, `manual`, `paused`)
- a plain-language recommendation based on current runtime state and server pressure
- profile and PHP version
- current pool mode / children / request limits
- current request timeout
- memory limit and a best-effort memory risk estimate
- opcache / redis extension presence
- cron / queue footprint summary

## perf-tune
Apply per-site PHP-FPM governance mode.

Options:
- `--domain` (required outside menu)
- `--mode` (`parked|safe|balanced|aggressive`, default `balanced`)
- `--confirm` (`yes|no`, default `no`; required outside menu)

Behavior:
- Stores managed site-level performance settings in `/etc/simai-env/sites/<domain>/perf.env`.
- Applies a managed `simai-site-perf-*` block to the current PHP-FPM pool.
- Keeps existing `site php-ini` and profile-managed INI blocks intact.
- Validates php-fpm config before reload and restores the previous pool on failure.
- `safe`, `balanced` and `aggressive` keep one PHP worker running
  (`pm = dynamic`, about 30 MB per site), unless `/etc/simai-env.conf` sets
  `SIMAI_PERF_FPM_PM`. `parked` stops all workers when idle
  (`pm = ondemand`) to save memory; a request that arrives while the last
  worker is being stopped can then hang until nginx answers 504.

## usage-status
Show the simple user-facing activity class for a site.

Options:
- `--domain` (required outside menu)

Output includes:
- activity class (`standard`, `high-traffic`, `rarely-used`)
- human-readable optimization posture
- mapped internal performance mode
- a plain-language recommendation
- current runtime state

## usage-set
Set the simple user-facing activity class for a site.

Options:
- `--domain` (required outside menu)
- `--class` (`standard|high-traffic|rarely-used`)
- `--confirm` (`yes|no`, default `no`; required outside menu)

Behavior:
- Stores `usage_class` in `/etc/simai-env/sites/<domain>/perf.env`.
- Automatically maps the class to the internal mode:
  - `standard` -> `balanced`
  - `high-traffic` -> `aggressive`
  - `rarely-used` -> `parked`
- Applies the mapped pool governance immediately for PHP sites.
- Non-PHP profiles still store the usage class so future tooling can respect the same user intent.

## auto-optimize-status
Show whether a site participates in automatic optimization.

Options:
- `--domain` (required outside menu)

Output includes:
- effective automatic optimization state
- current site-level override (`inherit`, `yes`, `no`)
- usage class and mapped performance mode
- runtime state

## auto-optimize-enable / auto-optimize-disable / auto-optimize-reset
Control the per-site automatic optimization override.

Options:
- `--domain` (required outside menu)
- `--confirm` (`yes|no`, default `no`; required outside menu)

Behavior:
- Stores `auto_optimize` in `/etc/simai-env/sites/<domain>/perf.env`.
- `enable` forces the site to participate in automatic optimization when the global scheduler job is enabled.
- `disable` excludes the site from scheduler-driven `auto` rebalance actions.
- `reset` removes the explicit decision and returns the site to the global default (`inherit`).
- Manual commands like `site perf-tune` still work even when automatic optimization is disabled for the site.

## runtime-status
Show whether a site runtime is active or suspended.

Options:
- `--domain` (required outside menu)

Output includes:
- runtime state (`active` / `suspended`)
- PHP pool state
- cron file state
- queue unit state

## suspend
Pause a site without deleting anything (1.57.0). `runtime-suspend` is the
older name of the same command.

Options:
- `--domain` (required outside menu)
- `--confirm` (`yes|no`; without `yes` only a plan is printed)

```bash
sudo /root/simai-env/simai-admin.sh site suspend --domain example.com --confirm yes
```

Behavior:
- nginx answers every request with `503` and a small HTML page ("site
  temporarily unavailable", Russian and English), `Retry-After: 3600`,
  `Cache-Control: no-store` and `X-Robots-Tag: noindex`. Requests to
  `/.well-known/acme-challenge/` are still served, so certificates renew.
- The page lives in `/etc/nginx/simai-suspend/<project>.conf`, included at
  server level by every site template (configs rendered before 1.57.0 get
  the include on the first pause). Commands that write the site's nginx
  again (`set-php`, `ssl`, `name-add`, `nginx-custom`, `apache`) keep it.
- Stops the scheduler file `/etc/cron.d/<slug>`, the site's cron jobs
  (`/etc/cron.d/simai-jobs-<slug>`), every queue worker
  (`laravel-queue-<project>*.service`) and app service
  (`simai-app-<project>.service`) that was enabled or running, and the
  site's own PHP-FPM pool (not a pool an alias shares with its target).
  Files, databases and backups are untouched; scheduled backups go on.
- What was stopped is recorded in `/etc/simai-env/sites/<domain>/runtime.env`
  (`SITE_RUNTIME_STATE=suspended`, `SITE_RUNTIME_UNITS`, ...). Everything is
  kept in files and in systemd's enabled state, so a pause survives a
  reboot and `self migrate`.
- While paused: `set-php` and `cron job-*` keep the new pool, cron file,
  jobs and workers stopped (they start on resume); `site deploy` is refused
  (resume first).
- Refused (also in the plan): a site that is already paused, the panel's
  own site.
- `site status`, `site describe` and `self describe` answer
  `suspended: true` (`describe` also `suspended_at`); server alerts do not
  report a paused site as down.

## resume
Resume a paused site (1.57.0). `runtime-resume` is the older name.

Options:
- `--domain` (required outside menu)
- `--confirm` (`yes|no`; without `yes` only a plan is printed)

Behavior:
- Starts exactly what `suspend` stopped: the PHP-FPM pool, the scheduler
  file and cron jobs, and the workers that were enabled or running (a
  worker that was disabled stays disabled); then removes the 503 page.
- Refused (also in the plan) when the site is not paused.
- A site paused by `runtime-suspend` before 1.57.0 (503 block inside the
  config) resumes the same way; `self migrate` moves such a block to the
  include so re-rendering commands keep it.

## fix
Plan or apply profile-required PHP fixes (PHP extensions and PHP INI overrides). Defaults to plan-only (no changes).

Options:
- `--domain` (required outside menu)
- `--apply` (`none|php-ext|php-ini|all`, default `none`)
- `--include-recommended` (`yes|no`, default `no`)
- `--confirm` (`yes|no`, default `no`; required in non-menu mode when `--apply != none`)

Behavior:
- Validates domain/path/profile; refuses alias/static (`PROFILE_IS_ALIAS=yes` or `PROFILE_REQUIRES_PHP=no`) or sites without PHP metadata.
- Plans missing PHP extensions (required; recommended when `--include-recommended=yes`) and INI entries (required; recommended when flag is on).
- Apply modes:
  - `php-ext`: install missing extensions via mapped apt packages, then reload php-fpm (config test skipped if binary absent); fails when required extensions remain missing.
- `php-ini`: write managed pool block (`; simai-profile-ini-begin/end`) with required (and optional recommended) INI overrides, php-fpm config test, reload on success; restores backup if test fails.
- `all`: both of the above.
- Non-menu apply requires `--confirm yes`; menu prompts for apply mode and whether to include recommended items.

Examples:
- Plan only: `simai-admin.sh site fix --domain example.com`
- Apply missing required extensions: `simai-admin.sh site fix --domain example.com --apply php-ext --confirm yes`
- Apply extensions + INI including recommended: `simai-admin.sh site fix --domain example.com --apply all --include-recommended yes --confirm yes`

## doctor
Diagnose a site against its profile contract (read-only; no fixes applied).

Options:
- `--domain` (required outside menu)
- `--strict` (`yes|no`, default `no`) – exit non-zero on FAIL when `yes`
- `--include-target` (`yes|no`, default `yes`) – for alias, run a partial (non-recursive) target inspection with prefixed results

Checks (non-destructive):
- Filesystem: root/docroot, markers, bootstrap files, writable paths, `.env`
  permissions, world-writable files/directories
- nginx: config/symlink presence, healthcheck policy vs profile, `nginx -t`
- PHP: version installed, php-fpm service/pool/socket, required/recommended extensions, INI expectations
- Cron: `/etc/cron.d/<project-slug>` when profile enables cron
- SSL: cert files present when metadata says ssl=on
- DB: mysql service presence when profile requires DB, public listener exposure
  on `3306/33060`, `.env` presence for required DB profiles
- Alias profiles: when `--include-target=yes`, performs a prefixed partial check of the target site (root/docroot/markers/healthcheck/nginx/php service/pool/socket) without recursion

Output: PASS/WARN/FAIL per check with hints; no secrets are shown.
Profile rules carry a fix id; see docs/commands/site-doctor.md.

## check-state / check-fix
One profile rule of a site (1.55.0):
`site check-state --domain <d> --id <key>` shows its state (`ok|needed|n/a`),
what the fix does and why a fix would be refused (`unknown_check`,
`check_ok`); `site check-fix --domain <d> --id <key> --confirm yes` runs the
fix and checks the rule again (without `--confirm` a plan, which is refused
the same way). The fixes are the toolkit's own steps (`bitrix finalize`,
`self migrate`), one at a time.

## cache-clear
One site's caches, and nothing of another site (1.57.0):

```bash
sudo /root/simai-env/simai-admin.sh site cache-clear --domain example.com              # plan
sudo /root/simai-env/simai-admin.sh site cache-clear --domain example.com --confirm yes
```

| Item | What is cleared |
| --- | --- |
| `opcache` | The site's scripts in the OPcache, invalidated by a small script run inside the site's own PHP-FPM pool (one FastCGI request to its socket, as the pool user). OPcache memory is shared by every pool of a PHP version, so there is no `opcache_reset()` and no PHP-FPM reload. |
| `nginx_cache` | The `fastcgi_cache` / `proxy_cache` zone the site's own nginx config (or its `site nginx-custom` file) uses: the contents of its `*_cache_path` directory. Skipped when the site uses no cache zone (`none`), when another site uses the same zone (`zone_shared`) or when the path is outside `/var/cache`, `/var/lib/nginx`, `/var/tmp`, `/tmp`, `/run`, `/dev/shm` (`path_not_allowed`). |
| `framework` | laravel: `php artisan optimize:clear` in the current release; wordpress: `wp cache flush` and `wp transient delete --all` (needs WP-CLI and an installed WordPress); bitrix: the contents of `bitrix/cache`, `bitrix/managed_cache`, `bitrix/stack_cache`. Always as the site user. Other profiles: `none`. |

The result is a table, or `simai-site-cache/1` with `--output json`:
`domain`, `profile`, `applied`, `items` `[{name, state, target, detail,
reason}]` (`state` `planned` in a plan, `cleared|skipped|failed` after).
A failed item makes the command fail; skipped items do not. Alias, redirect
and proxy sites are refused (`profile_unsupported`): they have no caches of
their own.

## db-browser / db-browser-close / db-browser-status

A temporary database browser for one site (1.58.0): Adminer, signed in to
the site's own database, on the site's own HTTPS address.

```bash
sudo /root/simai-env/simai-admin.sh site db-browser --domain example.com                 # plan
sudo /root/simai-env/simai-admin.sh site db-browser --domain example.com --minutes 60 --confirm yes
sudo /root/simai-env/simai-admin.sh site db-browser-status --domain example.com --output json
sudo /root/simai-env/simai-admin.sh site db-browser-close --domain example.com --confirm yes
```

- The address is `https://<domain>/.simai-db/<token>/` with a new random
  token on every opening; the previous address stops working. It opens
  only over HTTPS, so the site needs a certificate first.
- Adminer (version and SHA-256 pinned, downloaded once from its GitHub
  release into `/usr/local/share/simai-env/adminer/`; `SIMAI_ADMINER_FILE`
  points to a local copy on offline servers) runs in the site's own PHP-FPM
  pool as the site's user. A wrapper fixes the driver, server, user and
  database from `db.env`: other servers, users, databases or drivers in the
  address are ignored, and the password is never shown or put in the
  session.
- `--minutes` 5 to 480, default 60. At the deadline a timer runs
  `db-browser-close`; after a reboot the five-minute status refresh does it;
  and the wrapper itself answers 410 past the deadline.
- The location is not logged (`access_log off`) and answers with
  `Referrer-Policy: no-referrer`, `Cache-Control: no-store`, `X-Robots-Tag:
  noindex`. Any other path under `/.simai-db/` is 404.
- Refused: a site without its own database, without PHP, sharing another
  site's pool (an alias), without HTTPS, paused, or whose PHP lacks the
  database driver. `site remove` closes it.
- Files: `/etc/nginx/simai-tools/<project>.conf` (included by every PHP site
  template; older configs get the include on first use),
  `/etc/simai-env/db-browser/<project>.php` (root, group of the site user,
  0640), `/etc/simai-env/db-browser/<project>.env` (root, 0600).

`db-browser-status --output json`: `simai-db-browser/1` with `domain`,
`open`, `expires_at` (never the address). Panel gateway:
`site:db-browser {domain, minutes?}` (action; the address is in the job
result `browser_url`, handed out once by `job:status`, never in the job
log), `site:db-browser-close {domain}`, `site:db-browser-status {domain}`.

## restore-ready

Restore a plain PHP site (`generic` profile) from a copy (1.57.1). Bitrix
and WordPress sites have their own restore: `bitrix restore-ready`,
`wp restore-ready`.

```bash
simai-admin.sh site restore-ready --domain shop.example.com --files public/copy.tar.gz --dump dump.sql.gz
simai-admin.sh site restore-ready --domain shop.example.com --files public/copy.tar.gz --dump dump.sql.gz --confirm yes
```

- `--files`: a `.tar.gz`, `.tgz`, `.tar` or `.zip` archive inside the site
  directory (uploaded with `file upload` or over SFTP), relative to the site
  directory or absolute inside it; links and `..` are refused.
- `--dump` (optional): a `.sql`, `.sql.gz` or `.sql.zip` (exactly one `.sql`
  inside) file in the site directory,
  imported into the site's MySQL database with the site's own credentials.
  The site needs a database (`site db-create`).
- Everything runs as the site user. A single folder wrapping the archive is
  stripped. An archive that carries the web root folder itself (for example
  `public/index.php` and no `index.php` at its top) goes to the site root,
  any other archive to the web root.
- A site that already has files or database tables is refused unless
  `--overwrite yes`; then `backup data` runs first and the database is
  emptied before the import.
- Afterwards the archive and the dump go to the site's trash
  (`file trash-list`), out of the web root.
- The site's own configuration must use the database credentials of
  `/etc/simai-env/sites/<domain>/db.env`; the command does not edit it.

Without `--confirm yes` it prints the plan. Panel gateway:
`site:restore-ready {domain, files, dump?, overwrite?}`.
The plan names its refusal for the panel (`file_missing`,
`files_present`, `database_not_empty`, `no_database` and others; see
`docs/architecture/panel-gate.md`, 1.63.4) and what the check found: the
target folders, the database and its tables, existing files and whether a
backup is taken. `site status` shows route `restore` once an archive is
uploaded into the site.

## status
Where a site stands on its creation route (1.56.0), one answer for every
profile, so the panel draws one step tracker:

```bash
sudo /root/simai-env/simai-admin.sh site status --domain example.com --output json
```

`simai-site-status/1`: `domain`, `profile`, `suspended` (1.57.0, `site
suspend`), `route`
(`new|restore|repo|installed|none`), `step` (a step id of the route in `self
profiles`, or `done`), `next` (the gateway command of that step, `open_url`
or null), `restore_url` / `installer_url` (for an `open_url` step),
`pending` (what the next step changes) and `detail` (profile facts, no
secrets).

| Profile | Steps |
| --- | --- |
| bitrix | as `bitrix status`: `prepare`, `upload`, `validate`, `run_restore`, `run_setup`, `finalize`, `done`; route `setup` is answered as `new` |
| laravel | `deploy` (no application yet, next `site:deploy`), `configure` (no `APP_KEY` in the shared `.env`; `laravel finalize` generates it), `finalize` (the scheduler the application wants is missing, next `cron:add`), `done`; route `repo` with releases |
| others | `prepare` (the placeholder page is still there; next `site:deploy` for static and node, `file:upload` otherwise) or `done`; redirect and proxy sites are always `done` |

A profile adds its own answer with a function
`site_status_profile_<profile>` that fills the `SS_*` variables (see
`admin/commands/site_flow.sh`); WordPress gets one with its own steps.

## nginx-custom
Set a site's own nginx directives, included at server level of the site's
virtual host from `/etc/nginx/simai-custom/<project>.conf` (both the HTTP
and the HTTPS server). Use it for what the profile does not cover: extra
`location` blocks, headers, `client_max_body_size`, rewrites.

Options:
- `--domain <domain>` (required)
- `--content-file <file>` (required): the directives, text up to 64 KB; an
  empty file removes them
- `--window <seconds>` (30-600, default 120)
- `--confirm yes`

Behavior:
- the virtual host and the directives file are saved first; a site rendered
  before 1.41.0 gets the include on first use
- `nginx -t` must accept the directives, otherwise nothing changes and the
  nginx error is shown
- nginx reloads; if the site answered before and no longer does, the change
  is undone at once
- otherwise it is a timed change: it is undone after `--window` seconds
  unless `simai-admin.sh change confirm --id <id> --confirm yes` keeps it, so
  a mistake that locks you out repairs itself
- removing the site removes its directives

## nginx-custom-show
Show a site's own directives. `--output json` answers `simai-nginx-custom/1`:
`domain, file, present, included, content, sha256, pending_change
{change_id, expires_at}`.

## apache
Serve a PHP site (profiles `generic`, `laravel`, `wordpress`, `bitrix`)
through Apache, for applications that rely on `.htaccess`, or put it back on
nginx only.

Options:
- `--domain <domain>` (required)
- `--enable yes|no` (required)
- `--confirm yes`; without it only the plan is shown

Behavior:
- the first time, Apache is installed listening on `127.0.0.1:8088` only;
  nginx keeps ports 80 and 443
- nginx stays in front: HTTPS, access rules, own directives, ACME and the
  health check; every other request goes to Apache, including static files,
  so `.htaccess` rules apply to them
- Apache reads `.htaccess` (`AllowOverride All`) and runs PHP through the
  site's own PHP-FPM pool, so the PHP version, the pool user and PHP
  settings do not change; `site set-php` updates both servers
- the client address and scheme come from nginx (`mod_remoteip`,
  `HTTPS=on` only when nginx served HTTPS); a client cannot fake them
- Apache's vhost is `/etc/apache2/sites-available/simai-<project>.conf`,
  its error log `/var/log/apache2/<project>.error.log`; unknown names get
  403 from Apache
- if Apache rejects the configuration, or the site answered before and no
  longer does, everything is put back
- `--enable no` removes the site's Apache vhost (Apache stays installed);
  removing the site does the same
- `site describe` shows `web_server: apache|nginx`

## Per-site PHP ini overrides
- Overrides are stored at `/etc/simai-env/sites/<domain>/php.ini` and applied as a managed pool block `simai-site-ini-*` (profile-managed `simai-profile-ini-*` stays last and has higher priority).
- Commands:
  - `simai-admin.sh site php-ini-set --domain example.com --name memory_limit --value 512M --apply yes --confirm yes`
  - `simai-admin.sh site php-ini-unset --domain example.com --name memory_limit --apply yes --confirm yes`
  - `simai-admin.sh site php-ini-list --domain example.com`
  - `simai-admin.sh site php-ini-apply --domain example.com --confirm yes`

## Profile selection
- The admin menu lists profiles from the registry `profiles/*.profile.sh`; default ordering: `generic`, `laravel`, `static`, `alias`.
- CLI `--profile` must match a registered profile; registry is declarative only (no executable logic).
- **doctor**: `simai-admin.sh site doctor --domain <domain> [--strict yes|no] [--include-target yes|no]`  
  Read-only contract diagnostic: checks profile validity, filesystem/docroot,
  world-writable files, nginx healthcheck policy, PHP/cron/SSL/DB expectations,
  and MySQL network exposure. No fixes applied. Use `--strict yes` to exit
  non-zero on FAIL.
- **drift**: `simai-admin.sh site drift --domain <domain> [--fix yes]`  
  Checks metadata/cron drift; `--fix yes` can migrate marked legacy cron blocks to `/etc/cron.d/<slug>` (safe markers only). Does not auto-fix metadata/DB/files/SSL.
- **config-normalize**: `simai-admin.sh site config-normalize --domain <domain> --confirm yes`  
  Removes duplicate directives from the site PHP-FPM pool (the last value
  wins, site overrides are kept). For Bitrix sites it also aligns the request
  budget to 300 seconds in nginx, PHP-FPM and PHP. Every file is backed up
  first and restored if validation or reload fails.
