#!/usr/bin/env bash

# Site data backups: database dump + project files + site config, with
# retention, integrity checks, optional age encryption and rsync off-site copy.
# Layout: <dest>/<domain>/<YYYYmmdd-HHMMSS>/{db.sql.gz,files.tar.gz,config.tar.gz,manifest.txt,SHA256SUMS}
# plus db-extra-<name>.sql.gz for each extra database of the site (1.70.0,
# listed in manifest.txt as db_extra=name1,name2).

BACKUP_DATA_DEFAULT_DEST="${SIMAI_BACKUP_DEST:-/var/backups/simai}"
BACKUP_DATA_LOG="/var/log/simai-backup.log"
BACKUP_DATA_VERIFY_STATE="${SIMAI_BACKUP_VERIFY_STATE:-/var/lib/simai-env/backup-verify}"
BACKUP_DATA_RUNS="${SIMAI_BACKUP_RUNS:-/var/lib/simai-env/backup-runs}"

backup_data_validate_keep() {
  local keep="$1"
  if [[ ! "$keep" =~ ^[0-9]+$ ]] || (( keep < 1 || keep > 365 )); then
    error "--keep must be a number between 1 and 365"
    return 1
  fi
}

backup_data_validate_dest() {
  local dest="$1" normalized
  validate_path "$dest" || return 1
  normalized=$(realpath -m "$dest")
  if [[ -n "${WWW_ROOT:-}" && ( "$normalized" == "${WWW_ROOT%/}" || "$normalized" == "${WWW_ROOT%/}/"* ) ]]; then
    error "Backup destination must not be inside the web root ${WWW_ROOT}"
    return 1
  fi
}

# Destination for rsync over SSH: user@host:/absolute/path
backup_data_validate_offsite() {
  local target="$1"
  [[ -z "$target" ]] && return 0
  if [[ ! "$target" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:/[A-Za-z0-9._/-]+$ ]]; then
    error "--offsite must look like user@host:/absolute/path"
    return 1
  fi
}

