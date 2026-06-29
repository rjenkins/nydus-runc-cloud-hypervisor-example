#!/bin/bash
# Provision the whole demo INSIDE the Lima nested-virt VM.
# Run as a normal user (it uses sudo where needed):
#
#   limactl shell nv-test -- bash ~/<repo>/cloud-hypervisor-demo/setup.sh
#
# Builds everything under $HOME/nydus-ch-demo (local VM fs, not the mount).
set -euo pipefail

CH_VER="v52.0"          # cloud-hypervisor
NYDUS_VER="v2.4.4"      # nydusd / nydus-image

SRC="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
DEMO="$HOME/nydus-ch-demo"
ARCH="$(uname -m)"            # aarch64
KREL="$(uname -r)"
echo ">>> SRC=$SRC  DEMO=$DEMO  ARCH=$ARCH  KREL=$KREL"

echo ">>> [0/9] stop any running demo processes (idempotent re-run)"
# Match the installed binary paths (/bin/...), NOT bare names — otherwise the
# pattern "cloud-hypervisor" also matches this script's own path
# (cloud-hypervisor-demo/setup.sh) and pkill would kill its own session.
sudo pkill -f "$DEMO/bin/cloud-hypervisor" 2>/dev/null || true
sudo pkill -f "$DEMO/bin/nydusd"           2>/dev/null || true
pkill -f "$DEMO/bin/minio"                 2>/dev/null || true
sleep 1

echo ">>> [1/9] apt deps"
sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  busybox-static cpio e2fsprogs jq bc zstd curl >/dev/null

mkdir -p "$DEMO"/{bin,kernel,work}

echo ">>> [2/9] download binaries (cloud-hypervisor $CH_VER, nydus $NYDUS_VER, runc, minio)"
cd "$DEMO/bin"
dl(){ curl -sSL -o "$1" "$2"; chmod +x "$1"; }
dl cloud-hypervisor "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/$CH_VER/cloud-hypervisor-static-aarch64"
dl ch-remote        "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/$CH_VER/ch-remote-static-aarch64"
curl -sSL -o nydus.tgz "https://github.com/dragonflyoss/nydus/releases/download/$NYDUS_VER/nydus-static-$NYDUS_VER-linux-arm64.tgz"
tar xzf nydus.tgz && cp nydus-static/nydusd nydus-static/nydus-image . && rm -rf nydus.tgz
RUNC_VER="$(curl -sS https://api.github.com/repos/opencontainers/runc/releases/latest | jq -r .tag_name)"
dl runc  "https://github.com/opencontainers/runc/releases/download/$RUNC_VER/runc.arm64"
dl minio "https://dl.min.io/server/minio/release/linux-arm64/minio"
dl mc    "https://dl.min.io/client/mc/release/linux-arm64/mc"

echo ">>> [3/9] guest kernel: decompress host vmlinuz -> raw arm64 Image + grab modules"
sudo zcat "/boot/vmlinuz-$KREL" > "$DEMO/kernel/Image"   # CH arm64 needs uncompressed Image
[ "$(dd if="$DEMO/kernel/Image" bs=1 skip=56 count=4 2>/dev/null)" = "ARMd" ] || { echo "not an arm64 Image"; exit 1; }

echo ">>> [4/9] build container rootfs (root-owned, /tmp 1777, weighty blobs)"
cd "$DEMO/work"
sudo rm -rf rootfs && mkdir -p rootfs/{bin,etc,data,proc,sys,dev,tmp}
cp /usr/bin/busybox rootfs/bin/
for a in sh ls cat echo uname env sleep mount cut head dd md5sum; do ln -sf busybox "rootfs/bin/$a"; done
printf 'PRETTY_NAME="Nydus Demo Rootfs (lazy via virtio-fs)"\nID=nydus-demo\n' > rootfs/etc/os-release
for i in 1 2 3 4; do head -c 4194304 /dev/urandom > "rootfs/data/blob$i.bin"; done
echo "hello from inside the lazy nydus rootfs" > rootfs/data/marker.txt
sudo chown -R 0:0 rootfs && sudo chmod 1777 rootfs/tmp

