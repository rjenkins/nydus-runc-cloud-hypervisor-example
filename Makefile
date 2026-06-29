SOURCE_IMAGE ?= python:3.12
TARGET_IMAGE ?= registry:5000/python:nydus

COMPOSE := docker compose

.PHONY: up build mount shell demo watch-cache trace trace-cold logs ps down nuke

## bring up minio + registry + create bucket
up:
	$(COMPOSE) up -d minio registry mc-init
	$(COMPOSE) wait mc-init || true
	@echo
	@echo "minio:    http://localhost:9001  (minioadmin / minioadmin)"
	@echo "registry: http://localhost:5000/v2/_catalog"

## run nydusify to convert SOURCE_IMAGE and upload blobs to minio
build:
	SOURCE_IMAGE=$(SOURCE_IMAGE) TARGET_IMAGE=$(TARGET_IMAGE) \
	  $(COMPOSE) --profile build run --rm --build builder

## start nydusd client with FUSE mount; detached
mount:
	$(COMPOSE) --profile mount up -d --build client
	@sleep 2
	@echo
	@echo "Tail nydusd logs:    docker compose logs -f client"
	@echo "Open a shell:        docker compose exec client bash"
	@echo "List mount root:     docker compose exec client ls -la /mnt/lazy"

## interactive shell in client container with mount visible
shell:
	$(COMPOSE) exec client bash

## quick demo: read a few python files, show cache growth
demo:
	@echo "=== mount root ==="
	$(COMPOSE) exec client ls /mnt/lazy
	@echo
	@echo "=== /etc/os-release ==="
	$(COMPOSE) exec client cat /mnt/lazy/etc/os-release
	@echo
	@echo "=== cache before reading python ==="
	$(COMPOSE) exec client sh -c 'du -h /var/lib/nydus/cache/*.blob.data 2>/dev/null'
	@echo
	@echo "=== fetching python3.12 binary + a few stdlib modules ==="
	$(COMPOSE) exec client sh -c '\
	  cat /mnt/lazy/usr/local/bin/python3.12 > /dev/null; \
	  cat /mnt/lazy/usr/local/lib/python3.12/json/*.py > /dev/null; \
	  cat /mnt/lazy/usr/local/lib/python3.12/asyncio/*.py > /dev/null'
	@echo
	@echo "=== cache after ==="
	$(COMPOSE) exec client sh -c 'ls -lh /var/lib/nydus/cache/*.blob.data 2>/dev/null; du -h /var/lib/nydus/cache/*.blob.data 2>/dev/null'

## poll cache file allocation every 0.5s (macOS-friendly substitute for watch)
watch-cache:
	@echo "Ctrl-C to stop."
	@while :; do \
	  clear; echo "[$$(date +%T)] cache allocation (apparent / on-disk)"; echo; \
	  $(COMPOSE) exec -T client sh -c 'ls -lh /var/lib/nydus/cache/*.blob.data 2>/dev/null; echo; du -h /var/lib/nydus/cache/*.blob.data 2>/dev/null'; \
	  sleep 0.5; \
	done

## stream MinIO S3 traffic live until Ctrl-C; trigger reads from another pane
trace:
	@echo "Tailing MinIO S3 traffic. Trigger reads from another terminal:"
	@echo "  make shell  # then cat /mnt/lazy/<some-file>"
	@echo "Ctrl-C to stop."
	@$(COMPOSE) exec -T minio sh -c 'mc alias set local http://localhost:9000 minioadmin minioadmin >/dev/null'
	@$(COMPOSE) exec minio mc admin trace --verbose local

## wipe the local nydus chunk cache, remount, then start a live trace
trace-cold:
	@echo "=== dropping local nydus cache and restarting client ==="
	$(COMPOSE) --profile mount stop client
	$(COMPOSE) --profile mount rm -fv client
	docker volume rm nydus-runc-cloud-hypervisor-example_nydus-cache >/dev/null 2>&1 || true
	$(COMPOSE) --profile mount up -d client
	@echo "=== waiting for nydusd to be ready ==="
	@for i in $$(seq 1 20); do \
	  if $(COMPOSE) exec -T client ls /mnt/lazy >/dev/null 2>&1; then break; fi; sleep 0.5; \
	done
	@$(MAKE) trace

## tail logs from all services
logs:
	$(COMPOSE) logs -f --tail=50

ps:
	$(COMPOSE) ps

## stop everything (incl. profile-gated services) but keep volumes
down:
	$(COMPOSE) --profile build --profile mount down --remove-orphans

## stop and wipe volumes (full reset)
nuke:
	$(COMPOSE) --profile build --profile mount down -v --remove-orphans

# ─────────────────────────────────────────────────────────────────────────
# Cloud Hypervisor multi-VM demo (cloud-hypervisor-demo/)
#
# This demo does NOT run on Docker — it needs /dev/kvm, so everything runs
# inside a Lima nested-virt VM (macOS >= 15 on M3+). These targets are thin
# wrappers around `limactl`. The repo is mounted into the VM at the same path,
# so $(CH_DIR) resolves inside the guest too. Override the VM name with
# `make ch-pair NV_VM=myvm`.
# ─────────────────────────────────────────────────────────────────────────
NV_VM  ?= nv-test
ID     ?= vm1
CH_DIR := $(CURDIR)/cloud-hypervisor-demo
LIMA   := limactl shell $(NV_VM) --

.PHONY: ch-vm ch-setup ch-pair ch-demo ch-vm1 ch-shell ch-down

## create the Lima nested-virt VM and confirm /dev/kvm exists
ch-vm:
	limactl start --name=$(NV_VM) $(CH_DIR)/lima-nv.yaml
	$(LIMA) ls -l /dev/kvm

## provision the demo inside the VM (binaries, rootfs, RAFS, MinIO); re-runnable
ch-setup:
	$(LIMA) bash $(CH_DIR)/setup.sh

## TWO microVMs at once, each a container, sharing one host cache
ch-pair:
	$(LIMA) bash -lc 'sudo $$HOME/nydus-ch-demo/run-pair.sh'

## sequential fan-out: cold -> warm -> kill S3 -> warm (proves shared cache)
ch-demo:
	$(LIMA) bash -lc 'sudo $$HOME/nydus-ch-demo/run-demo.sh'

## single microVM (override id: make ch-vm1 ID=vm2)
ch-vm1:
	$(LIMA) bash -lc 'sudo $$HOME/nydus-ch-demo/run-vm.sh $(ID)'

## open a shell inside the Lima VM
ch-shell:
	limactl shell $(NV_VM)

## stop the Lima VM (keeps it; `limactl delete $(NV_VM)` to remove)
ch-down:
	limactl stop $(NV_VM)
