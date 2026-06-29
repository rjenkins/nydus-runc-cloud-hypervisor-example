#!/usr/bin/env bash
set -euo pipefail

: "${SOURCE_IMAGE:?SOURCE_IMAGE must be set, e.g. python:3.12}"
: "${TARGET_IMAGE:?TARGET_IMAGE must be set, e.g. registry:5000/python:nydus}"
: "${BACKEND_CONFIG_FILE:=/config/backend-s3.json}"
: "${BOOTSTRAP_OUT:=/shared/bootstrap}"

echo "[builder] waiting for minio and registry to be reachable..."
for i in $(seq 1 30); do
  if curl -fsS "http://minio:9000/minio/health/live" >/dev/null \
     && curl -fsS "http://registry:5000/v2/" >/dev/null; then
    echo "[builder] dependencies up"
    break
  fi
  sleep 1
done

echo "[builder] ensuring bucket exists..."
# Use the registry's own mc-equivalent via minio's S3 API. nydusify will fail
# if the bucket isn't there, so create it via a small curl PUT (S3 CreateBucket).
# Simpler: rely on the separate 'mc' init service in compose to create it.

mkdir -p "$(dirname "$BOOTSTRAP_OUT")" /shared/work /shared/check

echo "[builder] converting ${SOURCE_IMAGE} -> ${TARGET_IMAGE}"
nydusify convert \
  --source "${SOURCE_IMAGE}" \
  --target "${TARGET_IMAGE}" \
  --target-insecure \
  --source-insecure \
  --work-dir /shared/work \
  --backend-type s3 \
  --backend-config-file "${BACKEND_CONFIG_FILE}" \
  --output-json /tmp/nydusify-out.json

echo "[builder] convert output:"
cat /tmp/nydusify-out.json | jq .

# nydusify clears its work-dir on success, so re-fetch the bootstrap via
# `nydusify check`, which writes it to <work-dir>/target/nydus_bootstrap/image/image.boot.
echo "[builder] extracting bootstrap via nydusify check..."
rm -rf /shared/check
mkdir -p /shared/check
nydusify check \
  --target "${TARGET_IMAGE}" \
  --target-insecure \
  --work-dir /shared/check

BOOT=$(find /shared/check -type f -name 'image.boot' | head -1 || true)
if [[ -z "$BOOT" ]]; then
  echo "[builder] ERROR: bootstrap (image.boot) not found after check" >&2
  find /shared/check -maxdepth 5 -type f -printf '%s %p\n' >&2
  exit 1
fi
echo "[builder] bootstrap at $BOOT ($(stat -c%s "$BOOT") bytes)"
cp -v "$BOOT" "$BOOTSTRAP_OUT"
chmod 0644 "$BOOTSTRAP_OUT"

# Also expose the per-blob meta file(s) alongside; nydusd will look them up
# in the cache dir by blob id. Copy any .blob.meta files into a known place.
META_DIR="$(dirname "$BOOTSTRAP_OUT")/blob-meta"
mkdir -p "$META_DIR"
find /shared/check -type f -name '*.blob.meta' -exec cp -v {} "$META_DIR/" \;

echo "[builder] done. bootstrap=$BOOTSTRAP_OUT  blob-meta=$META_DIR"
