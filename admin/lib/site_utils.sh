#!/usr/bin/env bash
set -euo pipefail

SIMAI_USER=${SIMAI_USER:-simai}
# SIMAI_USER is switched to the site's own user while a site command runs;
# SIMAI_BASE_USER always names the shared account that owns SIMAI_HOME.
SIMAI_BASE_USER=${SIMAI_BASE_USER:-$SIMAI_USER}
SIMAI_HOME=${SIMAI_HOME:-/home/${SIMAI_BASE_USER}}
WWW_ROOT=${WWW_ROOT:-/home/${SIMAI_BASE_USER}/www}
SIMAI_WEB_GROUP=${SIMAI_WEB_GROUP:-www-data}
NGINX_TEMPLATE=${NGINX_TEMPLATE:-${SCRIPT_DIR}/templates/nginx-laravel.conf}
NGINX_TEMPLATE_GENERIC=${NGINX_TEMPLATE_GENERIC:-${SCRIPT_DIR}/templates/nginx-generic.conf}
NGINX_TEMPLATE_STATIC=${NGINX_TEMPLATE_STATIC:-${SCRIPT_DIR}/templates/nginx-static.conf}
HEALTHCHECK_TEMPLATE=${HEALTHCHECK_TEMPLATE:-${SCRIPT_DIR}/templates/healthcheck.php}
MYSQL_ROOT_PWD="${MYSQL_ROOT_PWD:-}"
source "${SIMAI_ENV_ROOT}/lib/site_metadata.sh"

project_slug_from_domain() {
  local domain="$1"
  local slug
  slug=$(echo "$domain" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]/-/g' -e 's/-\\+/-/g' -e 's/^-//' -e 's/-$//')
  [[ -z "$slug" ]] && slug="site"
  echo "$slug"
}

regex_escape_literal() {
  local text="$1"
  printf '%s' "$text" | sed 's/[][^$.*/\\|+?(){}]/\\&/g'
}

site_php_ini_dir() {
  site_sites_config_dir
}

site_php_ini_file() {
  local domain="$1"
  echo "$(site_php_ini_dir)/${domain}/php.ini"
}

site_sites_config_dir() {
  echo "/etc/simai-env/sites"
}

site_runtime_file() {
  local domain="$1"
  echo "$(site_sites_config_dir)/${domain}/runtime.env"
}

site_runtime_read_var() {
  local domain="$1" key="$2"
  local file
  file=$(site_runtime_file "$domain")
  [[ -f "$file" ]] || return 1
  awk -F= -v target="$key" '
    $1 == target {
      val=substr($0, index($0, "=")+1)
      sub(/^[[:space:]]+/, "", val)
      sub(/[[:space:]]+$/, "", val)
      print val
      found=1
      exit
    }
    END { if (!found) exit 1 }
  ' "$file"
}

site_runtime_state() {
  local domain="$1"
  local state
  state=$(site_runtime_read_var "$domain" "SITE_RUNTIME_STATE" 2>/dev/null || true)
  [[ -z "$state" ]] && state="active"
  echo "$state"
}

write_site_runtime_state() {
  local domain="$1"
  shift
  local file dir tmp
  file=$(site_runtime_file "$domain")
  dir=$(dirname "$file")
  mkdir -p "$dir"
  tmp=$(mktemp)
  local entry
  for entry in "$@"; do
    [[ -z "$entry" ]] && continue
    printf "%s=%s\n" "${entry%%|*}" "${entry#*|}" >>"$tmp"
  done
  if [[ -s "$tmp" ]]; then
    mv "$tmp" "$file"
    chmod 0644 "$file"
    chown root:root "$file" 2>/dev/null || true
  else
    rm -f "$tmp"
    rm -f "$file"
  fi
}

site_runtime_pool_disabled_path() {
  local php_version="$1" socket_project="$2"
  echo "/etc/php/${php_version}/fpm/pool.d/${socket_project}.conf.disabled-by-simai"
}

site_runtime_cron_disabled_path() {
  local slug="$1"
  echo "/etc/cron.d/${slug}.disabled-by-simai"
}

validate_ini_key() {
  local name="$1"
  if [[ "$name" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; then
    return 0
  fi
  error "Invalid INI key '${name}'"
  return 1
}

validate_ini_value() {
  local value="$1"
  if [[ -z "$value" ]]; then
    error "INI value must not be empty"
    return 1
  fi
  if [[ "$value" =~ [^[:print:]] ]]; then
    error "INI value contains control characters"
    return 1
  fi
  return 0
}

site_host_mode_normalize() {
  local mode="${1:-standard}"
  mode=$(echo "$mode" | tr '[:upper:]' '[:lower:]')
  case "$mode" in
    standard|wildcard) echo "$mode" ;;
    *) return 1 ;;
  esac
}

site_frame_policy_normalize() {
  local mode="${1:-same-origin}"
  if [[ "$mode" == origins:* || "$mode" == ORIGINS:* ]]; then
    # origins:https://a.example,https://*.b.example -> only these may frame the site.
    local list="${mode#*:}" origin out=""
    list="${list//[[:space:]]/,}"
    local IFS=','
    for origin in $list; do
      [[ -z "$origin" ]] && continue
      origin="${origin,,}"
      if [[ ! "$origin" =~ ^https?://(\*\.)?[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?$ ]]; then
        error "Invalid frame ancestor origin: ${origin} (use https://host or https://*.host)"
        return 1
      fi
      out+="${out:+,}${origin}"
    done
    [[ -n "$out" ]] || { error "origins: needs at least one origin"; return 1; }
    echo "origins:${out}"
    return 0
  fi
  mode=$(echo "$mode" | tr '[:upper:]' '[:lower:]' | tr '_' '-')
  case "$mode" in
    same-origin|sameorigin) echo "same-origin" ;;
    any) echo "any" ;;
    *)
      error "Unsupported frame policy: ${1}. Use: same-origin, any, origins:https://a.example,https://*.b.example"
      return 1
      ;;
  esac
}

site_frame_policy_render_file() {
  local source="$1" destination="$2" mode="$3"
  mode=$(site_frame_policy_normalize "$mode") || return 1
  if grep -Eq '^[[:space:]]*add_header[[:space:]]+Content-Security-Policy' "$source" \
    && ! grep -Fq '# simai-frame-policy-start' "$source"; then
    error "Custom Content-Security-Policy exists; refusing to overwrite it"
    return 1
  fi
  awk -v mode="$mode" '
    BEGIN { managed=0; inserted=0 }
    /^[[:space:]]*# simai-frame-policy-start[[:space:]]*$/ { managed=1; next }
    managed && /^[[:space:]]*# simai-frame-policy-end[[:space:]]*$/ { managed=0; next }
    managed { next }
    /^[[:space:]]*add_header[[:space:]]+X-Frame-Options[[:space:]]+"SAMEORIGIN"[[:space:]]+always;[[:space:]]*$/ { next }
    {
      print
      if (!inserted && $0 ~ /^[[:space:]]*error_log[[:space:]]/) {
        print ""
        print "    # simai-frame-policy-start"
        if (mode == "any") {
          print "    add_header Content-Security-Policy \"frame-ancestors *\" always;"
        } else if (index(mode, "origins:") == 1) {
          list = substr(mode, 9)
          gsub(/,/, " ", list)
          print "    add_header Content-Security-Policy \"frame-ancestors '\''self'\'' " list "\" always;"
        } else {
          print "    add_header X-Frame-Options \"SAMEORIGIN\" always;"
        }
        print "    # simai-frame-policy-end"
        inserted=1
      }
    }
    END { if (!inserted) exit 42 }
  ' "$source" >"$destination" || {
    local rc=$?
    [[ $rc -eq 42 ]] && error "Could not locate nginx error_log anchor for frame policy"
    rm -f "$destination"
    return 1
  }
}

site_default_wildcard_domain() {
  local domain="$1"
  echo "*.${domain}"
}

# Wildcard hostnames end up in server_name and in sed replacements, so only
# "*.<valid-domain>" is accepted.
site_validate_wildcard_domain() {
  local value="$1"
  if [[ "$value" != "*."* ]]; then
    error "Wildcard domain must start with '*.': ${value}"
    return 1
  fi
  validate_domain "${value#\*.}" allow
}

# A new site must not reuse the pool, cron or queue unit of another site:
# different domains (a-b.com / a.b.com) can map to the same project slug.
site_project_slug_in_use() {
  local project="$1" pool
  for pool in /etc/php/*/fpm/pool.d/"${project}".conf; do
    [[ -e "$pool" ]] && { printf '%s\n' "$pool"; return 0; }
  done
  [[ -e "/etc/cron.d/${project}" ]] && { printf '%s\n' "/etc/cron.d/${project}"; return 0; }
  return 1
}

# Site roots get chown -R to the site user, so they must stay inside the
# managed web roots unless the operator opts out explicitly.
site_path_is_allowed_root() {
  local path normalized
  path="$1"
  [[ "${SIMAI_ALLOW_EXTERNAL_SITE_PATH:-0}" == "1" ]] && return 0
  normalized=$(realpath -m "$path" 2>/dev/null || printf '%s' "$path")
  local base
  for base in "$WWW_ROOT" /var/www /srv; do
    [[ -n "$base" && "$normalized" == "${base%/}/"?* ]] && return 0
  done
  return 1
}

# ---- Per-site Unix users -------------------------------------------------
# Each isolated site runs PHP, cron and queue workers as its own user; files
# belong to <user>:<user> and nginx (www-data) is a member of that group.
# The registry maps a project slug to its user; sites without an entry keep
# running as SIMAI_BASE_USER (legacy shared mode).

site_users_registry_dir() {
  echo "/etc/simai-env/site-users"
}

site_owners_registry_dir() {
  echo "/etc/simai-env/owners"
}

# Owners are shared accounts (like hosting-panel users) that run several
# sites and log in over SSH to deploy them.
site_is_owner() {
  local name="$1"
  [[ "$name" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || return 1
  [[ -f "$(site_owners_registry_dir)/${name}" ]] || return 1
  id -u "$name" >/dev/null 2>&1
}

site_isolation_enabled() {
  [[ "${SIMAI_SITE_ISOLATION:-yes}" == "yes" ]]
}

site_user_name_for_project() {
  local project="$1" name="site-${1}"
  if (( ${#name} > 32 )); then
    name="site-${project:0:17}-$(printf '%s' "$project" | sha256sum | cut -c1-8)"
  fi
  printf '%s\n' "$name"
}

# Prints the dedicated user of an isolated project, or fails for legacy sites.
site_user_for_project() {
  local project="$1" file user
  [[ -n "$project" ]] && validate_project_slug "$project" 2>/dev/null || return 1
  file="$(site_users_registry_dir)/${project}"
  [[ -f "$file" && ! -L "$file" ]] || return 1
  user=$(head -n1 "$file")
  if [[ ! "$user" =~ ^site-[a-z0-9-]{1,27}$ ]] && ! site_is_owner "$user"; then
    return 1
  fi
  id -u "$user" >/dev/null 2>&1 || return 1
  printf '%s\n' "$user"
}

site_user_assign() {
  local project="$1" user="$2" registry
  registry="$(site_users_registry_dir)"
  install -d -m 0755 -o root -g root "$registry" || return 1
  printf '%s\n' "$user" >"${registry}/${project}.tmp" && mv -f "${registry}/${project}.tmp" "${registry}/${project}"
}

# Removes a per-site account (never an owner) and its group and home.
site_user_remove_account() {
  local user="$1"
  [[ "$user" =~ ^site-[a-z0-9-]{1,27}$ ]] || return 0
  site_is_owner "$user" && return 0
  access_end_sessions "$user"
  gpasswd -d www-data "$user" >/dev/null 2>&1 || true
  userdel "$user" >/dev/null 2>&1 || true
  groupdel "$user" >/dev/null 2>&1 || true
  rm -rf --one-file-system -- "/var/lib/simai-env/site-homes/${user:?}"
}

site_effective_user() {
  site_user_for_project "$1" 2>/dev/null || printf '%s\n' "$SIMAI_USER"
}

site_effective_group() {
  site_user_for_project "$1" 2>/dev/null || printf '%s\n' "www-data"
}

site_project_for_domain() {
  local domain="$1" cfg
  cfg="/etc/nginx/sites-available/${domain}.conf"
  [[ -f "$cfg" ]] || return 1
  sed -n 's/^# simai-project: *//p' "$cfg" | head -n1
}

# Switches SIMAI_USER/SIMAI_WEB_GROUP for the current (sub)shell when the
# command targets an isolated site. Called by the dispatcher.
site_apply_user_context() {
  local domain="" arg prev=""
  for arg in "$@"; do
    case "$prev" in --domain) domain="$arg" ;; esac
    case "$arg" in --domain=*) domain="${arg#--domain=}" ;; esac
    prev="$arg"
  done
  SIMAI_USER="$SIMAI_BASE_USER"
  SIMAI_WEB_GROUP="www-data"
  [[ -n "$domain" && "$domain" =~ ^[A-Za-z0-9.-]+$ ]] || return 0
  local project user
  project=$(site_project_for_domain "$domain" 2>/dev/null) || return 0
  user=$(site_user_for_project "$project" 2>/dev/null) || return 0
  SIMAI_USER="$user"
  SIMAI_WEB_GROUP="$user"
}

# Parents of project directories need search (x) permission for site users,
# without letting them list anything.
site_prepare_isolated_parents() {
  local dir
  for dir in "$SIMAI_HOME" "$WWW_ROOT"; do
    [[ -d "$dir" ]] && chmod o+x "$dir"
  done
  return 0
}

# opcache is shared by all pools of one PHP version; without these settings a
# site could read cached scripts of another site.
site_ensure_opcache_isolation() {
  local php_version="$1" conf
  [[ -d "/etc/php/${php_version}/fpm/conf.d" ]] || return 0
  conf="/etc/php/${php_version}/fpm/conf.d/99-simai-isolation.ini"
  grep -qs 'simai-isolation-v1' "$conf" && return 0
  printf '; simai-isolation-v1 (managed by simai-env)\nopcache.validate_permission=1\nopcache.validate_root=1\n' >"$conf"
  chmod 0644 "$conf"
}

# A new account must not inherit what a removed one with the same uid was
# granted (entries left by an older access remove).
account_drop_stale_acl() {
  local user="$1"
  getfacl -cp "$WWW_ROOT" 2>/dev/null | grep "^\(default:\)\?user:${user}:" >/dev/null || return 0
  warn "Dropping access entries left on ${WWW_ROOT} for the reused uid of ${user}"
  access_revoke_acl "$user" "$WWW_ROOT"
}

site_user_create() {
  local project="$1" user home registry
  validate_project_slug "$project" || return 1
  user=$(site_user_name_for_project "$project")
  home="/var/lib/simai-env/site-homes/${user}"
  if ! id -u "$user" >/dev/null 2>&1; then
    useradd --user-group --no-create-home --home-dir "$home" --shell /usr/sbin/nologin "$user" || {
      error "Failed to create site user ${user}"
      return 1
    }
    passwd -l "$user" >/dev/null 2>&1 || true
    account_drop_stale_acl "$user"
  fi
  install -d -m 0755 -o root -g root /var/lib/simai-env/site-homes
  install -d -m 0700 -o "$user" -g "$user" "$home" || return 1
  # nginx reads static files through the site group.
  usermod -a -G "$user" www-data || return 1
  site_user_assign "$project" "$user" || return 1
  printf '%s\n' "$user"
}

site_user_delete() {
  local project="$1" user
  user=$(site_user_for_project "$project" 2>/dev/null) || {
    rm -f -- "$(site_users_registry_dir)/${project}"
    return 0
  }
  site_user_remove_account "$user"
  rm -f -- "$(site_users_registry_dir)/${project}"
  site_owner_unlink_site "$user" "$project"
}

# Convenience links ~/sites/<domain> in an owner's home (created by root).
site_owner_link_site() {
  local owner="$1" domain="$2" root="$3" dir
  site_is_owner "$owner" || return 0
  dir="/home/${owner}/sites"
  install -d -m 0755 -o root -g root "$dir" || return 0
  ln -sfn "$root" "${dir}/${domain}"
}

site_owner_unlink_site() {
  local owner="$1" project="$2" link
  site_is_owner "$owner" || return 0
  for link in "/home/${owner}/sites"/*; do
    [[ -L "$link" ]] || continue
    [[ "$(project_slug_from_domain "$(basename "$link")")" == "$project" ]] && rm -f -- "$link"
  done
  return 0
}

site_best_effort_primary_ip() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip=$(ip route get 1.1.1.1 2>/dev/null | awk '/src / {for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}')
  fi
  if [[ -z "$ip" ]] && command -v hostname >/dev/null 2>&1; then
    ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  fi
  if [[ -n "$ip" && "$ip" != "127.0.0.1" ]]; then
    echo "$ip"
  else
    echo ""
  fi
}

site_server_name_value() {
  local domain="$1" host_mode="${2:-standard}" wildcard_domain="${3:-}" extra=""
  host_mode=$(site_host_mode_normalize "$host_mode" 2>/dev/null || echo "standard")
  # Extra names that show the site (site name-add --mode serve).
  [[ -f "/etc/simai-env/sites/${domain}/names.json" ]] && extra=$(python3 -I "${SIMAI_ENV_ROOT}/lib/site_names.py" serve "$domain" 2>/dev/null || true)
  if [[ "$host_mode" == "wildcard" ]]; then
    [[ -z "$wildcard_domain" ]] && wildcard_domain="$(site_default_wildcard_domain "$domain")"
    echo "${domain} ${wildcard_domain}${extra:+ ${extra}}"
  else
    echo "${domain}${extra:+ ${extra}}"
  fi
}

cron_site_file_path() {
  local slug="$1"
  echo "/etc/cron.d/${slug}"
}

cron_site_render() {
  local domain="$1" slug="$2" profile="$3" project_path="$4" php_version="$5"
  if ! validate_project_slug "$slug"; then
    slug="$(project_slug_from_domain "$domain")"
  fi
  cat <<EOF
# simai-managed: yes
# simai-domain: ${domain}
# simai-slug: ${slug}
# simai-profile: ${profile}

EOF
  local php_bin run_user
  php_bin=$(resolve_php_bin "$php_version")
  run_user=$(site_effective_user "$slug")
  case "$profile" in
    laravel)
      echo "* * * * * ${run_user} cd ${project_path} && ${php_bin} artisan schedule:run >> /dev/null 2>&1"
      ;;
    wordpress)
      echo "*/5 * * * * ${run_user} cd ${project_path} && ${php_bin} public/wp-cron.php >> /dev/null 2>&1"
      ;;
    bitrix)
      # SIMAI Guard reaches ClamAV through clamd (security_guard_sync).
      local clamd_sock=""
      if declare -F security_clamd_socket >/dev/null; then clamd_sock=$(security_clamd_socket); fi
      if [[ -n "$clamd_sock" ]]; then echo "SIMAI_GUARD_CLAMAV_SOCKET=${clamd_sock}"; fi
      echo "* * * * * ${run_user} cd ${project_path} && ${php_bin} -d short_open_tag=1 public/bitrix/modules/main/tools/cron_events.php >> /dev/null 2>&1"
      ;;
  esac
}

cron_site_write() {
  local domain="$1" slug="$2" profile="$3" project_path="$4" php_version="$5"
  if ! validate_project_slug "$slug"; then
    slug="$(project_slug_from_domain "$domain")"
  fi
  # A site with releases runs from current/; callers that pass the site
  # root (PHP switch, drift repair, site add) must not point cron at it.
  if [[ "$project_path" != */current && -L "${project_path}/current" && -d "${project_path}/releases" ]]; then
    project_path="${project_path}/current"
  fi
  local file
  file=$(cron_site_file_path "$slug")
  local content
  content=$(cron_site_render "$domain" "$slug" "$profile" "$project_path" "$php_version")
  local tmp
  tmp=$(mktemp)
  printf "%s\n" "$content" >"$tmp"
  chmod 644 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv "$tmp" "$file"
  reload_cron_daemon
}

cron_legacy_markers() {
  local domain="$1"
  local esc_domain
  esc_domain=$(regex_escape_literal "$domain")
  echo "begin_end_v1|^#[[:space:]]*BEGIN[[:space:]]+SIMAI[[:space:]]+${esc_domain}[[:space:]]*\$|^#[[:space:]]*END[[:space:]]+SIMAI[[:space:]]+${esc_domain}[[:space:]]*\$"
  echo "begin_end_v2|^#[[:space:]]*SIMAI[[:space:]]+BEGIN[[:space:]]+${esc_domain}[[:space:]]*\$|^#[[:space:]]*SIMAI[[:space:]]+END[[:space:]]+${esc_domain}[[:space:]]*\$"
}

