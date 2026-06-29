#!/bin/bash
# Launch ONE Cloud Hypervisor microVM with its own nydusd (virtio-fs).
# All instances share one chunk-cache dir (work/cache) and one read-only
# ext4 VM root, so the host-side cache is shared across every VM.
#
# nydusd virtio-fs is 1:1 with the VM and exits when CH disconnects, so we
# (re)start a fresh nydusd here immediately before booting CH.
#
#   ./run-vm.sh [instance-id]      # default: vm1
set -u
DEMO="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ID="${1:-vm1}"
RUN="$DEMO/work/run/$ID"; mkdir -p "$RUN"
SOCK="$RUN/nydus.sock"; APISOCK="$RUN/nydus-api.sock"
rm -f "$SOCK" "$APISOCK"

# nydusd for THIS vm; cache.work_dir in the config points at the SHARED dir.
"$DEMO/bin/nydusd" virtiofs --sock "$SOCK" --apisock "$APISOCK" \
  --bootstrap "$DEMO/work/meta/bootstrap" \
  --config "$DEMO/work/nydusd-virtiofs.json" \
  --log-level info >"$RUN/nydusd.log" 2>&1 &
NPID=$!
for _ in $(seq 1 50); do [ -S "$SOCK" ] && break; sleep 0.1; done
[ -S "$SOCK" ] || { echo "[$ID] nydusd socket failed"; tail -5 "$RUN/nydusd.log"; exit 1; }

# Cloud Hypervisor microVM:
#  --memory shared=on   required for vhost-user-fs
#  console=ttyAMA0       CH arm64 PL011 serial
#  root ext4 is journal-less + ro (CH blocks sector-0 writes on raw disks)
timeout 90 "$DEMO/bin/cloud-hypervisor" \
  --kernel "$DEMO/kernel/Image" \
  --disk path="$DEMO/work/vmroot.ext4",readonly=on \
  --cmdline "console=ttyAMA0 root=/dev/vda ro rootfstype=ext4 init=/init vmid=$ID" \
  --cpus boot=2 --memory size=1024M,shared=on \
  --fs tag=nydusfs,socket="$SOCK",num_queues=1,queue_size=512 \
  --serial tty --console off >"$RUN/boot.log" 2>&1
RC=$?
kill "$NPID" 2>/dev/null
echo "[$ID] CH exit: $RC"
