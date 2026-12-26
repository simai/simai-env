#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SIMAI_ENV_ROOT="$SCRIPT_DIR"
LOG_FILE=${LOG_FILE:-/var/log/simai-env.log}
SILENT=0
ACTION=install
DEPLOY_MODE=new
SIMAI_USER=simai
SIMAI_HOME=/home/${SIMAI_USER}
WWW_ROOT=${SIMAI_HOME}/www
PROJECT_NAME=""
PROJECT_PATH=""
DOMAIN=""
DB_NAME=""
DB_USER="simai"
DB_PASS=""
DB_HOST="127.0.0.1"
DB_PORT="3306"
PHP_VERSION=""
MYSQL_FLAVOR="mysql"
NODE_VERSION="22"
NODESOURCE_KEY_FPR="6F71F525282841EEDAF851B42F59B5F99B1BE0B4"
RUN_MIGRATIONS=0
RUN_OPTIMIZE=0
REMOVE_FILES=0
DROP_DB=0
DROP_DB_USER=0
CONFIRM=0
FORCE=0

mysql_root_exec_stdin() {
  local sql="$1"
  printf "%s
" "$sql" | mysql -uroot >>"$LOG_FILE" 2>&1
}


APT_UPDATED=0
PHP_BIN=""
QUEUE_TEMPLATE="${SCRIPT_DIR}/systemd/laravel-queue.service"
NGINX_TEMPLATE="${SCRIPT_DIR}/templates/nginx-laravel.conf"
ALLOW_RESERVED_DOMAIN=0
source "${SCRIPT_DIR}/lib/site_metadata.sh"
source "${SIMAI_ENV_ROOT}/lib/platform.sh"
source "${SIMAI_ENV_ROOT}/lib/os_adapter.sh"
source "${SIMAI_ENV_ROOT}/admin/lib/scheduler_utils.sh"
source "${SIMAI_ENV_ROOT}/admin/lib/php_fpm_host.sh"
if [[ -f /etc/simai-env.conf ]]; then
  # shellcheck disable=SC1091
  source /etc/simai-env.conf
fi

project_slug_from_domain() {
  local domain="$1"
  local slug
  slug=$(echo "$domain" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9]/-/g' -e 's/-\\+/-/g' -e 's/^-//' -e 's/-$//')
  [[ -z "$slug" ]] && slug="site"
  echo "$slug"
}