cron_legacy_detect_marked() {
  local domain="$1" user="$2"
  LEGACY_FOUND=0
  LEGACY_FORMAT="none"
  LEGACY_BEGIN_LINE=0
  LEGACY_END_LINE=0
  LEGACY_BEGIN_RE=""
  LEGACY_END_RE=""
  LEGACY_SUSPECT=0
  if ! command -v crontab >/dev/null 2>&1; then
    return 0
  fi
  local dump=""
  if [[ "$user" == "root" ]]; then
    dump=$(crontab -l 2>/dev/null || true)
  else
    dump=$(crontab -l -u "$user" 2>/dev/null || true)
  fi
  [[ -z "$dump" ]] && return 0
  if echo "$dump" | grep -F "SIMAI ${domain}" >/dev/null; then
    LEGACY_SUSPECT=1
  fi
  local fmt
  while IFS= read -r fmt; do
    [[ -z "$fmt" ]] && continue
    IFS="|" read -r fmt_id begin_re end_re <<<"$fmt"
    local begin_line=0 end_line=0 nr=0
    while IFS= read -r line; do
      nr=$(( nr + 1 ))
      if [[ $begin_line -eq 0 && $line =~ $begin_re ]]; then
        begin_line=$nr
        continue
      fi
      if [[ $begin_line -gt 0 && $line =~ $end_re ]]; then
        end_line=$nr
        break
      fi
    done <<<"$dump"
    if (( begin_line > 0 && end_line > begin_line )); then
      LEGACY_FOUND=1
      LEGACY_FORMAT="$fmt_id"
      LEGACY_BEGIN_LINE=$begin_line
      LEGACY_END_LINE=$end_line
      LEGACY_BEGIN_RE="$begin_re"
      LEGACY_END_RE="$end_re"
      break
    fi
  done < <(cron_legacy_markers "$domain")
  return 0
}

cron_legacy_remove_marked() {
  local domain="$1" user="$2"
  if ! command -v crontab >/dev/null 2>&1; then
    return 2
  fi
  cron_legacy_detect_marked "$domain" "$user"
  if [[ "${LEGACY_FOUND:-0}" -ne 1 ]]; then
    return 2
  fi
  local dump=""
  if [[ "$user" == "root" ]]; then
    dump=$(crontab -l 2>/dev/null || true)
  else
    dump=$(crontab -l -u "$user" 2>/dev/null || true)
  fi
  [[ -z "$dump" ]] && return 2
  local begin_re="$LEGACY_BEGIN_RE"
  local end_re="$LEGACY_END_RE"
  if [[ -z "$begin_re" || -z "$end_re" ]]; then
    return 2
  fi
  local tmp
  tmp=$(mktemp)
  awk -v b="$begin_re" -v e="$end_re" '
    BEGIN { skip=0 }
    {
      if (skip==0 && $0 ~ b) { skip=1; next }
      if (skip==1 && $0 ~ e) { skip=0; next }
      if (skip==0) { print }
    }
  ' <<<"$dump" >"$tmp"
  if [[ "$user" == "root" ]]; then
    crontab "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  else
    crontab -u "$user" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  fi
  rm -f "$tmp"
  return 0
}

cron_legacy_detect_any() {
  local domain="$1"
  local users=("$SIMAI_USER" root)
  local suspect_state="none"
  local suspect_user=""
  local u
  for u in "${users[@]}"; do
    cron_legacy_detect_marked "$domain" "$u"
    if [[ "${LEGACY_FOUND:-0}" -eq 1 ]]; then
      echo "marked|$u|${LEGACY_FORMAT:-none}|${LEGACY_BEGIN_LINE:-0}|${LEGACY_END_LINE:-0}"
      return 0
    fi
    if [[ "${LEGACY_SUSPECT:-0}" -eq 1 && "$suspect_state" == "none" ]]; then
      suspect_state="suspect"
      suspect_user="$u"
    fi
  done
  echo "${suspect_state}|${suspect_user}|none|0|0"
}

read_site_php_ini_overrides() {
  local domain="$1"
  local file
  file=$(site_php_ini_file "$domain")
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ $line =~ ^[[:space:]]*';' ]] && continue
    if [[ "$line" == *"="* ]]; then
      local key="${line%%=*}"
      local value="${line#*=}"
      key="${key#"${key%%[![:space:]]*}"}"
      key="${key%"${key##*[![:space:]]}"}"
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
      [[ -z "$key" ]] && continue
      echo "${key}|${value}"
    fi
  done < "$file"
}

