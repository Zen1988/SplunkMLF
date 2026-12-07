#!/usr/bin/env bash
# ==============================================================================
# configure_splunk_compression.sh
#
# RHEL utility for Splunk Enterprise Indexers / Cluster Manager to:
#   1. apply   — Configure zstd journalCompression, tsidxWritingLevel=4, and
#                age-based TSIDX reduction (default: 90 days / 3 months) in
#                indexes.conf (standalone or Cluster Manager manager-apps).
#   2. audit   — Inspect existing buckets on disk to report gzip vs zstd counts,
#                rawdata vs .tsidx disk usage, and estimated savings from
#                enabling TSIDX reduction.
#   3. migrate — Safely convert offline legacy gzip buckets (journal.gz) to
#                zstd (journal.zst) using Splunk's official exporttool +
#                importtool (NEVER re-compresses journal files externally,
#                which would corrupt slicesv2.dat).
#
# Note: Run on Indexers or Cluster Manager (NOT on Heavy Forwarders).
# ==============================================================================

set -euo pipefail

# ------------------------------- Defaults -------------------------------------
SPLUNK_HOME_OPT=""
INDEXES_CONF_OPT=""
CLUSTER_APP=""
COMPRESSION="zstd"
TSIDX_LEVEL="4"
ENABLE_REDUCTION="true"
REDUCE_AFTER_DAYS="90"
FROZEN_AFTER_DAYS=""
FROZEN_DIR=""
APPLY_DEFAULT="false"
TARGET_INDEXES=()
DO_RESTART="false"
DRY_RUN="false"

