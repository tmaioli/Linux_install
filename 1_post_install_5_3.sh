#!/usr/bin/env bash
# =============================================================================
# UBUNTU POST-INSTALL CONFIGURATION - VERSION 6.0.0
# =============================================================================
# Purpose:
#   Install a selected set of utilities, optionally add documented third-party
#   repositories, remove selected unwanted packages, and apply conservative
#   housekeeping.
#
# Safety changes in 6.0.0:
#   - No commands run before root/OS/dependency checks.
#   - --dry-run does not update APT indexes or change packages/configuration; it writes audit logs.
#   - Confirmation is the default; use --yes for unattended execution.
#   - APT transactions are simulated before execution.
#   - Unexpected dependency removals abort the transaction.
#   - autoremove is opt-in and separately previewed.
#   - Logs are stored in a root-controlled log directory.
#   - Recovery output is advisory; it is not described as a full rollback.
#   - Existing journald drop-ins are not overwritten blindly.
#
# This script installs UFW and Fail2ban but does NOT enable or configure them.
# Review the package manifests before running on a production workstation.
# =============================================================================

set -Eeuo pipefail
export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive

readonly SCRIPT_VERSION="6.0.0"
readonly SCRIPT_NAME="$(basename -- "$0")"
readonly DEFAULT_LOGDIR="/var/log/ubuntu-post-install"
readonly LOCKFILE="/run/lock/ubuntu-post-install.lock"
readonly JOURNAL_DROPIN="/etc/systemd/journald.conf.d/60-post-install-limits.conf"
readonly JOURNAL_MAX_USE="100M"

RUN_INSTALL=1
RUN_REMOVE=1
RUN_UPGRADE=1
RUN_HOUSEKEEPING=1
RUN_REPOSITORIES=1
RUN_AUTOREMOVE=0
DRY_RUN=0
ASSUME_YES=0
GENERATE_RECOVERY_INFO=0
LOGDIR="$DEFAULT_LOGDIR"

START_TIME=$SECONDS
TIMESTAMP="$(date -u +%Y%m%d_%H%M%S)"
LOGFILE=""
JSONLOG=""
REPORT_FILE=""
RECOVERY_FILE=""
LATEST_LINK=""
LOG_INITIALIZED=0
REPO_CHANGED=0
JOURNAL_CHANGED=0

STAT_INSTALLS=0
STAT_REMOVES=0
STAT_WARNINGS=0
STAT_ERRORS=0

CHANGED_INSTALLS=()
CHANGED_REMOVALS=()
REPOSITORY_CHANGES=()

if [[ -t 1 ]]; then
  C_RED=$'\033[1;31m'
  C_GREEN=$'\033[1;32m'
  C_YELLOW=$'\033[1;33m'
  C_BLUE=$'\033[1;34m'
  C_CYAN=$'\033[1;36m'
  C_NC=$'\033[0m'
else
  C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN="" C_NC=""
fi

usage() {
  local code="${1:-0}"
  cat <<USAGE
${SCRIPT_NAME} ${SCRIPT_VERSION} - Ubuntu post-install configuration

Usage:
  sudo ./${SCRIPT_NAME} [OPTIONS]

Execution options:
  --dry-run          Preview APT actions; do not change packages, repositories or services (logs are written).
  --yes              Confirm all reviewed operations automatically.
  --interactive      Use confirmation prompts (the default).
  --install-only     Configure install repositories and install packages only.
  --remove-only      Purge selected packages only; does not upgrade or install.
  --skip-upgrade     Do not upgrade already-installed packages.
  --skip-repositories Do not add third-party repositories.
  --skip-housekeeping Skip APT autoclean and journald tuning.
  --autoremove       Preview and optionally remove orphaned dependencies (opt-in).

Reporting options:
  --rollback-info    Write an advisory recovery plan (not a complete rollback).
  --log-dir DIR      Store logs and reports in DIR (default: ${DEFAULT_LOGDIR}).
  -h, --help         Show this help.

Safety defaults:
  - Interactive confirmation is the default; non-interactive runs require --yes.
  - APT install/purge/upgrade transactions are simulated before execution.
  - Purge/install transactions abort if APT proposes removing unlisted packages.
  - --dry-run uses the existing local APT cache and does not run apt-get update.
  - UFW and Fail2ban are installed if selected, but are not enabled/configured.
USAGE
  exit "$code"
}