write_site_php_ini_overrides() {
  local domain="$1"
  shift
  local entries=("$@")
  if [[ ${#entries[@]} -eq 0 ]]; then
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      entries+=("$line")
    done
  fi
  local dir
  dir=$(site_php_ini_dir)
  local domain_dir="${dir}/${domain}"
  mkdir -p "$domain_dir"
  local file="${domain_dir}/php.ini"
  local tmp
  tmp="$(mktemp)"
  declare -A kv=()
  local entry
  for entry in "${entries[@]}"; do
    [[ -z "$entry" ]] && continue
    local key="${entry%%|*}"
    local val="${entry#*|}"
    kv["$key"]="$val"
  done
  local key
  for key in $(printf "%s\n" "${!kv[@]}" | sort); do
    printf "%s=%s\n" "$key" "${kv[$key]}" >>"$tmp"
  done
  if [[ -s "$tmp" ]]; then
    mv "$tmp" "$file"
    chmod 0644 "$file"
    chown root:root "$file" 2>/dev/null || true
  else
    rm -f "$tmp"
    rm -f "$file"
  fi
}

apply_site_php_ini_overrides_to_pool() {
  local domain="$1" php_version="$2" socket_project="$3" reload_flag="${4:-yes}"
  local pool_file="/etc/php/${php_version}/fpm/pool.d/${socket_project}.conf"
  if [[ ! -f "$pool_file" ]]; then
    error "Pool file not found for ${socket_project} (php ${php_version})"
    return 1
  fi

  declare -A kv=()
  local entry
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local key="${entry%%|*}"
    local val="${entry#*|}"
    if ! validate_ini_key "$key"; then
      error "Invalid ini key in file for ${domain}: ${key}"
      return 1
    fi
    if ! validate_ini_value "$val"; then
      error "Invalid ini value for key ${key} in ${domain}"
      return 1
    fi
    kv["$key"]="$val"
  done < <(read_site_php_ini_overrides "$domain")

  local site_block=""
  if [[ ${#kv[@]} -gt 0 ]]; then
    site_block=$'; simai-site-ini-begin\n'
    local key
    for key in $(printf "%s\n" "${!kv[@]}" | sort); do
      local val="${kv[$key]}"
      local lower="${val,,}"
      case "$lower" in
        true|on|yes)
          site_block+=$'php_admin_flag['"$key"$'] = on\n'
          ;;
        false|off|no)
          site_block+=$'php_admin_flag['"$key"$'] = off\n'
          ;;
        *)
          # Keep numeric 0/1 as value, because many INI directives are numeric (not boolean flags).
          site_block+=$'php_admin_value['"$key"$'] = '"$val"$'\n'
          ;;
      esac
    done
    site_block+=$'; simai-site-ini-end\n'
  fi

  local profile_block=""
  if grep -qs '^# simai-profile: bitrix$' "/etc/nginx/sites-available/${domain}.conf"; then
    profile_block=$(bitrix_profile_ini_block)
  else
    profile_block=$(awk '/; simai-profile-ini-begin/{flag=1}flag{print}/; simai-profile-ini-end/{flag=0}' "$pool_file")
  fi

  local base_content
  base_content=$(sed '/; simai-profile-ini-begin/,/; simai-profile-ini-end/d;/; simai-site-ini-begin/,/; simai-site-ini-end/d' "$pool_file")

  local new_content=""
  new_content+="$base_content"
  [[ -n "$base_content" && "${base_content: -1}" != $'\n' ]] && new_content+=$'\n'
  if [[ -n "$site_block" ]]; then
    new_content+="$site_block"
    [[ "${new_content: -1}" != $'\n' ]] && new_content+=$'\n'
  fi
  if [[ -n "$profile_block" ]]; then
    new_content+="$profile_block"
    [[ "${new_content: -1}" != $'\n' ]] && new_content+=$'\n'
  fi

  new_content=$(printf '%s\n' "$new_content" | python3 "${SIMAI_ENV_ROOT}/lib/fpm_normalize.py")

  local current_content
  current_content=$(cat "$pool_file")
  if [[ "$current_content" == "$new_content" ]]; then
    info "No changes to apply for ${domain} (pool already up to date)."
    return 0
  fi

  local backup
  backup=$(mktemp)
  cp -p "$pool_file" "$backup" >>"$LOG_FILE" 2>&1 || backup=""
  local tmp_out
  tmp_out=$(mktemp)
  printf "%s" "$new_content" >"$tmp_out"
  chmod --reference="$pool_file" "$tmp_out" 2>/dev/null || true
  chown --reference="$pool_file" "$tmp_out" 2>/dev/null || true
  mv "$tmp_out" "$pool_file"

  local fpm_bin
  fpm_bin=$(command -v "php-fpm${php_version}" 2>/dev/null || true)
  if [[ -z "$fpm_bin" && -x "/usr/sbin/php-fpm${php_version}" ]]; then
    fpm_bin="/usr/sbin/php-fpm${php_version}"
  fi
  if [[ -z "$fpm_bin" ]]; then
    error "php-fpm${php_version} binary not found for config test"
    if [[ -n "$backup" && -f "$backup" ]]; then
      cp -p "$backup" "$pool_file" >>"$LOG_FILE" 2>&1 || true
      rm -f "$backup"
    fi
    return 1
  fi
  if ! "$fpm_bin" -t >>"$LOG_FILE" 2>&1; then
    error "php-fpm${php_version} config test failed; restoring previous pool"
    if [[ -n "$backup" && -f "$backup" ]]; then
      cp -p "$backup" "$pool_file" >>"$LOG_FILE" 2>&1 || true
      rm -f "$backup"
    fi
    return 1
  fi
  [[ -n "$backup" && -f "$backup" ]] && rm -f "$backup"

  if [[ "${reload_flag,,}" != "no" ]]; then
    if ! os_svc_reload "php${php_version}-fpm"; then
      warn "Failed to reload php${php_version}-fpm after applying site ini; please reload manually"
    fi
  fi
  return 0
}

list_sites() {
  shopt -s nullglob
  for cfg in /etc/nginx/sites-available/*.conf; do
    local name
    name=$(basename "$cfg" .conf)
    [[ "$name" == "000-catchall" ]] && continue
    echo "$name"
  done | sort
  shopt -u nullglob
}

list_simai_sites() {
  shopt -s nullglob
  local cfg name
  for cfg in /etc/nginx/sites-available/*.conf; do
    name=$(basename "$cfg" .conf)
    [[ "$name" == "000-catchall" ]] && continue
    if grep -qE '^[[:space:]]*# simai-domain:' "$cfg"; then
      echo "$name"
    fi
  done | sort -u
  shopt -u nullglob
}

site_alias_dependents() {
  local target_domain="$1"
  shopt -s nullglob
  local cfg name
  for cfg in /etc/nginx/sites-available/*.conf; do
    name=$(basename "$cfg" .conf)
    [[ "$name" == "000-catchall" || "$name" == "$target_domain" ]] && continue
    declare -A meta=()
    if site_nginx_metadata_parse "$cfg" meta; then
      if [[ "${meta[profile]:-}" == "alias" && "${meta[target]:-}" == "$target_domain" ]]; then
        echo "$name"
      fi
    fi
  done | sort -u
  shopt -u nullglob
}

has_simai_sites() {
  [[ -n "$(list_simai_sites | head -n 1)" ]]
}

require_site_exists() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  if [[ "$domain" == "000-catchall" ]]; then
    error "Domain 000-catchall is reserved"
    return 1
  fi
  if [[ ! -f "$cfg" ]]; then
    error "Domain is not configured as a site. Create it first: simai-admin.sh site add --domain ${domain} ..."
    return 1
  fi
  return 0
}

detect_pool_for_project() {
  local project="$1"
  shopt -s nullglob
  local pools=(/etc/php/*/fpm/pool.d/"${project}.conf")
  if [[ ${#pools[@]} -gt 0 ]]; then
    echo "${pools[0]}"
  fi
  shopt -u nullglob
}

ensure_user() {
  local base="$SIMAI_BASE_USER"
  if ! id -u "$base" >/dev/null 2>&1; then
    info "Creating user ${base}"
    useradd -m -s /bin/bash "$base"
  fi
  usermod -a -G www-data "$base" || true
  # The parent of the home directory (usually /home) must stay root-owned;
  # earlier releases handed it to the shared user, so repair that state here.
  local home_parent
  home_parent=$(dirname "$SIMAI_HOME")
  if [[ "$home_parent" == /home && "$(stat -c '%U' "$home_parent" 2>/dev/null)" == "$base" ]]; then
    chown root:root "$home_parent" && chmod 0755 "$home_parent"
  fi
  install -d -o "$base" -g www-data "$SIMAI_HOME" 2>/dev/null || true
  install -d -o "$base" -g www-data "$WWW_ROOT" 2>/dev/null || true
  chown "$base":www-data "$SIMAI_HOME" "$WWW_ROOT" 2>/dev/null || true
}

resolve_php_bin() {
  local php_version="$1"
  local php_bin
  php_bin=$(command -v "php${php_version}" || true)
  if [[ -z "$php_bin" ]]; then
    php_bin=$(command -v php || echo "/usr/bin/php")
  fi
  echo "$php_bin"
}

resolve_php_bin_strict() {
  local php_version="$1"
  [[ -z "$php_version" || "$php_version" == "none" ]] && return 1
  local php_bin
  php_bin=$(command -v "php${php_version}" || true)
  [[ -z "$php_bin" ]] && return 2
  echo "$php_bin"
}

queue_unit_name() {
  local project="$1"
  if ! validate_project_slug "$project"; then
    return 1
  fi
  echo "laravel-queue-${project}.service"
}

queue_unit_path() {
  local project="$1"
  local name
  name=$(queue_unit_name "$project") || return 1
  echo "/etc/systemd/system/${name}"
}

queue_template_path() {
  echo "${SIMAI_ENV_ROOT}/systemd/laravel-queue.service"
}

laravel_queue_has_real_app() {
  local project_root="$1"
  local artisan="${project_root}/artisan"
  local bootstrap_app="${project_root}/bootstrap/app.php"
  [[ -f "$artisan" && -f "$bootstrap_app" ]] || return 1
  if grep -q "SIMAI placeholder" "$artisan" 2>/dev/null; then
    return 1
  fi
  if grep -q "SIMAI placeholder" "$bootstrap_app" 2>/dev/null; then
    return 1
  fi
  return 0
}

create_queue_unit() {
  local project="$1" project_root="$2" php_version="$3" run_user="${4:-}"
  [[ -z "$run_user" ]] && run_user=$(site_effective_user "$project")
  local run_group
  run_group=$(site_effective_group "$project")
  declare -g QUEUE_UNIT_RESULT="unknown"
  if ! validate_project_slug "$project"; then
    return 1
  fi
  if ! validate_path "$project_root"; then
    return 1
  fi
  local template unit unit_name php_bin tmp
  template=$(queue_template_path)
  if [[ ! -f "$template" ]]; then
    error "Queue template not found: ${template}"
    return 1
  fi
  unit_name=$(queue_unit_name "$project") || return 1
  unit=$(queue_unit_path "$project") || return 1
  php_bin=$(resolve_php_bin "$php_version")
  tmp=$(mktemp)
  PROJECT_NAME="$project" PROJECT_ROOT="$project_root" PHP_BIN="$php_bin" USER_NAME="$run_user" GROUP_NAME="$run_group" \
    perl -0pe 's/\{\{PROJECT_NAME\}\}/$ENV{PROJECT_NAME}/g; s/\{\{PROJECT_ROOT\}\}/$ENV{PROJECT_ROOT}/g; s/\{\{PHP_BIN\}\}/$ENV{PHP_BIN}/g; s/\{\{USER\}\}/$ENV{USER_NAME}/g; s/\{\{GROUP\}\}/$ENV{GROUP_NAME}/g' \
    "$template" >"$tmp"
  chmod 644 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv "$tmp" "$unit"
  os_svc_daemon_reload || true

  if [[ "${SIMAI_DEFER_WORKER_START:-0}" == "1" ]]; then
    # The caller (site adopt) starts workers once the application is configured.
    info "Created queue unit ${unit_name}; start deferred until the application is configured"
    QUEUE_UNIT_RESULT="created/deferred"
  elif laravel_queue_has_real_app "$project_root"; then
    if os_svc_enable_now "$unit_name"; then
      info "Created and started queue unit ${unit_name}"
      QUEUE_UNIT_RESULT="created/started"
    else
      warn "Created queue unit ${unit_name}, but failed to enable/start it"
      QUEUE_UNIT_RESULT="created/inactive"
    fi
  else
    warn "Created queue unit ${unit_name}, but bootstrap placeholders were detected; leaving it disabled"
      # shellcheck disable=SC2034 # QUEUE_UNIT_RESULT is a shared global read by site command handlers.
      QUEUE_UNIT_RESULT="created/disabled"
  fi
}

installed_php_versions() {
  local versions=()
  shopt -s nullglob
  for d in /etc/php/*; do
    if [[ -d "$d" ]]; then
      local ver
      ver="$(basename "$d")"
      if is_php_version_installed "$ver"; then
        versions+=("$ver")
      fi
    fi
  done
  shopt -u nullglob
  printf "%s\n" "${versions[@]}"
}

generate_password() {
  local length="${1:-32}" out="" chunk
  while (( ${#out} < length )); do
    chunk=$(head -c 64 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
    out+="$chunk"
  done
  printf '%s' "${out:0:length}"
}

# Project directories are writable by the site user, so the file is never
# followed as a symlink: it is read with O_NOFOLLOW and replaced by rename.
env_set_kv() {
  local file="$1" key="$2" value="$3"
  local dir
  dir=$(dirname "$file")
  mkdir -p "$dir" || return 1
  if [[ -L "$file" ]] || [[ -e "$file" && ! -f "$file" ]]; then
    error "Refusing to update ${file}: it is not a regular file"
    return 1
  fi
  local src
  src=$(mktemp) || return 1
  if [[ -e "$file" ]] && ! dd if="$file" of="$src" iflag=nofollow status=none 2>/dev/null; then
    rm -f "$src"
    error "Refusing to update ${file}: it could not be read safely"
    return 1
  fi
  local encoded="$value"
  if [[ "$encoded" =~ [[:space:]\'\"] ]]; then
    encoded=${encoded//\\/\\\\}
    encoded=${encoded//\"/\\\"}
    encoded="\"${encoded}\""
  fi
  local tmp
  tmp=$(mktemp) || { rm -f "$src"; return 1; }
  awk -v target="$key" -v replacement="$encoded" '
    BEGIN { done=0 }
    {
      pos = index($0, "=")
      if (pos > 0) {
        current = substr($0, 1, pos - 1)
        if (current == target) {
          if (!done) {
            print target "=" replacement
            done = 1
          }
          next
        }
      }
      print $0
    }
    END {
      if (!done) {
        print target "=" replacement
      }
    }
  ' "$src" >"$tmp" || { rm -f "$src" "$tmp"; return 1; }
  rm -f "$src"
  chmod 0640 "$tmp"
  chown "${SIMAI_USER}:${SIMAI_USER}" "$tmp" 2>/dev/null || true
  mv -fT "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

validate_domain() {
  local domain="$1" policy="${2:-block}"
  local domain_lc
  domain_lc=$(echo "$domain" | tr '[:upper:]' '[:lower:]')
  if [[ -z "$domain_lc" ]]; then
    error "Domain is required"
    return 1
  fi
  if [[ "$domain_lc" =~ [[:space:]] ]]; then
    error "Domain must not contain whitespace"
    return 1
  fi
  if [[ "$domain_lc" =~ [^a-z0-9.-] ]]; then
    error "Domain contains invalid characters"
    return 1
  fi
  if [[ "$domain_lc" =~ \.\. ]]; then
    error "Domain must not contain consecutive dots"
    return 1
  fi
  if [[ "$domain_lc" == *"/"* || "$domain_lc" == *"\\"* || "$domain_lc" == *"\""* || "$domain_lc" == *"'"* || "$domain_lc" == *"$"* || "$domain_lc" == *";"* || "$domain_lc" == *"&"* || "$domain_lc" == *"|"* ]]; then
    error "Domain contains forbidden characters"
    return 1
  fi
  if [[ "$domain_lc" != *.* ]]; then
    error "Domain must contain at least one dot (e.g. your-domain.tld)"
    return 1
  fi
  case "$domain_lc" in
    example.com|example.net|example.org)
      if [[ "$policy" == "allow" ]]; then
        warn "Domain ${domain_lc} is reserved (RFC 2606); proceeding (cleanup/status)."
        return 0
      fi
      if [[ "${ALLOW_RESERVED_DOMAIN:-no}" == "yes" ]]; then
        warn "Domain ${domain_lc} is reserved (RFC 2606); proceeding because ALLOW_RESERVED_DOMAIN=yes."
      else
        warn "Domain ${domain_lc} is reserved for documentation/tests (RFC 2606). Set ALLOW_RESERVED_DOMAIN=yes to proceed."
        return 1
      fi
      ;;
  esac
  return 0
}

validate_path() {
  local path="$1"
  if [[ -z "$path" || "$path" == "/" ]]; then
    error "Path must not be empty or root"
    return 1
  fi
  if [[ "$path" != /* ]]; then
    error "Path must be absolute"
    return 1
  fi
  if [[ "$path" =~ [[:space:]] || "$path" =~ [[:cntrl:]] ]]; then
    error "Path must not contain whitespace or control characters"
    return 1
  fi
  if [[ "$path" == *".."* ]]; then
    error "Path must not contain '..'"
    return 1
  fi
  if [[ "$path" == *"//"* ]]; then
    error "Path must not contain double slashes"
    return 1
  fi
  if [[ ! "$path" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
    error "Path contains invalid characters; allowed: A-Za-z0-9._/-"
    return 1
  fi
  if command -v realpath >/dev/null 2>&1; then
    local normalized
    normalized=$(realpath -m "$path" 2>/dev/null || true)
    if [[ -z "$normalized" || "$normalized" == "/" || "$normalized" != /* ]]; then
      error "Path normalization failed for ${path}"
      return 1
    fi
    if [[ "$normalized" == *".."* ]]; then
      error "Normalized path is unsafe: ${normalized}"
      return 1
    fi
  fi
  return 0
}

validate_project_slug() {
  local slug="$1"
  if [[ -z "$slug" ]]; then
    error "Project slug must not be empty"
    return 1
  fi
  if [[ ! "$slug" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
    error "Invalid project slug '${slug}'. Use lowercase letters, numbers, and dashes only (1-63 chars, must start with alphanumeric)."
    return 1
  fi
  return 0
}

validate_public_dir() {
  local dir="$1"
  if [[ -z "$dir" || "$dir" == "." ]]; then
    return 0
  fi
  if [[ "$dir" == /* ]]; then
    error "public_dir must be relative (got absolute: ${dir})"
    return 1
  fi
  if [[ "$dir" == *".."* ]]; then
    error "public_dir must not contain '..' (${dir})"
    return 1
  fi
  if [[ "$dir" =~ [[:space:]] || "$dir" =~ [[:cntrl:]] ]]; then
    error "public_dir must not contain whitespace/control characters (${dir})"
    return 1
  fi
  if [[ "$dir" == *"\\"* ]]; then
    error "public_dir must not contain backslashes (${dir})"
    return 1
  fi
  if [[ "$dir" == *"//"* ]]; then
    error "public_dir must not contain double slashes (${dir})"
    return 1
  fi
  if [[ "$dir" == */ ]]; then
    error "public_dir must not end with '/' (${dir})"
    return 1
  fi
  if [[ "$dir" == *:* ]]; then
    error "public_dir must not contain ':' (${dir})"
    return 1
  fi
  if [[ ! "$dir" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    error "public_dir contains invalid characters (${dir}); allowed: A-Za-z0-9._/-"
    return 1
  fi
  return 0
}

site_compute_doc_root() {
  local project_root="$1" public_dir="$2"
  if ! validate_path "$project_root"; then
    return 1
  fi
  if ! validate_public_dir "$public_dir"; then
    return 1
  fi
  if [[ -z "$public_dir" || "$public_dir" == "." ]]; then
    echo "$project_root"
  else
    echo "${project_root}/${public_dir}"
  fi
}

site_compute_acme_root() {
  local doc_root="$1"
  echo "$doc_root"
}

create_mysql_db_user() {
  local db_name="$1" db_user="$2" db_pass="$3"
  if ! db_validate_db_name "$db_name"; then return 1; fi
  if ! db_validate_db_user "$db_user"; then return 1; fi
  if ! command -v mysql >/dev/null 2>&1; then
    warn "mysql client not found; skip DB creation"
    return 1
  fi
  mysql_root_detect_cli || { warn "Cannot connect to MySQL as root"; return 1; }
  local esc_pass
  esc_pass=$(db_sql_escape "$db_pass")
  mysql_root_exec "CREATE DATABASE IF NOT EXISTS \\\`${db_name}\\\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
  mysql_root_exec "CREATE USER IF NOT EXISTS '${db_user}'@'127.0.0.1' IDENTIFIED BY '${esc_pass}';"
  mysql_root_exec "CREATE USER IF NOT EXISTS '${db_user}'@'localhost' IDENTIFIED BY '${esc_pass}';"
  mysql_root_exec "ALTER USER '${db_user}'@'127.0.0.1' IDENTIFIED BY '${esc_pass}';"
  mysql_root_exec "ALTER USER '${db_user}'@'localhost' IDENTIFIED BY '${esc_pass}';"
  mysql_root_exec "GRANT ALL PRIVILEGES ON \\\`${db_name}\\\`.* TO '${db_user}'@'127.0.0.1';"
  mysql_root_exec "GRANT ALL PRIVILEGES ON \\\`${db_name}\\\`.* TO '${db_user}'@'localhost';"
  mysql_root_exec "GRANT SESSION_VARIABLES_ADMIN ON *.* TO '${db_user}'@'127.0.0.1';" || true
  mysql_root_exec "GRANT SESSION_VARIABLES_ADMIN ON *.* TO '${db_user}'@'localhost';" || true
  mysql_root_exec "FLUSH PRIVILEGES;"
}

bitrix_profile_ini_block() {
  cat <<'EOF'
; simai-profile-ini-begin
php_admin_flag[short_open_tag] = on
php_admin_value[memory_limit] = 512M
php_admin_value[max_input_vars] = 10000
php_admin_value[max_execution_time] = 300
php_admin_value[max_input_time] = 300
php_admin_value[post_max_size] = 64M
php_admin_value[upload_max_filesize] = 64M
php_admin_value[opcache.validate_timestamps] = 1
php_admin_value[opcache.revalidate_freq] = 0
; simai-profile-ini-end
EOF
}

# Bitrix CLI entry points (cron_events.php, agents, module scripts) use `<?`
# tags; keep that in a managed conf.d file instead of editing php.ini.
site_ensure_bitrix_cli_ini() {
  local php_version="$1" conf
  [[ -d "/etc/php/${php_version}/cli/conf.d" ]] || return 0
  conf="/etc/php/${php_version}/cli/conf.d/99-simai-bitrix.ini"
  grep -qs 'simai-bitrix-cli-v1' "$conf" && return 0
  printf '; simai-bitrix-cli-v1 (managed by simai-env)\nshort_open_tag = On\n' >"$conf"
  chmod 0644 "$conf"
}

create_php_pool() {
  local project="$1" php_version="$2" project_path="$3" profile_id="${4:-${PROFILE_ID:-}}"
  if ! validate_project_slug "$project"; then
    return 1
  fi
  # ondemand stops the only idle worker after the idle timeout; a request that
  # arrives at that moment waits until nginx gives up (504). dynamic keeps one.
  local fpm_pm="${SIMAI_PERF_FPM_PM:-dynamic}"
  local fpm_max_children="${SIMAI_PERF_FPM_MAX_CHILDREN:-10}"
  local fpm_max_spare=2
  [[ "$fpm_max_children" == 1 ]] && fpm_max_spare=1
  local fpm_idle_timeout="${SIMAI_PERF_FPM_IDLE_TIMEOUT:-10s}"
  local fpm_max_requests="${SIMAI_PERF_FPM_MAX_REQUESTS:-500}"
  local pool_dir="/etc/php/${php_version}/fpm/pool.d"
  local pool_file="${pool_dir}/${project}.conf"
  local request_timeout=120s
  [[ "$profile_id" == bitrix ]] && request_timeout=300s
  mkdir -p "$pool_dir"
  local pool_user pool_group
  pool_user=$(site_effective_user "$project")
  pool_group=$(site_effective_group "$project")
  [[ "$pool_group" != "www-data" ]] && site_ensure_opcache_isolation "$php_version"
  cat >"$pool_file" <<EOF
[${project}]
user = ${pool_user}
group = ${pool_group}
listen = /run/php/php${php_version}-fpm-${project}.sock
listen.owner = ${pool_user}
listen.group = www-data
listen.mode = 0660
pm = ${fpm_pm}
pm.max_children = ${fpm_max_children}
pm.start_servers = 1
pm.min_spare_servers = 1
pm.max_spare_servers = ${fpm_max_spare}
pm.process_idle_timeout = ${fpm_idle_timeout}
pm.max_requests = ${fpm_max_requests}
request_terminate_timeout = ${request_timeout}
chdir = ${project_path}
clear_env = yes
security.limit_extensions = .php
php_admin_value[error_log] = /var/log/php${php_version}-fpm-${project}.log
php_admin_flag[log_errors] = on
request_slowlog_timeout = ${SIMAI_FPM_SLOWLOG_TIMEOUT:-5s}
slowlog = /var/log/php${php_version}-fpm-${project}.slow.log
EOF
  if [[ "$profile_id" == "bitrix" ]]; then
    # Profile baseline lives in its own block: `site php-ini set` rewrites only
    # the site block, and php-fpm keeps the first value of a repeated key, so
    # site overrides (written before this block) still win.
    bitrix_profile_ini_block >>"$pool_file"
    site_ensure_bitrix_cli_ini "$php_version"
    # OPcache memory is per PHP version (the reload below applies it).
    php_fpm_opcache_baseline_ensure "$php_version" no >/dev/null || warn "OPcache baseline not applied for PHP ${php_version}"
    local clamd_sock=""
    if declare -F security_clamd_socket >/dev/null; then clamd_sock=$(security_clamd_socket); fi
    if [[ -n "$clamd_sock" ]]; then
      [[ -z "$(tail -c1 "$pool_file")" ]] || printf '\n' >>"$pool_file"
      printf 'env[SIMAI_GUARD_CLAMAV_SOCKET] = %s\n' "$clamd_sock" >>"$pool_file"
    fi
  fi
  os_svc_reload_or_restart "php${php_version}-fpm" || true
}

create_nginx_site() {
  local domain="$1"
  local project="$2"
  local project_path="$3"
  local php_version="$4"
  local template_path="${5:-$NGINX_TEMPLATE}"
  local profile="${6:-}"
  local target="${7:-}"
  local php_socket_project="${8:-$project}"
  local template_id="unknown"
  local ssl_cert="${9:-}"
  local ssl_key="${10:-}"
  local ssl_chain="${11:-}"
  local ssl_redirect="${12:-no}"
  local ssl_hsts="${13:-no}"
  local template_override="${14:-}"
  local public_dir="${15-public}"
  local host_mode="${16:-standard}"
  local wildcard_domain="${17:-}"
  local frame_policy="${18:-same-origin}"
  if [[ ! -f "$template_path" ]]; then
    error "nginx template not found at ${template_path}"
    return 1
  fi
  if ! validate_public_dir "$public_dir"; then
    return 1
  fi
  local site_available="/etc/nginx/sites-available/${domain}.conf"
  local site_enabled="/etc/nginx/sites-enabled/${domain}.conf"
  local ssl_flag="off"
  local backup=""
  [[ -n "$ssl_cert" && -n "$ssl_key" ]] && ssl_flag="on"
  local ssl_meta="none"
  [[ "$ssl_flag" == "on" ]] && ssl_meta="custom"
  local slug="$project"
  if ! validate_project_slug "$slug"; then
    slug="$(project_slug_from_domain "$domain")"
  fi
  if [[ -z "$php_socket_project" ]] || ! validate_project_slug "$php_socket_project"; then
    php_socket_project="$slug"
  fi
  host_mode=$(site_host_mode_normalize "$host_mode" 2>/dev/null || echo "standard")
  frame_policy=$(site_frame_policy_normalize "$frame_policy") || return 1
  if [[ "$host_mode" == "wildcard" && -z "$wildcard_domain" ]]; then
    wildcard_domain="$(site_default_wildcard_domain "$domain")"
  fi
  if [[ "$host_mode" == "wildcard" ]] && ! site_validate_wildcard_domain "$wildcard_domain"; then
    return 1
  fi
  case "$template_path" in
    *nginx-laravel.conf) template_id="laravel" ;;
    *nginx-generic.conf) template_id="generic" ;;
    *nginx-static.conf) template_id="static" ;;
    *nginx-alias.conf) template_id="alias" ;;
    *nginx-wordpress.conf) template_id="wordpress" ;;
    *nginx-bitrix.conf) template_id="bitrix" ;;
    *) template_id="${profile:-unknown}" ;;
  esac
  if [[ -n "$template_override" ]]; then
    template_id="$template_override"
  fi
  if [[ -z "$template_id" || "$template_id" == "unknown" ]]; then
    template_id="$(basename "$template_path" | sed -E 's/^nginx-//; s/\.conf$//')"
  fi
  if [[ ! "$template_id" =~ ^[a-z0-9-]+$ ]]; then
    template_id="unknown"
  fi
  # Apache mode (site apache): nginx proxies the site to Apache on 127.0.0.1.
  local web_backend=nginx
  if declare -F site_web_backend >/dev/null && [[ "$(site_web_backend "$domain")" == apache ]] && apache_profile_supported "$template_id"; then
    web_backend=apache
    template_path="${SCRIPT_DIR}/templates/nginx-apache.conf"
  fi
  local doc_root
  doc_root=$(site_compute_doc_root "$project_path" "$public_dir") || return 1
  local acme_root
  acme_root=$(site_compute_acme_root "$doc_root")
  if ! validate_path "$doc_root"; then
    return 1
  fi
  mkdir -p "$doc_root"
  chown -R "$SIMAI_USER":"$SIMAI_WEB_GROUP" "$doc_root" 2>/dev/null || true
  local meta_block
  meta_block=$(site_nginx_metadata_render "$domain" "$slug" "$profile" "$project_path" "$project" "$php_version" "$ssl_meta" "" "$target" "$php_socket_project" "$template_id" "$public_dir" "$host_mode" "$wildcard_domain" "$frame_policy")
  local server_name_value
  server_name_value=$(site_server_name_value "$domain" "$host_mode" "$wildcard_domain")
  if [[ -f "$site_available" ]]; then
    local ts
    ts=$(date +%Y%m%d%H%M%S)
    backup="${site_available}.bak.${ts}"
    if cp -p "$site_available" "$backup" >>"$LOG_FILE" 2>&1; then
      info "Backed up existing nginx config to ${backup}"
    else
      warn "Failed to backup existing nginx config ${site_available}"
      backup=""
    fi
  fi

  # Service sites: the port recorded for the site (or for an alias target)
  # unless the caller (site add) passes a new one in SITE_APP_PORT.
  local app_port="${SITE_APP_PORT:-}"
  if grep -q '{{APP_PORT}}' "$template_path"; then
    [[ -n "$app_port" ]] || app_port=$(app_port_get "$domain")
    [[ -n "$app_port" || -z "$target" ]] || app_port=$(app_port_get "$target")
    if [[ ! "$app_port" =~ ^[0-9]+$ ]]; then
      error "nginx template ${template_path##*/} needs an application port"
      return 1
    fi
  fi
  if grep -q '{{APP_ROUTES_FILE}}' "$template_path"; then
    app_routes_ensure "$domain" "$project" "$app_port" "$project_path" || return 1
  fi
  # Whole-domain redirect sites (profile redirect).
  local redirect_target="" redirect_code="" redirect_suffix='$request_uri'
  if grep -q '{{REDIRECT_TARGET}}' "$template_path"; then
    redirect_target="${SITE_REDIRECT_TARGET:-$(site_redirect_env_get "$domain" TARGET)}"
    redirect_code="${SITE_REDIRECT_CODE:-$(site_redirect_env_get "$domain" CODE)}"
    # Sites created before 1.19.0 have no PATH and keep the path.
    [[ "${SITE_REDIRECT_PATH:-$(site_redirect_env_get "$domain" PATH)}" == drop ]] && redirect_suffix="/"
    if ! site_redirect_target_valid "$redirect_target" || [[ ! "$redirect_code" =~ ^30[1278]$ ]]; then
      error "nginx template ${template_path##*/} needs a redirect target and code"
      return 1
    fi
  fi
  # Reverse proxy sites (profile proxy): a service on 127.0.0.1 only.
  local upstream_port="" upstream_path="" websockets='\# ' # commented out unless --websockets yes
  if grep -q '{{UPSTREAM_PORT}}' "$template_path"; then
    upstream_port="${SITE_PROXY_PORT:-$(site_proxy_env_get "$domain" PORT)}"
    upstream_path="${SITE_PROXY_PATH:-$(site_proxy_env_get "$domain" PATH)}"
    [[ "${SITE_PROXY_WEBSOCKETS:-$(site_proxy_env_get "$domain" WEBSOCKETS)}" == yes ]] && websockets=""
    if ! site_proxy_port_valid "$upstream_port" || ! site_proxy_path_valid "${upstream_path:-/}"; then
      error "nginx template ${template_path##*/} needs an upstream port"
      return 1
    fi
  fi
  {
    printf "%s\n" "$meta_block"
    sed -e "s#{{SERVER_NAME}}#${server_name_value}#g" \
      -e "s#{{PROJECT_ROOT}}#${project_path}#g" \
      -e "s#{{DOC_ROOT}}#${doc_root}#g" \
      -e "s#{{ACME_ROOT}}#${acme_root}#g" \
      -e "s#{{PROJECT_NAME}}#${project}#g" \
      -e "s#{{PHP_VERSION}}#${php_version}#g" \
      -e "s#{{PHP_SOCKET_PROJECT}}#${php_socket_project}#g" \
      -e "s#{{APP_PORT}}#${app_port}#g" \
      -e "s#{{APP_ROUTES_FILE}}#$(app_routes_file "$domain")#g" \
      -e "s#{{REDIRECT_TARGET}}#${redirect_target//&/\\&}#g" \
      -e "s#{{REDIRECT_CODE}}#${redirect_code}#g" \
      -e "s#{{REDIRECT_SUFFIX}}#${redirect_suffix}#g" \
      -e "s#{{UPSTREAM_PORT}}#${upstream_port}#g" \
      -e "s#{{UPSTREAM_PATH}}#${upstream_path:-/}#g" \
      -e "s#{{WEBSOCKETS}}#${websockets}#g" \
      -e "s#{{APACHE_PORT}}#${SIMAI_APACHE_PORT:-8088}#g" "$template_path"
  } > "$site_available"
  local frame_tmp
  frame_tmp=$(mktemp)
  if ! site_frame_policy_render_file "$site_available" "$frame_tmp" "$frame_policy"; then
    rm -f "$frame_tmp"
    restore_nginx_backup "$site_available" "$site_enabled" "$backup"
    return 1
  fi
  mv "$frame_tmp" "$site_available"
  if ! site_redirects_apply "$domain" "$site_available" || ! site_paths_allow_apply "$domain" "$site_available"; then
    restore_nginx_backup "$site_available" "$site_enabled" "$backup"
    return 1
  fi
  ln -sf "$site_available" "$site_enabled"
  if [[ -f /etc/nginx/sites-enabled/default ]]; then
    rm -f /etc/nginx/sites-enabled/default
  fi
  if [[ -n "$ssl_cert" && -n "$ssl_key" ]]; then
    local ssl_listen
    ssl_listen=$(nginx_https_listen_directives)
    SSL_CERT="$ssl_cert" SSL_KEY="$ssl_key" SSL_CHAIN="$ssl_chain" SSL_HSTS="$ssl_hsts" SSL_REDIRECT="$ssl_redirect" SSL_LISTEN="$ssl_listen" perl -0pi -e '
      my $listen   = $ENV{SSL_LISTEN} // "    listen 443 ssl;";
      $listen .= "\n" unless $listen =~ /\n\z/;
      my $cert     = $ENV{SSL_CERT} // "";
      my $key      = $ENV{SSL_KEY} // "";
      my $chain    = $ENV{SSL_CHAIN} // "";
      my $hsts     = lc($ENV{SSL_HSTS} // "no");
      my $redirect = lc($ENV{SSL_REDIRECT} // "no");

      sub insert_before_server_closing {
        my ($block) = @_;
        $block .= "\n" unless $block =~ /\n\z/;
        if ($_ =~ s/(\n}\s*\z)/"\n$block$1"/se) {
          return;
        }
        $_ .= "\n$block\n";
      }

      if ($cert && $key) {
        if ($_ !~ /listen\s+443\s+ssl\b/) {
          if ($_ =~ s/(^[ \t]*listen\s+80[^\n]*;[ \t]*\n)/$1$listen/m) {
          } elsif ($_ =~ s/(^[ \t]*server_name\s+.*;[ \t]*\n)/$1$listen/m) {
          } else {
            insert_before_server_closing($listen);
          }
        }

        if ($_ =~ /ssl_certificate\s+/) {
          s/(ssl_certificate\s+).*/${1}$cert;/;
        } else {
          insert_before_server_closing("    ssl_certificate $cert;");
        }

        if ($_ =~ /ssl_certificate_key\s+/) {
          s/(ssl_certificate_key\s+).*/${1}$key;/;
        } else {
          insert_before_server_closing("    ssl_certificate_key $key;");
        }

        if (length $chain) {
          if ($_ =~ /ssl_trusted_certificate\s+/) {
            s/(ssl_trusted_certificate\s+).*/${1}$chain;/;
          } else {
            insert_before_server_closing("    ssl_trusted_certificate $chain;");
          }
        }

        if ($hsts eq "yes" && $_ !~ /Strict-Transport-Security/) {
          insert_before_server_closing("    add_header Strict-Transport-Security \"max-age=31536000\" always;");
        }

        if ($redirect eq "yes" && $_ !~ /simai-ssl-redirect/) {
          my $block = "    # simai-ssl-redirect-start\n    if (\$scheme != \"https\") { return 301 https://\$host\$request_uri; }\n    # simai-ssl-redirect-end";
          insert_before_server_closing($block);
        }
      }
    ' "$site_available" || { restore_nginx_backup "$site_available" "$site_enabled" "$backup"; return 1; }
    if grep -q '\\\$scheme' "$site_available" || grep -q '\\"https\\"' "$site_available"; then
      error "nginx SSL config contains escaped literals; aborting"
      restore_nginx_backup "$site_available" "$site_enabled" "$backup"
      return 1
    fi
  fi
  ensure_nginx_catchall
  ensure_nginx_static_maps
  ensure_nginx_mime_types
  ensure_nginx_gzip
  if [[ "$web_backend" == apache ]]; then
    if ! apache_site_render "$domain" "$project" "$doc_root" "$php_version" "$php_socket_project" "$host_mode" "$wildcard_domain" || ! apache_reload; then
      restore_nginx_backup "$site_available" "$site_enabled" "$backup"
      return 1
    fi
  fi
  local nginx_test_output
  if ! nginx_test_output=$(nginx -t 2>&1); then
    echo "$nginx_test_output" >>"$LOG_FILE"
    local failure_ts
    failure_ts=$(date +%Y%m%d%H%M%S)
    if [[ -n "$backup" && -f "$site_available" ]]; then
      cp -p "$site_available" "${site_available}.failed.${failure_ts}" >>"$LOG_FILE" 2>&1 || true
    fi
    error "$(printf "nginx config test failed:\n%s" "$(echo "$nginx_test_output" | tail -n 8)")"
    restore_nginx_backup "$site_available" "$site_enabled" "$backup"
    return 1
  fi
  echo "$nginx_test_output" >>"$LOG_FILE"
  os_svc_reload_or_restart nginx || true
  if [[ "$web_backend" == nginx ]] && declare -F apache_site_remove >/dev/null; then
    apache_site_remove "$project"  # back from Apache mode
  fi
}