usage() {
  cat <<USAGE
Usage:
  simai-env.sh [install] --domain <domain> --project-name <project-slug> [options]
  simai-env.sh --existing --path <project-root> --domain <domain> [options]
  simai-env.sh clean --project-name <project-slug> --domain <domain> [clean options]
  simai-env.sh bootstrap [--php 8.2|none] [--mysql mysql|percona|none] [--node-version 22] [--silent]

Install options:
  --domain <fqdn>            Server name for nginx
  --project-name <name>      Project slug (used for pools/cron/queue/socket/log IDs)
  --path <dir>               Existing project path (sets --existing automatically)
  --existing                 Configure an existing Laravel project
  --db-name <name>           Database name (default: simai_<project-slug>)
  --db-user <name>           Database user (default: simai)
  --db-pass <pass>           Database password (generated if empty)
  --db-host <host>           Database host (default: 127.0.0.1)
  --db-port <port>           Database port (default: 3306)
  --php <version|none>       PHP version (default: 8.2 where ondrej/php covers the release,
                             otherwise the release's own PHP); none skips PHP and Composer
  --mysql <mysql|percona|none>  MySQL implementation (default: mysql); none skips it
  --node-version <N>         Node.js major version (default: 22)
  --run-migrations           Run php artisan migrate --force
  --optimize                 Run artisan caches (config/route/view)
  --silent                   Minimize console output
  --force                    Continue when non-critical checks fail
  --log-file <path>          Path for install log (default: /var/log/simai-env.log)
  --allow-reserved-domain    Permit reserved domains (RFC 2606) - not recommended

Clean options:
  clean                      Run cleanup mode
  --remove-files             Delete project files
  --drop-db                  Drop MySQL database
  --drop-db-user             Drop MySQL user
  --confirm                  Confirm destructive clean operations
  --php <version>            PHP version used for pool cleanup

Examples:
  simai-env.sh --domain <domain> --project-name blog --db-name blogdb --php 8.3
  simai-env.sh --existing --path /home/simai/www/<domain> --domain app.local --php 8.1
  simai-env.sh clean --project-name blog --domain <domain> --remove-files --drop-db --confirm
USAGE
}

log() {
  local level="$1"; shift
  local message="$*"
  local timestamp
  timestamp=$(date +"%Y-%m-%dT%H:%M:%S")
  mkdir -p "$(dirname "$LOG_FILE")"
  echo "${timestamp} [${level}] ${message}" >> "$LOG_FILE"
  if [[ $SILENT -eq 0 || $level == "ERROR" ]]; then
    echo "${timestamp} [${level}] ${message}"
  fi
}

info() { log "INFO" "$@"; }
warn() { log "WARN" "$@"; }
error() { log "ERROR" "$@"; }

run_long() {
  local desc="$1"; shift
  local has_tty=0
  [[ -t 1 && -r /dev/tty && -w /dev/tty ]] && has_tty=1
  local start
  start=$(date +%s)
  info "$desc"
  if command -v env >/dev/null 2>&1; then
    env "$@" >>"$LOG_FILE" 2>&1 &
  else
    "$@" >>"$LOG_FILE" 2>&1 &
  fi
  local cmd_pid=$!
  local spinner='|/-\\'
  local i=0
  local interrupted=0
  trap 'interrupted=1; kill '"$cmd_pid"' 2>/dev/null || true' INT TERM
  while kill -0 "$cmd_pid" 2>/dev/null; do
    if [[ $has_tty -eq 1 ]]; then
      local elapsed=$(( $(date +%s) - start ))
      printf "\r[%s] %s... %ss" "${spinner:i%4:1}" "$desc" "$elapsed" >/dev/tty
      i=$((i+1))
    fi
    sleep 1
  done
  wait "$cmd_pid"
  local rc=$?
  trap - INT TERM
  local elapsed=$(( $(date +%s) - start ))
  if [[ $has_tty -eq 1 ]]; then
    printf "\r" >/dev/tty
  fi
  if [[ $interrupted -eq 1 ]]; then
    [[ $has_tty -eq 1 ]] && echo "Interrupted" >/dev/tty || echo "Interrupted"
    return 130
  fi
  if [[ $rc -ne 0 ]]; then
    [[ $has_tty -eq 1 ]] && echo "[ERROR] ${desc} failed" >/dev/tty || echo "[ERROR] ${desc} failed"
    tail -n 80 "$LOG_FILE" 2>/dev/null || true
    return $rc
  fi
  if [[ $has_tty -eq 1 ]]; then
    printf "[OK] %s (%.0fs)\n" "$desc" "$elapsed" >/dev/tty
  else
    info "$desc completed in ${elapsed}s"
  fi
  return 0
}

progress_init() {
  PROGRESS_TOTAL=$1
  PROGRESS_CURRENT=0
}

progress_step() {
  local msg="$*"
  if [[ -z "${PROGRESS_TOTAL:-}" ]]; then
    info "[?/?] ${msg}"
    return
  fi
  PROGRESS_CURRENT=$((PROGRESS_CURRENT+1))
  info "[${PROGRESS_CURRENT}/${PROGRESS_TOTAL}] ${msg}"
}

progress_done() {
  local msg="${1:-Done}"
  if [[ -n "${PROGRESS_TOTAL:-}" && -n "${PROGRESS_CURRENT:-}" ]]; then
    info "[${PROGRESS_TOTAL}/${PROGRESS_TOTAL}] ${msg}"
  else
    info "${msg}"
  fi
  unset PROGRESS_TOTAL PROGRESS_CURRENT
}

fail() {
  error "$*"
  exit 1
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    fail "Run this script as root"
  fi
}

require_supported_os() {
  if ! platform_assert_supported_os; then
    fail "Unsupported OS. Supported only on $(platform_supported_matrix_string)"
  fi
  if ! os_adapter_init; then
    fail "Failed to initialize OS adapter"
  fi
}

validate_domain() {
  local domain="$1"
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
      warn "Domain ${domain_lc} is reserved for documentation/tests (RFC 2606)."
      if [[ "${ALLOW_RESERVED_DOMAIN:-0}" != "1" ]]; then
      fail "Set --allow-reserved-domain yes to continue with reserved domains (not recommended)."
      fi
      ;;
  esac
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

parse_args() {
  if [[ $# -eq 0 ]]; then
    usage
    exit 1
  fi
  local CONFIRM_VALUE=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      install|deploy)
        ACTION=install
        shift
        ;;
      bootstrap)
        ACTION=bootstrap
        shift
        ;;
      clean)
        ACTION=clean
        shift
        ;;
      --existing)
        DEPLOY_MODE=existing
        shift
        ;;
      --path)
        PROJECT_PATH="$2"
        DEPLOY_MODE=existing
        shift 2
        ;;
      --project-name)
        PROJECT_NAME="$2"
        shift 2
        ;;
      --domain)
        DOMAIN="$2"
        shift 2
        ;;
      --db-name)
        DB_NAME="$2"
        shift 2
        ;;
      --db-user)
        DB_USER="$2"
        shift 2
        ;;
      --db-pass)
        DB_PASS="$2"
        shift 2
        ;;
      --db-host)
        DB_HOST="$2"
        shift 2
        ;;
      --db-port)
        DB_PORT="$2"
        shift 2
        ;;
      --php)
        PHP_VERSION="$2"
        shift 2
        ;;
      --mysql)
        MYSQL_FLAVOR="$2"
        [[ "$MYSQL_FLAVOR" =~ ^(mysql|percona|none)$ ]] || fail "Invalid --mysql: ${MYSQL_FLAVOR} (expected mysql, percona or none)"
        shift 2
        ;;
      --node-version)
        NODE_VERSION="$2"
        [[ "$NODE_VERSION" =~ ^[0-9]{2}$ ]] || fail "Invalid --node-version: ${NODE_VERSION} (expected a major version such as 22)"
        shift 2
        ;;
      --run-migrations)
        RUN_MIGRATIONS=1
        shift
        ;;
      --optimize)
        RUN_OPTIMIZE=1
        shift
        ;;
      --remove-files)
        REMOVE_FILES=1
        shift
        ;;
      --drop-db)
        DROP_DB=1
        shift
        ;;
      --drop-db-user)
        DROP_DB_USER=1
        shift
        ;;
      --allow-reserved-domain)
        ALLOW_RESERVED_DOMAIN=1
        shift
        ;;
      --confirm)
        CONFIRM=1
        if [[ "${2:-}" =~ ^(yes|true|1)$ ]]; then
          shift 2
        else
          shift
        fi
        ;;
      --confirm=*)
        CONFIRM_VALUE="${1#*=}"
        if [[ "${CONFIRM_VALUE,,}" =~ ^(yes|true|1)$ ]]; then
          CONFIRM=1
        fi
        shift
        ;;
      --silent)
        SILENT=1
        shift
        ;;
      --force)
        FORCE=1
        shift
        ;;
      --log-file)
        LOG_FILE="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        fail "Unknown argument: $1"
        ;;
    esac
  done
}

