#!/usr/bin/env bash

# Dispatcher: load one or more backends from STORAGE_TYPE.
# Examples: STORAGE_TYPE="gcs"  |  STORAGE_TYPE="local,gcs"  |  STORAGE_TYPE="local, gcs, s3"
# Exposes: storage_upload, storage_prune (and STORAGE_BACKENDS array)

_BACKUPIT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${_BACKUPIT_LIB_DIR}/common.sh"

STORAGE_BACKENDS=()

_storage_normalize_name() {
  local name="$1"
  name=$(echo "$name" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  case "$name" in
    disk) echo "local" ;;
    gcs|local|s3) echo "$name" ;;
    *)
      die "unknown storage backend: '$1' (use gcs, local, s3)"
      ;;
  esac
}

_storage_parse_backends() {
  local raw="${STORAGE_TYPE:-}"
  local part normalized seen
  STORAGE_BACKENDS=()

  if [ -z "$raw" ]; then
    die "STORAGE_TYPE is not set (e.g. gcs, local, or local,gcs)"
  fi

  IFS=',' read -ra _storage_parts <<< "$raw"
  for part in "${_storage_parts[@]}"; do
    [ -n "$part" ] || continue
    normalized=$(_storage_normalize_name "$part")
    seen=0
    for b in "${STORAGE_BACKENDS[@]+"${STORAGE_BACKENDS[@]}"}"; do
      if [ "$b" = "$normalized" ]; then
        seen=1
        break
      fi
    done
    if [ "$seen" -eq 0 ]; then
      STORAGE_BACKENDS+=("$normalized")
    fi
  done

  if [ "${#STORAGE_BACKENDS[@]}" -eq 0 ]; then
    die "STORAGE_TYPE is empty after parsing"
  fi
}

_storage_load_backends() {
  local b
  for b in "${STORAGE_BACKENDS[@]}"; do
    case "$b" in
      gcs)
        # shellcheck source=gcs.sh
        source "${_BACKUPIT_LIB_DIR}/gcs.sh"
        ;;
      local)
        # shellcheck source=local.sh
        source "${_BACKUPIT_LIB_DIR}/local.sh"
        ;;
      s3)
        # shellcheck source=s3.sh
        source "${_BACKUPIT_LIB_DIR}/s3.sh"
        ;;
    esac
  done
}

_storage_parse_backends
_storage_load_backends

log "Storage backends: $(IFS=,; echo "${STORAGE_BACKENDS[*]}")"

# Upload/copy the file to every configured backend (fail if any fails).
storage_upload() {
  local local_file="$1"
  local b
  [ -f "$local_file" ] || die "file not found: $local_file"
  for b in "${STORAGE_BACKENDS[@]}"; do
    "${b}_upload" "$local_file" || die "upload failed for storage: $b"
  done
}

# A backend's own value of a retention setting, e.g. LOCAL_RETENTION_DAYS for
# RETENTION_DAYS on local, or the shared value when the backend has none.
# KEEP_WEEKLY_DAY counts as set even when empty, so LOCAL_KEEP_WEEKLY_DAY= turns
# weekly backups off on local only; the day counts must not be empty.
_storage_setting() {
  local backend="$1" setting="$2" fallback="$3"
  local name
  name="$(echo "$backend" | tr '[:lower:]' '[:upper:]')_${setting}"
  if [ "$setting" = "KEEP_WEEKLY_DAY" ] && [ -n "${!name+x}" ]; then
    echo "${!name}"
  elif [ -n "${!name:-}" ]; then
    echo "${!name}"
  else
    echo "$fallback"
  fi
}

# Prune old objects on each backend independently (see backups_to_delete).
storage_prune() {
  local retention_days="$1"
  local name b days weekly_day weekly_days

  for b in "${STORAGE_BACKENDS[@]}"; do
    days=$(_storage_setting "$b" RETENTION_DAYS "$retention_days")
    weekly_day=$(_storage_setting "$b" KEEP_WEEKLY_DAY "${KEEP_WEEKLY_DAY:-}")
    weekly_days=$(_storage_setting "$b" KEEP_WEEKLY_DAYS "${KEEP_WEEKLY_DAYS:-365}")
    [[ "$days" =~ ^[0-9]+$ ]] || die "retention days for $b must be a whole number, got '$days'"
    [[ "$weekly_days" =~ ^[0-9]+$ ]] || die "weekly retention days for $b must be a whole number, got '$weekly_days'"
    KEEP_WEEKLY_DAY="$weekly_day" weekly_day_number >/dev/null

    log "Pruning old backups on storage: $b (keep ${days} days, weekly: ${weekly_day:-off}, ${weekly_days} days)"
    while IFS= read -r name; do
      log "Removing old backup on $b: $name"
      "${b}_delete" "$name" || die "delete failed for $b: $name"
    done < <("${b}_list" | KEEP_WEEKLY_DAY="$weekly_day" KEEP_WEEKLY_DAYS="$weekly_days" backups_to_delete "$days")
  done
}

# Back-compat name used by backup scripts.
prune_remote() {
  storage_prune "$@"
}