site_runtime_disable_pool() {
  local php_version="$1" socket_project="$2"
  local pool="/etc/php/${php_version}/fpm/pool.d/${socket_project}.conf"
  local disabled
  disabled=$(site_runtime_pool_disabled_path "$php_version" "$socket_project")
  if [[ -f "$pool" ]]; then
    mv "$pool" "$disabled"
    os_svc_reload_or_restart "php${php_version}-fpm" || true
    echo "disabled"
    return 0
  fi
  if [[ -f "$disabled" ]]; then
    echo "disabled"
    return 0
  fi
  echo "missing"
}

site_runtime_enable_pool() {
  local php_version="$1" socket_project="$2"
  local pool="/etc/php/${php_version}/fpm/pool.d/${socket_project}.conf"
  local disabled
  disabled=$(site_runtime_pool_disabled_path "$php_version" "$socket_project")
  if [[ -f "$disabled" ]]; then
    mv "$disabled" "$pool"
    os_svc_reload_or_restart "php${php_version}-fpm" || true
    echo "enabled"
    return 0
  fi
  if [[ -f "$pool" ]]; then
    echo "enabled"
    return 0
  fi
  echo "missing"
}

site_runtime_disable_cron() {
  local slug="$1"
  local cron_file disabled
  cron_file=$(cron_site_file_path "$slug")
  disabled=$(site_runtime_cron_disabled_path "$slug")
  if [[ -f "$cron_file" ]]; then
    mv "$cron_file" "$disabled"
    reload_cron_daemon
    echo "disabled"
    return 0
  fi
  if [[ -f "$disabled" ]]; then
    echo "disabled"
    return 0
  fi
  echo "missing"
}

site_runtime_enable_cron() {
  local slug="$1"
  local cron_file disabled
  cron_file=$(cron_site_file_path "$slug")
  disabled=$(site_runtime_cron_disabled_path "$slug")
  if [[ -f "$disabled" ]]; then
    mv "$disabled" "$cron_file"
    reload_cron_daemon
    echo "enabled"
    return 0
  fi
  if [[ -f "$cron_file" ]]; then
    echo "enabled"
    return 0
  fi
  echo "missing"
}

ensure_project_permissions() {
  local project_path="$1"
  chown -R "$SIMAI_USER":"$SIMAI_WEB_GROUP" "$project_path"
  # Isolated sites: other site users must not even enter the project root.
  [[ "$SIMAI_WEB_GROUP" != "www-data" ]] && chmod o-rwx "$project_path"
  if [[ -d "$project_path/storage" || -d "$project_path/bootstrap/cache" ]]; then
    find "$project_path/storage" "$project_path/bootstrap/cache" -type d -print0 2>/dev/null | xargs -0 -r chmod 775 || true
  fi
}

require_laravel_structure() {
  local project_path="$1"
  if [[ ! -f "$project_path/artisan" ]]; then
    error "artisan not found in ${project_path}; is this a Laravel project?"
    return 1
  fi
}

create_placeholder_if_missing() {
  local project_path="$1"
  local public_index="${project_path}/public/index.php"
  if [[ -f "$public_index" ]]; then
    return
  fi
  mkdir -p "${project_path}/public"
  cat >"$public_index" <<'EOF'
<?php
http_response_code(200);
echo "Placeholder: site is configured.";
EOF
}

create_static_placeholder_if_missing() {
  local project_path="$1"
  local public_index="${project_path}/public/index.html"
  if [[ -f "$public_index" ]]; then
    return
  fi
  mkdir -p "${project_path}/public"
  cat >"$public_index" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Static site</title>
</head>
<body>
  <h1>It works</h1>
  <p>Static site is configured.</p>
</body>
</html>
EOF
}

remove_nginx_site() {
  local domain="$1"
  local site_available="/etc/nginx/sites-available/${domain}.conf"
  local site_enabled="/etc/nginx/sites-enabled/${domain}.conf"
  local backup=""
  if [[ -f "$site_available" ]]; then
    backup=$(mktemp "/tmp/simai-nginx-${domain}.XXXX.conf")
    cp -p "$site_available" "$backup" >>"$LOG_FILE" 2>&1 || backup=""
  fi
  local project="" custom=""
  [[ -f "$site_available" ]] && project=$(sed -n 's/^# simai-project: *//p' "$site_available" | head -n1)
  [[ "$project" =~ ^[a-z0-9-]+$ ]] && custom="${SIMAI_CUSTOM_NGINX_DIR:-/etc/nginx/simai-custom}/${project}.conf"
  rm -f "$site_enabled" "$site_available"
  if command -v nginx >/dev/null 2>&1; then
    if ! nginx -t >>"$LOG_FILE" 2>&1; then
      warn "nginx test failed after removing ${domain}"
      if [[ -n "$backup" && -f "$backup" ]]; then
        cp -p "$backup" "$site_available" >>"$LOG_FILE" 2>&1 || true
        ln -sf "$site_available" "$site_enabled"
        rm -f -- "$backup"
      fi
      return 1
    fi
  os_svc_reload nginx || true
  fi
  [[ -z "$custom" ]] || rm -f -- "$custom"  # the site's own directives go with it
  # A database browser of the site closes with it.
  if [[ "$project" =~ ^[a-z0-9-]+$ ]] && declare -F db_browser_teardown >/dev/null; then
    db_browser_teardown "$project"
  fi
  # So does its temporary link.
  if [[ "$project" =~ ^[a-z0-9-]+$ ]] && declare -F preview_teardown >/dev/null; then
    preview_teardown "$project"
  fi
  if [[ "$project" =~ ^[a-z0-9-]+$ ]] && declare -F apache_site_remove >/dev/null; then
    apache_site_remove "$project"
  fi
  [[ -z "$backup" ]] || rm -f -- "$backup"
}

nginx_supports_ssl_reject_handshake() {
  local version
  version=$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')
  [[ -n "$version" ]] || return 1
  [[ "$(printf '%s\n%s\n' 1.19.4 "$version" | sort -V | head -n1)" == 1.19.4 ]]
}

# nginx 1.25.1 moved HTTP/2 from the listen parameter (now deprecated and
# warned about) to the per-server `http2` directive.
nginx_supports_http2_directive() {
  local version
  version=$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')
  [[ -n "$version" ]] || return 1
  [[ "$(printf '%s\n%s\n' 1.25.1 "$version" | sort -V | head -n1)" == 1.25.1 ]]
}

# The HTTPS listener with HTTP/2 in the form this nginx understands.
nginx_https_listen_directives() {
  if nginx_supports_http2_directive; then
    printf '    listen 443 ssl;\n    http2 on;\n'
  else
    printf '    listen 443 ssl http2;\n'
  fi
}

# Brings a config rendered by an earlier release up to the current defaults
# in place: HTTP/2 on the HTTPS listener and X-Content-Type-Options. Prints
# what changed ("http2, nosniff"), nothing if the file is current. The
# previous file is kept as <cfg>.bak.<timestamp> and put back when nginx -t
# rejects the result; the caller reloads nginx.
site_nginx_hardening_upgrade() {
  local cfg="$1" backup changed http2_directive=no
  [[ -f "$cfg" ]] || return 1
  nginx_supports_http2_directive && http2_directive=yes
  backup=$(mktemp) || return 1
  cp -p "$cfg" "$backup" || { rm -f -- "$backup"; return 1; }
  changed=$(SIMAI_HTTP2_DIRECTIVE="$http2_directive" perl -0 -e '
      local $/; my $c = <STDIN>; my @done;
      if ($c =~ /^[ \t]*listen\s+443\s+ssl\b/m) {
        if ($ENV{SIMAI_HTTP2_DIRECTIVE} eq "yes") {
          $c =~ s/^([ \t]*listen\s+443\s+ssl)\s+http2;/$1;/mg;
          if ($c !~ /^[ \t]*http2\s+on\s*;/m
            && $c =~ s/^([ \t]*)(listen\s+443\s+ssl\b[^\n]*;[ \t]*\n)/$1$2$1http2 on;\n/m) {
            push @done, "http2";
          }
        } elsif ($c !~ /^[ \t]*listen\s+443\s+ssl\b[^;\n]*\bhttp2\b/m
          && $c !~ /^[ \t]*http2\s+on\s*;/m) {
          push @done, "http2" if $c =~ s/^([ \t]*listen\s+443\s+ssl)\s*;/$1 http2;/mg;
        }
      }
      if ($c !~ /X-Content-Type-Options/) {
        my $h = "    add_header X-Content-Type-Options \"nosniff\" always;\n";
        if ($c =~ s/^([ \t]*# simai-frame-policy-end[ \t]*\n)/$1$h/m
          || $c =~ s/^([ \t]*error_log\s[^\n]*;[ \t]*\n)/$1$h/m) {
          $c =~ s/^([ \t]+)(add_header\s+Cache-Control\s+"public, immutable";[ \t]*\n)/$1$2$1add_header X-Content-Type-Options "nosniff" always;\n/mg;
          push @done, "nosniff";
        }
      }
      print STDERR join(" ", @done);
      print $c;
    ' <"$backup" 2>&1 >"$cfg") || changed=""
  if [[ -z "$changed" ]] || cmp -s "$cfg" "$backup"; then
    cp -p "$backup" "$cfg"
    changed=""
  elif ! nginx -t >>"$LOG_FILE" 2>&1; then
    cp -p "$backup" "$cfg"
    warn "nginx -t failed after adding ${changed} to ${cfg}; previous config restored"
    rm -f -- "$backup"
    return 1
  fi
  if [[ -n "$changed" ]]; then
    cp -p "$backup" "${cfg}.bak.$(date +%Y%m%d%H%M%S)" || true
    printf '%s\n' "${changed// /, }"
  fi
  rm -f -- "$backup"
  return 0
}

nginx_catchall_ssl_directives() {
  if nginx_supports_ssl_reject_handshake; then
    printf '    ssl_reject_handshake on;\n'
    return 0
  fi
  # nginx < 1.19.4 (Ubuntu 22.04) needs a certificate to answer TLS at all.
  local dir="/etc/nginx/simai-catchall"
  if [[ ! -s "${dir}/cert.pem" || ! -s "${dir}/key.pem" ]]; then
    install -d -m 0700 -o root -g root "$dir" || return 1
    openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -subj "/CN=invalid" \
      -keyout "${dir}/key.pem" -out "${dir}/cert.pem" >>"$LOG_FILE" 2>&1 || return 1
    chmod 0600 "${dir}/key.pem"
  fi
  printf '    ssl_certificate %s/cert.pem;\n    ssl_certificate_key %s/key.pem;\n' "$dir" "$dir"
}

nginx_catchall_http_block() {
  cat <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    return 444;
}
EOF
}

# Unknown Host headers and bare-IP requests are dropped on both ports, so the
# first TLS site is never served for a foreign or missing Host.
# --- redirects --------------------------------------------------------------
# Path redirects live in /etc/simai-env/sites/<domain>/redirects (one
# "<code> <from> <to>" per line) and are rendered into the site config inside
# a managed block, so every re-render (ssl install, renew) keeps them.

site_redirect_target_valid() {
  # No spaces, quotes, ';', '$' or '\': the target is written into nginx.
  local to="$1" path_re='^/[A-Za-z0-9._~/?=&%+-]{0,300}$'
  local url_re='^https?://[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?(/[A-Za-z0-9._~/?=&%+-]{0,300})?$'
  [[ "$to" =~ $path_re || "$to" =~ $url_re ]]
}

site_redirect_from_valid() {
  [[ "$1" =~ ^/[A-Za-z0-9._~/-]{0,300}$ ]]
}

site_redirects_file() {
  echo "$(site_sites_config_dir)/$1/redirects"
}

site_proxy_env_get() {
  sed -n "s/^${2}=//p" "$(site_sites_config_dir)/$1/proxy.env" 2>/dev/null | tail -n1
}

# The upstream of a proxy site is a port on 127.0.0.1, never 80/443 (nginx itself).
site_proxy_port_valid() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 && $1 != 80 && $1 != 443 ))
}

site_proxy_path_valid() {
  [[ "$1" =~ ^/[A-Za-z0-9._~/-]{0,200}$ && "$1" != *..* ]]
}

site_redirect_env_get() {
  sed -n "s/^${2}=//p" "$(site_sites_config_dir)/$1/redirect.env" 2>/dev/null | tail -n1
}

site_redirects_apply() {
  local domain="$1" cfg="$2" file block="" code from to tmp
  file=$(site_redirects_file "$domain")
  if [[ -s "$file" ]]; then
    while read -r code from to; do
      [[ -z "$code" ]] && continue
      [[ "$code" =~ ^30[1278]$ ]] && site_redirect_from_valid "$from" && site_redirect_target_valid "$to" || { error "Invalid redirect entry in ${file}: ${code} ${from} ${to}"; return 1; }
      # The query string travels with the redirect unless the target sets one.
      local args='$is_args$args'
      [[ "$to" == *\?* ]] && args=""
      block+="    location = ${from} { return ${code} ${to}${args}; }"$'\n'
    done <"$file"
  fi
  tmp=$(mktemp) || return 1
  BLOCK="$block" awk '
    /# simai-redirects-begin/ {skip = 1; next}
    /# simai-redirects-end/ {skip = 0; next}
    skip {next}
    !done && ENVIRON["BLOCK"] != "" && /^[ \t]*location / {
      printf "    # simai-redirects-begin (site redirect-add)\n%s    # simai-redirects-end\n", ENVIRON["BLOCK"]
      done = 1
    }
    {print}
  ' "$cfg" >"$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" >"$cfg" && rm -f "$tmp"
}

# --- path allowlist ------------------------------------------------------------
# /etc/simai-env/sites/<domain>/paths-allow lists the only paths a site serves
# (exact files such as /runner.html, prefixes ending in /); everything else
# answers 404. ACME challenges always pass.

site_paths_allow_file() {
  echo "$(site_sites_config_dir)/$1/paths-allow"
}

site_paths_allow_apply() {
  local domain="$1" cfg="$2" file entry alt="" tmp
  file=$(site_paths_allow_file "$domain")
  if [[ -s "$file" ]]; then
    while read -r entry; do
      [[ -z "$entry" ]] && continue
      [[ "$entry" =~ ^/[A-Za-z0-9._~/-]{1,200}$ ]] || { error "Invalid allowed path in ${file}: ${entry}"; return 1; }
      entry="${entry#/}"
      entry="${entry//./\\.}"
      [[ "$entry" == */ ]] || entry="${entry}\$"
      alt+="${alt:+|}${entry}"
    done <"$file"
  fi
  tmp=$(mktemp) || return 1
  BLOCK="$alt" awk '
    /# simai-paths-allow-begin/ {skip = 1; next}
    /# simai-paths-allow-end/ {skip = 0; next}
    skip {next}
    !done && ENVIRON["BLOCK"] != "" && /^[ \t]*location / {
      printf "    # simai-paths-allow-begin (site paths-allow)\n    location ~ \"^/(?!(?:%s|\\.well-known/acme-challenge/))\" {\n        return 404;\n    }\n    # simai-paths-allow-end\n", ENVIRON["BLOCK"]
      done = 1
    }
    {print}
  ' "$cfg" >"$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" >"$cfg" && rm -f "$tmp"
}

# http-level maps used by the static template: HTML revalidates on every
# visit, file names carrying a content hash (12+ hex digits) are immutable for
# a year, other files revalidate after ten minutes (ETag/Last-Modified).
ensure_nginx_static_maps() {
  local conf=/etc/nginx/conf.d/simai-static.conf
  grep -qs 'simai-static-v2' "$conf" && return 0
  [[ -d /etc/nginx/conf.d ]] || return 0
  cat >"$conf" <<'EOF'
# simai-static-v2 (managed by simai-env)
map $sent_http_content_type $simai_static_html {
    ~*text/html 1;
    default     0;
}
map "$simai_static_html:$uri" $simai_static_cache_control {
    "~^1:"                                   "no-cache";
    "~*^0:.*[.-][0-9a-f]{12,}\.[a-z0-9]+$"   "public, max-age=31536000, immutable";
    default                                  "public, max-age=600";
}
EOF
  chmod 0644 "$conf"
}

# ES modules (.mjs) are JavaScript; browsers refuse to run a module served as
# application/octet-stream, which is what the stock mime.types of older nginx
# gives them. A second `types` block at http level adds to mime.types.
ensure_nginx_mime_types() {
  local conf=/etc/nginx/conf.d/simai-mime.conf
  [[ -d /etc/nginx/conf.d ]] || return 0
  if grep -Eqs '[[:space:]]mjs[[:space:];]' /etc/nginx/mime.types; then
    rm -f "$conf"
    return 0
  fi
  grep -qs 'simai-mime-v1' "$conf" && return 0
  cat >"$conf" <<'EOF'
# simai-mime-v1 (managed by simai-env)
types {
    text/javascript mjs;
}
EOF
  chmod 0644 "$conf"
}

# Stock nginx.conf on Ubuntu has `gzip on` but compresses only text/html.
# Add the text asset types at http level, writing only directives nginx.conf
# does not set itself (a duplicate fails nginx -t). The performance baseline
# (self perf-apply) carries its own gzip set and replaces this file.
ensure_nginx_gzip() {
  local conf=/etc/nginx/conf.d/simai-gzip.conf main=/etc/nginx/nginx.conf
  [[ -d /etc/nginx/conf.d ]] || return 0
  if [[ -f "$(perf_nginx_conf_path 2>/dev/null || echo /etc/nginx/conf.d/99-simai-performance.conf)" ]]; then
    rm -f "$conf"
    return 0
  fi
  grep -qs 'simai-gzip-v1' "$conf" && return 0
  local d line body=""
  for line in "gzip_vary on;" "gzip_proxied any;" "gzip_comp_level 5;" "gzip_min_length 1024;" \
    "gzip_types text/css application/javascript text/javascript application/json image/svg+xml;"; do
    d=${line%% *}
    grep -Eqs "^[[:space:]]*${d}[[:space:]]" "$main" && continue
    body+="${line}"$'\n'
  done
  [[ -n "$body" ]] || { rm -f "$conf"; return 0; }
  printf '# simai-gzip-v1 (managed by simai-env)\n%s' "$body" >"$conf"
  chmod 0644 "$conf"
}

ensure_nginx_catchall() {
  local catchall_avail="/etc/nginx/sites-available/000-catchall.conf"
  local catchall_enabled="/etc/nginx/sites-enabled/000-catchall.conf"
  if [[ -f "$catchall_avail" && -L "$catchall_enabled" ]] && grep -q 'simai-catchall-v2' "$catchall_avail"; then
    return 0
  fi
  local ssl_directives=""
  ssl_directives=$(nginx_catchall_ssl_directives 2>/dev/null) || ssl_directives=""
  {
    if [[ -n "$ssl_directives" ]]; then
      printf '# simai-catchall-v2\n'
    fi
    nginx_catchall_http_block
    if [[ -n "$ssl_directives" ]]; then
      printf '\nserver {\n    listen 443 ssl default_server;\n    server_name _;\n%s\n    return 444;\n}\n' "$ssl_directives"
    fi
  } >"$catchall_avail"
  ln -sf "$catchall_avail" "$catchall_enabled"
  if [[ -n "$ssl_directives" ]] && command -v nginx >/dev/null 2>&1 && ! nginx -t >>"$LOG_FILE" 2>&1; then
    warn "HTTPS catch-all was rejected by nginx -t; keeping the HTTP-only catch-all"
    nginx_catchall_http_block >"$catchall_avail"
  fi
  return 0
}