echo ">>> [5/9] nydus-image create (RAFS bootstrap + blob)"
sudo rm -rf meta blobs && mkdir -p meta blobs cache
sudo "$DEMO/bin/nydus-image" create -t dir-rafs -B meta/bootstrap -D blobs rootfs >/dev/null
sudo chown "$(id -u):$(id -g)" meta/bootstrap blobs/* 2>/dev/null || true

echo ">>> [6/9] start MinIO (S3 backend) + bucket + upload blob(s)"
pkill -f "[m]inio server" 2>/dev/null || true; sleep 1
mkdir -p minio-data
MINIO_ROOT_USER=minioadmin MINIO_ROOT_PASSWORD=minioadmin \
  setsid "$DEMO/bin/minio" server minio-data --address ":9000" --console-address ":9001" \
  >minio.log 2>&1 </dev/null &
for _ in $(seq 1 50); do curl -sf http://127.0.0.1:9000/minio/health/live >/dev/null && break; sleep 0.2; done
"$DEMO/bin/mc" alias set local http://127.0.0.1:9000 minioadmin minioadmin >/dev/null
"$DEMO/bin/mc" mb --ignore-existing local/nydus-blobs >/dev/null
"$DEMO/bin/mc" anonymous set download local/nydus-blobs >/dev/null
for b in blobs/*; do "$DEMO/bin/mc" cp "$b" "local/nydus-blobs/nydus/$(basename "$b")" >/dev/null; done

echo ">>> [7/9] render nydusd virtio-fs config"
sed -e "s#__ENDPOINT__#127.0.0.1:9000#" -e "s#__CACHE_DIR__#$DEMO/work/cache#" \
  "$SRC/config/nydusd-virtiofs.json.tmpl" > "$DEMO/work/nydusd-virtiofs.json"

echo ">>> [8/9] build VM root disk (journal-less, ro) with runc + modules + guest init"
sudo rm -rf vmroot && mkdir -p vmroot/{bin,sbin,proc,sys,dev,mnt,run,tmp,opt,lib/modules,sys/fs/cgroup}
cp /usr/bin/busybox vmroot/bin/ && cp "$DEMO/bin/runc" vmroot/sbin/runc
for a in sh mount umount uname ls cat echo sleep insmod mkdir md5sum grep ln cp; do ln -sf busybox "vmroot/bin/$a"; done
zstd -d -c "/lib/modules/$KREL/kernel/fs/fuse/virtiofs.ko.zst"     > vmroot/lib/modules/virtiofs.ko
zstd -d -c "/lib/modules/$KREL/kernel/fs/overlayfs/overlay.ko.zst" > vmroot/lib/modules/overlay.ko
cp "$SRC/guest/init" vmroot/init && chmod +x vmroot/init
# OCI bundle config: start from a valid `runc spec`, then patch.
rm -rf bundle && mkdir -p bundle && ( cd bundle && "$DEMO/bin/runc" spec )
# $(cat /etc/vmid) is written by the guest init from the kernel cmdline, so
# each VM's container reports its own id. The trailing `sleep` keeps the
# container (and its VM) alive a few seconds so two VMs launched together
# overlap long enough to observe both running at once (see run-pair.sh).
CMD='V=$(cat /etc/vmid 2>/dev/null || echo unknown); echo "===== INSIDE RUNC CONTAINER ($V) ====="; cat /etc/os-release; echo reads:; for f in /data/blob1.bin /data/blob2.bin /data/blob3.bin /data/blob4.bin; do md5sum $f; done; echo write:; echo "hello from $V" > /tmp/w && cat /tmp/w; echo "$V holding ..."; sleep 6'
jq --arg cmd "$CMD" '.process.terminal=false
  | .process.args=["/bin/sh","-c",$cmd]
  | .root={path:"rootfs",readonly:false}
  | .process.cwd="/"' bundle/config.json > bundle/c.json && mv bundle/c.json bundle/config.json
cp bundle/config.json vmroot/opt/config.json
rm -f vmroot.ext4
mkfs.ext4 -q -F -O ^has_journal -d vmroot -L vmroot vmroot.ext4 256M

echo ">>> [9/9] install runtime scripts into $DEMO"
cp "$SRC/run-vm.sh" "$SRC/run-demo.sh" "$SRC/run-pair.sh" "$DEMO/"; chmod +x "$DEMO"/run-*.sh

echo
echo ">>> DONE. Run the demo:"
echo "      sudo $DEMO/run-demo.sh        # cold -> warm -> kill S3 -> warm (sequential)"
echo "      sudo $DEMO/run-pair.sh        # TWO microVMs at once, sharing the cache"
echo "      sudo $DEMO/run-vm.sh vmX       # single microVM"
