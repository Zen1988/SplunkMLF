#!/usr/bin/env bash
# ==============================================================================
# install.sh — Install Splunk Multi Level Forwarder (Splunk MLF) on RHEL
#
# - Installs CLI & config into /opt/SplunkMLF and symlinks /usr/local/bin/splunkmlf
# - Auto-detects existing main Splunk path (e.g., /mnt/opt/splunk or /opt/splunk)
#   from running splunkd, systemd units, $SPLUNK_HOME, or common paths
# - Prompts to confirm main Splunk path, instances path, and backup path
#   (defaults instances/backups to the same mount as main Splunk to avoid
#   filling a small root /opt filesystem)
# ==============================================================================

set -euo pipefail

MLF_HOME="${MLF_HOME:-/opt/SplunkMLF}"
BIN_LINK="/usr/local/bin/splunkmlf"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

OPT_SRC_DIR=""
OPT_INSTANCES_DIR=""
OPT_BACKUP_BASE=""
NON_INTERACTIVE="false"

log()  { printf '[SplunkMLF install] %s\n' "$*"; }
warn() { printf '[SplunkMLF install] WARN: %s\n' "$*" >&2; }
die()  { printf '[SplunkMLF install] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]

Options:
  -s, --source DIR          Main Splunk directory (default: auto-detected)
      --instances-dir DIR   Directory where tenant instances will be stored
      --backup-dir DIR      Directory where upgrade/deprovision backups go
      --mlf-home DIR        Splunk MLF install directory (default: /opt/SplunkMLF)
  -y, --yes                 Non-interactive mode (accept detected/default paths)
  -h, --help                Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--source)        OPT_SRC_DIR="${2:-}"; shift 2 ;;
    --instances-dir)    OPT_INSTANCES_DIR="${2:-}"; shift 2 ;;
    --backup-dir)       OPT_BACKUP_BASE="${2:-}"; shift 2 ;;
    --mlf-home)         MLF_HOME="${2:-}"; shift 2 ;;
    -y|--yes)           NON_INTERACTIVE="true"; shift ;;
    -h|--help)          usage; exit 0 ;;
    *)                  die "Unknown option: $1 (use --help)" ;;
  esac
done

normalize_path() {
  local p="$1"
  while [[ "$p" != "/" && "$p" == */ ]]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

set_kv_value() {
  local file="$1" key="$2" val="$3"
  local tmp_file
  tmp_file="$(mktemp "${file}.tmp.XXXXXX")"
  awk -v key="$key" -v val="$val" '
    BEGIN { written = 0 }
    {
      if ($0 !~ /^[[:space:]]*#/ && $0 ~ "^[[:space:]]*" key "[[:space:]]*=") {
        if (!written) {
          print key "=\"" val "\""
          written = 1
        }
        next
      }
      print $0
    }
    END {
      if (!written) print key "=\"" val "\""
    }
  ' "$file" > "$tmp_file"
  mv -f "$tmp_file" "$file"
}

# Auto-detect main Splunk installation path on RHEL
DETECTED_SRC=""
DETECTED_HOW=""

detect_main_splunk() {
  local cand unit

  # 1. Running splunkd process (handles custom mounts like /mnt/opt/splunk)
  if command -v ps >/dev/null 2>&1; then
    while IFS= read -r cand; do
      [[ -n "$cand" ]] || continue
      cand="$(normalize_path "$cand")"
      [[ "$cand" == "${MLF_HOME}/instances/"* ]] && continue
      if [[ -x "${cand}/bin/splunk" ]]; then
        DETECTED_SRC="$cand"
        DETECTED_HOW="running splunkd process"
        return 0
      fi
    done < <(ps -eo args= 2>/dev/null | awk '{for(i=1;i<=NF;i++){if($i ~ /\/bin\/splunkd$/){sub(/\/bin\/splunkd$/,"",$i); print $i; break}}}' | awk '!seen[$0]++')
  fi

  # 2. Existing systemd unit files (excluding Splunk MLF managed units)
  for unit in /etc/systemd/system/Splunkd.service /etc/systemd/system/splunk.service /etc/systemd/system/*splunk*.service /usr/lib/systemd/system/*splunk*.service; do
    [[ -f "$unit" ]] || continue
    grep -q "Splunk Multi Level Forwarder" "$unit" 2>/dev/null && continue
    cand="$(awk -F= '/^[[:space:]]*Environment=.*SPLUNK_HOME=/{sub(/.*SPLUNK_HOME=/,""); gsub(/"/,""); print $1; exit}' "$unit" 2>/dev/null || true)"
    if [[ -z "$cand" ]]; then
      cand="$(awk '/^[[:space:]]*ExecStart=/{sub(/^[[:space:]]*ExecStart=-?/,""); sub(/[[:space:]].*/,""); sub(/\/bin\/splunk$/,""); print; exit}' "$unit" 2>/dev/null || true)"
    fi
    if [[ -n "$cand" && -x "${cand}/bin/splunk" ]]; then
      DETECTED_SRC="$(normalize_path "$cand")"
      DETECTED_HOW="systemd unit $(basename "$unit")"
      return 0
    fi
  done

  # 3. Legacy SysV init script (/etc/init.d/splunk)
  if [[ -f /etc/init.d/splunk ]]; then
    cand="$(awk -F'"' '/\/bin\/splunk/{for(i=1;i<=NF;i++){if($i ~ /\/bin\/splunk/){sub(/\/bin\/splunk.*/,"",$i); print $i; exit}}}' /etc/init.d/splunk 2>/dev/null || true)"
    if [[ -n "$cand" && -x "${cand}/bin/splunk" ]]; then
      DETECTED_SRC="$(normalize_path "$cand")"
      DETECTED_HOW="/etc/init.d/splunk"
      return 0
    fi
  fi

  # 4. SPLUNK_HOME environment variable
  if [[ -n "${SPLUNK_HOME:-}" && -x "${SPLUNK_HOME}/bin/splunk" ]]; then
    DETECTED_SRC="$(normalize_path "$SPLUNK_HOME")"
    DETECTED_HOW="SPLUNK_HOME environment variable"
    return 0
  fi

  # 5. Common RHEL paths
  for cand in /opt/splunk /mnt/opt/splunk /mnt/splunk /data/splunk /app/splunk /usr/local/splunk; do
    if [[ -x "${cand}/bin/splunk" ]]; then
      DETECTED_SRC="$cand"
      DETECTED_HOW="filesystem scan"
      return 0
    fi
  done

  DETECTED_SRC="/opt/splunk"
  DETECTED_HOW="default fallback (not found yet)"
}