remove_php_pools() {
  local project="$1"
  if ! validate_project_slug "$project"; then
    return 1
  fi
  shopt -s nullglob
  local pools=(/etc/php/*/fpm/pool.d/"${project}.conf")
  local versions=()
  for pool in "${pools[@]:-}"; do
    rm -f "$pool"
    local ver
    ver=$(echo "$pool" | awk -F'/' '{print $4}')
    versions+=("$ver")
  done
  shopt -u nullglob
  for v in $(printf "%s\n" "${versions[@]}" | sort -u); do
  os_svc_reload_or_restart "php${v}-fpm" || true
  done
}

backup_file() {
  local path="$1"
  if [[ -f "$path" ]]; then
    local ts backup
    ts=$(date +%Y%m%d%H%M%S)
    backup="${path}.bak.${ts}"
    if cp -p "$path" "$backup" >>"$LOG_FILE" 2>&1; then
      info "Backed up ${path} to ${backup}"
    else
      warn "Failed to backup ${path}"
    fi
  fi
}

restore_nginx_backup() {
  local site_available="$1" site_enabled="$2" backup="$3"
  if [[ -n "$backup" && -f "$backup" ]]; then
    if cp -p "$backup" "$site_available" >>"$LOG_FILE" 2>&1; then
      info "Restored nginx config from backup ${backup}"
      ln -sf "$site_available" "$site_enabled"
      if nginx -t >>"$LOG_FILE" 2>&1; then
        os_svc_reload_or_restart nginx || true
      else
        warn "nginx config still invalid after restore; check ${site_available}"
      fi
    else
      warn "Failed to restore nginx config from backup ${backup}"
    fi
  else
    rm -f "$site_available" "$site_enabled"
    warn "Removed generated nginx config due to failure"
  fi
}

reload_cron_daemon() {
  ensure_cron_service
  if os_svc_has_unit cron; then
    os_svc_restart cron || true
  fi
}

ensure_cron_service() {
  if ! os_svc_has_unit cron; then
    warn "cron service not found. Install cron package and enable/start the service."
    return
  fi
  if os_svc_is_active cron; then
    return
  fi
  os_svc_enable_now cron || os_svc_restart cron || true
  if ! os_svc_is_active cron; then
    warn "cron service is inactive; ensure cron is installed and enabled."
  fi
}

ensure_project_cron_entries() {
  local project="$1" project_path="$2" php_version="$3" profile_id="$4"
  shift 4 || true
  local entries=("$@")
  if [[ "${profile_id}" == "static" || "${profile_id}" == "alias" ]]; then
    return 0
  fi
  if [[ ${#entries[@]} -eq 0 ]]; then
    return 0
  fi
  if ! validate_project_slug "$project"; then
    return 1
  fi
  if ! validate_path "$project_path"; then
    return 1
  fi
  if [[ "$php_version" == "none" ]]; then
    warn "Profile ${profile_id} requested cron entries but PHP runtime is none; skipping cron creation"
    return 0
  fi

  cron_site_write "${project}.invalid" "$project" "$profile_id" "$project_path" "$php_version"
}

nginx_patch_php_socket() {
  local domain="$1" new_php="$2" socket_project="$3"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  if [[ ! -f "$cfg" ]]; then
    error "nginx config not found for ${domain} at ${cfg}"
    return 1
  fi
  backup_file "$cfg"
  local new_socket="/run/php/php${new_php}-fpm-${socket_project}.sock"
  local pattern="/run/php/php[0-9.]+-fpm-${socket_project}\\.sock"
  SOCKET_PATTERN="$pattern" NEW_SOCKET="$new_socket" \
    perl -0pi -e 's#$ENV{SOCKET_PATTERN}#$ENV{NEW_SOCKET}#g' "$cfg"
  if grep -q "^# simai-php:" "$cfg"; then
    NEW_PHP="$new_php" \
      perl -0pi -e 's/^# simai-php: .*/# simai-php: $ENV{NEW_PHP}/m' "$cfg"
  else
    if grep -q "^# simai-root:" "$cfg"; then
      NEW_PHP="$new_php" \
        perl -0pi -e 's/(# simai-root:.*\n)/${1}# simai-php: $ENV{NEW_PHP}\n/' "$cfg"
    else
      NEW_PHP="$new_php" \
        perl -0pi -e 's/(# simai-project:.*\n)/${1}# simai-php: $ENV{NEW_PHP}\n/' "$cfg"
    fi
  fi
  if ! grep -q "${new_socket}" "$cfg"; then
    error "Failed to update PHP socket to ${new_socket} in ${cfg}"
    return 1
  fi
  if declare -F apache_site_patch_socket >/dev/null; then
    local project
    project=$(sed -n 's/^# simai-project: *//p' "$cfg" | head -n1)
    [[ ! "$project" =~ ^[a-z0-9-]+$ ]] || apache_site_patch_socket "$project" "$new_php" "$socket_project" || return 1
  fi
}

remove_cron_file() {
  local slug="$1" domain_check="${2:-}"
  if ! validate_project_slug "$slug"; then
    return 1
  fi
  local cron_file
  cron_file=$(cron_site_file_path "$slug")
  if [[ ! -f "$cron_file" ]]; then
    warn "Cron file not found: ${cron_file}"
    return 0
  fi
  local head
  head=$(head -n 20 "$cron_file" 2>/dev/null || true)
  if ! echo "$head" | grep "^# simai-managed: yes" >/dev/null; then
    warn "Refusing to delete non-simai cron file: ${cron_file}"
    return 1
  fi
  if ! echo "$head" | grep "^# simai-slug: ${slug}" >/dev/null; then
    warn "Refusing to delete cron file with mismatched slug: ${cron_file}"
    return 1
  fi
  if [[ -n "$domain_check" ]] && ! echo "$head" | grep "^# simai-domain: ${domain_check}" >/dev/null; then
    warn "Refusing to delete cron file: domain mismatch for ${cron_file}"
    return 1
  fi
  rm -f "$cron_file"
  reload_cron_daemon
  info "Removed cron file ${cron_file}"
}

remove_queue_unit() {
  local project="$1"
  if ! validate_project_slug "$project"; then
    return 1
  fi
  local unit removed=0
  # Includes additional workers declared by the application manifest.
  for unit in /etc/systemd/system/laravel-queue-"${project}".service /etc/systemd/system/laravel-queue-"${project}"-*.service; do
    [[ -f "$unit" ]] || continue
    os_svc_disable_now "$(basename "$unit")" || true
    rm -f "$unit"
    removed=1
    info "Removed queue unit $(basename "$unit")"
  done
  (( removed )) && os_svc_daemon_reload || true
}

remove_php_pool_version() {
  local project="$1" version="$2"
  if ! validate_project_slug "$project"; then
    return 1
  fi
  local pool="/etc/php/${version}/fpm/pool.d/${project}.conf"
  if [[ -f "$pool" ]]; then
    rm -f "$pool"
    os_svc_reload_or_restart "php${version}-fpm" || true
  fi
}

remove_project_files() {
  local path="$1"
  if [[ -z "$path" || "$path" == "/" ]]; then
    warn "Skip removing dangerous path: ${path:-<empty>}"
    return 1
  fi
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    warn "Project path does not exist, nothing to remove: ${path}"
    return 0
  fi
  if ! validate_path "$path"; then
    warn "Refusing to remove invalid project path: ${path}"
    return 1
  fi
  if [[ "$path" != "$WWW_ROOT/"* || "$path" == "$WWW_ROOT" ]]; then
    warn "Refusing to remove path outside managed web root ${WWW_ROOT}: ${path}"
    return 1
  fi
  if [[ -L "$path" ]]; then
    warn "Refusing to remove symlink project path: ${path}"
    return 1
  fi
  local resolved_root resolved_path
  resolved_root=$(readlink -f "$WWW_ROOT" 2>/dev/null || true)
  resolved_path=$(readlink -f "$path" 2>/dev/null || true)
  if [[ -z "$resolved_root" || -z "$resolved_path" || "$resolved_path" != "$resolved_root/"* ]]; then
    warn "Refusing to remove path outside resolved managed web root: ${path}"
    return 1
  fi
  rm -rf --one-file-system "$path"
}

install_healthcheck() {
  local doc_root="$1"
  if [[ ! -f "$HEALTHCHECK_TEMPLATE" ]]; then
    warn "Healthcheck template not found at ${HEALTHCHECK_TEMPLATE}"
    return
  fi
  mkdir -p "$doc_root"
  cp "$HEALTHCHECK_TEMPLATE" "$doc_root/healthcheck.php"
}

# Render canonical nginx metadata block (metadata v1).
# shellcheck disable=SC2154,SC2034 # dynamic assoc keys populated for callers
site_nginx_metadata_parse() {
  local file="$1" out_name="$2"
  [[ ! -f "$file" ]] && return 1
  local -n out="$out_name"
  local found=0
  while IFS= read -r line; do
    [[ "$line" =~ ^\#\ simai-([a-z-]+):[[:space:]]*(.*)$ ]] || continue
    found=1
    local key="${BASH_REMATCH[1]}"
    local val="${BASH_REMATCH[2]}"
    case "$key" in
      managed) out[managed]="$val" ;;
      meta-version) out[meta_version]="$val" ;;
      domain) out[domain]="$val" ;;
      slug) out[slug]="$val" ;;
      profile) out[profile]="$val" ;;
      root) out[root]="$val" ;;
      project) out[project]="$val" ;;
      php) out[php]="$val" ;;
      target) out[target]="$val" ;;
      php-socket-project) out[php_socket_project]="$val" ;;
      nginx-template) out[nginx_template]="$val" ;;
      ssl) out[ssl]="$val" ;;
      public-dir) out[public_dir]="$val" ;;
      host-mode) out[host_mode]="$val" ;;
      wildcard-domain) out[wildcard_domain]="$val" ;;
      frame-policy) out[frame_policy]="$val" ;;
      updated-at) out[updated_at]="$val" ;;
    esac
  done <"$file"
  [[ $found -eq 1 ]] || return 1
  return 0
}

nginx_safe_write_config() {
  local cfg_path="$1" content="$2"
  local dir backup tmp
  dir=$(dirname "$cfg_path")
  mkdir -p "$dir"
  tmp=$(mktemp)
  printf "%s" "$content" >"$tmp"
  backup=""
  if [[ -f "$cfg_path" ]]; then
    backup="${cfg_path}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p "$cfg_path" "$backup"
  fi
  mv "$tmp" "$cfg_path"
  if ! nginx -t >>"$LOG_FILE" 2>&1; then
    error "nginx config test failed; restoring ${backup:-previous} for ${cfg_path}"
    if [[ -n "$backup" && -f "$backup" ]]; then
      mv "$backup" "$cfg_path"
    fi
    return 1
  fi
  os_svc_reload nginx || warn "nginx reload failed after updating ${cfg_path}"
  return 0
}

site_nginx_metadata_upsert() {
  local cfg="$1" domain="$2" slug="$3" profile="$4" root="$5" project="$6" php="$7" ssl="$8" updated_at="$9" target="${10}" socket_project="${11}" template="${12}" public_dir="${13}" host_mode="${14-}" wildcard_domain="${15-}" frame_policy="${16-}"
  declare -A parsed=()
  if site_nginx_metadata_parse "$cfg" parsed; then
    [[ -z "$domain" ]] && domain="${parsed[domain]}"
    [[ -z "$slug" ]] && slug="${parsed[slug]}"
    [[ -z "$profile" ]] && profile="${parsed[profile]}"
    [[ -z "$root" ]] && root="${parsed[root]}"
    [[ -z "$project" ]] && project="${parsed[project]}"
    [[ -z "$php" ]] && php="${parsed[php]}"
    [[ -z "$ssl" ]] && ssl="${parsed[ssl]}"
    [[ -z "$target" ]] && target="${parsed[target]}"
    [[ -z "$socket_project" ]] && socket_project="${parsed[php_socket_project]}"
    [[ -z "$template" ]] && template="${parsed[nginx_template]}"
    if [[ -z "${public_dir+x}" ]]; then
      public_dir="${parsed[public_dir]}"
    fi
    [[ -z "$host_mode" ]] && host_mode="${parsed[host_mode]:-}"
    [[ -z "$wildcard_domain" ]] && wildcard_domain="${parsed[wildcard_domain]:-}"
    [[ -z "$frame_policy" ]] && frame_policy="${parsed[frame_policy]:-}"
  fi
  [[ -z "$domain" ]] && domain="$(basename "${cfg%.conf}")"
  [[ -z "$slug" ]] && slug="$(project_slug_from_domain "$domain")"
  [[ -z "$project" ]] && project="$slug"
  [[ -z "$profile" ]] && profile="generic"
  [[ -z "$root" ]] && root="${WWW_ROOT}/${domain}"
  [[ -z "$php" ]] && php="none"
  [[ -z "$ssl" ]] && ssl="unknown"
  [[ -z "$socket_project" ]] && socket_project="$slug"
  [[ -z "$template" ]] && template="$profile"
  if [[ -z "${public_dir+x}" ]]; then
    public_dir="public"
  fi
  [[ -z "$host_mode" ]] && host_mode="standard"
  [[ -z "$frame_policy" ]] && frame_policy="same-origin"
  frame_policy=$(site_frame_policy_normalize "$frame_policy") || return 1
  local block
  block=$(site_nginx_metadata_render "$domain" "$slug" "$profile" "$root" "$project" "$php" "$ssl" "$updated_at" "$target" "$socket_project" "$template" "$public_dir" "$host_mode" "$wildcard_domain" "$frame_policy")
  local body
  body=$(awk 'BEGIN{meta=1}
    {
      if(meta && $0 ~ /^# simai-/) next
      if(meta && $0 ~ /^$/) next
      meta=0
      print
    }' "$cfg" 2>/dev/null || true)
  local new_content="${block}"$'\n'"${body}"
  nginx_safe_write_config "$cfg" "$new_content"
}

site_nginx_template_path_for_id() {
  local template_id="${1:-}"
  case "$template_id" in
    laravel) echo "$NGINX_TEMPLATE" ;;
    generic) echo "$NGINX_TEMPLATE_GENERIC" ;;
    static) echo "$NGINX_TEMPLATE_STATIC" ;;
    alias) echo "${SCRIPT_DIR}/templates/nginx-alias.conf" ;;
    wordpress) echo "${SCRIPT_DIR}/templates/nginx-wordpress.conf" ;;
    bitrix) echo "${SCRIPT_DIR}/templates/nginx-bitrix.conf" ;;
    node) echo "${SCRIPT_DIR}/templates/nginx-node.conf" ;;
    redirect) echo "${SCRIPT_DIR}/templates/nginx-redirect.conf" ;;
    proxy) echo "${SCRIPT_DIR}/templates/nginx-proxy.conf" ;;
    *)
      error "Unsupported nginx template id: ${template_id:-<empty>}"
      return 1
      ;;
  esac
}

ensure_ssl_dir() {
  local domain="$1"
  local dir="/etc/nginx/ssl/${domain}"
  mkdir -p "$dir"
  chmod 750 "$dir"
  chown root:root "$dir"
  echo "$dir"
}

# certbot renews from two places: this cron (with its own --deploy-hook) and
# the distribution's certbot.timer (without one). A deploy hook in
# renewal-hooks reloads nginx after every renewal, whichever ran it.
SITE_SSL_RENEW_STATE="${SIMAI_SSL_RENEW_STATE:-/var/lib/simai-env/ssl-renew}"

# The last renewal of a certificate, for site describe: {at, ok}.
ssl_record_renewal() {
  local name="$1" ok="$2"
  install -d -m 0755 "$SITE_SSL_RENEW_STATE" || return 1
  printf '{"at":"%s","ok":%s}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ok" >"${SITE_SSL_RENEW_STATE}/${name}.json"
}

ensure_certbot_record_hook() {
  local hook=/etc/letsencrypt/renewal-hooks/deploy/simai-record-renewal
  [[ -x "$hook" ]] && return 0
  install -d -m 0755 "$(dirname "$hook")" || return 1
  cat >"$hook" <<EOF || return 1
#!/bin/sh
# simai-env: remember a successful renewal for site describe.
mkdir -p ${SITE_SSL_RENEW_STATE}
printf '{"at":"%s","ok":true}\\n' "\$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"${SITE_SSL_RENEW_STATE}/\$(basename "\$RENEWED_LINEAGE").json"
EOF
  chmod 0755 "$hook"
  # shellcheck disable=SC2034 # read by self_migrate_certbot_hook
  SITE_CERTBOT_RECORD_CREATED=1
}

ensure_certbot_reload_hook() {
  local dir=/etc/letsencrypt/renewal-hooks/deploy hook
  hook="${dir}/simai-reload-nginx"
  ensure_certbot_record_hook || warn "Could not install the certbot renewal record hook"
  [[ -x "$hook" ]] && return 0
  install -d -m 0755 "$dir" || return 1
  printf '#!/bin/sh\n# simai-env: load renewed certificates.\nnginx -t -q && systemctl reload nginx\n' >"$hook" || return 1
  chmod 0755 "$hook"
  # shellcheck disable=SC2034 # read by self_migrate_certbot_hook
  SITE_CERTBOT_HOOK_CREATED=1
}

# Renewals go one certificate at a time through ssl renew-due, so a failed
# renewal is recorded for the certificate it belongs to.
ensure_certbot_cron() {
  local cron_file="/etc/cron.d/simai-certbot"
  ensure_certbot_reload_hook || warn "Could not install the certbot nginx reload hook"
  if grep -qs 'ssl renew-due' "$cron_file"; then
    return 0
  fi
  cat >"$cron_file" <<EOF
SHELL=/bin/bash
# simai-managed: certificate renewal, each result recorded for site describe
0 3,15 * * * root SIMAI_ADMIN_MENU=0 ${SIMAI_ENV_ROOT}/simai-admin.sh ssl renew-due --confirm yes >/dev/null 2>&1
EOF
}

site_ssl_brief() {
  local domain="$1"
  local cert="" key="" type="off" until=""
  local le_cert="/etc/letsencrypt/live/${domain}/fullchain.pem"
  local le_key="/etc/letsencrypt/live/${domain}/privkey.pem"
  local custom_cert="/etc/nginx/ssl/${domain}/fullchain.pem"
  local custom_key="/etc/nginx/ssl/${domain}/privkey.pem"
  if [[ -f "$le_cert" && -f "$le_key" ]]; then
    cert="$le_cert"; key="$le_key"; type="LE"
  elif [[ -f "$custom_cert" && -f "$custom_key" ]]; then
    cert="$custom_cert"; key="$custom_key"; type="custom"
  fi
  if [[ "$type" == "LE" ]]; then
    if ssl_cert_is_staging "$cert"; then
      type="LE-stg"
    fi
  fi
  if [[ -n "$cert" ]]; then
    until=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2 || true)
    [[ -n "$until" ]] && until=$(date -d "$until" +%Y-%m-%d 2>/dev/null || echo "$until")
  fi
  if [[ "$type" == "off" ]]; then
    echo "off"
  elif [[ -n "$until" ]]; then
    echo "${type}:${until}"
  else
    echo "${type}"
  fi
}

site_ssl_meta_is_enabled() {
  local ssl_value="${1:-${SITE_META[ssl]:-none}}"
  case "${ssl_value,,}" in
    on|yes|true|1|letsencrypt|custom|unknown) return 0 ;;
    *) return 1 ;;
  esac
}

ssl_cert_is_staging() {
  local cert="$1"
  if [[ -z "$cert" || ! -f "$cert" ]]; then
    return 1
  fi
  command -v openssl >/dev/null 2>&1 || return 1
  local issuer
  issuer=$(openssl x509 -issuer -noout -in "$cert" 2>/dev/null || true)
  echo "$issuer" | grep -iE '(fake|staging)' >/dev/null
}

site_nginx_is_enabled() {
  local domain="$1"
  local link="/etc/nginx/sites-enabled/${domain}.conf"
  if [[ -L "$link" || -f "$link" ]]; then
    echo "yes"
  else
    echo "no"
  fi
}

site_nginx_healthcheck_endpoint() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  if [[ ! -f "$cfg" ]]; then
    echo "unknown"
    return
  fi
  if grep -qE 'location[[:space:]]*=[[:space:]]*/healthcheck\.php' "$cfg"; then
    echo "/healthcheck.php"
    return
  fi
  if grep -qE 'location[[:space:]]*=[[:space:]]*/healthcheck' "$cfg"; then
    echo "/healthcheck"
    return
  fi
  echo "unknown"
}

site_nginx_ssl_redirect_enabled() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  if [[ ! -f "$cfg" ]]; then
    echo "unknown"
    return
  fi
  if grep -q "simai-ssl-redirect-start" "$cfg"; then
    echo "yes"
    return
  fi
  if grep -qE 'if[[:space:]]*\\(\\$scheme[[:space:]]*!=[[:space:]]*"https"\\)[[:space:]]*\\{[[:space:]]*return[[:space:]]*301' "$cfg"; then
    echo "yes"
    return
  fi
  echo "no"
}

site_nginx_hsts_enabled() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  if [[ ! -f "$cfg" ]]; then
    echo "unknown"
    return
  fi
  if grep -q "simai-ssl-hsts-start" "$cfg"; then
    echo "yes"
    return
  fi
  if grep -q "Strict-Transport-Security" "$cfg"; then
    echo "yes"
    return
  fi
  echo "no"
}

site_expected_nginx_logs() {
  local project="$1"
  echo "/var/log/nginx/${project}.access.log|/var/log/nginx/${project}.error.log"
}

site_cron_file_status() {
  local slug="$1"
  local file="/etc/cron.d/${slug}"
  if [[ -f "$file" ]]; then
    echo "present"
  else
    echo "missing"
  fi
}

site_worker_status() {
  local project="$1"
  local unit="laravel-queue-${project}.service"
  if ! os_svc_has_unit "$unit"; then
    echo "missing"
    return
  fi
  if os_svc_is_active "$unit"; then
    echo "active"
  else
    echo "inactive"
  fi
}

php_single_quote() {
  local raw="${1:-}"
  raw="${raw//\\/\\\\}"
  raw="${raw//\'/\\\'}"
  printf "'%s'" "$raw"
}

wordpress_wp_cli_url() {
  echo "${SIMAI_WORDPRESS_WPCLI_URL:-https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar}"
}

# The toolkit's own WP-CLI: the official phar, checked against the SHA-512
# published next to it, root-owned; /usr/local/bin/wp points to it.
WORDPRESS_WP_CLI_PHAR="/usr/local/lib/simai-env/wp-cli.phar"

# Downloads a URL to a file (curl or wget); 1 when it fails or is empty.
wordpress_fetch() {
  local url="$1" dest="$2" max="${3:-600}"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time "$max" --retry 2 "$url" -o "$dest" 2>>"${LOG_FILE:-/dev/null}" || return 1
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$dest" "$url" 2>>"${LOG_FILE:-/dev/null}" || return 1
  else
    return 1
  fi
  [[ -s "$dest" ]]
}