ensure_defaults() {
  if [[ $ACTION == "bootstrap" ]]; then
    return 0
  fi
  [[ -n $PHP_VERSION ]] || PHP_VERSION="8.2"
  if [[ -z $PROJECT_NAME && -n $PROJECT_PATH ]]; then
    PROJECT_NAME=$(basename "$PROJECT_PATH")
  fi
  if [[ -z $PROJECT_NAME ]]; then
    fail "--project-name is required"
  fi
  if ! validate_project_slug "$PROJECT_NAME"; then
    return 1
  fi
  if [[ -z $DOMAIN ]]; then
    fail "--domain is required for install and clean"
  fi
  if [[ -z $PROJECT_PATH ]]; then
    PROJECT_PATH="${WWW_ROOT}/${PROJECT_NAME}"
  fi
  if ! validate_domain "$DOMAIN"; then
    return 1
  fi
  if ! validate_path "$PROJECT_PATH"; then
    return 1
  fi
  if [[ -z $DB_NAME ]]; then
    DB_NAME="simai_${PROJECT_NAME}"
  fi
  if [[ -z $DB_PASS ]]; then
    local chunk
    while (( ${#DB_PASS} < 32 )); do
      chunk=$(head -c 64 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
      DB_PASS+="$chunk"
    done
    DB_PASS="${DB_PASS:0:32}"
  fi
  if [[ $ACTION == "clean" && $CONFIRM -ne 1 ]]; then
    fail "--confirm flag is required for clean operations"
  fi
}

apt_update_once() {
  if [[ $APT_UPDATED -eq 0 ]]; then
    os_cmd_pkg_update
    if ! run_long "Running apt-get update" "${OS_CMD[@]}"; then
      fail "apt-get update failed"
    fi
    APT_UPDATED=1
  fi
}

install_packages() {
  apt_update_once
  os_cmd_pkg_install \
    software-properties-common ca-certificates curl gnupg lsb-release sudo cron acl \
    git unzip htop rsyslog logrotate certbot fail2ban iproute2
  run_long "Installing base utilities" "${OS_CMD[@]}" || fail "Failed to install base utilities"
  os_svc_enable_now cron || true
  if command -v systemctl >/dev/null 2>&1; then
    local load_state
    load_state=$(systemctl show -p LoadState --value certbot.timer 2>/dev/null || true)
    if [[ "$load_state" == "loaded" ]]; then
      systemctl enable --now certbot.timer >>"$LOG_FILE" 2>&1 || warn "Failed to enable certbot.timer"
    fi
  fi
}

configure_fail2ban_sshd() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    warn "fail2ban is not installed; skipping SSH ban baseline"
    return
  fi
  mkdir -p /etc/fail2ban/jail.d
  cat >/etc/fail2ban/jail.d/simai-sshd.local <<'EOF'
[sshd]
enabled = true
backend = systemd
mode = normal
maxretry = 5
findtime = 10m
bantime = 1h
EOF
  chmod 0644 /etc/fail2ban/jail.d/simai-sshd.local
  chown root:root /etc/fail2ban/jail.d/simai-sshd.local 2>/dev/null || true
  if command -v fail2ban-server >/dev/null 2>&1; then
    fail2ban-server -t >>"$LOG_FILE" 2>&1 || {
      warn "fail2ban configuration test failed; SSH ban baseline not enabled"
      return
    }
  fi
  os_svc_enable_now fail2ban || warn "Failed to enable fail2ban"
}

install_php_stack() {
  [[ "$PHP_VERSION" == none ]] && { info "PHP skipped (--php none)"; return 0; }
  apt_update_once
  if [[ "$PHP_VERSION" == "$(platform_native_php_version)" ]]; then
    info "Using PHP ${PHP_VERSION} from the Ubuntu repository"
  elif ! platform_ondrej_php_available; then
    fail "PHP ${PHP_VERSION} needs ondrej/php, which has no packages for ${PLATFORM_OS_CODENAME} yet; use --php $(platform_native_php_version)"
  elif ! grep -R "ondrej/php" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null | grep ondrej >/dev/null; then
    info "Adding ondrej/php PPA"
    os_cmd_pkg_add_ppa "ppa:ondrej/php"
    if ! run_long "Adding ondrej/php" "${OS_CMD[@]}"; then
      fail "Failed to add ondrej/php"
    fi
    APT_UPDATED=0
  fi
  apt_update_once
  local pkgs=(
    "php${PHP_VERSION}" "php${PHP_VERSION}-cli" "php${PHP_VERSION}-fpm" "php${PHP_VERSION}-mbstring"
    "php${PHP_VERSION}-intl" "php${PHP_VERSION}-curl" "php${PHP_VERSION}-zip" "php${PHP_VERSION}-xml"
    "php${PHP_VERSION}-gd" "php${PHP_VERSION}-imagick" "php${PHP_VERSION}-mysql" "php${PHP_VERSION}-bcmath" "php${PHP_VERSION}-redis"
  )
  # PHP 8.5 builds OPcache into the core; earlier versions package it.
  [[ "$(printf '%s\n8.5\n' "$PHP_VERSION" | sort -V | head -n1)" == 8.5 ]] || pkgs+=("php${PHP_VERSION}-opcache")
  os_cmd_pkg_install "${pkgs[@]}"
  if ! run_long "Installing PHP ${PHP_VERSION} stack" "${OS_CMD[@]}"; then
    fail "Failed to install PHP ${PHP_VERSION}"
  fi
  PHP_BIN=$(command -v "php${PHP_VERSION}" || true)
  if [[ -z $PHP_BIN ]]; then
    warn "php${PHP_VERSION} binary not found; falling back to php"
    PHP_BIN=$(command -v php || echo "/usr/bin/php")
  fi
  os_svc_enable_now "php${PHP_VERSION}-fpm" || true
  php_fpm_process_control_timeout_ensure "$PHP_VERSION" >/dev/null || warn "process_control_timeout not set for php${PHP_VERSION}-fpm"
}

install_nginx() {
  apt_update_once
  os_cmd_pkg_install nginx
  run_long "Installing nginx" "${OS_CMD[@]}" || fail "Failed to install nginx"
  os_svc_enable_now nginx || true
}

ensure_nginx_catchall_safe() {
  local catchall_avail="/etc/nginx/sites-available/000-catchall.conf"
  local catchall_enabled="/etc/nginx/sites-enabled/000-catchall.conf"
  if [[ ! -f "$catchall_avail" ]]; then
    cat >"$catchall_avail" <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    return 444;
}
EOF
  fi
  ln -sf "$catchall_avail" "$catchall_enabled"
  if [[ -e /etc/nginx/sites-enabled/default ]]; then
    local others
    others=$(find /etc/nginx/sites-enabled -maxdepth 1 -type l ! -name 'default' ! -name '000-catchall.conf' | wc -l)
    if [[ $others -eq 0 ]]; then
      rm -f /etc/nginx/sites-enabled/default
    fi
  fi
}

install_mysql() {
  [[ "$MYSQL_FLAVOR" == none ]] && { info "Database server skipped (--mysql none)"; return 0; }
  local fresh=no
  command -v mysqld >/dev/null 2>&1 || fresh=yes
  apt_update_once
  if [[ $MYSQL_FLAVOR == "percona" ]]; then
    if [[ ! -f /etc/apt/sources.list.d/percona-release.list ]]; then
      info "Adding Percona repository"
      local percona_tmp
      percona_tmp=$(mktemp -d) || fail "Cannot create a temporary directory"
      run_long "Downloading Percona release package" curl -fsSL -o "${percona_tmp}/percona-release.deb" https://repo.percona.com/apt/percona-release_latest.generic_all.deb || fail "Cannot download Percona release package"
        os_cmd_pkg_install_deb "${percona_tmp}/percona-release.deb"
        run_long "Installing Percona release package" "${OS_CMD[@]}" || fail "Failed to install Percona release package"
      rm -rf "$percona_tmp"
      run_long "Configuring Percona repo" percona-release setup ps80 -y || fail "Failed to configure Percona repo"
      APT_UPDATED=0
    fi
    apt_update_once
    info "Installing Percona Server 8.0"
    os_cmd_pkg_install percona-server-server percona-server-client
    run_long "Installing Percona Server 8.0" "${OS_CMD[@]}" || fail "Failed to install Percona Server 8.0"
  else
    os_cmd_pkg_install mysql-server
    run_long "Installing MySQL Server" "${OS_CMD[@]}" || fail "Failed to install MySQL Server"
  fi
  # A database server this install brought listens on this host only (Percona
  # listens on every address by default); db network opens it on purpose.
  if [[ "$fresh" == yes && -d /etc/mysql/conf.d && ! -e /etc/mysql/conf.d/99-simai-network.cnf ]]; then
    printf '[mysqld]\nbind-address = 127.0.0.1\nmysqlx-bind-address = 127.0.0.1\n' >/etc/mysql/conf.d/99-simai-network.cnf
    chmod 0644 /etc/mysql/conf.d/99-simai-network.cnf
    os_svc_restart mysql >>"$LOG_FILE" 2>&1 || warn "MySQL did not restart with the local-only setting"
  fi
  os_svc_enable_now mysql || true
}

install_redis() {
  apt_update_once
  os_cmd_pkg_install redis-server
  run_long "Installing redis-server" "${OS_CMD[@]}" || fail "Failed to install redis-server"
  os_svc_enable_now redis-server || true
}

install_mail_transport() {
  apt_update_once
  export DEBIAN_FRONTEND=noninteractive
  if command -v debconf-set-selections >/dev/null 2>&1; then
    printf '%s\n' \
      "postfix postfix/mailname string localhost" \
      "postfix postfix/main_mailer_type select Local only" \
      "postfix postfix/destinations string localhost.localdomain, localhost" \
      "postfix postfix/protocols select all" \
      "postfix postfix/chattr boolean false" | debconf-set-selections || true
  fi
  os_cmd_pkg_install postfix
  run_long "Installing local mail transport (postfix)" "${OS_CMD[@]}" || warn "Failed to install postfix"
  os_svc_enable_now postfix || true
}

# Adds the NodeSource apt repository without running a remote script as root:
# the signing key is pinned by fingerprint and the repo uses signed-by.
add_nodesource_repo() {
  local keyring="/etc/apt/keyrings/nodesource.gpg" tmpdir fpr
  if ! command -v gpg >/dev/null 2>&1; then
    apt_update_once
    os_cmd_pkg_install gnupg
    run_long "Installing gnupg" "${OS_CMD[@]}" || return 1
  fi
  tmpdir=$(mktemp -d) || return 1
  if ! curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o "${tmpdir}/key.asc"; then
    rm -rf "$tmpdir"
    return 1
  fi
  fpr=$(gpg --show-keys --with-colons "${tmpdir}/key.asc" 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}')
  if [[ "$fpr" != "$NODESOURCE_KEY_FPR" ]]; then
    rm -rf "$tmpdir"
    error "NodeSource signing key fingerprint mismatch: ${fpr:-none}"
    return 1
  fi
  install -d -m 0755 /etc/apt/keyrings
  gpg --dearmor <"${tmpdir}/key.asc" >"${tmpdir}/nodesource.gpg" || { rm -rf "$tmpdir"; return 1; }
  install -m 0644 "${tmpdir}/nodesource.gpg" "$keyring"
  rm -rf "$tmpdir"
  # Repos written by the upstream setup script use another keyring path;
  # two different signed-by values for one repo make apt fail.
  rm -f /etc/apt/sources.list.d/nodesource.sources /usr/share/keyrings/nodesource.gpg
  printf 'deb [signed-by=%s] https://deb.nodesource.com/node_%s.x nodistro main\n' "$keyring" "$NODE_VERSION" \
    >/etc/apt/sources.list.d/nodesource.list
  printf 'Package: nodejs\nPin: origin deb.nodesource.com\nPin-Priority: 600\n' >/etc/apt/preferences.d/nodesource
  APT_UPDATED=0
  apt_update_once
}

install_node() {
  if command -v node >/dev/null 2>&1; then
    local current
    current=$(node -v | sed 's/v//' | cut -d'.' -f1)
    if [[ $current == "$NODE_VERSION" ]]; then
      info "Node.js $NODE_VERSION already installed"
      return
    fi
  fi
  [[ "$NODE_VERSION" =~ ^[0-9]{2}$ ]] || fail "Invalid Node.js major version: ${NODE_VERSION}"
  add_nodesource_repo || fail "Failed to add NodeSource"
  os_cmd_pkg_install nodejs
  run_long "Installing Node.js ${NODE_VERSION}" "${OS_CMD[@]}" || fail "Failed to install Node.js ${NODE_VERSION}"
}

install_composer() {
  [[ "$PHP_VERSION" == none ]] && return 0
  if command -v composer >/dev/null 2>&1; then
    info "Composer already installed"
    return
  fi
  # A run without a login session (systemd-run, cloud-init) has no HOME, and
  # composer-setup.php refuses to run without HOME or COMPOSER_HOME.
  [[ -n "${HOME:-}" ]] || export HOME=/root
  local php_cmd
  php_cmd=${PHP_BIN:-$(command -v "php${PHP_VERSION}" || true)}
  php_cmd=${php_cmd:-$(command -v php || echo "/usr/bin/php")}
  local sig
  sig=$(curl -fsSL https://composer.github.io/installer.sig)
  run_long "Downloading Composer installer" $php_cmd -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" || fail "Failed to download Composer installer"
  run_long "Verifying Composer installer checksum" $php_cmd -r "if (hash_file('SHA384', 'composer-setup.php') !== '$sig') { echo 'Installer corrupt'; exit(1); }" || fail "Composer installer checksum failed"
  run_long "Installing Composer" $php_cmd composer-setup.php --install-dir=/usr/local/bin --filename=composer || fail "Composer install failed"
  run_long "Cleaning up Composer installer" $php_cmd -r "unlink('composer-setup.php');" || true
}

ensure_user() {
  if ! id -u "$SIMAI_USER" >/dev/null 2>&1; then
    info "Creating user ${SIMAI_USER}"
    useradd -m -s /bin/bash "$SIMAI_USER"
  fi
  usermod -a -G www-data "$SIMAI_USER" || true
  # The parent of the home directory (usually /home) must stay root-owned;
  # earlier releases handed it to SIMAI_USER, so repair that state here.
  local home_parent
  home_parent=$(dirname "$SIMAI_HOME")
  if [[ "$home_parent" == /home && "$(stat -c '%U' "$home_parent" 2>/dev/null)" == "$SIMAI_USER" ]]; then
    chown root:root "$home_parent" && chmod 0755 "$home_parent"
  fi
  install -d -o "$SIMAI_USER" -g www-data "$SIMAI_HOME" 2>/dev/null || true
  install -d -o "$SIMAI_USER" -g www-data "$WWW_ROOT" 2>/dev/null || true
  chown "$SIMAI_USER":www-data "$SIMAI_HOME" "$WWW_ROOT" 2>/dev/null || true
}

run_as_simai() {
  local cmd="$1"
  sudo -u "$SIMAI_USER" -H env HOME="$SIMAI_HOME" bash -lc "$cmd"
}

prepare_project_paths() {
  mkdir -p "$PROJECT_PATH"
  chown -R "$SIMAI_USER":www-data "$PROJECT_PATH"
}

create_database() {
  info "Configuring database ${DB_NAME}"
  mysql_root_exec_stdin "CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" || warn "Failed to create database ${DB_NAME}"
  mysql_root_exec_stdin "CREATE USER IF NOT EXISTS '${DB_USER}'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';" || warn "Failed to create user ${DB_USER}@127.0.0.1"
  mysql_root_exec_stdin "CREATE USER IF NOT EXISTS '${DB_USER}'@'localhost' IDENTIFIED BY '${DB_PASS}';" || warn "Failed to create user ${DB_USER}@localhost"
  mysql_root_exec_stdin "GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'127.0.0.1';" || warn "Failed to grant privileges to ${DB_USER}@127.0.0.1"
  mysql_root_exec_stdin "GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'localhost';" || warn "Failed to grant privileges to ${DB_USER}@localhost"
  mysql_root_exec_stdin "GRANT SESSION_VARIABLES_ADMIN ON *.* TO '${DB_USER}'@'127.0.0.1';" || warn "Failed to grant session variable privileges to ${DB_USER}@127.0.0.1"
  mysql_root_exec_stdin "GRANT SESSION_VARIABLES_ADMIN ON *.* TO '${DB_USER}'@'localhost';" || warn "Failed to grant session variable privileges to ${DB_USER}@localhost"
  mysql_root_exec_stdin "FLUSH PRIVILEGES;" || warn "Failed to flush privileges for ${DB_USER}"
}

copy_env_if_needed() {
  local env_file="$PROJECT_PATH/.env"
  if [[ ! -f $env_file ]]; then
    if [[ -f "$PROJECT_PATH/.env.example" ]]; then
      cp "$PROJECT_PATH/.env.example" "$env_file"
    else
      cat >"$env_file" <<EOF_ENV
APP_NAME=${PROJECT_NAME}
APP_ENV=production
APP_KEY=
APP_DEBUG=false
APP_URL=http://${DOMAIN}

LOG_CHANNEL=stack

DB_CONNECTION=mysql
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
DB_DATABASE=${DB_NAME}
DB_USERNAME=${DB_USER}
DB_PASSWORD=${DB_PASS}

CACHE_DRIVER=redis
QUEUE_CONNECTION=redis
SESSION_DRIVER=redis
REDIS_HOST=127.0.0.1
EOF_ENV
    fi
  fi
}

set_env_value() {
  local key="$1"; local value="$2"; local file="$PROJECT_PATH/.env"
  if grep -q "^${key}=" "$file"; then
    sed -i "s#^${key}=.*#${key}=${value}#" "$file"
  else
    echo "${key}=${value}" >> "$file"
  fi
}

configure_env() {
  copy_env_if_needed
  set_env_value "APP_URL" "http://${DOMAIN}"
  set_env_value "DB_CONNECTION" "mysql"
  set_env_value "DB_HOST" "$DB_HOST"
  set_env_value "DB_PORT" "$DB_PORT"
  set_env_value "DB_DATABASE" "$DB_NAME"
  set_env_value "DB_USERNAME" "$DB_USER"
  set_env_value "DB_PASSWORD" "$DB_PASS"
}

deploy_new_project() {
  if [[ -f "$PROJECT_PATH/artisan" && $FORCE -eq 0 ]]; then
    warn "Project already exists at ${PROJECT_PATH}; skipping create-project"
    return
  fi
  local base_dir
  base_dir=$(dirname "$PROJECT_PATH")
  info "Creating new Laravel project ${PROJECT_NAME}"
  run_as_simai "cd \"$base_dir\" && composer create-project --no-interaction laravel/laravel \"$PROJECT_NAME\"" >>"$LOG_FILE" 2>&1
}

configure_existing_project() {
  if [[ ! -f "$PROJECT_PATH/artisan" ]]; then
    fail "artisan not found in ${PROJECT_PATH}; is this a Laravel project?"
  fi
  info "Installing composer dependencies"
  run_as_simai "cd \"${PROJECT_PATH}\" && composer install --no-interaction --prefer-dist" >>"$LOG_FILE" 2>&1 || warn "composer install failed"
}

run_artisan() {
  local args="$1"
  if [[ ! -x $PHP_BIN ]]; then
    PHP_BIN=$(command -v php || echo "/usr/bin/php")
  fi
  run_as_simai "cd \"${PROJECT_PATH}\" && ${PHP_BIN} artisan ${args}" >>"$LOG_FILE" 2>&1
}

finalize_laravel() {
  configure_env
  info "Generating APP_KEY"
  run_artisan "key:generate --force"
  info "Linking storage"
  run_artisan "storage:link" || warn "storage:link failed"
  if [[ $RUN_MIGRATIONS -eq 1 ]]; then
    info "Running migrations"
    run_artisan "migrate --force" || warn "migrate failed"
  fi
  if [[ $RUN_OPTIMIZE -eq 1 ]]; then
    info "Caching config/routes/views"
    run_artisan "config:cache" || warn "config:cache failed"
    run_artisan "route:cache" || warn "route:cache failed"
    run_artisan "view:cache" || warn "view:cache failed"
  fi
}

configure_php_pool() {
  local pool_dir="/etc/php/${PHP_VERSION}/fpm/pool.d"
  mkdir -p "$pool_dir"
  local pool_file="${pool_dir}/${PROJECT_NAME}.conf"
  # ondemand stops the only idle worker after the idle timeout; a request that
  # arrives at that moment waits until nginx gives up (504). dynamic keeps one.
  local fpm_pm="${SIMAI_PERF_FPM_PM:-dynamic}"
  local fpm_max_children="${SIMAI_PERF_FPM_MAX_CHILDREN:-10}"
  local fpm_max_spare=2
  [[ "$fpm_max_children" == 1 ]] && fpm_max_spare=1
  local fpm_idle_timeout="${SIMAI_PERF_FPM_IDLE_TIMEOUT:-10s}"
  local fpm_max_requests="${SIMAI_PERF_FPM_MAX_REQUESTS:-500}"
  cat >"$pool_file" <<EOF
[${PROJECT_NAME}]
user = ${SIMAI_USER}
group = www-data
listen = /run/php/php${PHP_VERSION}-fpm-${PROJECT_NAME}.sock
listen.owner = ${SIMAI_USER}
listen.group = www-data
listen.mode = 0660
pm = ${fpm_pm}
pm.max_children = ${fpm_max_children}
pm.start_servers = 1
pm.min_spare_servers = 1
pm.max_spare_servers = ${fpm_max_spare}
pm.process_idle_timeout = ${fpm_idle_timeout}
pm.max_requests = ${fpm_max_requests}
request_terminate_timeout = 120s
chdir = ${PROJECT_PATH}
clear_env = yes
security.limit_extensions = .php
php_admin_value[error_log] = /var/log/php${PHP_VERSION}-fpm-${PROJECT_NAME}.log
php_admin_flag[log_errors] = on
EOF
  os_svc_reload_or_restart "php${PHP_VERSION}-fpm" || true
}

configure_nginx_site() {
  if [[ ! -f $NGINX_TEMPLATE ]]; then
    fail "nginx template not found at ${NGINX_TEMPLATE}"
  fi
  local site_available="/etc/nginx/sites-available/${DOMAIN}.conf"
  local site_enabled="/etc/nginx/sites-enabled/${DOMAIN}.conf"
  if [[ -f "$site_available" ]]; then
    local ts backup
    ts=$(date +%Y%m%d%H%M%S)
    backup="${site_available}.bak.${ts}"
    if cp -p "$site_available" "$backup" >>"$LOG_FILE" 2>&1; then
      info "Backed up existing nginx config to ${backup}"
    else
      warn "Failed to backup existing nginx config ${site_available}"
    fi
  fi
  local simai_profile="laravel"
  local slug="${PROJECT_NAME}"
  if [[ -z "$slug" ]] || ! validate_project_slug "$slug"; then
    slug="$(project_slug_from_domain "$DOMAIN")"
  fi
  local public_dir="public"
  local doc_root="${PROJECT_PATH}/${public_dir}"
  local template_id="laravel"
  mkdir -p "$doc_root"
  chown -R "$SIMAI_USER":www-data "$doc_root" 2>/dev/null || true
  local meta_block
  meta_block=$(site_nginx_metadata_render "$DOMAIN" "$slug" "$simai_profile" "$PROJECT_PATH" "$PROJECT_NAME" "$PHP_VERSION" "none" "" "" "$slug" "$template_id" "$public_dir")
  {
    printf "%s\n" "$meta_block"
    sed -e "s#{{SERVER_NAME}}#${DOMAIN}#g" \
        -e "s#{{PROJECT_ROOT}}#${PROJECT_PATH}#g" \
        -e "s#{{DOC_ROOT}}#${doc_root}#g" \
        -e "s#{{ACME_ROOT}}#${doc_root}#g" \
        -e "s#{{PROJECT_NAME}}#${PROJECT_NAME}#g" \
        -e "s#{{PHP_VERSION}}#${PHP_VERSION}#g" \
        -e "s#{{PHP_SOCKET_PROJECT}}#${PROJECT_NAME}#g" "$NGINX_TEMPLATE"
  } > "$site_available"
  ln -sf "$site_available" "$site_enabled"
  if [[ -f /etc/nginx/sites-enabled/default ]]; then
    rm -f /etc/nginx/sites-enabled/default
  fi
  nginx -t >>"$LOG_FILE" 2>&1 || fail "nginx config test failed"
  os_svc_reload_or_restart nginx || true
}

reload_cron_daemon() {
  os_svc_reload_or_restart cron || true
}

configure_cron() {
  local slug="$PROJECT_NAME"
  if ! validate_project_slug "$slug"; then
    slug="$(project_slug_from_domain "$DOMAIN")"
  fi
  local cron_file="/etc/cron.d/${slug}"
  local php_cli
  php_cli=$(command -v "php${PHP_VERSION}" || true)
  [[ -z "$php_cli" ]] && php_cli="${PHP_BIN:-$(command -v php || echo "/usr/bin/php")}"
  cat >"$cron_file" <<EOF
# simai-managed: yes
# simai-domain: ${DOMAIN}
# simai-slug: ${slug}
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=""
* * * * * ${SIMAI_USER} cd ${PROJECT_PATH} && ${php_cli} artisan schedule:run >> /dev/null 2>&1
EOF
  chmod 644 "$cron_file" 2>/dev/null || true
  chown root:root "$cron_file" 2>/dev/null || true
  reload_cron_daemon
}

configure_queue_service() {
  if [[ ! -f $QUEUE_TEMPLATE ]]; then
    fail "queue template not found at ${QUEUE_TEMPLATE}"
  fi
  local unit_name="laravel-queue-${PROJECT_NAME}.service"
  local unit_path="/etc/systemd/system/${unit_name}"
  sed -e "s#{{PROJECT_NAME}}#${PROJECT_NAME}#g" \
      -e "s#{{PROJECT_ROOT}}#${PROJECT_PATH}#g" \
      -e "s#{{PHP_BIN}}#${PHP_BIN:-/usr/bin/php}#g" \
      -e "s#{{USER}}#${SIMAI_USER}#g" \
      -e "s#{{GROUP}}#www-data#g" "$QUEUE_TEMPLATE" > "$unit_path"
  os_svc_daemon_reload || true
  os_svc_enable_now "$unit_name" || warn "Failed to enable ${unit_name}"
}

install_stack() {
  install_packages
  configure_fail2ban_sshd
  install_php_stack
  install_nginx
  install_mysql
  install_redis
  install_mail_transport
  install_node
  install_composer
}

clean_cron() {
  local slug="${PROJECT_NAME}"
  if ! validate_project_slug "$slug"; then
    slug="$(project_slug_from_domain "$DOMAIN")"
  fi
  local cron_file="/etc/cron.d/${slug}"
  if [[ -f "$cron_file" ]]; then
    rm -f "$cron_file"
    reload_cron_daemon
  fi
}

clean_queue() {
  local unit_path="/etc/systemd/system/laravel-queue-${PROJECT_NAME}.service"
  if [[ -f $unit_path ]]; then
    os_svc_disable_now "laravel-queue-${PROJECT_NAME}.service" || true
    rm -f "$unit_path"
    os_svc_daemon_reload || true
  fi
}

clean_nginx() {
  local site_available="/etc/nginx/sites-available/${DOMAIN}.conf"
  local site_enabled="/etc/nginx/sites-enabled/${DOMAIN}.conf"
  rm -f "$site_enabled" "$site_available"
  if command -v nginx >/dev/null 2>&1; then
    nginx -t >>"$LOG_FILE" 2>&1 || warn "nginx test failed after cleanup"
  os_svc_reload nginx || true
  fi
}

clean_php_pool() {
  shopt -s nullglob
  local pools=(/etc/php/*/fpm/pool.d/"${PROJECT_NAME}.conf")
  if [[ -n ${pools[*]:-} ]]; then
    rm -f "${pools[@]}"
  fi
  os_svc_reload "php${PHP_VERSION}-fpm" || true
  for svc in /etc/init.d/php*fpm; do
    os_svc_reload "$(basename "$svc" .service)" || true
  done
  shopt -u nullglob
}

clean_database() {
  if [[ $DROP_DB -eq 1 ]]; then
    mysql_root_exec_stdin "DROP DATABASE IF EXISTS \`${DB_NAME}\`;" || warn "Failed to drop database ${DB_NAME}"
  fi
  if [[ $DROP_DB_USER -eq 1 ]]; then
    mysql_root_exec_stdin "DROP USER IF EXISTS '${DB_USER}'@'127.0.0.1';" || warn "Failed to drop user ${DB_USER}@127.0.0.1"
    mysql_root_exec_stdin "DROP USER IF EXISTS '${DB_USER}'@'localhost';" || warn "Failed to drop user ${DB_USER}@localhost"
    mysql_root_exec_stdin "DROP USER IF EXISTS '${DB_USER}'@'%';" || warn "Failed to drop legacy wildcard user ${DB_USER}@%"
  fi
}

clean_project_files() {
  if [[ $REMOVE_FILES -eq 1 && -n $PROJECT_PATH && $PROJECT_PATH != "/" ]]; then
    if ! validate_path "$PROJECT_PATH"; then
      warn "Skipping project file removal due to unsafe path: ${PROJECT_PATH}"
      return
    fi
    info "Removing project files at ${PROJECT_PATH}"
    rm -rf "$PROJECT_PATH"
  fi
}

install_flow() {
  info "Starting simai environment install"
  ensure_user
  prepare_project_paths
  install_stack
  create_database
  if [[ $DEPLOY_MODE == "existing" ]]; then
    configure_existing_project
  else
    deploy_new_project
  fi
  configure_env
  finalize_laravel
  configure_php_pool
  configure_nginx_site
  configure_cron
  configure_queue_service
  info "Installation complete for ${PROJECT_NAME}"
}

clean_flow() {
  info "Starting cleanup for ${PROJECT_NAME}"
  clean_cron
  clean_queue
  clean_nginx
  clean_php_pool
  clean_database
  clean_project_files
  info "Cleanup complete"
}

bootstrap_flow() {
  info "Starting bootstrap (no sites will be created)"
  progress_init 11
  progress_step "Checking OS compatibility"
  platform_detect_os
  platform_print_os_support_status || fail "Unsupported OS. Supported only on $(platform_supported_matrix_string)"
  progress_step "Ensuring simai user and base directories"
  ensure_user
  mkdir -p "$WWW_ROOT"
  chown "$SIMAI_USER":www-data "$WWW_ROOT"
  progress_step "Installing base utilities"
  install_packages
  configure_fail2ban_sshd
  [[ -n "$PHP_VERSION" ]] || PHP_VERSION=$(platform_default_php_version)
  [[ -n "$PHP_VERSION" ]] || fail "No default PHP for ${PLATFORM_OS_PRETTY}; pass --php <version> or --php none"
  progress_step "Installing PHP ${PHP_VERSION}"
  install_php_stack
  progress_step "Installing nginx"
  install_nginx
  ensure_nginx_catchall_safe
  progress_step "Installing database server (${MYSQL_FLAVOR})"
  install_mysql
  progress_step "Installing redis"
  install_redis
  progress_step "Installing local mail transport"
  install_mail_transport
  progress_step "Installing Node.js ${NODE_VERSION}"
  install_node
  progress_step "Installing Composer"
  install_composer
  progress_step "Installing simai scheduler"
  scheduler_bootstrap_install
  progress_done "Bootstrap completed"
}

main() {
  parse_args "$@"
  require_root
  require_supported_os
  mkdir -p "$(dirname "$LOG_FILE")"
  touch "$LOG_FILE"
  if [[ $ACTION == "bootstrap" ]]; then
    bootstrap_flow
    return
  fi
  ensure_defaults
  if [[ $ACTION == "clean" ]]; then
    clean_flow
  else
    install_flow
  fi
}

main "$@"
