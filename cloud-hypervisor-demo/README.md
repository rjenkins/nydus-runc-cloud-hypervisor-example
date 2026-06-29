# Multi-VM Nydus demo — host-side nydusd + Cloud Hypervisor microVMs

This is the "Option B" design from [`../firecracker-runc.md`](../firecracker-runc.md),
built for real: **one host-side `nydusd` per microVM, all sharing a single
on-host chunk cache**, lazily pulling a container rootfs from S3 over virtio-fs,
with `runc` running the container inside each microVM.

Multiple microVMs boot, mount the same nydus image lazily, and **share the host
cache** — proven by killing the S3 backend mid-demo and watching a warm VM keep
working.

## Why Cloud Hypervisor and not Firecracker

The original goal was Firecracker. Deep research (see memory / `firecracker-runc.md`)
established that it's **not buildable on Firecracker**:

- Upstream Firecracker has a deliberately minimal device model (virtio
  net/block/vsock/balloon/rng) and **no virtio-fs** — maintainers rejected it
  (PR #1351) and won't add it.
- `nydusd`'s virtio-fs mode — the only mode that projects a host-side mount
  *across the VM boundary* — is supported only by **QEMU and Cloud Hypervisor**.
- firecracker-containerd's own answer is to move the snapshotter *inside* each
  VM and expose rootfs as block devices — i.e. **not** host-side shared nydusd.

So to keep the actual point of the demo (one host-side daemon + shared cache
feeding many microVMs), the VMM is **Cloud Hypervisor** — a sibling Rust/KVM
microVM monitor that does support vhost-user virtio-fs.

> The full analysis of why Firecracker can't host this — and why Cloud
> Hypervisor was chosen — lives in [`../firecracker-runc.md`](../firecracker-runc.md).

## Architecture

```
 macOS (Apple silicon, M3+)
 └─ Lima vz VM  ← nested virtualization, has /dev/kvm   ("the host")
    ├─ MinIO (S3)         ── nydus blobs
    ├─ nydusd (vm1) ─┐
    ├─ nydusd (vm2) ─┼─ virtio-fs (vhost-user) ─┐   all share ONE
    ├─ nydusd (vm3) ─┘                          │   chunk cache dir
    │     ▲  lazy chunk fetch from S3 on miss   │   (work/cache)
    │     └─────────── shared work/cache ───────┘
    └─ Cloud Hypervisor microVMs (vm1/vm2/vm3)
          guest: mount -t virtiofs → overlay(tmpfs upper) → runc run
```

Each microVM: journal-less **read-only ext4** root → loads `virtiofs.ko`+`overlay.ko`
→ mounts the nydus RAFS via virtio-fs → overlays a tmpfs upper for writability
→ `runc` runs a container whose rootfs is the lazily-loaded nydus image.

## Prerequisites (on the Mac)

- **macOS ≥ 15** (Sequoia) on an **M3 or newer** chip — required for nested
  virtualization. (Verified working on macOS 26 / M3 Max.)
- [Lima](https://lima-vm.io) ≥ 1.x.
- Not OrbStack: as of 2.2.x it does not expose nested virt (`HYP mode not available`).

## Run it

> **Shortcut:** from the repo root there are `make` wrappers for all of this —
> `make ch-vm` (create VM), `make ch-setup` (provision), `make ch-pair` (two
> concurrent VMs), `make ch-demo` (sequential fan-out), `make ch-shell`,
> `make ch-down`. They just wrap the `limactl` commands below; override the VM
> name with `make ch-pair NV_VM=myvm`. The raw commands:

```bash
# 1. Create the nested-virt Linux "host" VM and confirm /dev/kvm exists
limactl start --name=nv-test ./lima-nv.yaml
limactl shell nv-test -- ls -l /dev/kvm          # must exist

# 2. Provision everything inside the VM (downloads CH/nydus/minio/runc, builds
#    the rootfs + RAFS image + ext4, starts MinIO). ~a few minutes.
limactl shell nv-test -- bash ~/<this-repo>/cloud-hypervisor-demo/setup.sh

# 3. Run the fan-out demo
limactl shell nv-test -- sudo \$HOME/nydus-ch-demo/run-demo.sh
```

Expected: `vm1` cold-fetches ~18M into the cache; `vm2` runs warm; MinIO is
killed; `vm3` still reads every blob and `runc exit: 0` — served entirely from
the shared host cache.

### Multiple VMs running at the same time, sharing the cache

`run-demo.sh` runs its VMs one after another. To see **multiple microVMs
running concurrently** — each running its own `runc` container, all backed by
the single host `work/cache` — use `run-pair.sh`:

```bash
limactl shell nv-test -- sudo \$HOME/nydus-ch-demo/run-pair.sh        # vmA + vmB
limactl shell nv-test -- sudo \$HOME/nydus-ch-demo/run-pair.sh foo bar # custom ids
```

It clears the cache, launches the VMs together, and prints a line like
`>>> 2 cloud-hypervisor VMs + 2 nydusd daemons running NOW` while they are all
live at once (each container holds for a few seconds so the overlap is
observable). When they finish, each container reports its own identity
(`INSIDE RUNC CONTAINER (vmA)` / `(vmB)`) and the same blob md5sums — and the
final `work/cache` holds **one** copy of the data, not one per VM, because
every nydusd points at the same shared cache dir.

> Each VM still gets its **own** nydusd (nydusd's virtio-fs is 1:1 with the VM).
> Sharing happens at the cache layer: every nydusd's `cache.work_dir` is the
> same directory, so a chunk fetched from S3 by one VM is reused by the others.

Single VM:

```bash
limactl shell nv-test -- sudo \$HOME/nydus-ch-demo/run-vm.sh vm1
# inspect: \$HOME/nydus-ch-demo/work/run/vm1/boot.log
```

## Files

| File | Purpose |
|------|---------|
| `lima-nv.yaml` | Lima `vz` VM with `nestedVirtualization: true` (gives `/dev/kvm`) |
| `setup.sh` | One-shot provisioner: binaries, rootfs, RAFS image, MinIO, ext4 root |
| `run-vm.sh` | Launch one microVM = fresh nydusd (virtio-fs) + Cloud Hypervisor |
| `run-demo.sh` | cold → warm → kill-S3 → warm fan-out, proving the shared cache |
| `run-pair.sh` | two microVMs running concurrently, each a container, one shared cache |
| `config/nydusd-virtiofs.json.tmpl` | nydusd S3 backend + shared blobcache |
| `guest/init` | microVM init: virtio-fs mount → overlay → `runc run` |

## Gotchas baked into these scripts

- **nydusd virtio-fs is 1:1 with the VM** and exits when CH disconnects, so a
  fresh nydusd is started before every boot (all pointed at the shared cache).
- CH arm64 needs `--memory shared=on` for vhost-user-fs; serial console is
  `ttyAMA0`; the kernel must be an **uncompressed** `Image` (Ubuntu's `vmlinuz`
  is gzip — `setup.sh` `zcat`s it).
- runc `pivot_root` fails on an initramfs root → the VM boots a real **ext4**.
- CH blocks sector-0 writes on raw disks → the root ext4 is **journal-less**
  (`mkfs.ext4 -O ^has_journal`) and mounted `ro`, with tmpfs scratch.
- The container rootfs is **root-owned with `/tmp` 1777** (runc's default
  capability set lacks `DAC_OVERRIDE`).