# Checks a file against a published checksum (the first hex word of the
# checksum file at sum_url, or the value given).
wordpress_checksum_ok() {
  local file="$1" algo="$2" sum_url="$3" want="${4:-}" sum_file have
  if [[ -z "$want" ]]; then
    sum_file=$(mktemp)
    if ! wordpress_fetch "$sum_url" "$sum_file" 60; then
      rm -f "$sum_file"
      warn "Cannot download the published checksum ${sum_url}"
      return 1
    fi
    want=$(grep -Eo '[0-9a-fA-F]{32,128}' "$sum_file" | head -n1 || true)
    rm -f "$sum_file"
  fi
  have=$("${algo}sum" "$file" | awk '{print $1}')
  if [[ -z "$want" || "${have,,}" != "${want,,}" ]]; then
    warn "Checksum mismatch for $(basename "$file") (${algo})"
    return 1
  fi
  return 0
}

# Path of a usable WP-CLI phar, or 1.
wordpress_wp_cli_bin() {
  local bin
  if [[ -f "$WORDPRESS_WP_CLI_PHAR" ]]; then
    echo "$WORDPRESS_WP_CLI_PHAR"
    return 0
  fi
  bin=$(command -v wp 2>/dev/null || true)
  [[ -n "$bin" ]] || return 1
  echo "$bin"
}

wordpress_wp_cli_install() {
  if wordpress_wp_cli_bin >/dev/null; then
    return 0
  fi
  command -v php >/dev/null 2>&1 || return 1
  local url tmp
  url=$(wordpress_wp_cli_url)
  tmp=$(mktemp)
  if ! wordpress_fetch "$url" "$tmp" 300; then
    rm -f "$tmp"
    return 1
  fi
  if ! wordpress_checksum_ok "$tmp" sha512 "${SIMAI_WORDPRESS_WPCLI_SHA512_URL:-${url}.sha512}" "${SIMAI_WORDPRESS_WPCLI_SHA512:-}"; then
    rm -f "$tmp"
    return 1
  fi
  if ! php "$tmp" --info >/dev/null 2>&1; then
    rm -f "$tmp"
    return 1
  fi
  install -d -m 0755 -o root -g root "$(dirname "$WORDPRESS_WP_CLI_PHAR")" || { rm -f "$tmp"; return 1; }
  install -m 0755 -o root -g root "$tmp" "$WORDPRESS_WP_CLI_PHAR" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  if [[ ! -e /usr/local/bin/wp ]]; then
    ln -s "$WORDPRESS_WP_CLI_PHAR" /usr/local/bin/wp 2>/dev/null || true
  fi
  return 0
}

# Runs WP-CLI as the site user (SIMAI_USER) in the docroot with the site's
# PHP; stdin passes through (for --prompt). Never as root.
wordpress_wp_cli_run() {
  local doc_root="$1" php_version="$2"
  shift 2
  local bin php_bin
  bin=$(wordpress_wp_cli_bin) || return 127
  php_bin=$(resolve_php_bin "$php_version")
  [[ -n "${SIMAI_USER:-}" && "${SIMAI_USER}" != root ]] || return 1
  (cd "$doc_root" && sudo -u "$SIMAI_USER" -H env WP_CLI_DISABLE_AUTO_CHECK_UPDATE=1 \
    "WP_CLI_CACHE_DIR=/tmp/wp-cli-cache-${SIMAI_USER}" "$php_bin" "$bin" --path="$doc_root" "$@")
}

# The official core package of the newest release for a locale: sets
# WP_CORE_URL and WP_CORE_VERSION from the version-check API; en_US falls
# back to latest.tar.gz when the API does not answer.
# shellcheck disable=SC2034 # WP_CORE_URL and WP_CORE_VERSION are read by wp_install.sh
wordpress_core_resolve() {
  local locale="${1:-en_US}" answer parsed
  WP_CORE_URL=""
  WP_CORE_VERSION=""
  if [[ -n "${SIMAI_WORDPRESS_ARCHIVE_URL:-}" ]]; then
    WP_CORE_URL="$SIMAI_WORDPRESS_ARCHIVE_URL"
    WP_CORE_VERSION="custom"
    return 0
  fi
  answer=$(curl -fsSL --max-time 30 "https://api.wordpress.org/core/version-check/1.7/?locale=${locale}" 2>>"${LOG_FILE:-/dev/null}" || true)
  parsed=$(printf '%s' "$answer" | python3 -I -c '
import json, re, sys
locale = sys.argv[1]
try:
    offers = json.load(sys.stdin).get("offers", [])
except ValueError:
    sys.exit(1)
for o in offers:
    url, version = str(o.get("download", "")), str(o.get("version", ""))
    if o.get("locale") == locale and re.match(r"^[0-9]+\.[0-9]+(\.[0-9]+)?$", version) \
            and re.match(r"^https://downloads\.wordpress\.org/release/([A-Za-z_]+/)?wordpress-[0-9.]+\.zip$", url):
        print(version, url[:-4] + ".tar.gz")
        sys.exit(0)
sys.exit(1)' "$locale" 2>/dev/null || true)
  if [[ -n "$parsed" ]]; then
    WP_CORE_VERSION="${parsed%% *}"
    WP_CORE_URL="${parsed#* }"
    return 0
  fi
  if [[ "$locale" == en_US ]]; then
    WP_CORE_URL="https://wordpress.org/latest.tar.gz"
    WP_CORE_VERSION="latest"
    return 0
  fi
  return 1
}

# Downloads a core package and checks it against its published SHA-1.
wordpress_core_fetch() {
  local url="$1" dest="$2"
  wordpress_fetch "$url" "$dest" 600 || return 1
  wordpress_checksum_ok "$dest" sha1 "${url}.sha1" "${SIMAI_WORDPRESS_ARCHIVE_SHA1:-}" || return 1
  tar -tzf "$dest" >/dev/null 2>&1
}

wordpress_distribution_archive_url() {
  echo "${SIMAI_WORDPRESS_ARCHIVE_URL:-https://wordpress.org/latest.tar.gz}"
}

laravel_distribution_package() {
  echo "${SIMAI_LARAVEL_CREATE_PACKAGE:-laravel/laravel}"
}

laravel_env_file_path() {
  local root="$1"
  echo "${root}/.env"
}

laravel_env_example_file_path() {
  local root="$1"
  echo "${root}/.env.example"
}

laravel_env_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 1
  awk -F= -v target="$key" '
    $0 ~ /^[[:space:]]*#/ { next }
    $1 == target {
      val=substr($0, index($0, "=")+1)
      sub(/^[[:space:]]+/, "", val)
      sub(/[[:space:]]+$/, "", val)
      if (val ~ /^".*"$/ || val ~ /^'\''.*'\''$/) {
        val=substr(val, 2, length(val)-2)
      }
      print val
      found=1
      exit
    }
    END { if (!found) exit 1 }
  ' "$file"
}

laravel_composer_state() {
  if command -v composer >/dev/null 2>&1; then
    echo "present"
  else
    echo "missing"
  fi
}

laravel_app_state() {
  local root="$1"
  if laravel_queue_has_real_app "$root"; then
    echo "app"
  else
    echo "placeholder"
  fi
}

laravel_app_key_state() {
  local root="$1"
  local env_file
  env_file=$(laravel_env_file_path "$root")
  if [[ ! -f "$env_file" ]]; then
    echo "missing"
    return 0
  fi
  local app_key=""
  app_key=$(laravel_env_get "$env_file" "APP_KEY" 2>/dev/null || true)
  if [[ -z "$app_key" ]]; then
    echo "missing"
  else
    echo "set"
  fi
}

laravel_prepare_env_file() {
  local domain="$1" root="$2" code="${3:-$2}"
  local env_file env_example
  env_file=$(laravel_env_file_path "$root")
  env_example=$(laravel_env_example_file_path "$code")
  if [[ -L "$env_file" || -L "$env_example" ]]; then
    error "Refusing to prepare ${env_file}: .env or .env.example is a symbolic link"
    return 1
  fi
  if [[ ! -e "$env_file" && -f "$env_example" ]]; then
    local tmp
    tmp=$(mktemp) || return 1
    if ! dd if="$env_example" of="$tmp" iflag=nofollow status=none 2>/dev/null; then
      rm -f "$tmp"
      error "Cannot read ${env_example} safely"
      return 1
    fi
    chmod 0640 "$tmp"
    chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$tmp" 2>/dev/null || true
    mv -fT "$tmp" "$env_file" || { rm -f "$tmp"; return 1; }
  elif [[ -f "$env_file" && -f "$env_example" ]] && [[ -z "$(laravel_env_get "$env_file" APP_KEY 2>/dev/null || true)" ]]; then
    # Not set up yet (site add wrote only the database): names from
    # .env.example the file does not have yet are added; existing ones stay.
    python3 -I - "$env_file" "$env_example" <<'PY' || return 1
import os, re, sys
path, example = sys.argv[1], sys.argv[2]
have = set()
lines = open(path, encoding="utf-8").read().splitlines()
for line in lines:
    m = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=", line)
    if m: have.add(m.group(1))
fd = os.open(example, os.O_RDONLY | os.O_NOFOLLOW)
with os.fdopen(fd, encoding="utf-8") as f: ex = f.read().splitlines()
add = []
for line in ex:
    m = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=", line)
    if m and m.group(1) not in have:
        add.append(line); have.add(m.group(1))
if "APP_KEY" not in have: add.append("APP_KEY=")
if add:
    st = os.stat(path)
    tmp = path + ".simai-tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f: f.write("\n".join(lines + add) + "\n")
    os.chown(tmp, st.st_uid, st.st_gid); os.chmod(tmp, st.st_mode & 0o777); os.replace(tmp, path)
PY
  fi
  if [[ -f "$env_file" ]] && ! grep -q '^APP_KEY=' "$env_file"; then
    printf 'APP_KEY=\n' >>"$env_file"
  fi

  env_set_kv "$env_file" "APP_ENV" "production" || return 1
  env_set_kv "$env_file" "APP_DEBUG" "false"
  env_set_kv "$env_file" "APP_URL" "$(site_primary_url "$domain")"
  # Runtime drivers are defaults only: an application that already chose
  # (for example QUEUE_CONNECTION=database) keeps its choice.
  local key default
  for key in CACHE_STORE:file SESSION_DRIVER:file QUEUE_CONNECTION:sync; do
    default="${key#*:}"
    key="${key%%:*}"
    if [[ -z "$(laravel_env_get "$env_file" "$key" 2>/dev/null || true)" ]]; then
      env_set_kv "$env_file" "$key" "$default"
    fi
  done

  # Database settings follow the site's db.env (and its engine) when present.
  if [[ -f "$(site_db_env_file "$domain")" ]]; then
    site_db_export_to_env "$domain" "$root" "$(basename "$env_file")" || return 1
  fi
}

laravel_db_state_probe() {
  local domain="$1"
  local db_name="" db_user="" db_pass="" db_host="localhost"
  local entry
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local k="${entry%%|*}" v="${entry#*|}"
    case "$k" in
      DB_NAME) db_name="$v" ;;
      DB_USER) db_user="$v" ;;
      DB_PASS) db_pass="$v" ;;
      DB_HOST) db_host="$v" ;;
    esac
  done < <(read_site_db_env "$domain" || true)
  if [[ -z "$db_name" || -z "$db_user" || -z "$db_pass" ]]; then
    echo "missing"
    return 0
  fi
  if ! command -v mysql >/dev/null 2>&1; then
    echo "unknown"
    return 0
  fi

  local query output
  query=$(cat <<'SQL'
SELECT
  CASE
    WHEN EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = DATABASE() AND table_name = 'migrations'
    ) THEN 'migrated'
    WHEN EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = DATABASE()
    ) THEN 'schema'
    ELSE 'empty'
  END AS state;
SQL
)
  output=$(MYSQL_PWD="$db_pass" mysql \
    --batch --skip-column-names \
    --host="$db_host" \
    --user="$db_user" \
    "$db_name" \
    -e "$query" 2>/dev/null || true)
  [[ -z "$output" ]] && {
    echo "unknown"
    return 0
  }
  case "$output" in
    migrated|schema|empty) echo "$output" ;;
    *) echo "unknown" ;;
  esac
}

laravel_web_probe_fetch() {
  local domain="$1" path="${2:-/}"
  if ! command -v curl >/dev/null 2>&1; then
    return 1
  fi
  curl -ksS --location --max-time 15 --connect-timeout 5 \
    --resolve "${domain}:80:127.0.0.1" \
    --resolve "${domain}:443:127.0.0.1" \
    "$(site_primary_scheme "$domain")://${domain}${path}" 2>/dev/null
}

laravel_web_probe_status_code() {
  local domain="$1" path="${2:-/}"
  if ! command -v curl >/dev/null 2>&1; then
    echo "000"
    return 0
  fi
  curl -ksS --location --max-time 15 --connect-timeout 5 \
    --resolve "${domain}:80:127.0.0.1" \
    --resolve "${domain}:443:127.0.0.1" \
    --output /dev/null \
    --write-out '%{http_code}' \
    "$(site_primary_scheme "$domain")://${domain}${path}" 2>/dev/null || echo "000"
}

laravel_web_state_probe() {
  local domain="$1" root="$2"
  local body="" code="000"
  body=$(laravel_web_probe_fetch "$domain" "/" || true)
  code=$(laravel_web_probe_status_code "$domain" "/")
  if printf '%s' "$body" | grep "SIMAI placeholder" >/dev/null; then
    echo "placeholder"
    return 0
  fi
  if [[ "$code" == "500" ]] || grep -Eqi 'Whoops|Server Error|ParseError|Fatal error|Illuminate\\' <<<"$body"; then
    echo "error"
    return 0
  fi
  if [[ "$(laravel_app_state "$root")" == "app" ]]; then
    case "$code" in
      200|301|302|403|404)
        echo "app"
        return 0
        ;;
    esac
  fi
  echo "unknown"
}

laravel_setup_stage() {
  local app_state="${1:-placeholder}" web_state="${2:-unknown}" app_key_state="${3:-missing}"
  if [[ "$app_state" != "app" ]]; then
    echo "placeholder"
    return 0
  fi
  if [[ "$web_state" == "app" && "$app_key_state" == "set" ]]; then
    echo "post-install"
    return 0
  fi
  echo "app-ready"
}

wordpress_distribution_archive_path() {
  local doc_root="$1"
  echo "${doc_root}/$(basename "$(wordpress_distribution_archive_url)")"
}

wordpress_download_distribution_archive() {
  local doc_root="$1" overwrite="${2:-no}"
  local url target tmp
  url=$(wordpress_distribution_archive_url)
  target=$(wordpress_distribution_archive_path "$doc_root")
  [[ "${overwrite,,}" == "yes" ]] || overwrite="no"
  if [[ "$overwrite" != "yes" && -s "$target" ]]; then
    return 0
  fi
  tmp=$(mktemp)
  if ! wordpress_core_fetch "$url" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$target"
  chmod 0644 "$target"
  chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$target" 2>/dev/null || true
  return 0
}

wordpress_unpack_distribution_archive() {
  local doc_root="$1" overwrite="${2:-no}" archive="${3:-}"
  local tmpdir src
  [[ -n "$archive" ]] || archive=$(wordpress_distribution_archive_path "$doc_root")
  [[ -s "$archive" ]] || return 1
  [[ "${overwrite,,}" == "yes" ]] || overwrite="no"
  if [[ "$overwrite" != "yes" && -d "${doc_root}/wp-includes" && -f "${doc_root}/wp-admin/install.php" ]]; then
    return 0
  fi
  tmpdir=$(mktemp -d)
  if ! tar -xzf "$archive" -C "$tmpdir"; then
    rm -rf "$tmpdir"
    return 1
  fi
  src="${tmpdir}/wordpress"
  if [[ ! -d "$src" ]]; then
    rm -rf "$tmpdir"
    return 1
  fi
  mkdir -p "$doc_root"
  cp -a "${src}/." "$doc_root/" || {
    rm -rf "$tmpdir"
    return 1
  }
  chown -R "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$doc_root" 2>/dev/null || true
  rm -rf "$tmpdir"
  return 0
}

wordpress_random_secret() {
  local value=""
  if command -v openssl >/dev/null 2>&1; then
    value=$(openssl rand -base64 48 2>/dev/null | tr -d '\r\n' || true)
  fi
  if [[ -z "$value" ]]; then
    value=$(head -c 48 /dev/urandom | base64 | tr -d '\r\n' 2>/dev/null || true)
  fi
  if [[ -z "$value" ]]; then
    value="simai$(date +%s%N)"
  fi
  printf '%s' "$value"
}

wordpress_wp_config_cron_mode() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    echo "missing"
    return 0
  fi
  if grep -q "SIMAI placeholder" "$file" 2>/dev/null; then
    echo "placeholder"
    return 0
  fi
  if grep -Eqi "define[[:space:]]*\\([[:space:]]*['\"]DISABLE_WP_CRON['\"][[:space:]]*,[[:space:]]*true[[:space:]]*\\)" "$file"; then
    echo "true"
    return 0
  fi
  if grep -Eqi "define[[:space:]]*\\([[:space:]]*['\"]DISABLE_WP_CRON['\"][[:space:]]*,[[:space:]]*false[[:space:]]*\\)" "$file"; then
    echo "false"
    return 0
  fi
  echo "missing"
}

wordpress_config_table_prefix() {
  local file="$1"
  local prefix="wp_"
  if [[ -f "$file" ]]; then
    local table_prefix_candidate=""
    table_prefix_candidate=$(perl -ne 'if (/\$table_prefix\s*=\s*["'\'']([^"'\'']+)["'\'']\s*;/) { print $1; exit }' "$file" 2>/dev/null || true)
    if [[ -n "$table_prefix_candidate" && "$table_prefix_candidate" =~ ^[A-Za-z0-9_]+$ ]]; then
      prefix="$table_prefix_candidate"
    fi
  fi
  printf '%s\n' "$prefix"
}

wordpress_write_config() {
  local domain="$1" doc_root="$2" overwrite="${3:-no}"
  local db_name="" db_user="" db_pass="" db_host="localhost"
  local entry
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local k="${entry%%|*}" v="${entry#*|}"
    case "$k" in
      DB_NAME) db_name="$v" ;;
      DB_USER) db_user="$v" ;;
      DB_PASS) db_pass="$v" ;;
      DB_HOST) db_host="$v" ;;
    esac
  done < <(read_site_db_env "$domain" || true)
  if [[ -z "$db_name" || -z "$db_user" || -z "$db_pass" ]]; then
    return 1
  fi

  local config_file="${doc_root}/wp-config.php"
  [[ "${overwrite,,}" == "yes" ]] || overwrite="no"
  if [[ "$overwrite" != "yes" && -f "$config_file" ]]; then
    if [[ "$(wordpress_wp_config_cron_mode "$config_file")" != "placeholder" ]]; then
      return 0
    fi
  fi

  local q_name q_user q_pass q_host
  q_name=$(php_single_quote "$db_name")
  q_user=$(php_single_quote "$db_user")
  q_pass=$(php_single_quote "$db_pass")
  q_host=$(php_single_quote "${db_host:-localhost}")
  local q_auth_key q_secure_auth_key q_logged_in_key q_nonce_key
  local q_auth_salt q_secure_auth_salt q_logged_in_salt q_nonce_salt
  q_auth_key=$(php_single_quote "$(wordpress_random_secret)")
  q_secure_auth_key=$(php_single_quote "$(wordpress_random_secret)")
  q_logged_in_key=$(php_single_quote "$(wordpress_random_secret)")
  q_nonce_key=$(php_single_quote "$(wordpress_random_secret)")
  q_auth_salt=$(php_single_quote "$(wordpress_random_secret)")
  q_secure_auth_salt=$(php_single_quote "$(wordpress_random_secret)")
  q_logged_in_salt=$(php_single_quote "$(wordpress_random_secret)")
  q_nonce_salt=$(php_single_quote "$(wordpress_random_secret)")

  local tmp
  tmp=$(mktemp)
  cat >"$tmp" <<EOF
<?php
define( 'DB_NAME', ${q_name} );
define( 'DB_USER', ${q_user} );
define( 'DB_PASSWORD', ${q_pass} );
define( 'DB_HOST', ${q_host} );
define( 'DB_CHARSET', 'utf8mb4' );
define( 'DB_COLLATE', '' );

define( 'AUTH_KEY',         ${q_auth_key} );
define( 'SECURE_AUTH_KEY',  ${q_secure_auth_key} );
define( 'LOGGED_IN_KEY',    ${q_logged_in_key} );
define( 'NONCE_KEY',        ${q_nonce_key} );
define( 'AUTH_SALT',        ${q_auth_salt} );
define( 'SECURE_AUTH_SALT', ${q_secure_auth_salt} );
define( 'LOGGED_IN_SALT',   ${q_logged_in_salt} );
define( 'NONCE_SALT',       ${q_nonce_salt} );

\$table_prefix = 'wp_';

define( 'DISABLE_WP_CRON', true );
define( 'WP_DEBUG', false );

if ( ! defined( 'ABSPATH' ) ) {
    define( 'ABSPATH', __DIR__ . '/' );
}

require_once ABSPATH . 'wp-settings.php';
EOF
  if ! php -l "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$config_file"
  chmod 0640 "$config_file"
  chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$config_file" 2>/dev/null || true
  return 0
}