if [[ "$(id -u)" -ne 0 ]]; then
  die "Please run install.sh as root (e.g., sudo ./install.sh)"
fi

command -v rsync >/dev/null 2>&1 || die "rsync is required. Install it on RHEL with: sudo dnf install -y rsync (or yum install -y rsync)"

MLF_HOME="$(normalize_path "$MLF_HOME")"
detect_main_splunk

# Load existing saved defaults if re-running install.sh
SAVED_SRC=""
SAVED_INSTANCES=""
SAVED_BACKUPS=""
if [[ -f "${MLF_HOME}/conf/mlf.conf" ]]; then
  SAVED_SRC="$(awk -F= '/^[[:space:]]*SRC_DIR=/{gsub(/["[:space:]]/,"",$2); print $2; exit}' "${MLF_HOME}/conf/mlf.conf" || true)"
  SAVED_INSTANCES="$(awk -F= '/^[[:space:]]*INSTANCES_DIR=/{gsub(/["[:space:]]/,"",$2); print $2; exit}' "${MLF_HOME}/conf/mlf.conf" || true)"
  SAVED_BACKUPS="$(awk -F= '/^[[:space:]]*BACKUP_BASE=/{gsub(/["[:space:]]/,"",$2); print $2; exit}' "${MLF_HOME}/conf/mlf.conf" || true)"
fi

# Ignore stale saved SRC_DIR (e.g. default /opt/splunk) if auto-detect found a real Splunk install
if [[ -n "$SAVED_SRC" && ! -x "${SAVED_SRC}/bin/splunk" && -x "${DETECTED_SRC}/bin/splunk" ]]; then
  SAVED_SRC=""
fi

DEFAULT_SRC="${OPT_SRC_DIR:-${SAVED_SRC:-$DETECTED_SRC}}"

if [[ -z "$OPT_SRC_DIR" ]]; then
  log "Auto-detected main Splunk: ${DETECTED_SRC} (via ${DETECTED_HOW})"
fi

CHOSEN_SRC="$DEFAULT_SRC"
if [[ "$NON_INTERACTIVE" != "true" && -t 0 && -z "$OPT_SRC_DIR" ]]; then
  printf 'Main Splunk directory [%s]: ' "$DEFAULT_SRC"
  read -r input_src
  if [[ -n "$input_src" ]]; then
    CHOSEN_SRC="$input_src"
  fi
fi
CHOSEN_SRC="$(normalize_path "$CHOSEN_SRC")"

if [[ ! -x "${CHOSEN_SRC}/bin/splunk" ]]; then
  warn "Splunk binary not found at '${CHOSEN_SRC}/bin/splunk' yet. You can update SRC_DIR later in ${MLF_HOME}/conf/mlf.conf or via 'splunkmlf config'."
fi

# Suggest storing instances & backups on the same parent mount as main Splunk
# (e.g., if main Splunk is /mnt/opt/splunk -> suggest /mnt/opt/SplunkMLF/instances)
SRC_PARENT="$(dirname "$CHOSEN_SRC")"
if [[ "$SRC_PARENT" != "/opt" && "$SRC_PARENT" != "/" ]]; then
  SUGGESTED_INSTANCES="${SRC_PARENT}/SplunkMLF/instances"
  SUGGESTED_BACKUPS="${SRC_PARENT}/SplunkMLF/backups"
else
  SUGGESTED_INSTANCES="${MLF_HOME}/instances"
  SUGGESTED_BACKUPS="${MLF_HOME}/backups"
fi