# Parse arguments before requiring root so --help works for ordinary users.
MODE="full"
MODE_SELECTED=0
while (($#)); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --yes) ASSUME_YES=1 ;;
    --interactive) ASSUME_YES=0 ;;
    --install-only)
      if (( MODE_SELECTED )) && [[ "$MODE" != "install" ]]; then
        printf 'Error: --install-only and --remove-only cannot be combined.\n' >&2
        exit 2
      fi
      MODE="install"
      MODE_SELECTED=1
      ;;
    --remove-only)
      if (( MODE_SELECTED )) && [[ "$MODE" != "remove" ]]; then
        printf 'Error: --install-only and --remove-only cannot be combined.\n' >&2
        exit 2
      fi
      MODE="remove"
      MODE_SELECTED=1
      ;;
    --skip-upgrade) RUN_UPGRADE=0 ;;
    --skip-repositories) RUN_REPOSITORIES=0 ;;
    --skip-housekeeping) RUN_HOUSEKEEPING=0 ;;
    --autoremove) RUN_AUTOREMOVE=1 ;;
    --rollback-info) GENERATE_RECOVERY_INFO=1 ;;
    --log-dir)
      if (($# < 2)) || [[ -z "$2" ]]; then
        printf 'Error: --log-dir requires a directory path.\n' >&2
        exit 2
      fi
      LOGDIR="$2"
      shift
      ;;
    -h|--help) usage 0 ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; usage 2 ;;
  esac
  shift
done

case "$MODE" in
  install)
    RUN_INSTALL=1
    RUN_REMOVE=0
    RUN_UPGRADE=0
    RUN_HOUSEKEEPING=0
    ;;
  remove)
    RUN_INSTALL=0
    RUN_REMOVE=1
    RUN_UPGRADE=0
    RUN_HOUSEKEEPING=0
    RUN_REPOSITORIES=0
    ;;
esac

if [[ $(id -u) -ne 0 ]]; then
  printf 'Error: This script must run as root. Use: sudo ./%s\n' "$SCRIPT_NAME" >&2
  exit 1
fi

if [[ $ASSUME_YES -eq 0 && $DRY_RUN -eq 0 && ! -t 0 ]]; then
  printf 'Error: No interactive terminal is available. Re-run with --yes or --dry-run.\n' >&2
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  printf 'Error: Cannot read /etc/os-release.\n' >&2
  exit 1
fi
# shellcheck source=/etc/os-release
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" ]]; then
  printf 'Error: This script supports Ubuntu only; detected ID=%s.\n' "${ID:-unknown}" >&2
  exit 1
fi
if [[ -z "${VERSION_ID:-}" || -z "${VERSION_CODENAME:-}" ]]; then
  printf 'Error: Ubuntu release metadata is incomplete.\n' >&2
  exit 1
fi

umask 027
install -d -m 0750 -- "$LOGDIR"
LOGFILE="${LOGDIR}/post_install_${TIMESTAMP}.log"
JSONLOG="${LOGDIR}/audit_${TIMESTAMP}.jsonl"
REPORT_FILE="${LOGDIR}/report_${TIMESTAMP}.txt"
RECOVERY_FILE="${LOGDIR}/recovery_plan_${TIMESTAMP}.txt"
LATEST_LINK="${LOGDIR}/latest.log"
: > "$LOGFILE"
: > "$JSONLOG"
chmod 0640 "$LOGFILE" "$JSONLOG"
ln -sfn -- "$LOGFILE" "$LATEST_LINK"
LOG_INITIALIZED=1

log_plain() {
  printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*" >> "$LOGFILE"
}

msg_info() {
  printf '%s[INFO]%s  %s\n' "$C_CYAN" "$C_NC" "$*"
  log_plain "INFO: $*"
}

msg_ok() {
  printf '%s[ OK ]%s  %s\n' "$C_GREEN" "$C_NC" "$*"
  log_plain "OK: $*"
}

msg_warn() {
  printf '%s[WARN]%s  %s\n' "$C_YELLOW" "$C_NC" "$*"
  log_plain "WARN: $*"
  STAT_WARNINGS=$((STAT_WARNINGS + 1))
}

msg_error() {
  printf '%s[FAIL]%s  %s\n' "$C_RED" "$C_NC" "$*" >&2
  log_plain "ERROR: $*"
  STAT_ERRORS=$((STAT_ERRORS + 1))
}

json_escape() {
  local value="$1"
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  printf '%s' "$value"
}