wordpress_web_probe_fetch() {
  local domain="$1" path="${2:-/}"
  if ! command -v curl >/dev/null 2>&1; then
    return 1
  fi
  curl -ksS --location --max-time 15 --connect-timeout 5 \
    --resolve "${domain}:80:127.0.0.1" \
    --resolve "${domain}:443:127.0.0.1" \
    "$(site_primary_scheme "$domain")://${domain}${path}" 2>/dev/null
}

wordpress_db_state_probe() {
  local domain="$1"
  local db_name="" db_user="" db_pass="" db_host="localhost"
  local entry
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local k="${entry%%|*}" v="${entry#*|}"
    case "$k" in
      DB_NAME) db_name="$v" ;;
      DB_USER) db_user="$v" ;;
      DB_PASS) db_pass="$v" ;;
      DB_HOST) db_host="$v" ;;
    esac
  done < <(read_site_db_env "$domain" || true)
  if [[ -z "$db_name" || -z "$db_user" || -z "$db_pass" ]]; then
    echo "missing"
    return 0
  fi
  if ! command -v mysql >/dev/null 2>&1; then
    echo "unknown"
    return 0
  fi

  local public_dir
  if [[ -z "${SITE_META[public_dir]+x}" ]]; then
    public_dir="public"
  else
    public_dir="${SITE_META[public_dir]}"
  fi
  local config_file
  config_file="$(site_compute_doc_root "${SITE_META[root]:-${WWW_ROOT}/${domain}}" "$public_dir" 2>/dev/null || true)/wp-config.php"
  local prefix
  prefix=$(wordpress_config_table_prefix "$config_file")
  [[ "$prefix" =~ ^[A-Za-z0-9_]+$ ]] || prefix="wp_"
  local user_table="${prefix}users"
  local options_table="${prefix}options"
  local query output has_users=0 has_options=0 user_count=0
  query=$(cat <<SQL
SELECT
  SUM(table_name = '${user_table}') AS has_users,
  SUM(table_name = '${options_table}') AS has_options
FROM information_schema.tables
WHERE table_schema = DATABASE()
  AND table_name IN ('${user_table}', '${options_table}');
SQL
)
  output=$(MYSQL_PWD="$db_pass" mysql \
    --batch --skip-column-names \
    --host="$db_host" \
    --user="$db_user" \
    "$db_name" \
    -e "$query" 2>/dev/null || true)
  [[ -z "$output" ]] && {
    echo "unknown"
    return 0
  }
  if [[ "$output" == *$'\t'* ]]; then
    has_users="${output%%$'\t'*}"
    has_options="${output#*$'\t'}"
  else
    has_users="$output"
  fi
  [[ "$has_users" =~ ^[0-9]+$ ]] || has_users=0
  [[ "$has_options" =~ ^[0-9]+$ ]] || has_options=0

  if (( has_users > 0 )); then
    user_count=$(MYSQL_PWD="$db_pass" mysql \
      --batch --skip-column-names \
      --host="$db_host" \
      --user="$db_user" \
      "$db_name" \
      -e "SELECT COUNT(*) FROM \`${user_table}\`;" 2>/dev/null || echo "0")
    [[ "$user_count" =~ ^[0-9]+$ ]] || user_count=0
    if (( user_count > 0 )); then
      echo "installed"
    else
      echo "schema"
    fi
    return 0
  fi
  if (( has_options > 0 )); then
    echo "schema"
    return 0
  fi
  echo "empty"
}

wordpress_web_state_probe() {
  local domain="$1"
  local root_body="" login_body="" install_body="" db_state="unknown"
  db_state=$(wordpress_db_state_probe "$domain")
  root_body=$(wordpress_web_probe_fetch "$domain" "/" || true)
  login_body=$(wordpress_web_probe_fetch "$domain" "/wp-login.php" || true)
  install_body=$(wordpress_web_probe_fetch "$domain" "/wp-admin/install.php" || true)

  if [[ "$db_state" == "installed" ]]; then
    echo "installed"
    return 0
  fi
  if printf '%s' "$root_body" | grep "SIMAI placeholder" >/dev/null; then
    echo "placeholder"
    return 0
  fi
  if grep -Eq 'id="loginform"|name="log"|name="pwd"|wp-submit' <<<"$login_body"; then
    echo "installed"
    return 0
  fi
  if grep -Eqi 'WordPress[^<]*Installation|Install WordPress|Welcome to WordPress|language-chooser' <<<"$install_body"; then
    echo "installer"
    return 0
  fi
  if [[ "$db_state" == "schema" ]]; then
    echo "installer"
    return 0
  fi
  echo "unknown"
}

wordpress_install_stage() {
  local db_state="${1:-unknown}" web_state="${2:-unknown}"
  case "$web_state" in
    installed) echo "post-install" ;;
    installer) echo "installer" ;;
    placeholder) echo "placeholder" ;;
    *)
      case "$db_state" in
        installed) echo "post-install" ;;
        schema) echo "installer" ;;
        empty) echo "scaffold" ;;
        missing) echo "missing-db" ;;
        *) echo "unknown" ;;
      esac
      ;;
  esac
}

wordpress_installer_open_url() {
  local domain="$1"
  echo "$(site_primary_url "$domain")/wp-admin/install.php"
}

bitrix_php_quote() {
  php_single_quote "$1"
}

bitrix_setup_script_url() {
  echo "${SIMAI_BITRIX_SETUP_URL:-https://www.1c-bitrix.ru/download/scripts/bitrixsetup.php}"
}

bitrix_setup_script_path() {
  local doc_root="$1"
  echo "${doc_root}/bitrixsetup.php"
}

bitrix_restore_script_path() {
  local doc_root="$1"
  echo "${doc_root}/restore.php"
}

bitrix_restore_script_urls() {
  if [[ -n "${SIMAI_BITRIX_RESTORE_URL:-}" ]]; then
    echo "$SIMAI_BITRIX_RESTORE_URL"
    return
  fi
  echo "https://www.1c-bitrix.ru/download/files/scripts/restore.php"
  echo "https://www.1c-bitrix.ru/download/scripts/restore.php"
}

bitrix_setup_script_kind() {
  local script_path="$1"
  if [[ ! -s "$script_path" ]]; then
    echo "missing"
    return
  fi
  if grep -qE 'Bitrix24|portal/en_bitrix24|Choose a package' "$script_path" 2>/dev/null; then
    echo "bitrix24-loader"
    return
  fi
  if grep -qE 'Управление сайтом|Site Management|sitemanager|site manager' "$script_path" 2>/dev/null; then
    echo "site-management"
    return
  fi
  echo "unknown"
}

bitrix_web_probe_fetch() {
  local domain="$1" path="${2:-/}"
  if ! command -v curl >/dev/null 2>&1; then
    return 1
  fi
  curl -ksS --location --max-time 15 --connect-timeout 5 \
    --resolve "${domain}:80:127.0.0.1" \
    --resolve "${domain}:443:127.0.0.1" \
    "$(site_primary_scheme "$domain")://${domain}${path}" 2>/dev/null
}

bitrix_db_state_probe() {
  local domain="$1"
  local db_name="" db_user="" db_pass="" db_host="localhost"
  local entry
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local k="${entry%%|*}" v="${entry#*|}"
    case "$k" in
      DB_NAME) db_name="$v" ;;
      DB_USER) db_user="$v" ;;
      DB_PASS) db_pass="$v" ;;
      DB_HOST) db_host="$v" ;;
    esac
  done < <(read_site_db_env "$domain" || true)

  if [[ -z "$db_name" || -z "$db_user" || -z "$db_pass" ]]; then
    echo "missing"
    return 0
  fi
  if ! command -v mysql >/dev/null 2>&1; then
    echo "unknown"
    return 0
  fi

  local query output user_count=0
  query=$(cat <<'SQL'
SELECT
  CASE
    WHEN EXISTS (
      SELECT 1
      FROM information_schema.tables
      WHERE table_schema = DATABASE() AND table_name = 'b_user'
    ) THEN 'b_user'
    WHEN EXISTS (
      SELECT 1
      FROM information_schema.tables
      WHERE table_schema = DATABASE() AND table_name = 'b_option'
    ) THEN 'schema'
    ELSE 'empty'
  END AS state,
  CASE
    WHEN EXISTS (
      SELECT 1
      FROM information_schema.tables
      WHERE table_schema = DATABASE() AND table_name = 'b_user'
    ) THEN (SELECT COUNT(*) FROM b_user)
    ELSE 0
  END AS user_count;
SQL
)
  output=$(MYSQL_PWD="$db_pass" mysql \
    --batch --skip-column-names \
    --host="$db_host" \
    --user="$db_user" \
    "$db_name" \
    -e "$query" 2>/dev/null || true)
  [[ -z "$output" ]] && {
    echo "unknown"
    return 0
  }

  local state="${output%%$'\t'*}"
  if [[ "$output" == *$'\t'* ]]; then
    user_count="${output#*$'\t'}"
  fi
  case "$state" in
    b_user)
      if [[ "${user_count:-0}" =~ ^[0-9]+$ ]] && (( user_count > 0 )); then
        echo "installed"
      else
        echo "schema"
      fi
      ;;
    schema)
      echo "schema"
      ;;
    empty)
      echo "empty"
      ;;
    *)
      echo "unknown"
      ;;
  esac
}

bitrix_web_state_probe() {
  local domain="$1"
  local root_body="" admin_body="" db_state="unknown"
  db_state=$(bitrix_db_state_probe "$domain")
  root_body=$(bitrix_web_probe_fetch "$domain" "/" || true)
  admin_body=$(bitrix_web_probe_fetch "$domain" "/bitrix/admin/index.php" || true)

  if [[ "$db_state" == "installed" ]]; then
    echo "installed"
    return 0
  fi
  if printf '%s' "$root_body" | grep "SIMAI placeholder" >/dev/null; then
    echo "placeholder"
    return 0
  fi
  if grep -Eq 'name="USER_LOGIN"|AUTH_FORM|login-popup-title|Пожалуйста, авторизуйтесь|Авторизация -' <<<"$admin_body"; then
    echo "installed"
    return 0
  fi
  if grep -Eq '__wizard_form|wizard-next-button|installer_style\.css|Установка .*1С-Битрикс|Регистрация продукта|Установка продукта' <<<"$root_body"; then
    echo "installer"
    return 0
  fi
  if [[ "$db_state" == "schema" ]]; then
    echo "installer"
    return 0
  fi
  echo "unknown"
}

bitrix_installer_open_url() {
  local domain="$1" doc_root="$2"
  if [[ -f "${doc_root}/install.config" && -f "${doc_root}/index.php" ]]; then
    echo "$(site_primary_url "$domain")/"
    return 0
  fi
  echo "$(site_primary_url "$domain")/bitrixsetup.php?test=1"
}

site_primary_scheme() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  if [[ -f "$cfg" ]] && grep -qE 'listen[[:space:]]+443|ssl_certificate[[:space:]]' "$cfg"; then
    echo "https"
    return
  fi
  echo "http"
}

site_primary_url() {
  local domain="$1"
  echo "$(site_primary_scheme "$domain")://${domain}"
}

bitrix_distribution_edition_normalize() {
  local edition="${1:-standard}"
  edition=$(echo "$edition" | tr '[:upper:]' '[:lower:]')
  case "$edition" in
    start|standard|small-business|business)
      echo "$edition"
      return 0
      ;;
  esac
  return 1
}

bitrix_distribution_archive_url() {
  local edition
  edition=$(bitrix_distribution_edition_normalize "${1:-standard}") || return 1
  case "$edition" in
    start) echo "https://www.1c-bitrix.ru/download/start_encode.tar.gz" ;;
    standard) echo "https://www.1c-bitrix.ru/download/standard_encode.tar.gz" ;;
    small-business) echo "https://www.1c-bitrix.ru/download/small_business_encode.tar.gz" ;;
    business) echo "https://www.1c-bitrix.ru/download/business_encode.tar.gz" ;;
  esac
}

bitrix_distribution_archive_path() {
  local doc_root="$1" edition="${2:-standard}"
  local url
  url=$(bitrix_distribution_archive_url "$edition") || return 1
  echo "${doc_root}/$(basename "$url")"
}

bitrix_download_distribution_archive() {
  local doc_root="$1" edition="${2:-standard}" overwrite="${3:-no}"
  local url target tmp
  url=$(bitrix_distribution_archive_url "$edition") || return 1
  target=$(bitrix_distribution_archive_path "$doc_root" "$edition") || return 1
  [[ "${overwrite,,}" == "yes" ]] || overwrite="no"
  if [[ "$overwrite" != "yes" && -s "$target" ]]; then
    return 0
  fi

  tmp=$(mktemp)
  if command -v curl >/dev/null 2>&1; then
    if ! curl -fsSL "$url" -o "$tmp"; then
      rm -f "$tmp"
      return 1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if ! wget -qO "$tmp" "$url"; then
      rm -f "$tmp"
      return 1
    fi
  else
    rm -f "$tmp"
    return 1
  fi

  if [[ ! -s "$tmp" ]] || ! tar -tzf "$tmp" >/dev/null 2>&1; then
    rm -f "$tmp"
    return 1
  fi

  mv "$tmp" "$target"
  chmod 0644 "$target"
  chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$target" 2>/dev/null || true
  return 0
}