# Heavy backup work (archiving, compression, dumps, checksums, checks) runs
# at low CPU and I/O priority so the sites and the panel stay responsive.
# SIMAI_BACKUP_NICE: 0-19 (default 10; 0 keeps normal CPU priority). ionice
# (util-linux) is used when present and allowed, otherwise silently skipped.
# Each process of a pipeline is wrapped on its own, so exit codes and
# pipefail checks stay as they were.
backup_data_lowprio_init() {
  [[ "${BACKUP_LOWPRIO_READY:-0}" == 1 ]] && return 0
  BACKUP_LOWPRIO=()
  local n="${SIMAI_BACKUP_NICE:-10}"
  if [[ "$n" =~ ^[0-9]{1,2}$ ]] && (( 10#$n <= 19 )); then n=$((10#$n)); else n=10; fi
  if (( n > 0 )) && nice -n "$n" true >/dev/null 2>&1; then
    BACKUP_LOWPRIO+=(nice -n "$n")
  fi
  if command -v ionice >/dev/null 2>&1 && ionice -c3 true >/dev/null 2>&1; then
    BACKUP_LOWPRIO+=(ionice -c3)
  fi
  BACKUP_LOWPRIO_READY=1
}

backup_lowprio() {
  backup_data_lowprio_init
  ${BACKUP_LOWPRIO[@]+"${BACKUP_LOWPRIO[@]}"} "$@"
}

backup_data_dump_cli() {
  mysql_root_detect_cli || return 1
  BACKUP_DATA_DUMP_CLI=("${MYSQL_ROOT_CLI[@]}")
  BACKUP_DATA_DUMP_CLI[0]="mysqldump"
}

backup_data_file_excludes() {
  local profile="$1"
  # restore-archive: an already compressed backup kept next to the docroot
  # after a restore; packing it again only doubles the size and the load.
  # restore-download: a download for bitrix restore-ready --url in progress.
  printf '%s\n' './.git' './restore-archive' './restore-download' '*/node_modules' './storage/logs' './storage/framework/cache' \
    './storage/framework/sessions' './storage/framework/views'
  # One call's own extra patterns, one per line (bitrix restore-ready leaves
  # out the archive volumes it is about to restore from).
  [[ -z "${BACKUP_DATA_EXTRA_EXCLUDES:-}" ]] || printf '%s\n' "$BACKUP_DATA_EXTRA_EXCLUDES"
  if [[ "$profile" == "bitrix" ]]; then
    printf '%s\n' './public/bitrix/cache' './public/bitrix/managed_cache' './public/bitrix/stack_cache' \
      './public/bitrix/backup' './public/upload/resize_cache'
  fi
}

backup_data_dump_db() {
  local db_name="$1" out="$2" engine="${3:-mysql}"
  if [[ "$engine" == pgsql ]]; then
    pgsql_dump_gz "$db_name" "$out"
    return
  fi
  backup_data_dump_cli || return 1
  local rc=0
  if [[ -n "${MYSQL_ROOT_PWD:-}" ]]; then
    MYSQL_PWD="$MYSQL_ROOT_PWD" backup_lowprio "${BACKUP_DATA_DUMP_CLI[@]}" --single-transaction --quick --routines --triggers \
      --events --hex-blob --no-tablespaces --default-character-set=utf8mb4 "$db_name" 2>>"$LOG_FILE" | backup_lowprio gzip -c >"$out" || rc=$?
  else
    backup_lowprio "${BACKUP_DATA_DUMP_CLI[@]}" --single-transaction --quick --routines --triggers \
      --events --hex-blob --no-tablespaces --default-character-set=utf8mb4 "$db_name" 2>>"$LOG_FILE" | backup_lowprio gzip -c >"$out" || rc=$?
  fi
  return "$rc"
}

backup_data_archive_files() {
  local root="$1" profile="$2" out="$3"
  local -a excludes=()
  local pattern
  while IFS= read -r pattern; do
    excludes+=("--exclude=${pattern}")
  done < <(backup_data_file_excludes "$profile")
  # Release layout: keep only the release that is live.
  if [[ -L "${root}/current" && -d "${root}/releases" ]]; then
    local live release
    live=$(basename "$(readlink "${root}/current")")
    for release in "${root}"/releases/*/; do
      release=$(basename "$release")
      [[ "$release" == "$live" ]] || excludes+=("--exclude=./releases/${release}")
    done
  fi
  local rc=0
  backup_lowprio tar -czf "$out" --warning=no-file-changed --warning=no-file-removed "${excludes[@]}" -C "$root" . 2>>"$LOG_FILE" || rc=$?
  # GNU tar exits 1 when files changed while being read on a live site.
  (( rc == 0 || rc == 1 ))
}

# The backup's keep_until (manifest.txt) as epoch seconds, or nothing.
backup_data_keep_until() {
  local value
  value=$(sed -n 's/^keep_until=\([0-9T:Z-]*\)$/\1/p' "$1/manifest.txt" 2>/dev/null | head -n1)
  [[ -n "$value" ]] && date -u -d "$value" +%s 2>/dev/null
}

# A backup still on hold (taken before a removal, 1.64.0) is neither pruned
# nor counted toward --keep.
backup_data_prune() {
  local domain_dir="$1" keep="$2"
  local old name until now
  now=$(date +%s)
  find "$domain_dir" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*-[0-9]*' -printf '%f\n' 2>/dev/null \
    | while IFS= read -r name; do
      until=$(backup_data_keep_until "${domain_dir}/${name}")
      [[ -n "$until" ]] && (( until > now )) && continue
      printf '%s\n' "$name"
    done | sort -r | awk -v keep="$keep" 'NR > keep' \
    | while IFS= read -r old; do
      [[ "$old" =~ ^[0-9]{8}-[0-9]{6}$ ]] && rm -rf --one-file-system -- "${domain_dir:?}/${old}"
    done
}

backup_data_encrypt() {
  local dir="$1" recipient="$2" f
  command -v age >/dev/null 2>&1 || { error "age is not installed (apt-get install age)"; return 1; }
  for f in db.sql.gz files.tar.gz config.tar.gz $(backup_data_extra_files "$dir"); do
    [[ -f "${dir}/${f}" ]] || continue
    backup_lowprio age -r "$recipient" -o "${dir}/${f}.age" "${dir}/${f}" || return 1
    rm -f -- "${dir:?}/${f}"
  done
}

# The extra database dumps present in a backup directory (file names).
backup_data_extra_files() {
  local f
  for f in "$1"/db-extra-*.sql.gz; do
    [[ -f "$f" ]] && basename "$f"
  done
  return 0
}

# The extra database names a backup's manifest lists (db_extra=), one per line.
backup_data_manifest_extras() {
  local raw name
  raw=$(sed -n 's/^db_extra=//p' "$1/manifest.txt" 2>/dev/null | head -n1)
  [[ -n "$raw" ]] || return 0
  local -a names=()
  IFS=',' read -r -a names <<<"$raw"
  for name in "${names[@]}"; do
    [[ "$name" =~ ^[a-z0-9_]{1,16}$ ]] && printf '%s\n' "$name"
  done
  return 0
}

backup_data_write_checksums() {
  local dir="$1"
  (cd "$dir" && find . -maxdepth 1 -type f ! -name SHA256SUMS -printf '%f\n' | sort | backup_lowprio xargs -r sha256sum >SHA256SUMS)
}

# Backup directories live under the default destination or the one the
# site's schedule writes to; a backup is named by its directory.
backup_data_dests() {
  local domain="$1" slug cron
  printf '%s\n' "$BACKUP_DATA_DEFAULT_DEST"
  slug=$(project_slug_from_domain "$domain")
  cron="/etc/cron.d/simai-backup-${slug}"
  [[ -f "$cron" ]] && grep -v '^#' "$cron" | grep -o -- '--dest [^ ]*' | head -n1 | cut -d' ' -f2
  return 0
}

backup_data_schedule_exclude() {
  local cron
  cron="/etc/cron.d/simai-backup-$(project_slug_from_domain "$1")"
  [[ -f "$cron" ]] && grep -v '^#' "$cron" | grep -o -- '--exclude [A-Za-z0-9._/,-]*' | head -n1 | cut -d' ' -f2
  return 0
}

backup_data_schedule_keep() {
  local cron
  cron="/etc/cron.d/simai-backup-$(project_slug_from_domain "$1")"
  [[ -f "$cron" ]] && grep -v '^#' "$cron" | grep -o -- '--keep [0-9]*' | head -n1 | cut -d' ' -f2
  return 0
}

backup_data_resolve() {
  local domain="$1" name="$2" dest
  if [[ "$name" == latest ]]; then
    name=$(while IFS= read -r dest; do
      [[ -n "$dest" && -d "${dest%/}/${domain}" ]] && ls -1 "${dest%/}/${domain}"
    done < <(backup_data_dests "$domain" | sort -u) | grep -E '^[0-9]{8}-[0-9]{6}$' | sort | tail -n1)
    [[ -n "$name" ]] || { error "No backups of ${domain} yet"; return 1; }
  fi
  if [[ ! "$name" =~ ^[0-9]{8}-[0-9]{6}$ ]]; then
    error "--backup must be a backup name like 20260101-033000, or latest"
    return 1
  fi
  while IFS= read -r dest; do
    [[ -n "$dest" && -d "${dest%/}/${domain}/${name}" ]] && { printf '%s\n' "${dest%/}/${domain}/${name}"; return 0; }
  done < <(backup_data_dests "$domain" | sort -u)
  error "Backup ${name} of ${domain} not found"
  return 1
}

# The result of every backup of an existing site is kept for the server watch
# (lib/server_watch.py: backup_failed).
# --exclude: comma-separated paths under the site directory left out of
# files.tar.gz (large data that can be fetched or built again). Prints them
# as tar patterns, one per line.
backup_data_exclude_patterns() {
  local raw="$1" item
  local -a items=()
  IFS=',' read -r -a items <<<"$raw"
  for item in "${items[@]}"; do
    item="${item#./}"; item="${item%/}"
    if [[ ! "$item" =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ || "$item" == *..* ]]; then
      error "--exclude takes paths inside the site directory, comma-separated (letters, digits, . _ - /)"
      return 1
    fi
    printf './%s\n' "$item"
  done
}

backup_data_handler() {
  local rc=0 domain
  backup_data_run "$@" || rc=$?
  domain=$(command_arg domain "$@")
  if [[ -n "$domain" && -f "/etc/nginx/sites-available/${domain}.conf" && "$domain" =~ ^[a-z0-9.-]+$ ]]; then
    install -d -m 0755 "$BACKUP_DATA_RUNS" &&
      printf '{"at":"%s","ok":%s}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$([[ $rc -eq 0 ]] && echo true || echo false)" \
        >"${BACKUP_DATA_RUNS}/${domain}.json"
  fi
  return "$rc"
}

backup_data_run() {
  parse_kv_args "$@"
  local domain="${PARSED_ARGS[domain]:-}"
  local dest="${PARSED_ARGS[dest]:-$BACKUP_DATA_DEFAULT_DEST}"
  local keep="${PARSED_ARGS[keep]:-}"
  local with_db="${PARSED_ARGS[db]:-yes}" with_files="${PARSED_ARGS[files]:-yes}"
  local offsite="${PARSED_ARGS[offsite]:-${SIMAI_BACKUP_OFFSITE:-}}"
  local encrypt_to="${PARSED_ARGS[encrypt-to]:-${SIMAI_BACKUP_AGE_RECIPIENT:-}}"
  local storage="${PARSED_ARGS[storage]:-}"
  require_args "domain" || return 1
  if [[ -n "$storage" && "$storage" != none ]] && ! backup_storage_require "$storage"; then
    return 1
  fi
  validate_domain "$domain" "allow" || return 1
  require_site_exists "$domain" || return 1
  # Without --keep a manual backup keeps as many as the site's schedule does.
  [[ -n "$keep" ]] || keep=$(backup_data_schedule_keep "$domain")
  keep="${keep:-7}"
  # Without --exclude a manual backup leaves out what the schedule does.
  local exclude="${PARSED_ARGS[exclude]:-}" exclude_patterns=""
  [[ -n "$exclude" ]] || exclude=$(backup_data_schedule_exclude "$domain")
  if [[ -n "$exclude" && "$exclude" != none ]]; then
    exclude_patterns=$(backup_data_exclude_patterns "$exclude") || return 1
    local BACKUP_DATA_EXTRA_EXCLUDES="${BACKUP_DATA_EXTRA_EXCLUDES:+${BACKUP_DATA_EXTRA_EXCLUDES}$'\n'}${exclude_patterns}"
  fi
  backup_data_validate_keep "$keep" || return 1
  backup_data_validate_dest "$dest" || return 1
  backup_data_validate_offsite "$offsite" || return 1
  if [[ -n "$encrypt_to" && ! "$encrypt_to" =~ ^age1[a-z0-9]{58}$ ]]; then
    error "--encrypt-to must be an age public key (age1...)"
    return 1
  fi
  read_site_metadata "$domain" || return 1
  local profile="${SITE_META[profile]:-generic}" root="${SITE_META[root]:-}"
  if [[ "$profile" == "alias" ]]; then
    error "Alias sites have no own data; back up the target site instead."
    return 1
  fi
  load_profile "$profile" >/dev/null 2>&1 || true
  [[ "${PROFILE_REQUIRES_DB:-no}" == "no" ]] && with_db="no"

  local db_name=""
  if [[ "${with_db,,}" == "yes" ]]; then
    local entry
    while IFS= read -r entry; do
      [[ "${entry%%|*}" == DB_NAME ]] && db_name="${entry#*|}"
    done < <(read_site_db_env "$domain" || true)
    if [[ -z "$db_name" ]] || ! db_validate_db_name "$db_name"; then
      error "Cannot determine the database for ${domain} (db.env missing or invalid)."
      return 1
    fi
  fi
  if [[ "${with_files,,}" == "yes" && ( -z "$root" || ! -d "$root" ) ]]; then
    error "Project root not found for ${domain}: ${root:-unknown}"
    return 1
  fi

  local domain_dir="${dest%/}/${domain}" ts dir
  install -d -m 0700 -o root -g root "$dest" "$domain_dir" || return 1
  exec 8>"${domain_dir}/.lock"
  flock -n 8 || { error "Another backup of ${domain} is running"; return 1; }
  ts=$(date +%Y%m%d-%H%M%S)
  # Names are per second: never write into an existing backup.
  while [[ -e "${domain_dir}/${ts}" ]]; do
    sleep 1
    ts=$(date +%Y%m%d-%H%M%S)
  done
  dir="${domain_dir}/${ts}"
  install -d -m 0700 "$dir" || return 1

  backup_data_lowprio_init
  ui_header "SIMAI ENV · Data backup"
  local failed=""
  local -a extra_done=()
  if [[ -n "$db_name" ]]; then
    info "Dumping database ${db_name}"
    backup_data_dump_db "$db_name" "${dir}/db.sql.gz" "$(site_db_engine "$domain")" || failed="database dump"
    # Extra databases (1.70.0): one dump each; one missing on the server is
    # left out with a warning (and not listed in the manifest).
    local xengine xn
    xengine=$(site_db_engine "$domain")
    while IFS= read -r xn; do
      [[ -n "$xn" && -z "$failed" ]] || continue
      if ! site_db_extra_exists "$xengine" "${db_name}_${xn}"; then
        warn "Extra database ${db_name}_${xn} is missing on the server; it is not in this backup"
        continue
      fi
      info "Dumping extra database ${db_name}_${xn}"
      backup_data_dump_db "${db_name}_${xn}" "${dir}/db-extra-${xn}.sql.gz" "$xengine" \
        || failed="extra database dump (${db_name}_${xn})"
      extra_done+=("$xn")
    done < <(site_db_extra_names "$domain")
  fi
  if [[ -z "$failed" && "${with_files,,}" == "yes" ]]; then
    info "Archiving ${root}"
    backup_data_archive_files "$root" "$profile" "${dir}/files.tar.gz" || failed="files archive"
  fi
  if [[ -z "$failed" ]]; then
    SIMAI_ADMIN_MENU=0 backup_export_handler --domain "$domain" --out "${dir}/config.tar.gz" >/dev/null 2>&1 \
      || warn "Site config export failed; data files are still complete"
    {
      printf 'domain=%s\nprofile=%s\ncreated_at=%s\ndatabase=%s\nproject_root=%s\nsimai_env_version=%s\n' \
        "$domain" "$profile" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${db_name:-none}" "$root" \
        "$(cat "${SIMAI_ENV_ROOT}/VERSION" 2>/dev/null || echo unknown)"
      printf 'db_engine=%s\n' "$([[ -n "$db_name" ]] && site_db_engine "$domain" || echo none)"
      (( ${#extra_done[@]} == 0 )) || printf 'db_extra=%s\n' "$(IFS=,; echo "${extra_done[*]}")"
      printf 'encrypted=%s\n' "$([[ -n "$encrypt_to" ]] && echo age || echo no)"
      if [[ -n "${BACKUP_DATA_REASON:-}" ]]; then
        printf 'reason=%s\nkeep_until=%s\n' "$BACKUP_DATA_REASON" \
          "$(date -u -d "+${BACKUP_DATA_HOLD_DAYS:-7} days" +%Y-%m-%dT%H:%M:%SZ)"
      fi
    } >"${dir}/manifest.txt"
  fi
  if [[ -z "$failed" && -n "$encrypt_to" ]]; then
    backup_data_encrypt "$dir" "$encrypt_to" || failed="encryption"
  fi
  [[ -z "$failed" ]] && { backup_data_write_checksums "$dir" || failed="checksums"; }
  if [[ -n "$failed" ]]; then
    rm -rf --one-file-system -- "${dir:?}"
    error "Backup of ${domain} failed at: ${failed}. Partial files were removed."
    return 1
  fi
  chmod -R go-rwx "$dir"
  BACKUP_DATA_DIR="$dir"
  [[ "${BACKUP_DATA_NO_PRUNE:-0}" == 1 ]] || backup_data_prune "$domain_dir" "$keep"

  local offsite_state="not configured"
  if [[ -n "$offsite" ]]; then
    info "Copying to ${offsite}"
    if rsync -a --delete -e "ssh -o BatchMode=yes -o StrictHostKeyChecking=yes" \
      --exclude='.lock' "${domain_dir}/" "${offsite%/}/${domain}/" >>"$LOG_FILE" 2>&1; then
      offsite_state="copied"
    else
      error "Local backup is complete, but the off-site copy to ${offsite} failed."
      return 1
    fi
  fi
  BACKUP_OFFSITE_RESULT="not configured"
  BACKUP_DATA_STORAGE="$storage" backup_storage_upload "$domain" "$dir"
  ui_result_table \
    "Domain|${domain}" \
    "Backup|${dir}" \
    "Database|${db_name:-skipped}${extra_done[0]:+ (+ extra: $(IFS=,; echo "${extra_done[*]}"))}" \
    "Files|${with_files}" \
    "Size|$(du -sh "$dir" | awk '{print $1}')" \
    "Kept|last ${keep}" \
    "Off-site|${offsite_state}" \
    "Storage|${BACKUP_OFFSITE_RESULT}"
  ui_next_steps
  ui_kv "Verify" "simai-admin.sh backup data-verify --path ${dir} --restore-test yes --confirm yes"
}

# A check of a site's backup by name (the panel, the schedule) is remembered as
# the site's last_verify; checks of a bare --path are not.
# The last backup before a site's files or database go (site remove,
# site db-drop; 1.64.0): kept BACKUP_HOLD_DAYS whatever --keep says, listed by
# backup data-list (also once the site is gone) and restorable with
# backup data-restore. Local only: an off-site failure must not block it.
# Sets BACKUP_DATA_DIR; on failure the caller removes nothing.
BACKUP_HOLD_DAYS=7
backup_data_last() {
  local domain="$1" reason="$2" db="$3" files="$4" rc=0
  BACKUP_DATA_DIR=""
  info "Taking the last backup of ${domain} (kept ${BACKUP_HOLD_DAYS} days)"
  # A subshell: the backup parses its own arguments over the caller's. Its
  # own steps stay out of the caller's panel job (SIMAI_JOB_STEPS_FILE).
  BACKUP_DATA_DIR=$(
    # shellcheck disable=SC2034 # read by progress_record in core.sh
    SIMAI_JOB_STEPS_FILE=""
    BACKUP_DATA_NO_PRUNE=1 BACKUP_DATA_REASON="$reason" BACKUP_DATA_HOLD_DAYS="$BACKUP_HOLD_DAYS" \
      SIMAI_BACKUP_OFFSITE="" backup_data_handler --domain "$domain" --dest "$BACKUP_DATA_DEFAULT_DEST" \
      --db "$db" --files "$files" --storage none >/dev/null || exit 1
    printf '%s' "$BACKUP_DATA_DIR"
  ) || rc=$?
  if (( rc != 0 )) || [[ -z "$BACKUP_DATA_DIR" || ! -f "${BACKUP_DATA_DIR}/manifest.txt" ]]; then
    error "backup_failed: the last backup of ${domain} failed; nothing was removed or replaced"
    return 1
  fi
  echo "Last backup: ${BACKUP_DATA_DIR} (kept until $(sed -n 's/^keep_until=//p' "${BACKUP_DATA_DIR}/manifest.txt"))"
}

# Held backups past keep_until of sites that are gone (hourly at most, from
# self status-refresh). Backups of existing sites follow --keep once their
# hold ends.
backup_data_hold_sweep() {
  local stamp=/var/lib/simai-env/backup-hold.stamp base dir until now
  [[ ! -f "$stamp" || -n "$(find "$stamp" -mmin +59 2>/dev/null)" ]] || return 0
  install -d -m 0755 /var/lib/simai-env 2>/dev/null && touch "$stamp" 2>/dev/null || return 0
  now=$(date +%s)
  for base in "${BACKUP_DATA_DEFAULT_DEST%/}"/*/; do
    base="${base%/}"
    [[ -d "$base" && ! -L "$base" && "$(basename "$base")" =~ ^[a-z0-9.-]+$ ]] || continue
    [[ -f "/etc/nginx/sites-available/$(basename "$base").conf" ]] && continue
    for dir in "$base"/[0-9]*-[0-9]*; do
      [[ -d "$dir" && "$(basename "$dir")" =~ ^[0-9]{8}-[0-9]{6}$ ]] || continue
      until=$(backup_data_keep_until "$dir")
      [[ -n "$until" ]] && (( until <= now )) && rm -rf --one-file-system -- "${dir:?}"
    done
  done
  return 0
}

backup_data_list_handler() {
  parse_kv_args "$@"
  local domain="${PARSED_ARGS[domain]:-}"
  [[ -z "$domain" ]] || validate_domain "$domain" "allow" || return 1
  SIMAI_BACKUP_DEST="$BACKUP_DATA_DEFAULT_DEST" python3 -I "${SIMAI_ENV_ROOT}/lib/host_describe.py" "$SIMAI_ENV_ROOT" \
    backups "$domain" | if [[ "${SIMAI_COMMAND_OUTPUT:-human}" == json ]]; then cat; else python3 -I -c '
import json, sys
d = json.load(sys.stdin)
for i in d["items"]:
    hold = " hold until " + i["keep_until"] + " (" + (i["reason"] or "") + ")" if i["keep_until"] else ""
    print("{:<30} {}  {:>12}  {}{}{}".format(i["domain"], i["backup"], i["size_bytes"], ",".join(i["parts"]), hold,
                                          "" if i["site_exists"] else "  [site removed]"))
print("{} backups in {}".format(d["count"], d["dest"]))'; fi
}

backup_data_verify_handler() {
  parse_kv_args "$@"
  local dir="${PARSED_ARGS[path]:-}" domain="${PARSED_ARGS[domain]:-}" name="${PARSED_ARGS[backup]:-}"
  local restore_test="${PARSED_ARGS[restore-test]:-no}" rc=0
  if [[ -z "$dir" && -n "$domain" && -n "$name" ]]; then
    validate_domain "$domain" "allow" || return 1
    dir=$(backup_data_resolve "$domain" "$name") || return 1
    backup_data_verify_dir "$dir" "$restore_test" || rc=$?
    install -d -m 0755 "$BACKUP_DATA_VERIFY_STATE" &&
      printf '{"at":"%s","ok":%s,"backup":"%s","restore_test":%s}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "$([[ $rc -eq 0 ]] && echo true || echo false)" "$(basename "$dir")" \
        "$([[ "${restore_test,,}" == no ]] && echo false || echo true)" >"${BACKUP_DATA_VERIFY_STATE}/${domain}.json"
    return "$rc"
  fi
  [[ -n "$dir" ]] || { error "Give --path, or --domain with --backup"; return 1; }
  backup_data_verify_dir "$dir" "$restore_test"
}

# restore-test: yes (fails without a plain dump), auto (tests when there is
# one; the daily schedule uses it) or no.
backup_data_verify_dir() {
  local dir="$1" restore_test="$2"
  validate_path "$dir" || return 1
  [[ -f "${dir}/SHA256SUMS" ]] || { error "SHA256SUMS not found in ${dir}"; return 1; }
  ui_header "SIMAI ENV · Verify data backup"
  backup_data_lowprio_init
  (cd "$dir" && backup_lowprio sha256sum --quiet -c SHA256SUMS) || { error "Checksum mismatch in ${dir}"; return 1; }
  echo "PASS checksums"
  if [[ -f "${dir}/db.sql.gz" ]]; then
    backup_lowprio gzip -t "${dir}/db.sql.gz" || { error "db.sql.gz is corrupt"; return 1; }
    echo "PASS db.sql.gz integrity"
  fi
  if [[ -f "${dir}/files.tar.gz" ]]; then
    backup_lowprio tar -tzf "${dir}/files.tar.gz" >/dev/null || { error "files.tar.gz is corrupt"; return 1; }
    echo "PASS files.tar.gz integrity"
  fi
  # Extra databases (1.70.0): every one the manifest lists has its dump
  # (plain or encrypted); backups without extras have none to check.
  local xn
  while IFS= read -r xn; do
    [[ -n "$xn" ]] || continue
    if [[ -f "${dir}/db-extra-${xn}.sql.gz" ]]; then
      backup_lowprio gzip -t "${dir}/db-extra-${xn}.sql.gz" || { error "db-extra-${xn}.sql.gz is corrupt"; return 1; }
      echo "PASS db-extra-${xn}.sql.gz integrity"
    elif [[ ! -f "${dir}/db-extra-${xn}.sql.gz.age" ]]; then
      error "The manifest lists the extra database ${xn}, but db-extra-${xn}.sql.gz is missing"
      return 1
    fi
  done < <(backup_data_manifest_extras "$dir")
  [[ "${restore_test,,}" == auto && -f "${dir}/db.sql.gz" ]] && restore_test=yes
  if [[ "${restore_test,,}" == "yes" ]]; then
    [[ -f "${dir}/db.sql.gz" ]] || { error "No plain db.sql.gz to test (encrypted or files-only backup)"; return 1; }
    local engine
    engine=$(sed -n 's/^db_engine=//p' "${dir}/manifest.txt" 2>/dev/null | head -n1)
    backup_data_restore_test_one "${dir}/db.sql.gz" "$engine" "" || return 1
    while IFS= read -r xn; do
      [[ -n "$xn" && -f "${dir}/db-extra-${xn}.sql.gz" ]] || continue
      backup_data_restore_test_one "${dir}/db-extra-${xn}.sql.gz" "$engine" " of extra database ${xn}" || return 1
    done < <(backup_data_manifest_extras "$dir")
  fi
  return 0
}

# Imports one dump into a scratch database and drops it again.
backup_data_restore_test_one() {
  local file="$1" engine="$2" label="$3" scratch
  scratch="simai_restore_check_$(date +%s)_$$"
  if [[ "$engine" == pgsql ]]; then
    pgsql_require || return 1
    pgsql_create_scratch "$scratch" || { error "Cannot create scratch database"; return 1; }
    local prc=0 ptables=0
    pgsql_restore_gz "$scratch" "$file" || prc=$?
    ptables=$(pgsql_table_count "$scratch" || echo 0)
    pgsql_drop_scratch "$scratch" || warn "Drop scratch database ${scratch} manually"
    if (( prc != 0 )); then
      error "Restore test${label} failed: the dump does not import cleanly"
      return 1
    fi
    echo "PASS restore test${label} (${ptables} tables imported into a scratch database)"
    return 0
  fi
  mysql_root_exec_stdin "CREATE DATABASE \`${scratch}\` CHARACTER SET utf8mb4;" || { error "Cannot create scratch database"; return 1; }
  local rc=0 tables=0
  if [[ -n "${MYSQL_ROOT_PWD:-}" ]]; then
    backup_lowprio gzip -dc "$file" | MYSQL_PWD="$MYSQL_ROOT_PWD" "${MYSQL_ROOT_CLI[@]}" "$scratch" 2>>"$LOG_FILE" || rc=$?
  else
    backup_lowprio gzip -dc "$file" | "${MYSQL_ROOT_CLI[@]}" "$scratch" 2>>"$LOG_FILE" || rc=$?
  fi
  tables=$(mysql_root_query_stdin "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${scratch}'" || echo 0)
  mysql_root_exec_stdin "DROP DATABASE \`${scratch}\`;" || warn "Drop scratch database ${scratch} manually"
  if (( rc != 0 )); then
    error "Restore test${label} failed: the dump does not import cleanly"
    return 1
  fi
  echo "PASS restore test${label} (${tables} tables imported into a scratch database)"
}

backup_data_schedule_handler() {
  parse_kv_args "$@"
  local domain="${PARSED_ARGS[domain]:-}" enabled="${PARSED_ARGS[enabled]:-yes}"
  local at="${PARSED_ARGS[time]:-03:30}" keep="${PARSED_ARGS[keep]:-7}" verify="${PARSED_ARGS[verify]:-no}"
  local exclude="${PARSED_ARGS[exclude]:-}" exclude_arg=""
  local dest="${PARSED_ARGS[dest]:-$BACKUP_DATA_DEFAULT_DEST}"
  require_args "domain" || return 1
  validate_domain "$domain" "allow" || return 1
  require_site_exists "$domain" || return 1
  local slug cron
  slug=$(project_slug_from_domain "$domain")
  cron="/etc/cron.d/simai-backup-${slug}"
  if [[ "${enabled,,}" != "yes" ]]; then
    rm -f -- "$cron"
    ui_result_table "Domain|${domain}" "Schedule|disabled"
    return 0
  fi
  backup_data_validate_keep "$keep" || return 1
  backup_data_validate_dest "$dest" || return 1
  if [[ -n "$exclude" ]]; then
    backup_data_exclude_patterns "$exclude" >/dev/null || return 1
    printf -v exclude_arg ' --exclude %q' "$exclude"
  fi
  if [[ ! "$at" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]]; then
    error "--time must be HH:MM"
    return 1
  fi
  [[ "${verify,,}" == yes || "${verify,,}" == no ]] || { error "--verify must be yes or no"; return 1; }
  local hh="${BASH_REMATCH[1]#0}" mm="${BASH_REMATCH[2]#0}" check=""
  # The check runs only after a successful backup, on that newest copy.
  [[ "${verify,,}" == yes ]] && printf -v check ' && %q backup data-verify --domain %q --backup latest --restore-test auto --confirm yes >>%s 2>&1' \
    "${SIMAI_ENV_ROOT}/simai-admin.sh" "$domain" "$BACKUP_DATA_LOG"
  {
    printf '# simai-managed backup domain=%s\n' "$domain"
    printf '%s %s * * * root %q backup data --domain %q --keep %q --dest %q%s --confirm yes >>%s 2>&1%s\n' \
      "${mm:-0}" "${hh:-0}" "${SIMAI_ENV_ROOT}/simai-admin.sh" "$domain" "$keep" "$dest" "$exclude_arg" "$BACKUP_DATA_LOG" "$check"
  } >"${cron}.tmp" && chmod 0644 "${cron}.tmp" && mv -f "${cron}.tmp" "$cron" || return 1
  ui_result_table "Domain|${domain}" "Schedule|daily at ${at}" "Keep|${keep}" "Check after backup|${verify,,}" "Left out|${exclude:-nothing extra}" \
    "Destination|${dest}" "Log|${BACKUP_DATA_LOG}"
  ui_next_steps
  ui_kv "Off-site copy" "set SIMAI_BACKUP_OFFSITE=user@host:/path in /etc/simai-env.conf"
}

# Files straight into a new, empty site (--files-live yes, 1.65.0): the site
# directory may hold only what site add put there (the placeholder, the
# health check, empty directories). Sets BR_REFUSAL (root_missing, releases,
# root_not_empty, no_files_archive) on refusal.
BR_REFUSAL=""
backup_data_restore_live_check() {
  local root="$1" dir="$2" f
  BR_REFUSAL=""
  [[ -f "${dir}/files.tar.gz" ]] || { BR_REFUSAL=no_files_archive; error "The backup has no plain files archive"; return 1; }
  [[ -n "$root" && -d "$root" && ! -L "$root" ]] || { BR_REFUSAL=root_missing; error "Site directory ${root:-unknown} is missing"; return 1; }
  if [[ -L "${root}/current" || -d "${root}/releases" ]]; then
    BR_REFUSAL=releases; error "The site is deployed in releases; files cannot be put live here"; return 1
  fi
  while IFS= read -r f; do
    [[ "$(basename "$f")" == healthcheck.php ]] && continue
    grep -qE "SIMAI placeholder|Placeholder: site is configured" "$f" 2>/dev/null && continue
    BR_REFUSAL=root_not_empty
    error "root_not_empty: ${root} already has files (e.g. ${f#"${root}"/}); files go live only into an empty site"
    return 1
  done < <(find "$root" -mindepth 1 \( -type f -o -type l \) -not -path "${root}/.simai-trash/*" 2>/dev/null | head -n 20)
  return 0
}

backup_data_restore_plan_check() {
  local domain name dir live
  domain=$(command_arg domain "$@"); name=$(command_arg backup "$@"); dir=$(command_arg path "$@"); live=$(command_arg files-live "$@")
  [[ "${live,,}" == yes && -n "$domain" ]] || return 0
  [[ "$(command_arg files "$@")" != no ]] || return 0
  require_site_exists "$domain" >/dev/null 2>&1 || return 0
  [[ -n "$dir" ]] || dir=$(backup_data_resolve "$domain" "$name" 2>/dev/null) || return 0
  read_site_metadata "$domain" >/dev/null 2>&1 || return 0
  if ! backup_data_restore_live_check "${SITE_META[root]:-}" "$dir"; then
    site_plan_data_write "{\"refusal\": \"${BR_REFUSAL}\"}"
    return 1
  fi
}

# The extra databases of a backup (1.70.0) go into <main>_<name> of the
# site: created for the site's user when missing and recorded in db.env.
backup_data_restore_extras() {
  local domain="$1" dir="$2" main="$3" engine="$4" xn full user="" entry charset="utf8mb4" coll="utf8mb4_unicode_ci" rc
  while IFS= read -r entry; do
    case "${entry%%|*}" in
      DB_USER) user="${entry#*|}" ;;
      DB_CHARSET) [[ -n "${entry#*|}" ]] && charset="${entry#*|}" ;;
      DB_COLLATION) [[ -n "${entry#*|}" ]] && coll="${entry#*|}" ;;
    esac
  done < <(read_site_db_env "$domain" 2>/dev/null || true)
  while IFS= read -r xn; do
    [[ -n "$xn" && -f "${dir}/db-extra-${xn}.sql.gz" ]] || continue
    full="${main}_${xn}"
    if (( ${#full} > $(site_db_extra_max_len "$engine") )) || ! db_validate_db_name "$full"; then
      error "Extra database ${xn} does not fit the site's database name ${main}; not restored"
      return 1
    fi
    if ! site_db_extra_exists "$engine" "$full"; then
      [[ -n "$user" ]] || { error "db.env has no DB_USER for ${domain}"; return 1; }
      local -a privs=()
      if [[ -n "${PROFILE_DB_REQUIRED_PRIVILEGES+x}" && ${#PROFILE_DB_REQUIRED_PRIVILEGES[@]} -gt 0 ]]; then
        privs=("${PROFILE_DB_REQUIRED_PRIVILEGES[@]}")
      fi
      info "Creating the extra database ${full}"
      site_db_extra_create "$engine" "$full" "$user" "$charset" "$coll" ${privs[@]+"${privs[@]}"} || return 1
    fi
    site_db_extra_names "$domain" | grep -qx -- "$xn" || site_db_extra_record "$domain" add "$xn" || return 1
    rc=0
    if [[ "$engine" == pgsql ]]; then
      pgsql_restore_gz "$full" "${dir}/db-extra-${xn}.sql.gz" || rc=$?
    elif [[ -n "${MYSQL_ROOT_PWD:-}" ]]; then
      gzip -dc "${dir}/db-extra-${xn}.sql.gz" | MYSQL_PWD="$MYSQL_ROOT_PWD" "${MYSQL_ROOT_CLI[@]}" "$full" 2>>"$LOG_FILE" || rc=$?
    else
      gzip -dc "${dir}/db-extra-${xn}.sql.gz" | "${MYSQL_ROOT_CLI[@]}" "$full" 2>>"$LOG_FILE" || rc=$?
    fi
    if (( rc != 0 )); then
      error "Import of the extra database ${full} failed. Restore the backup taken just before it to return to the previous state."
      return 1
    fi
    echo "Extra database ${full} restored from $(basename "$dir")"
  done < <(backup_data_manifest_extras "$dir")
  return 0
}

# A Laravel site keeps its scheduler locks (withoutOverlapping) in its cache,
# often in the database: a restored dump brings back the locks held when it was
# taken, and the scheduler skips those commands until they expire (hours).
# Clear them as the site user; a failure only warns.
backup_data_restore_schedule_unlock() {
  local domain="$1" root project user php artisan
  [[ "${SITE_META[profile]:-}" == laravel ]] || return 0
  root="${SITE_META[root]:-}"
  artisan="${root}/current/artisan"
  [[ -f "$artisan" ]] || artisan="${root}/artisan"
  [[ -f "$artisan" ]] || return 0
  project="${SITE_META[project]:-$(project_slug_from_domain "$domain")}"
  user=$(site_effective_user "$project")
  php="php${SITE_META[php]:-}"
  command -v "$php" >/dev/null 2>&1 || php=php
  # shellcheck disable=SC2024 # root writes the log; artisan runs as the site user
  if (cd "$(dirname "$artisan")" && sudo -u "$user" -H "$php" artisan schedule:clear-cache </dev/null >>"$LOG_FILE" 2>&1); then
    echo "Scheduler locks of the restored database cleared"
  else
    warn "Could not clear the scheduler locks; if scheduled commands do not run, run artisan schedule:clear-cache as ${user}"
  fi
}

backup_data_restore_handler() {
  parse_kv_args "$@"
  local live="${PARSED_ARGS[files-live]:-no}"
  [[ "${live,,}" == yes || "${live,,}" == no ]] || { error "--files-live must be yes or no"; return 1; }
  local domain="${PARSED_ARGS[domain]:-}" dir="${PARSED_ARGS[path]:-}" confirm="${PARSED_ARGS[confirm]:-no}"
  local name="${PARSED_ARGS[backup]:-}" want_db="${PARSED_ARGS[db]:-yes}" want_files="${PARSED_ARGS[files]:-yes}"
  require_args "domain" || return 1
  validate_domain "$domain" "allow" || return 1
  require_site_exists "$domain" || return 1
  if [[ -z "$dir" ]]; then
    [[ -n "$name" ]] || { error "Give --path or --backup"; return 1; }
    dir=$(backup_data_resolve "$domain" "$name") || return 1
  fi
  validate_path "$dir" || return 1
  [[ "${want_db,,}" == yes || "${want_db,,}" == no ]] || { error "--db must be yes or no"; return 1; }
  [[ "${want_files,,}" == yes || "${want_files,,}" == no ]] || { error "--files must be yes or no"; return 1; }
  backup_data_verify_handler --path "$dir" >/dev/null || { error "Backup failed verification; nothing restored"; return 1; }
  read_site_metadata "$domain" || return 1
  local db_name="" entry
  while IFS= read -r entry; do
    [[ "${entry%%|*}" == DB_NAME ]] && db_name="${entry#*|}"
  done < <(read_site_db_env "$domain" || true)
  local do_db=no do_files=no
  [[ "${want_db,,}" == yes && -f "${dir}/db.sql.gz" && -n "$db_name" ]] && do_db=yes
  [[ "${want_files,,}" == yes && -f "${dir}/files.tar.gz" ]] && do_files=yes
  if [[ "$do_db" == no && "$do_files" == no ]]; then
    error "Nothing to restore: the backup has no plain database dump or files archive for the parts asked"
    return 1
  fi
  if [[ "$do_files" == yes && "${live,,}" == yes ]]; then
    backup_data_restore_live_check "${SITE_META[root]:-}" "$dir" || return 1
  fi
  if [[ "${confirm,,}" != "yes" ]]; then
    echo "Plan for ${domain}:"
    if [[ "$do_db" == yes ]]; then
      echo "  - back up the current database ${db_name} (kept ${BACKUP_HOLD_DAYS} days), then replace it with ${dir}/db.sql.gz"
      local pxn
      while IFS= read -r pxn; do
        [[ -n "$pxn" && -f "${dir}/db-extra-${pxn}.sql.gz" ]] || continue
        echo "  - replace the extra database ${db_name}_${pxn} with ${dir}/db-extra-${pxn}.sql.gz (created if missing)"
      done < <(backup_data_manifest_extras "$dir")
    fi
    if [[ "$do_files" == yes && "${live,,}" == yes ]]; then
      echo "  - put the files live into the empty site directory ${SITE_META[root]} (as the site user)"
    elif [[ "$do_files" == yes ]]; then
      echo "  - extract files into ${SITE_META[root]}.restore-<timestamp> for review; live files are not replaced"
    fi
    echo "Rerun with --confirm yes to apply."
    return 0
  fi
  ui_header "SIMAI ENV · Restore data backup"
  if [[ "$do_db" == yes ]]; then
    db_validate_db_name "$db_name" || return 1
    # The current database becomes a held backup (reason data-restore, kept
    # BACKUP_HOLD_DAYS whatever --keep says, 1.65.3): restoring it undoes this.
    backup_data_last "$domain" data-restore yes no || return 1
    local engine rc=0
    engine=$(site_db_engine "$domain")
    [[ "$engine" == pgsql ]] || mysql_root_detect_cli || return 1
    if [[ "$engine" == pgsql ]]; then
      pgsql_restore_gz "$db_name" "${dir}/db.sql.gz" || rc=$?
    elif [[ -n "${MYSQL_ROOT_PWD:-}" ]]; then
      gzip -dc "${dir}/db.sql.gz" | MYSQL_PWD="$MYSQL_ROOT_PWD" "${MYSQL_ROOT_CLI[@]}" "$db_name" 2>>"$LOG_FILE" || rc=$?
    else
      gzip -dc "${dir}/db.sql.gz" | "${MYSQL_ROOT_CLI[@]}" "$db_name" 2>>"$LOG_FILE" || rc=$?
    fi
    if (( rc != 0 )); then
      error "Database import failed. Restore the backup taken just before it to return to the previous state."
      return 1
    fi
    echo "Database ${db_name} restored from $(basename "$dir")"
    backup_data_restore_extras "$domain" "$dir" "$db_name" "$engine" || return 1
    backup_data_restore_schedule_unlock "$domain"
  fi
  if [[ "$do_files" == yes && "${live,,}" == yes ]]; then
    local root="${SITE_META[root]}" user project f
    project="${SITE_META[project]:-$(project_slug_from_domain "$domain")}"
    user=$(site_effective_user "$project")
    # The placeholder site add wrote goes first; the archive brings the site's own.
    while IFS= read -r f; do
      grep -qE "SIMAI placeholder|Placeholder: site is configured" "$f" 2>/dev/null && rm -f -- "$f"
    done < <(find "$root" -mindepth 1 -maxdepth 3 -type f 2>/dev/null)
    info "Putting the files live into ${root} as ${user}"
    # shellcheck disable=SC2024 # root opens the archive; only tar runs as the site user
    if ! sudo -u "$user" -H tar --no-same-owner -xzf - -C "$root" <"${dir}/files.tar.gz" >>"$LOG_FILE" 2>&1; then
      error "File extraction into ${root} failed; what was unpacked stays for review"
      return 1
    fi
    echo "Files restored live into ${root}"
  elif [[ "$do_files" == yes ]]; then
    local staging
    staging="${SITE_META[root]}.restore-$(date +%Y%m%d-%H%M%S)"
    install -d -m 0750 "$staging" || return 1
    tar --no-same-owner -xzf "${dir}/files.tar.gz" -C "$staging" || { error "File extraction failed"; return 1; }
    chown -R "${SIMAI_USER}:${SIMAI_WEB_GROUP:-www-data}" "$staging" 2>/dev/null || true
    echo "Files extracted to ${staging}"
    echo "Review them, then swap directories during a maintenance window."
  fi
}

register_cmd "backup" "data" "Back up site database and files (with retention)" "backup_data_handler" "domain" "dest= keep= db= files= exclude= offsite= encrypt-to= storage=" "tier:advanced"
register_cmd "backup" "data-list" "List data backups, also of removed sites (with their hold)" "backup_data_list_handler" "" "domain=" "tier:advanced effects:read"
register_cmd "backup" "data-verify" "Verify a data backup (checksums, archives, optional restore test)" "backup_data_verify_handler" "" "path= domain= backup= restore-test=" "tier:advanced effects:read"
register_cmd "backup" "data-schedule" "Enable or disable the daily data backup for a site" "backup_data_schedule_handler" "domain" "enabled= time= keep= dest= verify= exclude=" "tier:advanced"
register_cmd "backup" "data-restore" "Restore a site database and stage its files from a data backup" "backup_data_restore_handler" "domain" "path= backup= db= files= files-live= confirm=" "tier:advanced"
