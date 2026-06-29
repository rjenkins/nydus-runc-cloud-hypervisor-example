#!/bin/bash
# Fan-out demo: multiple Cloud Hypervisor microVMs, each with its own nydusd,
# ALL sharing one host chunk-cache dir. Proves the shared cache by KILLING the
# S3 backend (MinIO) mid-run and showing a warm VM still works.
set -u
DEMO="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "$DEMO"

cachesz(){ du -sh work/cache 2>/dev/null | cut -f1; }
reads(){ sed -n "/reads:/,/write:/p" "work/run/$1/boot.log" | grep -E "blob[0-9]"; }
runvm(){ local id=$1 t0 t1; t0=$(date +%s.%N); ./run-vm.sh "$id" >/dev/null 2>&1; t1=$(date +%s.%N); echo "$(echo "$t1 - $t0" | bc)"; }

echo "############ CLEAR SHARED CACHE ############"
rm -rf work/cache; mkdir -p work/cache
echo "cache before: $(cachesz)"

echo; echo "############ VM1 (COLD - cache empty, fetches from S3) ############"
echo "vm1 wall: $(runvm vm1)s   cache after: $(cachesz)"; reads vm1

echo; echo "############ VM2 (WARM - shared cache hot) ############"
echo "vm2 wall: $(runvm vm2)s   cache: $(cachesz)"; reads vm2

echo; echo "############ KILL MINIO (remove the object store entirely) ############"
pkill -f "[m]inio server"; sleep 1
pgrep -af "[m]inio server" >/dev/null && echo "minio STILL up" || echo "minio DOWN (S3 backend gone)"

echo; echo "############ VM3 (WARM, NO S3 - served purely from shared host cache) ############"
echo "vm3 wall: $(runvm vm3)s   cache: $(cachesz)"; reads vm3
echo "vm3 runc result: $(grep -E 'runc exit' work/run/vm3/boot.log)"