log_json() {
  local event target status duration
  event="$(json_escape "$1")"
  target="$(json_escape "$2")"
  status="$(json_escape "$3")"
  duration="${4:-0}"
  [[ "$duration" =~ ^[0-9]+$ ]] || duration=0
  printf '{"timestamp":"%s","event":"%s","target":"%s","status":"%s","duration_sec":%d}\n' \
    "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$event" "$target" "$status" "$duration" >> "$JSONLOG"
}

on_error() {
  local exit_code=$?
  local err_line="${1:-unknown}"
  local err_cmd="${2:-unknown command}"
  trap - ERR
  set +e
  msg_error "Critical failure at line ${err_line} (exit ${exit_code})."
  msg_error "Failing command: ${err_cmd}"
  log_json "script_error" "line_${err_line}" "failed" 0
  exit "$exit_code"
}

write_recovery_plan() {
  [[ $GENERATE_RECOVERY_INFO -eq 1 ]] || return 0
  {
    printf 'UBUNTU POST-INSTALL RECOVERY NOTES\n'
    printf 'Generated: %s UTC\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    printf 'Script version: %s\n\n' "$SCRIPT_VERSION"
    printf 'IMPORTANT: This is an advisory package recovery plan, not a complete rollback.\n'
    printf 'It cannot restore removed package configuration, original package versions,\n'
    printf 'APT repository state, downloaded files, or unrelated dependency changes.\n\n'
    if ((${#CHANGED_INSTALLS[@]})); then
      printf 'Packages installed by this run (review before removing):\n'
      printf '  %s\n' "${CHANGED_INSTALLS[@]}"
      printf 'Suggested command:\n  sudo apt-get purge -y --'
      printf ' %q' "${CHANGED_INSTALLS[@]}"
      printf '\n\n'
    else
      printf 'No package installations recorded.\n\n'
    fi
    if ((${#CHANGED_REMOVALS[@]})); then
      printf 'Packages purged by this run (review before reinstalling):\n'
      printf '  %s\n' "${CHANGED_REMOVALS[@]}"
      printf 'Suggested command:\n  sudo apt-get install -y --no-install-recommends --'
      printf ' %q' "${CHANGED_REMOVALS[@]}"
      printf '\n\n'
    else
      printf 'No package purges recorded.\n\n'
    fi
    if ((${#REPOSITORY_CHANGES[@]})); then
      printf 'Repository changes made:\n'
      printf '  %s\n' "${REPOSITORY_CHANGES[@]}"
      printf 'Review /etc/apt/sources.list.d and related keyring files manually.\n\n'
    fi
    if (( JOURNAL_CHANGED )); then
      printf 'Journald drop-in created or updated: %s\n' "$JOURNAL_DROPIN"
      printf 'Review this file and any backup under /var/backups/ubuntu-post-install.\n\n'
    fi
  } > "$RECOVERY_FILE"
  chmod 0640 "$RECOVERY_FILE"
  msg_info "Advisory recovery notes written to: $RECOVERY_FILE"
}

cleanup() {
  local exit_code=$?
  local elapsed=$((SECONDS - START_TIME))
  set +e
  if (( LOG_INITIALIZED )); then
    write_recovery_plan
    log_plain "FINISHED exit_code=${exit_code} elapsed=${elapsed}s"
    log_json "script_finish" "exit" "$exit_code" "$elapsed"
    printf '\n%s============================================================%s\n' "$C_BLUE" "$C_NC"
    msg_info "Execution complete. Exit status: ${exit_code}"
    msg_info "Elapsed time: ${elapsed}s"
    msg_info "Package install requests completed: ${STAT_INSTALLS}"
    msg_info "Package purge requests completed: ${STAT_REMOVES}"
    msg_info "Warnings: ${STAT_WARNINGS}"
    msg_info "Errors: ${STAT_ERRORS}"
    msg_info "Text log: ${LOGFILE}"
    msg_info "JSON audit: ${JSONLOG}"
    printf '%s============================================================%s\n' "$C_BLUE" "$C_NC"
  fi
}

trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'msg_warn "Received SIGINT; stopping."; exit 130' INT
trap 'msg_warn "Received SIGTERM; stopping."; exit 143' TERM

check_dependencies() {
  local missing=0
  local command_name
  local required=(apt-get apt-cache dpkg dpkg-query flock tee awk grep mktemp install sort)
  for command_name in "${required[@]}"; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
      msg_error "Required command not found: ${command_name}"
      missing=1
    fi
  done
  if (( missing )); then
    msg_error "Install the missing base utilities, then run this script again."
    return 1
  fi
}

acquire_lock() {
  install -d -m 0755 /run/lock
  exec 9> "$LOCKFILE"
  if ! flock -n 9; then
    msg_error "Another instance is running (lock: ${LOCKFILE})."
    return 1
  fi
}

prompt_user() {
  local prompt="$1"
  local answer
  (( ASSUME_YES )) && return 0
  if [[ ! -t 0 ]]; then
    msg_error "Cannot request confirmation without a terminal; use --yes explicitly."
    return 2
  fi
  printf '%s [y/N] ' "$prompt"
  if ! IFS= read -r answer; then
    return 1
  fi
  [[ "$answer" =~ ^([Yy]|[Yy][Ee][Ss])$ ]]
}

is_installed() {
  local status
  status="$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)"
  [[ "$status" == "installed" ]]
}

is_available() {
  apt-cache show --no-all-versions "$1" >/dev/null 2>&1
}

repo_contains() {
  local pattern="$1"
  grep -RqsF -- "$pattern" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null
}

contains_value() {
  local needle="$1"
  shift
  local value
  for value in "$@"; do
    [[ "$value" == "$needle" ]] && return 0
  done
  return 1
}

apt_simulation() {
  local action="$1"
  shift
  local -a args=(apt-get -s -q -o DPkg::Lock::Timeout=120)
  case "$action" in
    install) args+=(--no-install-recommends install "$@");;
    purge) args+=(purge "$@");;
    upgrade) args+=(upgrade --with-new-pkgs);;
    autoremove) args+=(autoremove --purge);;
    *) msg_error "Internal error: unsupported APT simulation action '$action'."; return 2;;
  esac
  "${args[@]}"
}

apt_safe_exec() {
  local action="$1"
  shift || true
  local -a packages=("$@")
  local simulation_file
  local started elapsed package_name
  local -a removals=()
  local -a apt_command=(apt-get -y -o DPkg::Lock::Timeout=120)

  simulation_file="$(mktemp)"
  if ! apt_simulation "$action" "${packages[@]}" > "$simulation_file" 2>&1; then
    cat "$simulation_file" | tee -a "$LOGFILE" >&2
    rm -f -- "$simulation_file"
    msg_error "APT simulation failed for action '${action}'. No changes were made."
    return 1
  fi

  cat "$simulation_file" | tee -a "$LOGFILE"
  mapfile -t removals < <(awk '$1 == "Remv" { print $2 }' "$simulation_file" | sort -u)

  if [[ "$action" == "install" || "$action" == "purge" || "$action" == "upgrade" ]]; then
    for package_name in "${removals[@]}"; do
      if [[ "$action" != "purge" ]] || ! contains_value "$package_name" "${packages[@]}"; then
        rm -f -- "$simulation_file"
        msg_error "APT proposes removing unapproved package '${package_name}'. Transaction blocked."
        msg_error "Review the dependency conflict and adjust the package manifest manually."
        return 1
      fi
    done
  fi

  if [[ "$action" == "autoremove" && ${#removals[@]} -eq 0 ]]; then
    rm -f -- "$simulation_file"
    msg_ok "APT reports no packages eligible for autoremove."
    return 0
  fi

  if (( DRY_RUN )); then
    msg_ok "[DRY RUN] APT ${action} transaction simulated; no package changes made."
    log_json "apt_sim_${action}" "${packages[*]:-}" "simulated" 0
    rm -f -- "$simulation_file"
    return 0
  fi

  if [[ "$action" == "install" && ${#packages[@]} -eq 0 ]]; then
    rm -f -- "$simulation_file"
    return 0
  fi

  local confirmation_text="Proceed with APT ${action}?"
  if ((${#packages[@]})); then
    confirmation_text="Proceed with APT ${action} for: ${packages[*]}?"
  fi
  if prompt_user "$confirmation_text"; then
    :
  else
    local prompt_status=$?
    rm -f -- "$simulation_file"
    if (( prompt_status == 2 )); then
      return 1
    fi
    msg_info "Skipped APT ${action} by user."
    return 0
  fi

  case "$action" in
    install) apt_command+=(--no-install-recommends install "${packages[@]}");;
    purge) apt_command+=(purge "${packages[@]}");;
    upgrade) apt_command+=(upgrade --with-new-pkgs);;
    autoremove) apt_command+=(autoremove --purge);;
  esac

  started=$SECONDS
  msg_info "Executing APT ${action}."
  if "${apt_command[@]}" 2>&1 | tee -a "$LOGFILE"; then
    elapsed=$((SECONDS - started))
    msg_ok "APT ${action} completed in ${elapsed}s."
    log_json "apt_${action}" "${packages[*]:-}" "success" "$elapsed"
    case "$action" in
      install)
        STAT_INSTALLS=$((STAT_INSTALLS + ${#packages[@]}))
        CHANGED_INSTALLS+=("${packages[@]}")
        ;;
      purge)
        STAT_REMOVES=$((STAT_REMOVES + ${#packages[@]}))
        CHANGED_REMOVALS+=("${packages[@]}")
        ;;
    esac
  else
    elapsed=$((SECONDS - started))
    log_json "apt_${action}" "${packages[*]:-}" "failed" "$elapsed"
    rm -f -- "$simulation_file"
    msg_error "APT ${action} failed. Review the log for details."
    return 1
  fi
  rm -f -- "$simulation_file"
}

refresh_package_lists() {
  if (( DRY_RUN )); then
    msg_info "[DRY RUN] Skipping apt-get update; using the existing local package indexes. Audit logs are still written."
    return 0
  fi
  msg_info "Refreshing APT package indexes..."
  if apt-get -o DPkg::Lock::Timeout=120 update 2>&1 | tee -a "$LOGFILE"; then
    msg_ok "APT package indexes refreshed."
  else
    msg_error "apt-get update failed. Stopping rather than using stale package indexes."
    return 1
  fi
}

ensure_ppa_tool() {
  if command -v add-apt-repository >/dev/null 2>&1; then
    return 0
  fi
  if ! is_available software-properties-common; then
    msg_warn "software-properties-common is unavailable; cannot add PPAs."
    return 1
  fi
  msg_info "Installing software-properties-common to manage Ubuntu PPAs."
  apt_safe_exec install software-properties-common || return 1
  command -v add-apt-repository >/dev/null 2>&1
}

add_ppa() {
  local ppa="$1"
  local marker="$2"
  if repo_contains "$marker"; then
    msg_info "PPA already configured: ${ppa}"
    return 0
  fi
  if (( DRY_RUN )); then
    msg_info "[DRY RUN] Would add PPA: ${ppa}"
    return 0
  fi
  if ! ensure_ppa_tool; then
    msg_warn "Skipping PPA ${ppa}; repository management tools are unavailable."
    return 0
  fi
  if prompt_user "Add third-party PPA ${ppa}?"; then
    :
  else
    local prompt_status=$?
    if (( prompt_status == 2 )); then return 1; fi
    msg_warn "User declined PPA ${ppa}; related packages may be unavailable."
    return 0
  fi
  msg_info "Adding PPA ${ppa}."
  if add-apt-repository -y "$ppa" 2>&1 | tee -a "$LOGFILE"; then
    REPO_CHANGED=1
    REPOSITORY_CHANGES+=("PPA ${ppa}")
    msg_ok "Added PPA ${ppa}."
  else
    msg_warn "Could not add PPA ${ppa}; continuing without it."
  fi
}

configure_external_repos() {
  local microsoft_deb_url="https://packages.microsoft.com/config/ubuntu/${VERSION_ID}/packages-microsoft-prod.deb"
  local temp_dir=""

  msg_info "Checking optional external repositories."

  if ! is_installed powershell && ! is_available powershell && ! repo_contains "packages.microsoft.com/ubuntu/${VERSION_ID}/prod"; then
    if (( DRY_RUN )); then
      msg_info "[DRY RUN] Would install Microsoft's official repository package for PowerShell."
    else
      if ! command -v curl >/dev/null 2>&1; then
        if is_available curl; then
          msg_info "curl is needed to download Microsoft's repository configuration."
          apt_safe_exec install curl || return 1
        else
          msg_warn "curl is unavailable; skipping Microsoft's repository setup."
        fi
      fi

      if command -v curl >/dev/null 2>&1; then
        if prompt_user "Add Microsoft's official APT repository for PowerShell?"; then
          temp_dir="$(mktemp -d)"
          if curl --fail --show-error --silent --location --retry 3 --connect-timeout 15 \
              --proto '=https' --tlsv1.2 "$microsoft_deb_url" -o "${temp_dir}/packages-microsoft-prod.deb"; then
            if dpkg -i "${temp_dir}/packages-microsoft-prod.deb" 2>&1 | tee -a "$LOGFILE"; then
              REPO_CHANGED=1
              REPOSITORY_CHANGES+=("Microsoft PowerShell repository (${VERSION_ID})")
              msg_ok "Configured Microsoft's PowerShell repository."
            else
              rm -rf -- "$temp_dir"
              msg_error "Failed to install Microsoft's repository package."
              return 1
            fi
          else
            rm -rf -- "$temp_dir"
            msg_error "Could not download Microsoft's repository package from packages.microsoft.com."
            return 1
          fi
          rm -rf -- "$temp_dir"
        else
          local prompt_status=$?
          if (( prompt_status == 2 )); then return 1; fi
          msg_warn "User declined Microsoft's repository; PowerShell may be unavailable."
        fi
      fi
    fi
  fi

  if ! is_installed python3.13 && ! is_available python3.13; then
    case "$VERSION_CODENAME" in
      noble|jammy) add_ppa "ppa:deadsnakes/ppa" "ppa.launchpadcontent.net/deadsnakes/ppa" ;;
      *) msg_warn "Python 3.13 is not available in current indexes; Deadsnakes setup is limited to tested Ubuntu releases in this script." ;;
    esac
  fi

  if ! is_installed ghostty && ! is_available ghostty; then
    case "$VERSION_CODENAME" in
      noble) add_ppa "ppa:mkasberg/ghostty-ubuntu" "ppa.launchpadcontent.net/mkasberg/ghostty-ubuntu" ;;
      *) msg_warn "Ghostty is unavailable in current indexes. No fallback PPA is configured for ${VERSION_CODENAME}." ;;
    esac
  fi
}

validate_manifests() {
  local -A install_seen=()
  local package_name
  for package_name in "${INSTALL_PKGS[@]}"; do
    if [[ -n "${install_seen[$package_name]:-}" ]]; then
      msg_error "Duplicate package in INSTALL_PKGS: ${package_name}"
      return 1
    fi
    install_seen["$package_name"]=1
  done
  for package_name in "${REMOVE_PKGS[@]}"; do
    if [[ -n "${install_seen[$package_name]:-}" ]]; then
      msg_error "Package manifest conflict: ${package_name} appears in install and purge lists."
      return 1
    fi
  done
}

# =============================================================================
# PACKAGE MANIFESTS
# =============================================================================
INSTALL_PKGS=(
  # Terminal, shell and Python development
  ghostty
  powershell
  python3
  python3-pip
  python3-venv
  python3-dev
  python3.13
  python3.13-venv
  python3.13-dev
  build-essential

  # Core CLI utilities
  curl wget git nano jq
  ripgrep fd-find btop htop fzf zoxide shellcheck shfmt
  dos2unix colordiff tree most fastfetch
  fail2ban ufw

  # Desktop utilities (only considered when a graphical session is detected)
  meld
  usb-creator-gtk
)

REMOVE_PKGS=(
  # Editors (nano is retained)
  vim vim-common vim-runtime vim-tiny vim-gtk3 vim-gtk vim-athena
  emacs emacs-common emacs-nox emacs-gtk emacs-lucid

  # Legacy network services / clients
  xinetd nis tftpd tftpd-hpa telnetd telnet rsh-server rsh-redone-server

  # Telemetry, diagnostics and crash reporting
  whoopsie apport apport-gtk ubuntu-report popularity-contest

  # Selected desktop applications and GNOME components
  geary cheese gnome-contacts evolution evolution-data-server nautilus-sendto
  thunderbird shotwell totem transmission-gtk simple-scan
  aisleriot gnome-mahjongg gnome-mines gnome-sudoku gnome-2048 gnome-chess

  # Obsolete CLI tools
  neofetch xxdiff byobu
)

CLEANUP_GROUPS=(
  "hunspell-ar hunspell-de-de-frami hunspell-es hunspell-fr hunspell-it hunspell-ru hyphen-de hyphen-es hyphen-fr hyphen-it hyphen-ru"
  "language-pack-ar language-pack-de language-pack-es language-pack-fr language-pack-it language-pack-ja language-pack-ru language-pack-zh-hans"
  "brasero-common cdrdao libbrasero-media3-1"
)

# =============================================================================
# MAIN EXECUTION
# =============================================================================
check_dependencies
acquire_lock
validate_manifests

msg_info "Starting Ubuntu post-install ${SCRIPT_VERSION}."
msg_info "Ubuntu: ${PRETTY_NAME:-Ubuntu ${VERSION_ID}} (${VERSION_CODENAME}); dry-run: ${DRY_RUN}."
msg_info "Logs will be stored in ${LOGDIR}."
log_json "script_start" "${SCRIPT_VERSION}" "ok" 0

# APT index refresh is a metadata operation. In dry-run mode it is intentionally
# skipped so that --dry-run does not write to APT state or contact repositories.
if (( RUN_INSTALL || RUN_REMOVE || RUN_UPGRADE )); then
  refresh_package_lists
fi

if (( RUN_INSTALL && RUN_REPOSITORIES )); then
  configure_external_repos
  if (( REPO_CHANGED )); then
    refresh_package_lists
  fi
elif (( RUN_INSTALL && ! RUN_REPOSITORIES )); then
  msg_info "Third-party repository setup skipped by --skip-repositories."
fi

if (( RUN_UPGRADE )); then
  printf '\n%s--- PHASE A: SYSTEM UPGRADE ---%s\n' "$C_BLUE" "$C_NC"
  apt_safe_exec upgrade
fi

if (( RUN_INSTALL )); then
  printf '\n%s--- PHASE B: PACKAGE INSTALLATION ---%s\n' "$C_BLUE" "$C_NC"
  to_install=()
  for package_name in "${INSTALL_PKGS[@]}"; do
    if [[ "$package_name" == "meld" || "$package_name" == "usb-creator-gtk" ]]; then
      if [[ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
        msg_info "Skipping graphical package in headless/non-graphical session: ${package_name}"
        continue
      fi
    fi
    if is_installed "$package_name"; then
      msg_info "Already installed: ${package_name}"
    elif is_available "$package_name"; then
      to_install+=("$package_name")
    else
      msg_warn "Package unavailable in active APT indexes; skipped: ${package_name}"
    fi
  done
  if ((${#to_install[@]})); then
    apt_safe_exec install "${to_install[@]}"
  else
    msg_ok "No installation actions are required from the current package indexes."
  fi
fi

if (( RUN_REMOVE )); then
  printf '\n%s--- PHASE C: SELECTED PACKAGE PURGE ---%s\n' "$C_BLUE" "$C_NC"
  to_remove=()
  declare -A remove_seen=()
  for package_name in "${REMOVE_PKGS[@]}"; do
    if is_installed "$package_name" && [[ -z "${remove_seen[$package_name]:-}" ]]; then
      to_remove+=("$package_name")
      remove_seen["$package_name"]=1
    fi
  done
  for group in "${CLEANUP_GROUPS[@]}"; do
    read -r -a group_packages <<< "$group"
    for package_name in "${group_packages[@]}"; do
      if is_installed "$package_name" && [[ -z "${remove_seen[$package_name]:-}" ]]; then
        to_remove+=("$package_name")
        remove_seen["$package_name"]=1
      fi
    done
  done
  if ((${#to_remove[@]})); then
    msg_info "Proposed explicit purge targets (${#to_remove[@]}): ${to_remove[*]}"
    apt_safe_exec purge "${to_remove[@]}"
  else
    msg_ok "None of the selected purge targets are installed."
  fi
fi

if (( RUN_AUTOREMOVE )); then
  printf '\n%s--- OPTIONAL PHASE: AUTOREMOVE ---%s\n' "$C_BLUE" "$C_NC"
  msg_warn "Autoremove can remove packages beyond the explicit purge manifest; review its full APT simulation."
  apt_safe_exec autoremove
fi

if (( RUN_HOUSEKEEPING )); then
  printf '\n%s--- PHASE D: HOUSEKEEPING ---%s\n' "$C_BLUE" "$C_NC"
  if (( DRY_RUN )); then
    msg_info "[DRY RUN] Would offer APT autoclean and journald size tuning."
  else
    if prompt_user "Run APT autoclean and apply the managed journald disk cap (${JOURNAL_MAX_USE})?"; then
      if apt-get -y -o DPkg::Lock::Timeout=120 autoclean 2>&1 | tee -a "$LOGFILE"; then
        msg_ok "APT cache cleaned."
      else
        msg_warn "APT autoclean failed; continuing to journald configuration."
      fi

      if [[ -d /etc/systemd ]]; then
        install -d -m 0755 /etc/systemd/journald.conf.d
        if [[ -e "$JOURNAL_DROPIN" ]] && ! grep -qF '# Managed by ubuntu-post-install' "$JOURNAL_DROPIN"; then
          msg_warn "Existing unmanaged journald drop-in found at ${JOURNAL_DROPIN}; leaving it untouched."
        else
          if [[ -e "$JOURNAL_DROPIN" ]]; then
            install -d -m 0700 /var/backups/ubuntu-post-install
            cp -a -- "$JOURNAL_DROPIN" "/var/backups/ubuntu-post-install/60-post-install-limits.conf.${TIMESTAMP}.bak"
          fi
          journal_tmp="$(mktemp /etc/systemd/journald.conf.d/.post-install.XXXXXX)"
          {
            printf '# Managed by ubuntu-post-install %s\n' "$SCRIPT_VERSION"
            printf '[Journal]\nSystemMaxUse=%s\n' "$JOURNAL_MAX_USE"
          } > "$journal_tmp"
          chmod 0644 "$journal_tmp"
          mv -f -- "$journal_tmp" "$JOURNAL_DROPIN"
          JOURNAL_CHANGED=1
          if command -v systemctl >/dev/null 2>&1; then
            if systemctl restart systemd-journald 2>&1 | tee -a "$LOGFILE"; then
              msg_ok "Applied journald disk cap (${JOURNAL_MAX_USE})."
            else
              msg_warn "Wrote journald configuration, but the service restart failed."
            fi
          else
            msg_warn "Wrote journald configuration; systemctl is unavailable, so it was not restarted."
          fi
        fi
      else
        msg_info "systemd is not present; journald tuning skipped."
      fi
    else
      local_prompt_status=$?
      if (( local_prompt_status == 2 )); then
        msg_error "Cannot confirm housekeeping without a terminal. Re-run with --yes or --skip-housekeeping."
        exit 1
      fi
      msg_info "Housekeeping skipped by user."
    fi
  fi
fi

# =============================================================================
# REPORTING
# =============================================================================
generate_text_report() {
  local os_name="${PRETTY_NAME:-Ubuntu ${VERSION_ID}}"
  local summary="SUCCESS"
  (( STAT_WARNINGS > 0 )) && summary="COMPLETED WITH WARNINGS"
  (( STAT_ERRORS > 0 )) && summary="COMPLETED WITH ERRORS"

  {
    printf '================================================================\n'
    printf ' UBUNTU POST-INSTALL REPORT - %s\n' "$SCRIPT_VERSION"
    printf '================================================================\n'
    printf 'Host            : %s\n' "$(hostname)"
    printf 'Operating system: %s\n' "$os_name"
    printf 'Kernel          : %s\n' "$(uname -r)"
    printf 'Execution time  : %ss\n' "$((SECONDS - START_TIME))"
    printf 'Result          : %s\n' "$summary"
    printf 'Dry run         : %s\n' "$([[ $DRY_RUN -eq 1 ]] && printf Yes || printf No)"
    printf 'Install actions : %s\n' "$STAT_INSTALLS"
    printf 'Purge actions   : %s\n' "$STAT_REMOVES"
    printf 'Warnings        : %s\n' "$STAT_WARNINGS"
    printf '\nKEY COMPONENT VERIFICATION\n'
    for binary in ghostty pwsh python3.13 git ufw; do
      if command -v "$binary" >/dev/null 2>&1; then
        printf '  [AVAILABLE] %s -> %s\n' "$binary" "$(command -v "$binary")"
      else
        printf '  [MISSING]   %s\n' "$binary"
      fi
    done
    if is_installed ufw || is_installed fail2ban; then
      printf '\nNOTE: Installing UFW/Fail2ban does not enable or configure either service.\n'
    fi
    printf '\nText log        : %s\n' "$LOGFILE"
    printf 'JSON audit      : %s\n' "$JSONLOG"
    if (( GENERATE_RECOVERY_INFO )); then
      printf 'Recovery notes  : %s\n' "$RECOVERY_FILE"
    fi
    printf '================================================================\n'
  } > "$REPORT_FILE"
  chmod 0640 "$REPORT_FILE"
  msg_ok "Report written to: ${REPORT_FILE}"
  cat "$REPORT_FILE"
}

generate_text_report

if [[ -t 1 ]] && command -v fastfetch >/dev/null 2>&1; then
  printf '\n'
  fastfetch || msg_warn "fastfetch failed; package operations are complete."
fi

exit 0
