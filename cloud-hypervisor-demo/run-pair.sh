#!/bin/bash
# TWO Cloud Hypervisor microVMs running CONCURRENTLY, each running its own
# `runc` user container, BOTH backed by ONE shared host chunk cache
# (work/cache). Each VM gets its own nydusd (virtio-fs is 1:1 with the VM),
# but every nydusd points cache.work_dir at the same shared dir -- so the
# image data is fetched from S3 once and reused, not duplicated per VM.
#
#   ./run-pair.sh [idA] [idB]      # default: vmA vmB
set -u
DEMO="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "$DEMO"
A="${1:-vmA}"; B="${2:-vmB}"

cachesz(){ du -sh work/cache 2>/dev/null | cut -f1; }
nch(){ pgrep -f "$DEMO/bin/cloud-hypervisor" | wc -l | tr -d ' '; }
nnyd(){ pgrep -f "$DEMO/bin/nydusd" | wc -l | tr -d ' '; }
report(){ # $1 = instance id
  echo "--- $1 ---"
  grep -E "INSIDE RUNC CONTAINER|^[0-9a-f]{32}  |hello from|runc exit" \
    "work/run/$1/boot.log" 2>/dev/null || echo "  (no boot.log -- did the VM boot?)"
}

echo "############ CLEAR SHARED CACHE ############"
rm -rf work/cache; mkdir -p work/cache
mkdir -p work/run
echo "cache before: $(cachesz)"

echo; echo "############ LAUNCH $A AND $B CONCURRENTLY ############"
# Background both launchers so the two VMs boot at the same time. Each
# run-vm.sh starts its own nydusd + cloud-hypervisor and blocks until that VM
# powers off; we wait on both below.
./run-vm.sh "$A" >"work/run/$A.pair.log" 2>&1 &  PA=$!
./run-vm.sh "$B" >"work/run/$B.pair.log" 2>&1 &  PB=$!
echo "launched: $A (pid $PA)   $B (pid $PB)"

echo; echo "############ SAMPLE: BOTH VMs ALIVE AT THE SAME TIME ############"
# The containers hold for a few seconds (sleep in their command), so there is
# a window where both cloud-hypervisor processes are running concurrently.
seen=0
for _ in $(seq 1 40); do
  c=$(nch)
  if [ "$c" -ge 2 ]; then
    echo "  >>> $c cloud-hypervisor VMs + $(nnyd) nydusd daemons running NOW; shared cache: $(cachesz)"
    seen=1; break
  fi
  sleep 0.25
done
[ "$seen" = 1 ] || echo "  (did not observe 2 VMs overlapping -- they may have run too fast; check boot logs)"

echo; echo "############ WAIT FOR BOTH TO FINISH ############"
wait "$PA"; echo "$A finished"
wait "$PB"; echo "$B finished"

echo; echo "############ RESULTS ############"
echo "shared cache after BOTH VMs (one copy of the data, not two): $(cachesz)"
echo
report "$A"
report "$B"
echo
echo "Both containers read the same blobs from the same shared host cache."
echo "Per-VM nydusd logs: work/run/$A/nydusd.log , work/run/$B/nydusd.log"