bitrix_detect_distribution_archives() {
  local doc_root="$1"
  local pattern
  shopt -s nullglob
  local files=("${doc_root}/"*_encode.tar.gz)
  shopt -u nullglob
  if [[ ${#files[@]} -eq 0 ]]; then
    echo "none"
    return
  fi
  local names=()
  local f
  for f in "${files[@]}"; do
    names+=("$(basename "$f")")
  done
  local IFS=','
  echo "${names[*]}"
}

bitrix_unpack_distribution_archive() {
  local doc_root="$1" edition="${2:-standard}"
  local archive
  archive=$(bitrix_distribution_archive_path "$doc_root" "$edition") || return 1
  [[ -s "$archive" ]] || return 1

  if [[ -f "${doc_root}/install.config" && -f "${doc_root}/index.php" && -d "${doc_root}/bitrix/modules" ]]; then
    return 0
  fi

  tar -xzf "$archive" -C "$doc_root" || return 1
  chown -R "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$doc_root" 2>/dev/null || true
  return 0
}

bitrix_download_setup_script() {
  local doc_root="$1" overwrite="${2:-no}"
  local target
  target=$(bitrix_setup_script_path "$doc_root")
  [[ "${overwrite,,}" == "yes" ]] || overwrite="no"
  if [[ "$overwrite" != "yes" && -s "$target" ]]; then
    return 0
  fi

  local url
  url=$(bitrix_setup_script_url)
  local tmp
  tmp=$(mktemp)
  if command -v curl >/dev/null 2>&1; then
    if ! curl -fsSL "$url" -o "$tmp"; then
      rm -f "$tmp"
      return 1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if ! wget -qO "$tmp" "$url"; then
      rm -f "$tmp"
      return 1
    fi
  else
    rm -f "$tmp"
    return 1
  fi

  if [[ ! -s "$tmp" ]] || ! grep -q "<\\?php" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi

  mv "$tmp" "$target"
  chmod 0644 "$target"
  chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$target" 2>/dev/null || true
  return 0
}

bitrix_download_restore_script() {
  local doc_root="$1" overwrite="${2:-no}"
  local target
  target=$(bitrix_restore_script_path "$doc_root")
  [[ "${overwrite,,}" == "yes" ]] || overwrite="no"
  if [[ "$overwrite" != "yes" && -s "$target" ]]; then
    return 0
  fi

  local url tmp
  tmp=$(mktemp)
  while IFS= read -r url; do
    [[ -z "$url" ]] && continue
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "$url" -o "$tmp" || true
    elif command -v wget >/dev/null 2>&1; then
      wget -qO "$tmp" "$url" || true
    else
      rm -f "$tmp"
      return 1
    fi
    if [[ -s "$tmp" ]] && grep -q "<\\?php" "$tmp"; then
      mv "$tmp" "$target"
      chmod 0644 "$target"
      chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$target" 2>/dev/null || true
      return 0
    fi
    : >"$tmp"
  done < <(bitrix_restore_script_urls)

  rm -f "$tmp"
  return 1
}

# Heavy archive reads (gzip -t, tar listings) at low priority when the
# backup helper is loaded (admin/commands/backup_data.sh).
bitrix_restore_lowprio() {
  if declare -F backup_lowprio >/dev/null; then
    backup_lowprio "$@"
  else
    "$@"
  fi
}

# Sets BITRIX_RESTORE_ARCHIVE_SQL from a tar listing file: yes when the
# Bitrix dump (bitrix/backup/*.sql) is listed.
bitrix_restore_listing_has_sql() {
  if grep -qE '(^|/)bitrix/backup/[^/]+\.sql$' "$1"; then
    BITRIX_RESTORE_ARCHIVE_SQL="yes"
    return 0
  fi
  return 1
}

# Validates the base archive in the docroot (auto: the only one, or a
# filename; .tar.gz, .tgz, .tar, .enc.gz with Bitrix parts .1 .. .N).
# Sets BITRIX_RESTORE_ARCHIVE_STATE, _PATH, _PARTS, _DETAIL and what was
# found: _VOLUMES ("name size" rows), _BYTES, _ENCRYPTED (yes|no) and _SQL
# (yes: the dump is in the archive, no: it is not, unknown: not readable
# without unpacking, e.g. encrypted or listed beyond the first volume).
# Returns 0 ready or skipped, 1 a problem, 2 no archive yet.
bitrix_restore_archive_validate() {
  local doc_root="$1" requested="${2:-auto}"
  local requested_normalized
  requested_normalized=$(printf '%s' "$requested" | tr '[:upper:]' '[:lower:]')
  BITRIX_RESTORE_ARCHIVE_STATE="not uploaded"
  BITRIX_RESTORE_ARCHIVE_PATH=""
  BITRIX_RESTORE_ARCHIVE_PARTS="0"
  BITRIX_RESTORE_ARCHIVE_DETAIL="Upload the archive, then run restore-ready again"
  BITRIX_RESTORE_ARCHIVE_VOLUMES=""
  BITRIX_RESTORE_ARCHIVE_BYTES="0"
  BITRIX_RESTORE_ARCHIVE_ENCRYPTED="no"
  BITRIX_RESTORE_ARCHIVE_SQL="unknown"
  export BITRIX_RESTORE_ARCHIVE_STATE BITRIX_RESTORE_ARCHIVE_PATH
  export BITRIX_RESTORE_ARCHIVE_PARTS BITRIX_RESTORE_ARCHIVE_DETAIL
  export BITRIX_RESTORE_ARCHIVE_VOLUMES BITRIX_RESTORE_ARCHIVE_BYTES
  export BITRIX_RESTORE_ARCHIVE_ENCRYPTED BITRIX_RESTORE_ARCHIVE_SQL

  if [[ "$requested_normalized" == "none" ]]; then
    BITRIX_RESTORE_ARCHIVE_STATE="skipped"
    BITRIX_RESTORE_ARCHIVE_DETAIL="Archive validation explicitly skipped"
    return 0
  fi

  local archive=""
  if [[ "$requested_normalized" == "auto" ]]; then
    local candidates=() file
    shopt -s nullglob
    for file in "${doc_root}/"*.tar.gz "${doc_root}/"*.tgz "${doc_root}/"*.tar "${doc_root}/"*.enc.gz; do
      [[ "$file" == *_encode.tar.gz ]] && continue
      candidates+=("$file")
    done
    shopt -u nullglob
    if [[ ${#candidates[@]} -eq 0 ]]; then
      return 2
    fi
    if [[ ${#candidates[@]} -gt 1 ]]; then
      BITRIX_RESTORE_ARCHIVE_STATE="ambiguous"
      BITRIX_RESTORE_ARCHIVE_DETAIL="Multiple base archives found; pass --archive <filename>"
      return 1
    fi
    archive="${candidates[0]}"
  else
    if [[ "$requested" == */* || "$requested" == "." || "$requested" == ".." ]]; then
      BITRIX_RESTORE_ARCHIVE_STATE="invalid path"
      BITRIX_RESTORE_ARCHIVE_DETAIL="Archive must be a filename inside the site document root"
      return 1
    fi
    archive="${doc_root}/${requested}"
    archive=$(printf '%s' "$archive" | sed -E 's/\.[0-9]+$//')
  fi

  BITRIX_RESTORE_ARCHIVE_PATH="$archive"
  [[ "$archive" == *.enc.gz ]] && BITRIX_RESTORE_ARCHIVE_ENCRYPTED="yes"
  if [[ -L "$archive" || ! -s "$archive" ]]; then
    BITRIX_RESTORE_ARCHIVE_STATE="missing"
    BITRIX_RESTORE_ARCHIVE_DETAIL="Base archive is missing or empty"
    return 1
  fi

  case "$archive" in
    *.tar)
      BITRIX_RESTORE_ARCHIVE_VOLUMES="$(basename "$archive") $(stat -c %s "$archive" 2>/dev/null || echo 0)"
      BITRIX_RESTORE_ARCHIVE_BYTES=$(stat -c %s "$archive" 2>/dev/null || echo 0)
      local listing tar_rc=0
      listing=$(mktemp)
      bitrix_restore_lowprio tar -tf "$archive" >"$listing" 2>/dev/null || tar_rc=$?
      if (( tar_rc == 0 )); then
        bitrix_restore_listing_has_sql "$listing" || BITRIX_RESTORE_ARCHIVE_SQL="no"
        rm -f "$listing"
        BITRIX_RESTORE_ARCHIVE_STATE="ready"
        BITRIX_RESTORE_ARCHIVE_PARTS="1"
        BITRIX_RESTORE_ARCHIVE_DETAIL="Single-volume tar archive passed integrity check"
        return 0
      fi
      rm -f "$listing"
      ;;
    *.tar.gz|*.tgz|*.enc.gz)
      local extra_signature last_low last_high last_part=0
      extra_signature=$(od -An -tx1 -j12 -N2 "$archive" 2>/dev/null | tr -d '[:space:]')
      if [[ "$extra_signature" == "4c4e" ]]; then
        last_low=$(od -An -tu1 -j14 -N1 "$archive" 2>/dev/null | tr -d '[:space:]')
        last_high=$(od -An -tu1 -j15 -N1 "$archive" 2>/dev/null | tr -d '[:space:]')
        if [[ ! "$last_low" =~ ^[0-9]+$ || ! "$last_high" =~ ^[0-9]+$ ]]; then
          BITRIX_RESTORE_ARCHIVE_STATE="invalid header"
          BITRIX_RESTORE_ARCHIVE_DETAIL="Cannot read Bitrix multi-volume metadata"
          return 1
        fi
        last_part=$((last_low + last_high * 256))
        if (( last_part > 9999 )); then
          BITRIX_RESTORE_ARCHIVE_STATE="invalid header"
          BITRIX_RESTORE_ARCHIVE_DETAIL="Unreasonable Bitrix archive part count"
          return 1
        fi
      fi

      local part index size part_count=$((last_part + 1)) bytes=0 rows=""
      for ((index = 0; index <= last_part; index++)); do
        part="$archive"
        (( index > 0 )) && part="${archive}.${index}"
        if [[ -L "$part" || ! -s "$part" ]]; then
          BITRIX_RESTORE_ARCHIVE_STATE="missing part"
          BITRIX_RESTORE_ARCHIVE_PARTS="$part_count"
          BITRIX_RESTORE_ARCHIVE_DETAIL="Missing or empty archive part: $(basename "$part")"
          BITRIX_RESTORE_ARCHIVE_VOLUMES="$rows"
          BITRIX_RESTORE_ARCHIVE_BYTES="$bytes"
          return 1
        fi
        size=$(stat -c %s "$part" 2>/dev/null || echo 0)
        bytes=$((bytes + size))
        rows+="$(basename "$part") ${size}"$'\n'
      done
      BITRIX_RESTORE_ARCHIVE_VOLUMES="$rows"
      BITRIX_RESTORE_ARCHIVE_BYTES="$bytes"
      for ((index = 0; index <= last_part; index++)); do
        part="$archive"
        (( index > 0 )) && part="${archive}.${index}"
        if ! bitrix_restore_lowprio gzip -t "$part" >/dev/null 2>&1; then
          BITRIX_RESTORE_ARCHIVE_STATE="corrupt part"
          BITRIX_RESTORE_ARCHIVE_PARTS="$part_count"
          BITRIX_RESTORE_ARCHIVE_DETAIL="Integrity check failed: $(basename "$part")"
          return 1
        fi
      done

      if [[ "$BITRIX_RESTORE_ARCHIVE_ENCRYPTED" != yes ]]; then
        local listing tar_rc=0
        listing=$(mktemp)
        if (( last_part == 0 )); then
          bitrix_restore_lowprio tar -tzf "$archive" >"$listing" 2>/dev/null || tar_rc=$?
          if (( tar_rc != 0 )); then
            rm -f "$listing"
            BITRIX_RESTORE_ARCHIVE_STATE="invalid archive"
            BITRIX_RESTORE_ARCHIVE_PARTS="1"
            BITRIX_RESTORE_ARCHIVE_DETAIL="The gzip stream is valid but does not contain a readable tar archive"
            return 1
          fi
          bitrix_restore_listing_has_sql "$listing" || BITRIX_RESTORE_ARCHIVE_SQL="no"
        else
          # The first volume alone: tar stops at its end; the dump is usually there.
          { bitrix_restore_lowprio gzip -dc "$archive" 2>/dev/null | tar -t >"$listing" 2>/dev/null; } || true
          bitrix_restore_listing_has_sql "$listing" || true
        fi
        rm -f "$listing"
      fi

      BITRIX_RESTORE_ARCHIVE_STATE="ready"
      BITRIX_RESTORE_ARCHIVE_PARTS="$part_count"
      BITRIX_RESTORE_ARCHIVE_DETAIL="All archive volumes passed gzip integrity checks"
      [[ "$BITRIX_RESTORE_ARCHIVE_ENCRYPTED" == yes ]] \
        && BITRIX_RESTORE_ARCHIVE_DETAIL="All archive volumes passed gzip integrity checks (encrypted: restore.php asks for the password)"
      return 0
      ;;
  esac

  BITRIX_RESTORE_ARCHIVE_STATE="corrupt"
  BITRIX_RESTORE_ARCHIVE_PARTS="1"
  BITRIX_RESTORE_ARCHIVE_DETAIL="Archive integrity check failed"
  return 1
}

bitrix_prepare_restore_writable_paths() {
  local doc_root="$1"
  local dir
  local dirs=(
    "$doc_root"
    "${doc_root}/upload"
    "${doc_root}/bitrix"
    "${doc_root}/bitrix/backup"
    "${doc_root}/bitrix/cache"
    "${doc_root}/bitrix/managed_cache"
    "${doc_root}/bitrix/stack_cache"
    "${doc_root}/bitrix/tmp"
    "${doc_root}/bitrix/php_interface"
  )
  for dir in "${dirs[@]}"; do
    mkdir -p "$dir"
    chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "$dir" 2>/dev/null || true
    chmod 0775 "$dir" 2>/dev/null || true
  done
}

# Connection initialization written by the toolkit (preseed, or finalize
# when the file is missing). Bitrix includes this file from the connection
# object right after it connects.
bitrix_after_connect_template() {
  cat <<'EOF'
<?php
if (!class_exists('\Bitrix\Main\Application')) {
    return;
}

$connection = \Bitrix\Main\Application::getConnection();
$connection->queryExecute("SET SESSION sql_mode=''");
$connection->queryExecute("SET SESSION innodb_strict_mode=0");
$connection->queryExecute("SET SESSION collation_connection='utf8mb4_unicode_ci'");
EOF
}

bitrix_write_db_preseed_files() {
  local domain="$1" doc_root="$2" overwrite="${3:-no}" short_install="${4:-yes}" write_dbconn="${5:-yes}"
  local db_name="" db_user="" db_pass="" db_host="localhost"
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    local k="${entry%%|*}" v="${entry#*|}"
    case "$k" in
      DB_NAME) db_name="$v" ;;
      DB_USER) db_user="$v" ;;
      DB_PASS) db_pass="$v" ;;
      DB_HOST) db_host="$v" ;;
    esac
  done < <(read_site_db_env "$domain" || true)

  if [[ -z "$db_name" || -z "$db_user" || -z "$db_pass" ]]; then
    return 1
  fi
  write_dbconn=$(printf '%s' "$write_dbconn" | tr '[:upper:]' '[:lower:]')
  case "$write_dbconn" in
    yes|no) ;;
    *) return 1 ;;
  esac

  local bx_dir="${doc_root}/bitrix"
  local settings_file="${bx_dir}/.settings.php"
  local dbconn_file="${bx_dir}/php_interface/dbconn.php"
  local after_connect_file="${bx_dir}/php_interface/after_connect_d7.php"
  local q_host q_name q_user q_pass
  q_host=$(bitrix_php_quote "${db_host:-localhost}")
  q_name=$(bitrix_php_quote "$db_name")
  q_user=$(bitrix_php_quote "$db_user")
  q_pass=$(bitrix_php_quote "$db_pass")

  local do_write="yes"
  if [[ "$overwrite" != "yes" && -s "$settings_file" && -s "$after_connect_file" ]]; then
    if [[ "$write_dbconn" == "no" || -s "$dbconn_file" ]]; then
      do_write="no"
    fi
  fi
  if [[ "$do_write" != "yes" ]]; then
    return 0
  fi

  case "$short_install" in
    [Yy][Ee][Ss]) short_install="yes" ;;
    *) short_install="no" ;;
  esac
  local short_install_php="false"
  [[ "$short_install" == "yes" ]] && short_install_php="true"

  mkdir -p "${bx_dir}/php_interface"
  chmod 0775 "${bx_dir}/php_interface" 2>/dev/null || true
  chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "${bx_dir}/php_interface" 2>/dev/null || true

  local tmp_settings tmp_dbconn="" tmp_after_connect
  tmp_settings=$(mktemp)
  tmp_after_connect=$(mktemp)
  if [[ "$write_dbconn" == "yes" ]]; then
    tmp_dbconn=$(mktemp)
  fi

  cat >"$tmp_settings" <<EOF
<?php
return [
  'connections' => [
    'value' => [
      'default' => [
        'className' => '\\Bitrix\\Main\\DB\\MysqliConnection',
        'host' => ${q_host},
        'database' => ${q_name},
        'login' => ${q_user},
        'password' => ${q_pass},
        'init_commands' => "SET NAMES utf8mb4 COLLATE utf8mb4_unicode_ci; SET SESSION sql_mode=''; SET SESSION innodb_strict_mode=0; SET SESSION collation_connection='utf8mb4_unicode_ci';",
        'options' => 2,
      ],
    ],
    'readonly' => true,
  ],
];
EOF

  if [[ "$write_dbconn" == "yes" ]]; then
    cat >"$tmp_dbconn" <<EOF
<?php
\$DBType = "mysql";
\$DBHost = ${q_host};
\$DBLogin = ${q_user};
\$DBPassword = ${q_pass};
\$DBName = ${q_name};
\$DBDebug = false;
\$DBDebugToFile = false;
if (!defined("BX_FILE_PERMISSIONS")) {
    define("BX_FILE_PERMISSIONS", 0644);
}
if (!defined("BX_DIR_PERMISSIONS")) {
    define("BX_DIR_PERMISSIONS", 0755);
}
define("BX_UTF", true);
if (!defined("SHORT_INSTALL")) {
    define("SHORT_INSTALL", ${short_install_php});
}
EOF
  fi

  bitrix_after_connect_template >"$tmp_after_connect"

  if ! php -l "$tmp_settings" >/dev/null 2>&1 \
    || ! php -l "$tmp_after_connect" >/dev/null 2>&1; then
    rm -f "$tmp_settings" "$tmp_dbconn" "$tmp_after_connect"
    return 1
  fi
  if [[ "$write_dbconn" == "yes" ]] && ! php -l "$tmp_dbconn" >/dev/null 2>&1; then
    rm -f "$tmp_settings" "$tmp_dbconn" "$tmp_after_connect"
    return 1
  fi

  # Move every linted file into place; on any failure remove the temp files
  # that are left so nothing leaks into /tmp.
  local moved="yes"
  mv -f "$tmp_settings" "$settings_file" || moved="no"
  if [[ "$moved" == "yes" && "$write_dbconn" == "yes" ]]; then
    mv -f "$tmp_dbconn" "$dbconn_file" || moved="no"
  fi
  if [[ "$moved" == "yes" ]]; then
    mv -f "$tmp_after_connect" "$after_connect_file" || moved="no"
  fi
  if [[ "$moved" != "yes" ]]; then
    rm -f "$tmp_settings" "$tmp_dbconn" "$tmp_after_connect"
    return 1
  fi
  local -a written_files=("$settings_file" "$after_connect_file")
  [[ "$write_dbconn" == "yes" ]] && written_files+=("$dbconn_file")
  chmod 0640 "${written_files[@]}"
  chown "${SIMAI_USER}:${SIMAI_WEB_GROUP}" "${written_files[@]}" 2>/dev/null || true
  return 0
}

site_ssl_info() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  local enabled="false" type="none"
  if site_ssl_meta_is_enabled "${SITE_META[ssl]:-none}"; then
    enabled="true"
    if grep -q "/etc/letsencrypt/live/${domain}/" "$cfg" 2>/dev/null; then
      type="letsencrypt"
    elif grep -q "/etc/nginx/ssl/${domain}/" "$cfg" 2>/dev/null; then
      type="custom"
    else
      type="unknown"
    fi
  fi
  echo "${enabled} ${type}"
}

has_simai_metadata() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  [[ -f "$cfg" ]] && grep -q "^# simai-" "$cfg"
}

mysql_root_detect_cli() {
  if [[ -n "${MYSQL_ROOT_CLI:-}" ]]; then
    return 0
  fi
  local cli
  cli=(mysql -uroot)
  if printf "SELECT 1;\n" | "${cli[@]}" >/dev/null 2>>"$LOG_FILE"; then
    MYSQL_ROOT_CLI=("${cli[@]}")
    MYSQL_ROOT_PWD=""
    return 0
  fi
  if [[ -n "${SIMAI_MYSQL_ROOT_PASSWORD:-}" ]]; then
    MYSQL_ROOT_PWD="${SIMAI_MYSQL_ROOT_PASSWORD}"
    if printf "SELECT 1;\n" | MYSQL_PWD="$MYSQL_ROOT_PWD" "${cli[@]}" >/dev/null 2>>"$LOG_FILE"; then
      MYSQL_ROOT_CLI=("${cli[@]}")
      return 0
    fi
    MYSQL_ROOT_PWD=""
  fi
  if [[ -f /root/.my.cnf ]]; then
    cli=(mysql --defaults-extra-file=/root/.my.cnf)
    if printf "SELECT 1;\n" | "${cli[@]}" >/dev/null 2>>"$LOG_FILE"; then
      MYSQL_ROOT_CLI=("${cli[@]}")
      MYSQL_ROOT_PWD=""
      return 0
    fi
  fi
  error "Cannot connect to MySQL as root. Check that Percona/MySQL is installed and root auth is configured."
  return 1
}

mysql_root_exec() {
  local sql="$1"
  mysql_root_detect_cli || return 1
  if [[ -n "${MYSQL_ROOT_PWD:-}" ]]; then
    printf "%s\n" "$sql" | MYSQL_PWD="$MYSQL_ROOT_PWD" "${MYSQL_ROOT_CLI[@]}" >>"$LOG_FILE" 2>&1
  else
    printf "%s\n" "$sql" | "${MYSQL_ROOT_CLI[@]}" >>"$LOG_FILE" 2>&1
  fi
}

mysql_root_query() {
  local sql="$1"
  mysql_root_detect_cli || return 1
  if [[ -n "${MYSQL_ROOT_PWD:-}" ]]; then
    printf "%s\n" "$sql" | MYSQL_PWD="$MYSQL_ROOT_PWD" "${MYSQL_ROOT_CLI[@]}" -N -B 2>>"$LOG_FILE"
  else
    printf "%s\n" "$sql" | "${MYSQL_ROOT_CLI[@]}" -N -B 2>>"$LOG_FILE"
  fi
}

db_sql_escape() {
  local input="$1"
  input=${input//\\/\\\\}
  input=${input//\'/\\\'}
  echo "$input"
}

db_validate_db_name() {
  local name="$1"
  if [[ -z "$name" || ${#name} -gt 64 || ! "$name" =~ ^[a-z0-9_-]+$ ]]; then
    error "Invalid database name: ${name}"
    return 1
  fi
}

db_validate_db_user() {
  local user="$1"
  if [[ -z "$user" || ${#user} -gt 32 || ! "$user" =~ ^[a-z0-9_-]+$ ]]; then
    error "Invalid database user: ${user}"
    return 1
  fi
}

switch_site_php() {
  local domain="$1" new_php="$2" keep_old="${3:-no}"
  if ! validate_domain "$domain"; then
    return 1
  fi
  read_site_metadata "$domain"
  local profile="${SITE_META[profile]:-generic}"
  if [[ "$profile" == "alias" ]]; then
    error "Cannot change PHP version for alias site ${domain}; update target site instead."
    return 1
  fi
  local project="${SITE_META[project]}"
  local root="${SITE_META[root]}"
  local socket_project="${SITE_META[php_socket_project]:-$project}"
  local old_php="${SITE_META[php]}"
  if [[ ! -d "$root" ]]; then
    warn "Project root ${root} not found; continuing"
  fi

  if [[ "$new_php" == "$old_php" ]]; then
    info "PHP version for ${domain} is already ${new_php}; nothing to do."
    return 0
  fi
  if [[ ! -d "/etc/php/${new_php}" ]]; then
    error "PHP ${new_php} is not installed."
    return 1
  fi

  create_php_pool "$socket_project" "$new_php" "$root" "$profile"
  if ! nginx_patch_php_socket "$domain" "$new_php" "$socket_project"; then
    return 1
  fi

  nginx -t >>"$LOG_FILE" 2>&1 || { error "nginx config test failed"; return 1; }
  os_svc_reload_or_restart nginx || true

  if [[ "$profile" == "laravel" ]]; then
    local cron_project="$project"
    if ! validate_project_slug "$cron_project"; then
      cron_project="$(project_slug_from_domain "$domain")"
    fi
    cron_site_write "$domain" "$cron_project" "$profile" "$root" "$new_php"
    local unit="/etc/systemd/system/laravel-queue-${project}.service"
    if [[ -f "$unit" ]]; then
      backup_file "$unit"
      local php_bin
      php_bin=$(resolve_php_bin "$new_php")
      perl -pi -e "s#^(ExecStart=)\\S+(\\s+.*)#\\1${php_bin}\\2#" "$unit"
      os_svc_daemon_reload || true
      os_svc_restart "laravel-queue-${project}.service" || warn "Failed to restart queue service laravel-queue-${project}.service"
    fi
  fi

  if [[ "$keep_old" != "yes" && -n "$old_php" && "$old_php" != "$new_php" ]]; then
    remove_php_pool_version "$socket_project" "$old_php"
  fi

  echo "===== PHP switch summary ====="
  echo "Domain      : ${domain}"
  echo "Profile     : ${profile}"
  echo "Socket proj : ${socket_project}"
  echo "PHP         : ${old_php} -> ${new_php}"
  echo "Nginx       : patched in-place (SSL preserved)"
  echo "Pool        : new ${new_php} created; old $([[ "$keep_old" == "yes" ]] && echo kept || echo removed)"
  if [[ "$profile" == "laravel" ]]; then
    echo "Cron        : /etc/cron.d/${project} refreshed"
    if [[ -f "/etc/systemd/system/laravel-queue-${project}.service" ]]; then
      echo "Queue unit  : updated to php ${new_php}"
    fi
  fi
}

read_site_metadata() {
  local domain="$1"
  local cfg="/etc/nginx/sites-available/${domain}.conf"
  declare -gA SITE_META=(
    ["domain"]="$domain"
    ["profile"]="generic"
    ["project"]="$(project_slug_from_domain "$domain")"
    ["root"]="${WWW_ROOT}/${domain}"
    ["php"]=""
    ["target"]=""
    ["php_socket_project"]=""
    ["ssl"]="none"
    ["meta_version"]=""
    ["nginx_template"]=""
    ["public_dir"]="public"
    ["host_mode"]="standard"
    ["wildcard_domain"]=""
  )
  if [[ -f "$cfg" ]]; then
    declare -A parsed=()
    if site_nginx_metadata_parse "$cfg" parsed; then
      local k
      for k in "${!parsed[@]}"; do
        SITE_META["$k"]="${parsed[$k]}"
      done
    else
      while IFS= read -r line; do
        if [[ "$line" =~ ^\#\ simai-([a-z-]+):[[:space:]]*(.*)$ ]]; then
          local key="${BASH_REMATCH[1]}"
          local val="${BASH_REMATCH[2]}"
          case "$key" in
            domain) SITE_META["domain"]="$val" ;;
            profile) SITE_META["profile"]="$val" ;;
            project) SITE_META["project"]="$val" ;;
            root) SITE_META["root"]="$val" ;;
            php) SITE_META["php"]="$val" ;;
            target) SITE_META["target"]="$val" ;;
            php-socket-project) SITE_META["php_socket_project"]="$val" ;;
            nginx-template) SITE_META["nginx_template"]="$val" ;;
            ssl) SITE_META["ssl"]="$val" ;;
            public-dir) SITE_META["public_dir"]="$val" ;;
            host-mode) SITE_META["host_mode"]="$val" ;;
            wildcard-domain) SITE_META["wildcard_domain"]="$val" ;;
          esac
        fi
      done <"$cfg"
    fi
  fi
  if [[ "${SITE_META[profile]}" == "alias" ]]; then
    if [[ -z "${SITE_META[php_socket_project]}" ]]; then
      SITE_META["php_socket_project"]="${SITE_META[project]}"
    fi
    [[ -z "${SITE_META[php]}" ]] && SITE_META["php"]="none"
    return 0
  fi
  [[ -z "${SITE_META[root]}" ]] && SITE_META["root"]="${WWW_ROOT}/${domain}"
  if [[ "${SITE_META[profile]}" == "static" ]]; then
    if [[ -z "${SITE_META[php]}" ]]; then
      SITE_META["php"]="none"
    fi
    if [[ -z "${SITE_META[php_socket_project]}" ]]; then
      SITE_META["php_socket_project"]="${SITE_META[project]}"
    fi
  else
    if [[ -z "${SITE_META[php]}" ]]; then
      local pool
      pool=$(detect_pool_for_project "${SITE_META[php_socket_project]:-${SITE_META[project]}}")
      if [[ -n "$pool" ]]; then
        SITE_META["php"]="$(echo "$pool" | awk -F'/' '{print $4}')"
      fi
    fi
    if [[ -z "${SITE_META[php_socket_project]}" ]]; then
      SITE_META["php_socket_project"]="${SITE_META[project]}"
    fi
    if [[ -z "${SITE_META[php]}" ]]; then
      mapfile -t _vers < <(installed_php_versions)
      SITE_META["php"]="${_vers[0]:-8.2}"
    fi
  fi
  return 0
}
