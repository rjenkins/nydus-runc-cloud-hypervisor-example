#!/usr/bin/env bash
set -euo pipefail

: "${BOOTSTRAP:=/shared/bootstrap}"
: "${MOUNTPOINT:=/mnt/lazy}"
: "${NYDUSD_CONFIG:=/config/nydusd-fuse.json}"
: "${CACHE_DIR:=/var/lib/nydus/cache}"

echo "[client] waiting for bootstrap at ${BOOTSTRAP}..."
for i in $(seq 1 120); do
  if [[ -s "$BOOTSTRAP" ]]; then
    echo "[client] bootstrap ready ($(stat -c%s "$BOOTSTRAP") bytes)"
    break
  fi
  sleep 1
done
if [[ ! -s "$BOOTSTRAP" ]]; then
  echo "[client] ERROR: bootstrap never appeared at $BOOTSTRAP" >&2
  exit 1
fi

mkdir -p "$MOUNTPOINT" "$CACHE_DIR"

# Sanity: /dev/fuse must be available
if [[ ! -c /dev/fuse ]]; then
  echo "[client] ERROR: /dev/fuse missing - container needs --device /dev/fuse" >&2
  exit 1
fi

echo "[client] starting nydusd (FUSE) mount=${MOUNTPOINT}"
exec nydusd \
  --mountpoint "${MOUNTPOINT}" \
  --bootstrap "${BOOTSTRAP}" \
  --config "${NYDUSD_CONFIG}" \
  --log-level info
