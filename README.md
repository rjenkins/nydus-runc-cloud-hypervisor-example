# nydus-runc-cloud-hypervisor-example

A toy lazy-loading filesystem backed by object storage, built on
[Nydus](https://github.com/dragonflyoss/nydus). Demonstrates serving an OCI
container image (default: `python:3.12`, ~1 GB) as a FUSE mount that fetches
data chunks on demand from an S3-compatible blob store (MinIO).

> **See also: [`cloud-hypervisor-demo/`](./cloud-hypervisor-demo/)** — the
> multi-microVM version of this idea: one host-side `nydusd` per VM, all sharing
> a single host chunk cache, serving a container rootfs over virtio-fs into
> Cloud Hypervisor microVMs running `runc`. (Cloud Hypervisor rather than
> Firecracker — see [`firecracker-runc.md`](./firecracker-runc.md) for why.)

## Topology

```
┌─────────┐  ┌──────────┐  ┌──────────────┐  ┌────────────────────┐
│  minio  │  │ registry │  │   builder    │  │       client       │
│  :9000  │  │  :5000   │  │  nydusify    │  │  nydusd (FUSE)     │
│  blobs  │  │ bootstrap│  │  (oneshot)   │  │  mounts /mnt/lazy  │
└─────────┘  └──────────┘  └──────────────┘  └────────────────────┘
     ▲             ▲              │                     │
     │             │              │ pushes bootstrap    │ pulls bootstrap
     │             └──────────────┘ + blob refs         │ from shared vol
     │                                                  │
     └──────────────────────────────────────────────────┘
                       fetches chunks lazily
```

- **minio** — S3 API for content-addressed blobs (the chunked image data)
- **registry** — plain OCI registry; nydusify needs a target registry for the bootstrap manifest
- **builder** — one-shot: runs `nydusify convert` to turn an OCI image into a nydus image; pushes blobs to MinIO and bootstrap to the registry
- **client** — runs `nydusd` in FUSE mode, holding the lazy mount at `/mnt/lazy`

## Requirements

- Docker (OrbStack on macOS recommended — better FUSE/virtualization story)
- ~2 GB free disk (image + MinIO blob volume + local chunk cache)

## Quick start

```bash
make up       # minio + registry; creates the nydus-blobs bucket
make build    # nydusify converts python:3.12 -> nydus, uploads blobs to MinIO
make mount    # nydusd starts in client container, FUSE mount appears at /mnt/lazy
make demo     # reads a few files and prints cache size before/after
```

After `make mount` the lazy filesystem is live. Nothing has been read from S3
yet — the chunk cache is empty even though `ls /mnt/lazy` shows the full
~1 GB of files.

`make build` takes a minute or two the first time (chunking + uploading the
full image). Subsequent builds against the same image are fast.

## Inspecting the mount

```bash
make shell                                                          # bash inside the client
docker compose exec client ls /mnt/lazy
docker compose exec client cat /mnt/lazy/etc/os-release
docker compose exec client cat /mnt/lazy/usr/local/bin/python3.12 > /dev/null
```

To force a full cache populate:

```bash
docker compose exec client sh -c 'find /mnt/lazy -type f -exec cat {} \; > /dev/null'
```

## Seeing the laziness

Open three terminals. In two of them, run watchers; in the third, drive reads.

**Terminal 1 — watch the cache file grow** (logical vs on-disk allocation):

```bash
make watch-cache
```

You'll see two sizes for the blob cache file:

- `ls -lh` — logical/apparent size (the full uncompressed blob, ~hundreds of MB)
- `du -h` — actual on-disk allocation (starts small, grows as chunks are
  fetched). Cache file is sparse, so unfetched chunks take zero disk.

**Terminal 2 — stream S3 GETs from MinIO** (until Ctrl-C):

```bash
make trace
```

This shows every S3 request nydusd makes to MinIO in real time, including the
byte range. If nothing prints while you're reading, the chunks are already
cached locally — use `make trace-cold` instead, which wipes the cache,
remounts, and starts a fresh trace so every read goes to S3.

**Terminal 3 — drive reads:**

```bash
make shell
# inside the container, simulate "boot a python runtime":
cat /mnt/lazy/usr/local/bin/python3.12 > /dev/null
cat /mnt/lazy/usr/local/lib/python3.12/json/*.py > /dev/null
cat /mnt/lazy/usr/local/lib/python3.12/asyncio/*.py > /dev/null
# or hit a whole subtree:
find /mnt/lazy/usr/local/lib/python3.12/site-packages -type f -exec cat {} \; > /dev/null
```

Each read of an uncached chunk should appear in terminal 2 as a
`[REQUEST s3.GetObject]` with a `Range:` header, and terminal 1's `du`
number should tick up.

Watching the cache go from 0 to ~200 MB while you read your way through a
fully-functional Python install — without ever fetching the parts you didn't
touch — is the point of the demo.

## Service UIs

- **MinIO web console** — http://localhost:9001 (login: `minioadmin` / `minioadmin`)
- **Registry catalog** — http://localhost:5000/v2/_catalog

## Logs

```bash
make logs                      # tail all services
docker compose logs -f client  # nydusd logs only
docker compose logs -f minio   # MinIO server log (process info; not S3 traffic — use `make trace`)
```

## Tear down

```bash
make down    # stop everything, keep volumes (faster restart)
make nuke    # stop everything and wipe blobs, bootstrap, and chunk cache
```

## Layout

```
.
├── compose.yaml          # all services
├── Makefile              # demo targets
├── builder/Dockerfile    # nydusify + nydus-image
├── client/Dockerfile     # nydusd + FUSE
├── config/
│   ├── backend-s3.json   # nydusify s3 backend config
│   └── nydusd-fuse.json  # nydusd runtime config
└── scripts/
    ├── builder-entrypoint.sh
    └── client-entrypoint.sh
```

## Next steps (not implemented)

- **EROFS + fscache on-demand mode** instead of FUSE. Kernel-fast hot path,
  only misses round-trip to nydusd. OrbStack's kernel (7.x) supports it.
- **Overlayfs upper layer** to make the mount writable.
- **Prefetch tuning** — turn on `fs_prefetch` in `nydusd-fuse.json` and
  experiment with chunk merging size.
- **Real container snapshot ingestion** — pipeline a `docker commit` / rootfs
  flatten as the source instead of pulling from a registry.
