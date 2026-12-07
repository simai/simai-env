#!/usr/bin/env bash

# Idempotent host migrations: brings servers installed by earlier releases in
# line with the current layout. Safe to run repeatedly; self update runs it.

self_migrate_observer_storage() {
  local legacy="${SIMAI_HOME}/runtime-observer" base dir slug target
  [[ -d "$legacy" && ! -L "$legacy" ]] || return 0
  base=$(observer_base)
  install -d -m 0700 -o root -g root "$base" || return 1
  for dir in "$legacy"/*/; do
    dir="${dir%/}"
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    slug=$(basename "$dir")
    target="${base}/${slug}"
    if [[ -e "$target" ]]; then
      warn "Observer storage ${target} already exists; leaving ${dir} for manual review"
      continue
    fi
    mv "$dir" "$target" || return 1
    chown -R root:root "$target"
    chmod -R go-rwx "$target"
    # The old location was reachable by site users: drop anything git could
    # execute (config drivers, hooks, attribute files) and start clean.
    if [[ -d "${target}/repo/.git" ]]; then
      rm -rf -- "${target}/repo/.git/hooks" "${target}/repo/.git/info/attributes"
      printf '[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n' \
        >"${target}/repo/.git/config"
    fi
    # Session state is re-validated by observer_read_session on next use.
    info "Observer storage moved: ${dir} -> ${target}"
    SELF_MIGRATE_CHANGES+=("observer ${slug} -> ${target}")
  done
  rmdir "$legacy" 2>/dev/null || true
  return 0
}

self_migrate_catchall() {
  local conf="/etc/nginx/sites-available/000-catchall.conf"
  command -v nginx >/dev/null 2>&1 || return 0
  grep -qs 'simai-catchall-v2' "$conf" && return 0
  local backup=""
  [[ -f "$conf" ]] && { backup=$(mktemp); cp -p "$conf" "$backup"; }
  ensure_nginx_catchall
  if nginx -t >>"$LOG_FILE" 2>&1; then
    os_svc_reload nginx || true
    grep -qs 'simai-catchall-v2' "$conf" && SELF_MIGRATE_CHANGES+=("catch-all answers 443")
  elif [[ -n "$backup" ]]; then
    cp -p "$backup" "$conf"
    warn "nginx -t failed with the new catch-all; previous catch-all restored"
  fi
  [[ -n "$backup" ]] && rm -f -- "$backup"
  return 0
}

self_migrate_home_owner() {
  local parent owner
  parent=$(dirname "$SIMAI_HOME")
  owner=$(stat -c '%U' "$parent" 2>/dev/null) || return 0
  [[ "$parent" == /home && "$owner" == "$SIMAI_BASE_USER" ]] || return 0
  if chown root:root "$parent" && chmod 0755 "$parent"; then
    SELF_MIGRATE_CHANGES+=("/home owner restored to root")
  else
    warn "Could not restore root ownership of ${parent}"
  fi
}

# Site users can read anything world-readable under the shared home. Report
# directories other than the web root and shared code checkouts.
self_migrate_report_open_home_dirs() {
  local dir name mode
  for dir in "$SIMAI_HOME"/*/; do
    dir="${dir%/}"
    [[ -d "$dir" && ! -L "$dir" ]] || continue
    name=$(basename "$dir")
    case "$name" in www|git|releases) continue ;; esac
    mode=$(stat -c '%a' "$dir")
    if (( (8#$mode & 8#005) != 0 )); then
      warn "${dir} (mode ${mode}) is readable by site users; if sites do not need it: chmod o-rwx ${dir}"
    fi
  done
  return 0
}

# Bitrix pools created by earlier releases kept the profile baseline inside
# the site ini block, so `site php-ini set` silently dropped short_open_tag.
self_migrate_bitrix_runtime() {
  local cfg domain project slug pool ver cron backup
  for cfg in /etc/nginx/sites-available/*.conf; do
    [[ -f "$cfg" ]] || continue
    grep -q '^# simai-profile: bitrix$' "$cfg" || continue
    domain=$(basename "$cfg" .conf)
    project=$(sed -n 's/^# simai-php-socket-project: *//p' "$cfg" | head -n1)
    [[ -n "$project" ]] || project=$(sed -n 's/^# simai-project: *//p' "$cfg" | head -n1)
    slug=$(sed -n 's/^# simai-slug: *//p' "$cfg" | head -n1)
    validate_project_slug "$project" 2>/dev/null || continue
    for pool in /etc/php/*/fpm/pool.d/"${project}".conf; do
      [[ -f "$pool" ]] || continue
      ver=$(awk -F/ '{print $4}' <<<"$pool")
      site_ensure_bitrix_cli_ini "$ver"
      grep -q '; simai-profile-ini-begin' "$pool" && continue
      backup=$(mktemp) && cp -p "$pool" "$backup"
      bitrix_profile_ini_block >>"$pool"
      if command -v "php-fpm${ver}" >/dev/null 2>&1 && ! "php-fpm${ver}" -t >>"$LOG_FILE" 2>&1; then
        cp -p "$backup" "$pool"
        warn "Could not add the Bitrix profile block to ${pool}; left unchanged"
      else
        os_svc_reload "php${ver}-fpm" >/dev/null 2>&1 || true
        SELF_MIGRATE_CHANGES+=("${domain}: Bitrix PHP baseline moved to the profile block (php ${ver})")
      fi
      rm -f -- "$backup"
    done
    cron="/etc/cron.d/${slug:-$project}"
    if [[ -f "$cron" ]] && grep -q 'cron_events\.php' "$cron" && ! grep -q 'short_open_tag=1.*cron_events\.php' "$cron"; then
      sed -i -E 's#(/php[0-9.]*) (public/bitrix/modules/main/tools/cron_events\.php)#\1 -d short_open_tag=1 \2#' "$cron"
      SELF_MIGRATE_CHANGES+=("${domain}: cron runs Bitrix agents with short_open_tag")
    fi
  done
  return 0
}

# Agents that connect over SSH start in /root; point them at the guide.
# An existing /root/AGENTS.md written by the operator is left alone.
self_migrate_agent_guide() {
  local guide="${SIMAI_ENV_ROOT}/AGENTS.md" link="/root/AGENTS.md"
  [[ -f "$guide" && -d /root ]] || return 0
  if [[ -L "$link" && "$(readlink "$link")" == "$guide" ]]; then
    return 0
  fi
  [[ -e "$link" || -L "$link" ]] && return 0
  if ln -s "$guide" "$link"; then
    SELF_MIGRATE_CHANGES+=("/root/AGENTS.md -> ${guide}")
  else
    warn "Could not link ${link}"
  fi
}

self_migrate_confirmed_schedules() {
  local file changed
  for file in /etc/cron.d/simai-scheduler /etc/cron.d/simai-runtime-observer-* /etc/cron.d/simai-backup-*; do
    [[ -f "$file" ]] || continue
    changed=$(python3 "${SIMAI_ENV_ROOT}/lib/cron_confirm.py" "$file") || return 1
    [[ -z "$changed" ]] || SELF_MIGRATE_CHANGES+=("${changed}: explicit confirmation; original cron retained in private recovery storage")
  done
  return 0
}

# Hosts with Let's Encrypt certificates from earlier releases: renewals by
# certbot.timer did not reload nginx.
self_migrate_certbot_hook() {
  [[ -d /etc/letsencrypt/live ]] || return 0
  SITE_CERTBOT_HOOK_CREATED=0 SITE_CERTBOT_RECORD_CREATED=0
  ensure_certbot_reload_hook || { warn "Could not install the certbot nginx reload hook"; return 0; }
  if [[ "$SITE_CERTBOT_HOOK_CREATED" == 1 ]]; then
    SELF_MIGRATE_CHANGES+=("certbot reloads nginx after every renewal")
  fi
  if [[ "$SITE_CERTBOT_RECORD_CREATED" == 1 ]]; then
    SELF_MIGRATE_CHANGES+=("certificate renewals are recorded for site describe")
  fi
  # Earlier cron renewed all certificates at once without a per-certificate result.
  if [[ -f /etc/cron.d/simai-certbot ]] && ! grep -qs 'ssl renew-due' /etc/cron.d/simai-certbot; then
    ensure_certbot_cron && SELF_MIGRATE_CHANGES+=("certificate renewal cron records each result")
  fi
  return 0
}

# Sites rendered by earlier releases: HTTPS without HTTP/2 and no
# X-Content-Type-Options.
self_migrate_nginx_hardening() {
  command -v nginx >/dev/null 2>&1 || return 0
  local cfg changed reload=0
  for cfg in /etc/nginx/sites-available/*.conf; do
    [[ -f "$cfg" && ! -L "$cfg" ]] || continue
    grep -q '^# simai-profile:' "$cfg" || continue
    changed=$(site_nginx_hardening_upgrade "$cfg") || continue
    [[ -n "$changed" ]] || continue
    SELF_MIGRATE_CHANGES+=("$(basename "$cfg" .conf): ${changed}")
    reload=1
  done
  (( reload == 0 )) || os_svc_reload nginx || true
  return 0
}

# Static sites rendered by 1.17.0-1.17.2 answered text without a charset.
self_migrate_static_charset() {
  local cfg domain backup
  for cfg in /etc/nginx/sites-available/*.conf; do
    [[ -f "$cfg" ]] || continue
    grep -q '^# simai-nginx-template: static$' "$cfg" || continue
    grep -q '^[[:space:]]*default_type text/plain;' "$cfg" || continue
    grep -q '^[[:space:]]*charset utf-8;' "$cfg" && continue
    domain=$(basename "$cfg" .conf)
    backup="${cfg}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "$cfg" "$backup" || continue
    sed -i '/^[[:space:]]*default_type text\/plain;/a\    charset utf-8;\n    charset_types text/html text/plain text/xml text/css application/javascript application/json image/svg+xml;' "$cfg"
    if nginx -t >>"$LOG_FILE" 2>&1; then
      SELF_MIGRATE_CHANGES+=("${domain}: text served with charset utf-8")
      SELF_MIGRATE_RELOAD_NGINX=1
    else
      cp -p "$backup" "$cfg"
      warn "Could not add charset to ${cfg}; previous configuration restored"
    fi
  done
  return 0
}

# Static sites rendered before 1.24.0 refused fonts to other origins, so icon
# fonts did not load in sandboxed example frames.
self_migrate_static_font_cors() {
  local cfg domain backup
  for cfg in /etc/nginx/sites-available/*.conf; do
    [[ -f "$cfg" ]] || continue
    grep -q '^# simai-nginx-template: static$' "$cfg" || continue
    grep -q '^    location / {$' "$cfg" || continue
    grep -q 'woff2?|ttf|otf|eot' "$cfg" && continue
    domain=$(basename "$cfg" .conf)
    backup="${cfg}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "$cfg" "$backup" || continue
    FONT_BLOCK="$(sed -n '/# Fonts load in CORS mode/,/^    }$/p' "$NGINX_TEMPLATE_STATIC")" awk '
      $0 == "    location / {" && !done { print ENVIRON["FONT_BLOCK"]; print ""; done = 1 }
      { print }' "$backup" >"$cfg"
    if grep -q 'woff2?|ttf|otf|eot' "$cfg" && nginx -t >>"$LOG_FILE" 2>&1; then
      SELF_MIGRATE_CHANGES+=("${domain}: fonts allowed to any origin")
      SELF_MIGRATE_RELOAD_NGINX=1
    else
      cp -p "$backup" "$cfg"
      warn "Could not add the font location to ${cfg}; previous configuration restored"
    fi
  done
  return 0
}

# Static sites rendered before 1.63.2 refused the SIMAI Framework icon names
# list to sandboxed example frames.
self_migrate_static_icon_names_cors() {
  local cfg domain backup
  for cfg in /etc/nginx/sites-available/*.conf; do
    [[ -f "$cfg" ]] || continue
    grep -q '^# simai-nginx-template: static$' "$cfg" || continue
    grep -q '^    location / {$' "$cfg" || continue
    grep -q 'contracts/icon-names' "$cfg" && continue
    domain=$(basename "$cfg" .conf)
    backup="${cfg}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "$cfg" "$backup" || continue
    ICON_BLOCK="$(sed -n '/# The SIMAI Framework icon names list/,/^    }$/p' "$NGINX_TEMPLATE_STATIC")" awk '
      $0 == "    location / {" && !done { print ENVIRON["ICON_BLOCK"]; print ""; done = 1 }
      { print }' "$backup" >"$cfg"
    if grep -q 'contracts/icon-names' "$cfg" && nginx -t >>"$LOG_FILE" 2>&1; then
      SELF_MIGRATE_CHANGES+=("${domain}: icon names list allowed to any origin")
      SELF_MIGRATE_RELOAD_NGINX=1
    else
      cp -p "$backup" "$cfg"
      warn "Could not add the icon names location to ${cfg}; previous configuration restored"
    fi
  done
  return 0
}

# Node sites with a static root rendered by 1.18.0-1.18.1: routes without
# charset; render them again from the current release.
self_migrate_app_routes_charset() {
  local routes domain root project port current
  for routes in /etc/nginx/simai-app/*/routes.conf; do
    [[ -f "$routes" ]] || continue
    grep -q '^[[:space:]]*root ' "$routes" || continue
    grep -q '^[[:space:]]*charset utf-8;' "$routes" && continue
    domain=$(basename "$(dirname "$routes")")
    read_site_metadata "$domain" >/dev/null 2>&1 || continue
    root="${SITE_META[root]}"; project="${SITE_META[project]}"
    port=$(app_port_get "$domain")
    current=$(readlink "${root}/current" 2>/dev/null) || continue
    if app_routes_apply "$domain" "$project" "$port" "$root" "${root}/${current}" "$(basename "$current")"; then
      SELF_MIGRATE_CHANGES+=("${domain}: routes render charset utf-8")
    else
      warn "Could not render the routes of ${domain} again"
    fi
  done
  return 0
}

# Bitrix sites rendered before 1.53.1 refused every ".default" folder as a
# hidden file, so admin styles and scripts (tables, filters) did not load.
self_migrate_bitrix_dot_default() {
  local cfg rc
  for cfg in /etc/nginx/sites-available/*.conf; do
    [[ -f "$cfg" ]] || continue
    rc=0; bitrix_nginx_dot_default_fix "$cfg" || rc=$?
    case $rc in
      0) SELF_MIGRATE_CHANGES+=("$(basename "$cfg" .conf): Bitrix .default folders served (admin styles and scripts)")
         SELF_MIGRATE_RELOAD_NGINX=1 ;;
      1) warn "Could not allow .default folders in ${cfg}; previous configuration restored" ;;
    esac
  done
  return 0
}

# Hosts set up by earlier releases: an FPM reload killed busy workers (nginx
# answered 502), and Bitrix hosts ran with the default OPcache memory.
self_migrate_php_fpm_host() {
  local ver
  while IFS= read -r ver; do
    [[ -n "$ver" ]] || continue
    if [[ "$(php_fpm_process_control_timeout_ensure "$ver")" == changed ]]; then
      SELF_MIGRATE_CHANGES+=("php${ver}-fpm: busy requests finish on reload (process_control_timeout ${PHP_FPM_PROCESS_CONTROL_TIMEOUT})")
    fi
  done < <(php_fpm_host_versions)
  while IFS= read -r ver; do
    [[ -n "$ver" ]] || continue
    if [[ "$(php_fpm_opcache_baseline_ensure "$ver")" == changed ]]; then
      SELF_MIGRATE_CHANGES+=("php ${ver}: OPcache baseline for Bitrix sites ($(php_fpm_opcache_baseline_path "$ver"))")
    fi
  done < <(php_fpm_bitrix_versions)
  return 0
}

# Temporary links opened by 1.65.0 logged the link key in the request line:
# log them masked from now on and mask the keys already in the log.
self_migrate_preview_log() {
  [[ -f "$SIMAI_PREVIEW_INCLUDE" ]] || return 0
  [[ "$(cat "$SIMAI_PREVIEW_INCLUDE")" == "$(preview_include_text)" ]] && return 0
  local backup conf
  backup="${SIMAI_PREVIEW_INCLUDE}.bak.$(date +%Y%m%d%H%M%S)"
  cp -p "$SIMAI_PREVIEW_INCLUDE" "$backup" || return 0
  preview_include_ensure || return 0
  for conf in "$SIMAI_PREVIEW_NGINX_DIR"/*.conf; do
    [[ -f "$conf" ]] || continue
    sed -i 's#^\(    access_log /var/log/nginx/simai-preview.access.log\);$#\1 simai_preview;#' "$conf"
  done
  if nginx -t >>"$LOG_FILE" 2>&1; then
    SELF_MIGRATE_CHANGES+=("temporary links: the link key is no longer written to the access log")
    SELF_MIGRATE_RELOAD_NGINX=1
  else
    cp -p "$backup" "$SIMAI_PREVIEW_INCLUDE"
    for conf in "$SIMAI_PREVIEW_NGINX_DIR"/*.conf; do
      [[ -f "$conf" ]] && sed -i 's#^\(    access_log /var/log/nginx/simai-preview.access.log\) simai_preview;$#\1;#' "$conf"
    done
    warn "Could not switch the temporary link log format; previous configuration restored"
  fi
  preview_log_scrub
  return 0
}

self_migrate_mime_types() {
  command -v nginx >/dev/null 2>&1 || return 0
  [[ -d /etc/nginx/conf.d ]] || return 0
  local conf=/etc/nginx/conf.d/simai-mime.conf had=0
  grep -qs 'simai-mime-v1' "$conf" && had=1
  ensure_nginx_mime_types
  grep -qs 'simai-mime-v1' "$conf" || return 0
  (( had )) && return 0
  if nginx -t >>"$LOG_FILE" 2>&1; then
    SELF_MIGRATE_RELOAD_NGINX=1
    SELF_MIGRATE_CHANGES+=("nginx serves .mjs as JavaScript")
  else
    rm -f "$conf"
    warn "nginx -t failed with the .mjs type; left as it was"
  fi
  return 0
}

self_migrate_gzip() {
  command -v nginx >/dev/null 2>&1 || return 0
  [[ -d /etc/nginx/conf.d ]] || return 0
  local conf=/etc/nginx/conf.d/simai-gzip.conf
  grep -qs 'simai-gzip-v1' "$conf" && return 0
  ensure_nginx_gzip
  grep -qs 'simai-gzip-v1' "$conf" || return 0
  if nginx -t >>"$LOG_FILE" 2>&1; then
    SELF_MIGRATE_RELOAD_NGINX=1
    SELF_MIGRATE_CHANGES+=("nginx compresses css, js, json and svg")
  else
    rm -f "$conf"
    warn "nginx -t failed with the gzip types; left as it was"
  fi
  return 0
}

# Pools rendered before 1.70.7 log no slow requests. Add the default to pools
# simai-env rendered (socket php<ver>-fpm-<project>.sock) that set none.
self_migrate_fpm_slowlog() {
  local pool ver project changed="" v
  for pool in /etc/php/*/fpm/pool.d/*.conf; do
    [[ -f "$pool" ]] || continue
    ver=$(cut -d/ -f4 <<<"$pool"); project=$(basename "$pool" .conf)
    grep -qF "listen = /run/php/php${ver}-fpm-${project}.sock" "$pool" || continue
    grep -q '^request_slowlog_timeout' "$pool" && continue
    [[ -z "$(tail -c1 "$pool")" ]] || printf '\n' >>"$pool"
    printf 'request_slowlog_timeout = 5s\nslowlog = /var/log/php%s-fpm-%s.slow.log\n' "$ver" "$project" >>"$pool"
    [[ " $changed " == *" $ver "* ]] || changed+=" $ver"
  done
  for v in $changed; do
    if "php-fpm${v}" -t >>"$LOG_FILE" 2>&1; then
      os_svc_reload_or_restart "php${v}-fpm" >/dev/null 2>&1 || warn "php${v}-fpm reload failed after adding slow-request logs"
      SELF_MIGRATE_CHANGES+=("PHP ${v} sites log requests slower than 5 s")
    else
      warn "php-fpm${v} -t failed after adding slow-request logs"
    fi
  done
  return 0
}

self_migrate_handler() {
  parse_kv_args "$@"
  declare -ga SELF_MIGRATE_CHANGES=()
  ui_header "SIMAI ENV · Host migrations"
  self_migrate_home_owner || warn "Could not repair /home ownership"
  ensure_simai_logrotate
  self_migrate_observer_storage || warn "Observer storage migration failed"
  self_migrate_catchall
  self_migrate_bitrix_runtime
  self_migrate_agent_guide
  if self_status_cron_ensure; then
    SELF_MIGRATE_CHANGES+=("site answers and disk refreshed every five minutes")
    SIMAI_ADMIN_MENU=0 bash "${SIMAI_ENV_ROOT}/simai-admin.sh" self status-refresh --confirm yes >/dev/null 2>&1 || true
  fi
  self_migrate_certbot_hook
  SELF_MIGRATE_RELOAD_NGINX=0
  self_migrate_static_charset
  self_migrate_static_font_cors
  self_migrate_static_icon_names_cors
  self_migrate_app_routes_charset
  self_migrate_bitrix_dot_default
  self_migrate_preview_log
  self_migrate_mime_types
  self_migrate_gzip
  self_migrate_fpm_slowlog
  if [[ "$SELF_MIGRATE_RELOAD_NGINX" == 1 ]]; then
    os_svc_reload nginx >/dev/null 2>&1 || warn "nginx reload failed after the static site migrations"
  fi
  self_migrate_nginx_hardening
  self_migrate_php_fpm_host
  self_migrate_suspended_sites
  self_migrate_confirmed_schedules || return 1
  if [[ ${#SELF_MIGRATE_CHANGES[@]} -eq 0 ]]; then
    info "Host is up to date; nothing to migrate"
  else
    local change
    for change in "${SELF_MIGRATE_CHANGES[@]}"; do info "Migrated: ${change}"; done
  fi
  local legacy=0 f
  for f in /etc/php/*/fpm/pool.d/*.conf; do
    [[ -f "$f" ]] && grep -q "^user = ${SIMAI_BASE_USER}\$" "$f" && legacy=$((legacy + 1))
  done
  if (( legacy > 0 )); then
    warn "${legacy} PHP pool(s) still run as the shared ${SIMAI_BASE_USER} user; migrate them with: simai-admin.sh site isolate --domain <domain>"
  fi
  self_migrate_report_open_home_dirs
  return 0
}

# confirm:none: toolkits up to 1.14.x run `self migrate` after `self update`
# without --confirm; requiring it would leave managed cron unconfirmed and
# silently stop scheduled backups, observer snapshots and further updates.
register_cmd "self" "migrate" "Apply idempotent host migrations after an update" "self_migrate_handler" "" "" "tier:advanced confirm:none"
