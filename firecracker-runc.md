# Notes: moving nydus-runc-cloud-hypervisor-example toward Firecracker + runc

> **Update — Option B was built, but on Cloud Hypervisor, not Firecracker.**
> Deep research established that upstream Firecracker has **no virtio-fs** (and
> maintainers won't add it), so a *host-side* nydusd mount cannot be projected
> into a Firecracker guest — the "Option B" sketch below glossed over this.
> nydusd's virtio-fs mode only works with QEMU / Cloud Hypervisor. The working
> demo (one host-side nydusd per microVM, all sharing one chunk cache, proven by
> killing S3 mid-run) therefore uses **Cloud Hypervisor**. See
> [`cloud-hypervisor-demo/`](./cloud-hypervisor-demo/). On Firecracker the only
> options are a per-VM block-device export or running nydusd *inside* each guest
> (Option A) — neither keeps a single shared host-side cache.

Context: we have a working prototype (see [README.md](./README.md)) that runs
`nydusd` inside a Docker container, mounts a lazy filesystem at `/mnt/lazy`
via FUSE, and lazily fetches chunks from MinIO over the S3 API. This document
sketches what would change if we wanted to use the same image format and
backend to serve container rootfs inside a Firecracker microVM started by
`runc`.

## TL;DR

Mostly works. The image format, blob storage, bootstrap distribution, and
`nydusd` itself all carry over unchanged. What changes is how the lazy mount
gets handed to the container runtime, and where `nydusd` lives relative to
the VM.

## What carries over unchanged

The entire **image side** of the prototype:

- `nydusify` converting OCI → nydus chunks (no behavior change)
- MinIO / S3 as the blob backend (just point at real S3 in prod)
- The bootstrap manifest format and distribution path (registry or sidecar
  file)
- `nydusd` itself — same binary, same backend config

Call it ~70% of the system. None of it cares about runc or Firecracker.

## What changes for runc

The change is in **how nydusd's mount gets handed to the container**, not in
nydusd itself.

In the toy: nydusd holds a FUSE mount visible inside its own container; we
`docker exec` to look at it. That's a development convenience — no container
is actually using it as a rootfs.

For runc, runc just needs an OCI bundle with a populated `rootfs/` directory
before you run it. So the workflow becomes:

```
nydusd mounts /var/run/nydus/<image-id>/rootfs        # lazy mount, lower layer
overlayfs mounts upper=tmpfs, lower=that nydus mount   # makes it writable
write OCI bundle config.json pointing at the merged mount
runc run -b /var/run/runc/<container-id> <id>
```

So you replace docker's `docker run` plumbing with ~50 lines of
"mount → overlay → bundle → runc" wiring. This is exactly what
**containerd + nydus-snapshotter** automates; with bare runc you do it
yourself. Not hard, just not free.

You'd also probably move from **FUSE mode → EROFS + fscache mode** in nydusd:
same daemon, same blobs, but the kernel serves cache hits directly. Big
latency win for any container that re-reads files. OrbStack's guest kernel
(7.x) supports it; production Linux hosts on a recent kernel do too.

## What changes for Firecracker

Two real questions: where does nydusd live, and how does the VM see the
mount?

### Option A — nydusd inside the guest VM (simplest mental model)

- VM boots with a small rootfs containing `nydusd` and `runc`
- `nydusd` mounts the lazy filesystem inside the VM
- `runc` uses it as a container rootfs (still inside the VM)
- VM's network reaches S3 directly

Tradeoffs:

- Each VM does its own S3 fetching — no host-side dedup
- Chunk cache lives in the VM and dies with it
- Closest jump from where we are today

### Option B — nydusd on the host, expose via virtio-fs (more efficient, more moving parts)

- `nydusd` runs on the host, holds the lazy mount in a host directory
- Firecracker exposes that directory to the guest via **virtio-fs**
- Inside the guest, `runc` uses the virtio-fs mount as rootfs

Tradeoffs:

- Wins: chunk cache shared across all VMs on the host; pre-warmed cache
  speeds up new VMs
- Costs: virtio-fs setup, slightly slower hot reads than in-guest,
  more daemons to monitor

### What people actually do in production

For real production Firecracker + Nydus, there's already integration via
**firecracker-containerd** + **nydus-snapshotter**. If you adopt the
containerd ecosystem you get this mostly for free; if you stay on bare runc
inside Firecracker, you build the wiring yourself but it's the same handful
of mount/overlay steps as above, just executed inside the guest's init.

## Honest summary

- The lazy-fetch machinery the toy demonstrates is the hard part and it's
  done.
- **runc:** small wrapper around nydusd's mount + overlayfs + bundle
  generation. A weekend.
- **Firecracker:** mostly about deciding host-side vs guest-side nydusd;
  either is achievable. Guest-side is the smaller jump. Host-side with
  virtio-fs is the more efficient final form and is what serious deployments
  do.
- None of this invalidates the current prototype. Same converter, same
  blobs, same daemon — you're swapping the mount-consumer, not the
  foundation.

## Suggested incremental path

If we wanted to walk this from toy to real, the order I'd go:

1. **Switch nydusd to EROFS + fscache** (still in Docker, still toy). Proves
   the kernel-fast mount mode works against our blobs. Cheapest win.
2. **Replace Docker-as-mount-consumer with runc-as-mount-consumer** on the
   host. The "snapshotter without containerd" exercise. Forces us to wire up
   overlayfs and OCI bundle generation.
3. **Move that whole thing into a Firecracker guest.** Build a tiny VM rootfs
   containing `nydusd` + `runc` + the wiring from step 2.
4. **Experiment with host-side nydusd + virtio-fs** if and when shared host
   cache becomes worth the complexity. This is the production-shape jump.

Each step is independently testable and doesn't invalidate the previous one.