DEFAULT_INSTANCES="${OPT_INSTANCES_DIR:-${SAVED_INSTANCES:-$SUGGESTED_INSTANCES}}"
DEFAULT_BACKUPS="${OPT_BACKUP_BASE:-${SAVED_BACKUPS:-$SUGGESTED_BACKUPS}}"

CHOSEN_INSTANCES="$DEFAULT_INSTANCES"
CHOSEN_BACKUPS="$DEFAULT_BACKUPS"

if [[ "$NON_INTERACTIVE" != "true" && -t 0 ]]; then
  if [[ -z "$OPT_INSTANCES_DIR" ]]; then
    printf 'Directory for tenant Splunk instances [%s]: ' "$DEFAULT_INSTANCES"
    read -r input_inst
    [[ -n "$input_inst" ]] && CHOSEN_INSTANCES="$input_inst"
  fi
  if [[ -z "$OPT_BACKUP_BASE" ]]; then
    printf 'Directory for upgrade/deprovision backups [%s]: ' "$DEFAULT_BACKUPS"
    read -r input_bak
    [[ -n "$input_bak" ]] && CHOSEN_BACKUPS="$input_bak"
  fi
fi

CHOSEN_INSTANCES="$(normalize_path "$CHOSEN_INSTANCES")"
CHOSEN_BACKUPS="$(normalize_path "$CHOSEN_BACKUPS")"

log "Installing Splunk Multi Level Forwarder (Splunk MLF) to ${MLF_HOME}..."
mkdir -p "${MLF_HOME}/bin" "${MLF_HOME}/conf" "${MLF_HOME}/scripts" "$CHOSEN_INSTANCES" "$CHOSEN_BACKUPS"
chmod 0755 "${MLF_HOME}" "${MLF_HOME}/bin" "${MLF_HOME}/conf" "${MLF_HOME}/scripts" "$CHOSEN_INSTANCES" 2>/dev/null || true
INST_PARENT="$(dirname "$CHOSEN_INSTANCES")"
if [[ "$INST_PARENT" != "/" && "$INST_PARENT" != "/mnt" && "$INST_PARENT" != "/opt" ]]; then
  chmod a+rx "$INST_PARENT" 2>/dev/null || true
fi

install -m 0755 "${SCRIPT_DIR}/bin/splunkmlf" "${MLF_HOME}/bin/splunkmlf"
if [[ -f "${SCRIPT_DIR}/scripts/configure_splunk_compression.sh" ]]; then
  install -m 0755 "${SCRIPT_DIR}/scripts/configure_splunk_compression.sh" "${MLF_HOME}/scripts/configure_splunk_compression.sh"
fi

if [[ ! -f "${MLF_HOME}/conf/mlf.conf" ]]; then
  install -m 0644 "${SCRIPT_DIR}/conf/mlf.conf" "${MLF_HOME}/conf/mlf.conf"
  log "Created configuration: ${MLF_HOME}/conf/mlf.conf"
else
  install -m 0644 "${SCRIPT_DIR}/conf/mlf.conf" "${MLF_HOME}/conf/mlf.conf.example"
  log "Existing ${MLF_HOME}/conf/mlf.conf preserved (latest defaults saved as mlf.conf.example)."
fi

# Persist confirmed paths in mlf.conf
set_kv_value "${MLF_HOME}/conf/mlf.conf" "MLF_HOME"      "$MLF_HOME"
set_kv_value "${MLF_HOME}/conf/mlf.conf" "SRC_DIR"       "$CHOSEN_SRC"
set_kv_value "${MLF_HOME}/conf/mlf.conf" "INSTANCES_DIR" "$CHOSEN_INSTANCES"
set_kv_value "${MLF_HOME}/conf/mlf.conf" "BACKUP_BASE"   "$CHOSEN_BACKUPS"

if [[ ! -f "${MLF_HOME}/conf/instances.db" ]]; then
  cat > "${MLF_HOME}/conf/instances.db" <<'DBEOF'
# Splunk MLF Instance Registry (managed automatically — do not edit manually)
# name|target_dir|service_name|source_dir|os_user|os_group|updated_at
DBEOF
  chmod 0644 "${MLF_HOME}/conf/instances.db"
  log "Initialized instance registry: ${MLF_HOME}/conf/instances.db"
fi

ln -sf "${MLF_HOME}/bin/splunkmlf" "${BIN_LINK}"
log "Symlinked ${BIN_LINK} -> ${MLF_HOME}/bin/splunkmlf"

log "Installation complete!"
cat <<EOF

Configured paths:
  Main Splunk (SRC_DIR) : ${CHOSEN_SRC}
  Instances Dir         : ${CHOSEN_INSTANCES}
  Backups Dir           : ${CHOSEN_BACKUPS}
  Config File           : ${MLF_HOME}/conf/mlf.conf

Next steps:
  1. Provision a tenant HF:         sudo splunkmlf provision splunk_app1
  2. Check version & patch status:  sudo splunkmlf status
  3. Patch ALL tenants after upgrading main Splunk (${CHOSEN_SRC}):
                                    sudo splunkmlf update-all
  4. Deprovision a tenant:          sudo splunkmlf deprovision splunk_app1 --yes
EOF