# ------------------------------- Logging --------------------------------------
log()  { printf '[%s] [INFO]  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '[%s] [WARN]  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
err()  { printf '[%s] [ERROR] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { err "$*"; exit 1; }

usage() {
  cat <<'EOF'
Splunk Storage Compression & TSIDX Reduction Tool (Indexers / Cluster Manager)

Usage:
  ./configure_splunk_compression.sh <command> [options]

Commands:
  apply     Configure journalCompression, tsidxWritingLevel, and age-based
            TSIDX reduction in indexes.conf (with automatic backup).
  audit     Scan existing buckets on disk (gzip vs zstd, rawdata vs tsidx
            size, and buckets older than N days eligible for TSIDX reduction).
  migrate   Safely convert an offline legacy gzip bucket (journal.gz) to zstd
            using Splunk's exporttool + importtool.

Common Options:
  -s, --splunk-home DIR       Splunk home directory (auto-detected if omitted,
                              e.g., /opt/splunk or /mnt/opt/splunk)
      --dry-run               Preview changes without modifying files
  -h, --help                  Show this help

Apply Options:
  -i, --index NAME            Target index name (repeatable: -i main -i sec)
      --all                   Apply globally to [default] stanza
      --cluster-app NAME      Write to Cluster Manager app:
                              $SPLUNK_HOME/etc/manager-apps/<NAME>/local/indexes.conf
      --indexes-conf FILE     Explicit path to indexes.conf to edit
      --compression ALGO      zstd | gzip | lz4 (default: zstd)
      --tsidx-level NUM       1 | 2 | 3 | 4 (default: 4; requires Splunk 8.1+)
      --reduce-after-days N   Enable TSIDX reduction after N days (default: 90)
      --no-tsidx-reduction    Do not enable TSIDX reduction (e.g., SmartStore)
      --frozen-after-days N   Optional: set frozenTimePeriodInSecs (N days)
      --frozen-dir DIR        Optional: set coldToFrozenDir
      --restart               Restart standalone Splunk after applying

Audit Options:
      --db-dir DIR            Override $SPLUNK_DB path to scan buckets
      --reduce-after-days N   Age threshold in days for savings estimate (default: 90)

Migrate Options (offline bucket gzip -> zstd):
      --bucket DIR            Path to a single warm/cold bucket directory
      --index-name NAME       Index name for the bucket (e.g., main)
      --staging-dir DIR       Temp staging directory for CSV export/import
      --force-live            Skip stopped-splunkd check (only if bucket is
                              copied to an offline staging path!)

Examples:
  # 1. Preview applying zstd + tsidxWritingLevel=4 + 90-day TSIDX reduction to [default]
  sudo ./configure_splunk_compression.sh apply --all --reduce-after-days 90 --dry-run

  # 2. Apply to specific indexes on a Cluster Manager app
  sudo ./configure_splunk_compression.sh apply \
    --cluster-app org_indexer_compression \
    -i main -i firewall -i windows \
    --compression zstd --tsidx-level 4 --reduce-after-days 90

  # 3. Audit current gzip vs zstd buckets and potential TSIDX reduction savings
  sudo ./configure_splunk_compression.sh audit --reduce-after-days 90

  # 4. Safely migrate one offline gzip bucket to zstd
  sudo ./configure_splunk_compression.sh migrate \
    --bucket /mnt/opt/splunk/var/lib/splunk/main/colddb/db_1700000000_1699000000_12 \
    --index-name main --staging-dir /tmp/splunk_migrate
EOF
}

# ------------------------------- Helpers --------------------------------------
normalize_path() {
  local p="$1"
  while [[ "$p" != "/" && "$p" == */ ]]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

detect_splunk_home() {
  local cand
  if [[ -n "$SPLUNK_HOME_OPT" ]]; then
    cand="$(normalize_path "$SPLUNK_HOME_OPT")"
    [[ -d "$cand" ]] || die "Specified --splunk-home does not exist: $cand"
    printf '%s' "$cand"
    return 0
  fi

  if [[ -n "${SPLUNK_HOME:-}" && -x "${SPLUNK_HOME}/bin/splunk" ]]; then
    normalize_path "$SPLUNK_HOME"
    return 0
  fi

  if command -v ps >/dev/null 2>&1; then
    cand="$(ps -eo args= 2>/dev/null | awk '{for(i=1;i<=NF;i++){if($i ~ /\/bin\/splunkd$/){sub(/\/bin\/splunkd$/,"",$i); print $i; exit}}}' || true)"
    if [[ -n "$cand" && -x "${cand}/bin/splunk" ]]; then
      normalize_path "$cand"
      return 0
    fi
  fi

  for cand in /opt/splunk /mnt/opt/splunk /mnt/splunk /data/splunk /app/splunk; do
    if [[ -x "${cand}/bin/splunk" ]]; then
      printf '%s' "$cand"
      return 0
    fi
  done

  die "Could not auto-detect Splunk home. Specify it with -s /path/to/splunk."
}

set_ini_value() {
  local file="$1" stanza="$2" key="$3" val="$4"
  local tmp_file
  mkdir -p "$(dirname "$file")"
  [[ -f "$file" ]] || : > "$file"
  tmp_file="$(mktemp "${file}.tmp.XXXXXX")"

  awk -v stanza="$stanza" -v key="$key" -v val="$val" '
    BEGIN { in_stanza = 0; stanza_found = 0; key_written = 0 }
    /^[[:space:]]*\[.*\][[:space:]]*$/ {
      if (in_stanza && !key_written) {
        print key " = " val
        key_written = 1
      }
      trimmed = $0
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", trimmed)
      if (trimmed == "[" stanza "]") {
        in_stanza = 1
        stanza_found = 1
      } else {
        in_stanza = 0
      }
      print $0
      next
    }
    {
      if (in_stanza && $0 !~ /^[[:space:]]*#/ && $0 ~ "^[[:space:]]*" key "[[:space:]]*=") {
        if (!key_written) {
          print key " = " val
          key_written = 1
        }
        next
      }
      print $0
    }
    END {
      if (in_stanza && !key_written) {
        print key " = " val
      } else if (!stanza_found) {
        if (NR > 0) print ""
        print "[" stanza "]"
        print key " = " val
      }
    }
  ' "$file" > "$tmp_file"

  mv -f "$tmp_file" "$file"
}

bytes_to_human() {
  local b="$1"
  awk -v b="$b" 'BEGIN {
    split("B KB MB GB TB", u, " ")
    i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf "%.2f %s", b, u[i]
  }'
}

# ==============================================================================
# COMMAND: apply
# ==============================================================================
cmd_apply() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s|--splunk-home)       SPLUNK_HOME_OPT="${2:-}"; shift 2 ;;
      -i|--index)             TARGET_INDEXES+=("${2:-}"); shift 2 ;;
      --all)                  APPLY_DEFAULT="true"; shift ;;
      --cluster-app)          CLUSTER_APP="${2:-}"; shift 2 ;;
      --indexes-conf)         INDEXES_CONF_OPT="${2:-}"; shift 2 ;;
      --compression)          COMPRESSION="${2:-}"; shift 2 ;;
      --tsidx-level)          TSIDX_LEVEL="${2:-}"; shift 2 ;;
      --reduce-after-days)    REDUCE_AFTER_DAYS="${2:-}"; ENABLE_REDUCTION="true"; shift 2 ;;
      --no-tsidx-reduction)   ENABLE_REDUCTION="false"; shift ;;
      --frozen-after-days)    FROZEN_AFTER_DAYS="${2:-}"; shift 2 ;;
      --frozen-dir)           FROZEN_DIR="${2:-}"; shift 2 ;;
      --restart)              DO_RESTART="true"; shift ;;
      --dry-run)              DRY_RUN="true"; shift ;;
      -h|--help)              usage; exit 0 ;;
      *)                      die "Unknown option for apply: $1" ;;
    esac
  done

  case "$COMPRESSION" in
    zstd|gzip|lz4) ;;
    *) die "Invalid --compression '$COMPRESSION'. Must be zstd, gzip, or lz4." ;;
  esac
  case "$TSIDX_LEVEL" in
    1|2|3|4) ;;
    *) die "Invalid --tsidx-level '$TSIDX_LEVEL'. Must be 1, 2, 3, or 4." ;;
  esac
  if [[ "$ENABLE_REDUCTION" == "true" ]]; then
    [[ "$REDUCE_AFTER_DAYS" =~ ^[0-9]+$ ]] && (( REDUCE_AFTER_DAYS >= 1 )) \
      || die "Invalid --reduce-after-days '$REDUCE_AFTER_DAYS' (must be >= 1)."
  fi
  if [[ -n "$FROZEN_AFTER_DAYS" ]]; then
    [[ "$FROZEN_AFTER_DAYS" =~ ^[0-9]+$ ]] && (( FROZEN_AFTER_DAYS >= 1 )) \
      || die "Invalid --frozen-after-days '$FROZEN_AFTER_DAYS' (must be >= 1)."
  fi

  if [[ "$APPLY_DEFAULT" != "true" ]] && (( ${#TARGET_INDEXES[@]} == 0 )); then
    die "Specify at least one index (-i <name>) or --all (for [default])."
  fi

  local shome=""
  local target_conf=""
  if [[ -n "$INDEXES_CONF_OPT" ]]; then
    target_conf="$INDEXES_CONF_OPT"
  else
    shome="$(detect_splunk_home)"
    if [[ -n "$CLUSTER_APP" ]]; then
      if [[ -d "$shome/etc/manager-apps" ]]; then
        target_conf="$shome/etc/manager-apps/${CLUSTER_APP}/local/indexes.conf"
      elif [[ -d "$shome/etc/master-apps" ]]; then
        target_conf="$shome/etc/master-apps/${CLUSTER_APP}/local/indexes.conf"
      else
        target_conf="$shome/etc/manager-apps/${CLUSTER_APP}/local/indexes.conf"
      fi
    else
      target_conf="$shome/etc/system/local/indexes.conf"
    fi
  fi

  local reduce_secs=$(( REDUCE_AFTER_DAYS * 86400 ))
  local frozen_secs=""
  [[ -n "$FROZEN_AFTER_DAYS" ]] && frozen_secs=$(( FROZEN_AFTER_DAYS * 86400 ))

  local stanzas=()
  [[ "$APPLY_DEFAULT" == "true" ]] && stanzas+=("default")
  if (( ${#TARGET_INDEXES[@]} > 0 )); then
    local idx
    for idx in "${TARGET_INDEXES[@]}"; do
      stanzas+=("$idx")
    done
  fi

  log "============================================================"
  log "Splunk Index Storage Compression Configuration"
  log "============================================================"
  log "Target File         : $target_conf"
  log "Stanzas             : ${stanzas[*]}"
  log "journalCompression  : $COMPRESSION (applies to NEW buckets)"
  log "tsidxWritingLevel   : $TSIDX_LEVEL (applies to NEW buckets)"
  if [[ "$ENABLE_REDUCTION" == "true" ]]; then
    log "TSIDX Reduction     : enabled after ${REDUCE_AFTER_DAYS} days (${reduce_secs}s) (RETROACTIVE on existing buckets)"
  else
    log "TSIDX Reduction     : disabled / unchanged"
  fi
  [[ -n "$frozen_secs" ]] && log "frozenTimePeriod    : ${FROZEN_AFTER_DAYS} days (${frozen_secs}s)"
  [[ -n "$FROZEN_DIR" ]]  && log "coldToFrozenDir     : $FROZEN_DIR"
  log "Dry Run             : $DRY_RUN"
  log "============================================================"

  # Work on a temporary preview copy first so --dry-run shows the exact diff
  local work_file
  work_file="$(mktemp /tmp/indexes.conf.preview.XXXXXX)"
  trap 'rm -f "$work_file"' RETURN
  if [[ -f "$target_conf" ]]; then
    cp "$target_conf" "$work_file"
  else
    : > "$work_file"
  fi

  local st
  for st in "${stanzas[@]}"; do
    set_ini_value "$work_file" "$st" "journalCompression" "$COMPRESSION"
    set_ini_value "$work_file" "$st" "tsidxWritingLevel" "$TSIDX_LEVEL"
    if [[ "$ENABLE_REDUCTION" == "true" ]]; then
      set_ini_value "$work_file" "$st" "enableTsidxReduction" "true"
      set_ini_value "$work_file" "$st" "timePeriodInSecBeforeTsidxReduction" "$reduce_secs"
    fi
    if [[ -n "$frozen_secs" ]]; then
      set_ini_value "$work_file" "$st" "frozenTimePeriodInSecs" "$frozen_secs"
    fi
    if [[ -n "$FROZEN_DIR" ]]; then
      set_ini_value "$work_file" "$st" "coldToFrozenDir" "$FROZEN_DIR"
    fi
  done

  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Resulting indexes.conf diff:"
    if [[ -f "$target_conf" ]]; then
      diff -u "$target_conf" "$work_file" || true
    else
      cat "$work_file"
    fi
    return 0
  fi

  mkdir -p "$(dirname "$target_conf")"
  if [[ -f "$target_conf" ]]; then
    local bak="${target_conf}.bak.$(date '+%Y%m%d-%H%M%S')"
    cp -a "$target_conf" "$bak"
    log "Backed up existing indexes.conf to: $bak"
  fi

  cp "$work_file" "$target_conf"
  if [[ -n "$shome" && "$(id -u)" -eq 0 ]]; then
    local owner group
    owner="$(stat -c '%U' "$shome" 2>/dev/null || echo 'splunk')"
    group="$(stat -c '%G' "$shome" 2>/dev/null || echo "$owner")"
    chown "${owner}:${group}" "$target_conf"
  fi
  log "Updated $target_conf successfully."

  if [[ -n "$CLUSTER_APP" ]]; then
    log "Next step (Cluster Manager): validate & push bundle to indexer peers:"
    log "  ${shome}/bin/splunk validate cluster-bundle"
    log "  ${shome}/bin/splunk apply cluster-bundle"
  elif [[ "$DO_RESTART" == "true" && -n "$shome" && -x "$shome/bin/splunk" ]]; then
    log "Restarting Splunk at $shome..."
    local owner
    owner="$(stat -c '%U' "$shome" 2>/dev/null || echo 'splunk')"
    if [[ "$(id -un)" == "$owner" ]]; then
      "$shome/bin/splunk" restart
    else
      su -s /bin/bash "$owner" -c "SPLUNK_HOME=\"$shome\" \"$shome/bin/splunk\" restart"
    fi
  else
    log "Next step: restart the indexer(s) for indexes.conf changes to take effect."
  fi
}

# ==============================================================================
# COMMAND: audit
# ==============================================================================
cmd_audit() {
  local db_dir=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s|--splunk-home)     SPLUNK_HOME_OPT="${2:-}"; shift 2 ;;
      --db-dir)             db_dir="${2:-}"; shift 2 ;;
      --reduce-after-days)  REDUCE_AFTER_DAYS="${2:-}"; shift 2 ;;
      -h|--help)            usage; exit 0 ;;
      *)                    die "Unknown option for audit: $1" ;;
    esac
  done

  if [[ -z "$db_dir" ]]; then
    local shome
    shome="$(detect_splunk_home)"
    if [[ -f "$shome/etc/splunk-launch.conf" ]]; then
      db_dir="$(awk -F= '/^[[:space:]]*SPLUNK_DB[[:space:]]*=/{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}' "$shome/etc/splunk-launch.conf" || true)"
    fi
    db_dir="${db_dir:-$shome/var/lib/splunk}"
  fi
  db_dir="$(normalize_path "$db_dir")"
  [[ -d "$db_dir" ]] || die "SPLUNK_DB directory not found: $db_dir"

  local now_epoch cutoff_epoch
  now_epoch="$(date +%s)"
  cutoff_epoch=$(( now_epoch - REDUCE_AFTER_DAYS * 86400 ))

  log "Auditing buckets under $db_dir (TSIDX reduction threshold: >${REDUCE_AFTER_DAYS} days old)..."
  printf '\n%-20s %6s %6s %6s %12s %12s %12s\n' \
    "INDEX" "ZSTD" "GZIP" "LZ4" "RAWDATA" "TSIDX" "ELIG_TSIDX"
  printf '%-20s %6s %6s %6s %12s %12s %12s\n' \
    "-----" "----" "----" "---" "-------" "-----" "----------"

  local idx_dir idx_name sub bdir bname latest_ts
  local total_zst=0 total_gz=0 total_lz4=0
  local total_raw=0 total_tsidx=0 total_elig_tsidx=0

  for idx_dir in "$db_dir"/*; do
    [[ -d "$idx_dir" ]] || continue
    [[ -d "$idx_dir/db" || -d "$idx_dir/colddb" ]] || continue
    idx_name="$(basename "$idx_dir")"

    local c_zst=0 c_gz=0 c_lz4=0
    local b_raw=0 b_tsidx=0 b_elig=0

    for sub in "$idx_dir/db" "$idx_dir/colddb"; do
      [[ -d "$sub" ]] || continue
      for bdir in "$sub"/db_* "$sub"/rb_*; do
        [[ -d "$bdir" ]] || continue
        bname="$(basename "$bdir")"

        if [[ -f "$bdir/rawdata/journal.zst" ]]; then
          c_zst=$((c_zst + 1))
        elif [[ -f "$bdir/rawdata/journal.gz" ]]; then
          c_gz=$((c_gz + 1))
        elif [[ -f "$bdir/rawdata/journal.lz4" ]]; then
          c_lz4=$((c_lz4 + 1))
        fi

        local raw_sz=0 tsidx_sz=0
        if [[ -d "$bdir/rawdata" ]]; then
          raw_sz="$(du -sb "$bdir/rawdata" 2>/dev/null | awk '{print $1}' || echo 0)"
        fi
        tsidx_sz="$(find "$bdir" -maxdepth 1 -name '*.tsidx' -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {print s+0}')"

        b_raw=$((b_raw + raw_sz))
        b_tsidx=$((b_tsidx + tsidx_sz))

        # Bucket name format: db_<latestEpoch>_<earliestEpoch>_<id>[_<guid>]
        latest_ts="$(printf '%s' "$bname" | awk -F_ '{print $2}')"
        if [[ "$latest_ts" =~ ^[0-9]+$ ]] && (( latest_ts < cutoff_epoch )); then
          b_elig=$((b_elig + tsidx_sz))
        fi
      done
    done

    if (( c_zst + c_gz + c_lz4 > 0 )); then
      printf '%-20s %6d %6d %6d %12s %12s %12s\n' \
        "$idx_name" "$c_zst" "$c_gz" "$c_lz4" \
        "$(bytes_to_human "$b_raw")" \
        "$(bytes_to_human "$b_tsidx")" \
        "$(bytes_to_human "$b_elig")"
      total_zst=$((total_zst + c_zst))
      total_gz=$((total_gz + c_gz))
      total_lz4=$((total_lz4 + c_lz4))
      total_raw=$((total_raw + b_raw))
      total_tsidx=$((total_tsidx + b_tsidx))
      total_elig_tsidx=$((total_elig_tsidx + b_elig))
    fi
  done

  printf '%-20s %6s %6s %6s %12s %12s %12s\n' \
    "--------------------" "------" "------" "------" "------------" "------------" "------------"
  printf '%-20s %6d %6d %6d %12s %12s %12s\n\n' \
    "TOTAL" "$total_zst" "$total_gz" "$total_lz4" \
    "$(bytes_to_human "$total_raw")" \
    "$(bytes_to_human "$total_tsidx")" \
    "$(bytes_to_human "$total_elig_tsidx")"
  log "ELIG_TSIDX = .tsidx bytes in warm/cold buckets older than ${REDUCE_AFTER_DAYS} days (reclaimable by enableTsidxReduction = true)."
}

# ==============================================================================
# COMMAND: migrate (offline single bucket gzip -> zstd via exporttool/importtool)
# ==============================================================================
cmd_migrate() {
  local bucket_dir="" idx_name="" staging_dir="" force_live="false"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -s|--splunk-home)  SPLUNK_HOME_OPT="${2:-}"; shift 2 ;;
      --bucket)          bucket_dir="${2:-}"; shift 2 ;;
      --index-name)      idx_name="${2:-}"; shift 2 ;;
      --staging-dir)     staging_dir="${2:-}"; shift 2 ;;
      --force-live)      force_live="true"; shift ;;
      --dry-run)         DRY_RUN="true"; shift ;;
      -h|--help)         usage; exit 0 ;;
      *)                 die "Unknown option for migrate: $1" ;;
    esac
  done

  [[ -n "$bucket_dir" ]]  || die "Missing --bucket <bucket_dir>"
  [[ -n "$idx_name" ]]    || die "Missing --index-name <index_name>"
  [[ -n "$staging_dir" ]] || die "Missing --staging-dir <dir>"

  bucket_dir="$(normalize_path "$bucket_dir")"
  staging_dir="$(normalize_path "$staging_dir")"
  [[ -d "$bucket_dir" ]] || die "Bucket directory not found: $bucket_dir"
  [[ -f "$bucket_dir/rawdata/journal.gz" ]] || die "Bucket does not contain rawdata/journal.gz (already zstd or not a warm/cold bucket): $bucket_dir"

  local shome
  shome="$(detect_splunk_home)"
  [[ -x "$shome/bin/splunk" ]] || die "Splunk CLI not found at $shome/bin/splunk"

  if [[ "$force_live" != "true" ]] && pgrep -f -- "${shome}/bin/splunkd" >/dev/null 2>&1; then
    die "splunkd appears to be running under $shome. Stop Splunk (or put Cluster in Maintenance Mode) before migrating live buckets, or pass --force-live ONLY on an offline copy."
  fi

  local bname work_dir csv_file new_bucket bak_bucket
  bname="$(basename "$bucket_dir")"
  work_dir="${staging_dir}/${bname}.work"
  csv_file="${work_dir}/export.csv"
  new_bucket="${work_dir}/${bname}"
  bak_bucket="${staging_dir}/${bname}.gzip.bak"

  log "============================================================"
  log "Offline Splunk Bucket Migration (gzip -> zstd)"
  log "============================================================"
  log "Splunk Home : $shome"
  log "Bucket      : $bucket_dir"
  log "Index Name  : $idx_name"
  log "Staging Dir : $staging_dir"
  log "Backup Path : $bak_bucket"
  log "Dry Run     : $DRY_RUN"
  log "============================================================"

  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Would export $bucket_dir via 'splunk cmd exporttool' -> $csv_file"
    log "[DRY-RUN] Would import into $new_bucket via 'splunk cmd importtool' (creates zstd journal + new tsidx)"
    log "[DRY-RUN] Would move original gzip bucket to $bak_bucket and swap $new_bucket into $bucket_dir"
    return 0
  fi

  mkdir -p "$work_dir"
  local before_sz after_sz
  before_sz="$(du -sb "$bucket_dir" | awk '{print $1}')"

  log "Step 1/4: Exporting events from gzip bucket via splunk cmd exporttool..."
  "$shome/bin/splunk" cmd exporttool "$bucket_dir" "$csv_file" -csv

  log "Step 2/4: Re-importing into new zstd bucket via splunk cmd importtool..."
  "$shome/bin/splunk" cmd importtool "$new_bucket" "$csv_file"

  if [[ ! -f "$new_bucket/rawdata/journal.zst" ]]; then
    die "New bucket did not produce rawdata/journal.zst. Ensure journalCompression = zstd is active in indexes.conf for [$idx_name] or [default]. Original bucket untouched."
  fi

  log "Step 3/4: Backing up original gzip bucket to $bak_bucket and swapping in zstd bucket..."
  mv "$bucket_dir" "$bak_bucket"
  mv "$new_bucket" "$bucket_dir"

  if [[ "$(id -u)" -eq 0 ]]; then
    local owner group
    owner="$(stat -c '%U' "$shome" 2>/dev/null || echo 'splunk')"
    group="$(stat -c '%G' "$shome" 2>/dev/null || echo "$owner")"
    chown -R "${owner}:${group}" "$bucket_dir"
  fi

  log "Step 4/4: Cleaning up temporary export CSV..."
  rm -rf "$work_dir"

  after_sz="$(du -sb "$bucket_dir" | awk '{print $1}')"
  log "Migration complete! Before: $(bytes_to_human "$before_sz") -> After: $(bytes_to_human "$after_sz")"
  log "Original gzip bucket backup kept at: $bak_bucket (remove once verified in Splunk)."
}

# ==============================================================================
# MAIN DISPATCH
# ==============================================================================
if [[ $# -eq 0 ]]; then
  usage
  exit 1
fi

CMD="$1"
shift

case "$CMD" in
  apply)    cmd_apply "$@" ;;
  audit)    cmd_audit "$@" ;;
  migrate)  cmd_migrate "$@" ;;
  -h|--help|help) usage ;;
  *)        die "Unknown command: '$CMD' (run with --help for usage)" ;;
esac
