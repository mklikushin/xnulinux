# Running `xnulinux` with `krunkit` + Venus GPU on Apple Silicon Macs

`tools/krunkit/` packages the reproducible, no-`sudo` Apple Silicon host setup for running concurrent GPU-accelerated
hosted macOS instances under `krunkit` (`libkrun` + Hypervisor.framework + `virtio-gpu` Venus + MoltenVK) without
replacing Homebrew's global `krunkit` or `libkrun` installation.

## Why stock Homebrew `libkrun 1.19.8` wedges or crashes under GPU churn (#24)

Homebrew's `libkrun 1.19.8` statically links `slp/virglrenderer` (`0.10.4e-krunkit`, built with `-Drender-server=false`
so all Venus contexts share one in-process `gpu worker` thread). Under repeated GPU process creation/teardown (such as
running Electron viewport/presentation specs in parallel VMs), stock `0.10.4e-krunkit` has three distinct defects:

1. **`vkr_context_wait_ring_seqno()` deadlocks `libkrun`'s single `gpu worker` thread** (`patches/0001-vkr-fix-wait-ring-seqno-deadlock.patch`):
   - `vkr_dispatch_vkWaitRingSeqnoMESA()` enters `vkr_context_wait_ring_seqno()` without waking an idle `vkr-ring`
     thread (`vkr_ring_notify()`), and `vkr_ring_thread()` neither checks for unreachable `wait_ring` seqnos nor signals
     `ctx->wait_ring.cond` on fatal exit (`vkr_context_on_ring_fatal()`).
   - Once `gpu worker` blocks forever in `_pthread_cond_wait`, the host stops processing the `virtio-gpu` control queue.
     The guest Linux `xnudrmd` process then hangs permanently in D-state inside `virtio_gpu_vram_mmap()` waiting for
     `VIRTIO_GPU_CMD_RESOURCE_MAP_BLOB`, causing `XnuDrm: host call failed (-110)` timeouts and wedging the VM.
2. **Unsynchronized fence/context lists abort `krunkit` with `SIGABRT`** (`patches/0002-venus-context-lock-fences-and-contexts.patch`):
   - `src/venus_context.c` enables `VKR_RENDERER_ASYNC_FENCE_CB` (background `vkr-queue-*` threads call
     `venus_state_cb_retire_fence()`), but leaves `timeline_mutex` and `free_fences_mutex` commented out and `contexts`
     unlocked. Under concurrent process exit/churn, `ctx->free_fences` corrupts and `venus_context_destroy()` aborts
     `krunkit` inside `libmalloc` (`POINTER_BEING_FREED_WAS_NOT_ALLOCATED`).
3. **Failed MoltenVK pipeline creation kills the Venus ring** (`gpu/venus/virglrenderer-patches/0001-vkr-tombstone-failed-pipelines.patch`):
   - Registers `VK_NULL_HANDLE` tombstones so `vkDestroyPipeline` / `vkCmdBindPipeline` on a failed pipeline do not
     trigger a fatal command-stream error.

## Prerequisites (no `sudo`)

- Apple Silicon Mac with Xcode Command Line Tools (`xcode-select --install`)
- Homebrew `krunkit` (`brew install krunkit`, which also installs `libkrunfw`, `libepoxy`, `molten-vk`)
- `gvproxy` (`containers/gvisor-tap-vsock`, e.g. `v0.9.1` Darwin binary)

## 1. Build patched `libkrun` + local `krunkit` into a user prefix

```bash
tools/krunkit/build-libkrun.sh --prefix "$HOME/.local/krunkit-patched"
```

This script:
- Uses private build tools (`meson`/`ninja` venv, local `pkgconf`, local `rustup`/`cargo` if missing) inside `$W`.
- Builds `slp/virglrenderer` (`0.10.4e-krunkit`) with:
  - `gpu/venus/virglrenderer-patches/0001-vkr-tombstone-failed-pipelines.patch`
  - `tools/krunkit/patches/0001-vkr-fix-wait-ring-seqno-deadlock.patch`
  - `tools/krunkit/patches/0002-venus-context-lock-fences-and-contexts.patch`
- Builds `containers/libkrun` (`v1.19.8`, `blk,net,gpu`, without `krun-init-blob`) statically linked against the patched
  `libvirglrenderer.a` and installs it to `$PREFIX/lib/libkrun.1.19.8.dylib` (with `libkrunfw` rpath embedded).
- Copies Homebrew's `krunkit` binary to `$PREFIX/bin/krunkit`, rewrites its `libkrun.1.dylib` reference with
  `install_name_tool`, ad-hoc signs it with `com.apple.security.hypervisor`, and symlinks `KRUN_EFI.silent.fd` under
  `$PREFIX/share/krunkit/`. Homebrew's `/opt/homebrew` installation is never modified.

## 2. Prepare a cloneable Ubuntu 24.04 arm64 golden image

Ubuntu cloud images pin the first VM's MAC address in `/etc/netplan/50-cloud-init.yaml`, so APFS clones (`cp -c`)
booted with unique MACs never obtain a `gvproxy` DHCP lease unless cloud-init network regeneration is disabled and
replaced with a wildcard `match: { name: "e*" }` netplan rule.

```bash
tools/krunkit/prepare-golden-ubuntu.sh \
  --out "$HOME/krunkit-images" \
  --ssh-pubkey "$HOME/.ssh/id_ed25519.pub" \
  --size-gib 96
```

This produces `base-ubuntu.raw` (96 GiB sparse raw, ~1.9 GiB on disk; no `qemu-img` required) and a flat ISO9660
`seed.iso` (`CIDATA`) configured with wildcard DHCP.

Inside the golden Ubuntu VM:
1. Install the Ubuntu 24.04 HWE kernel (`sudo apt-get install -y linux-generic-hwe-24.04`) and reboot onto it (7.0+
   or 6.14+, with newer `virtio_gpu` handling).
2. Configure the FKI carve-out for 14 GiB VMs (`--cpus 4 --memory 14336`):
   ```bash
   LINUX_MEM=5G CARVE_BASE=0x180000000 CARVE_MB=8156 bash scripts/vm-install-fki-service.sh
   ```
   and `/etc/xnulinux.conf`:
   ```ini
   CPUS=3
   RAM_MB=7900
   GPU=auto
   DISK=/var/tmp/mac.img
   MAC_CONF=/var/tmp/mac.conf
   XNU_ARGS="vm16k=1"
   ```
3. Power off cleanly (`sudo systemctl poweroff`) to freeze `golden.raw`.

## 3. Launch concurrent VMs via APFS zero-copy clones

Clone `golden.raw` instantaneously with `cp -c` and give each VM its own `--state`, `--ssh-port`, and `--mac`:

```bash
for i in 1 2 3; do
  cp -c "$HOME/krunkit-images/golden.raw" "$HOME/krunkit-images/vm${i}.raw"
  tools/krunkit/run-vm.sh start \
    --state "$HOME/krunkit-state/vm${i}" \
    --disk "$HOME/krunkit-images/vm${i}.raw" \
    --krunkit "$HOME/.local/krunkit-patched/bin/krunkit" \
    --gvproxy "$HOME/.local/bin/gvproxy" \
    --cpus 4 --memory 14336 \
    --ssh-port "$((2250 + i))" \
    --mac "52:54:00:24:02:0${i}"
done
```

Stop a VM cleanly:

```bash
tools/krunkit/run-vm.sh stop --state "$HOME/krunkit-state/vm1"
```

## Notes for CI runners

- **Resource budget:** Each VM configured with `--cpus 4 --memory 14336` uses ~5.5–6.9 GB of physical host `footprint`
  under active Electron GPU specs (3 concurrent VMs = 12 vCPUs, ~18–20 GB physical host memory).
- **Hosted macOS DHCP IP:** `scripts/vm-net-up.sh` runs `dnsmasq` over `192.168.77.2..50` on `xnu0`; read the guest IP
  from `/var/lib/misc/dnsmasq.leases` rather than hardcoding `192.168.77.2`.
- **Background `iconservicesagent` churn:** On macOS 27.2, `iconservicesagent` has both a LaunchAgent and LaunchDaemon
  plist (`/System/Library/LaunchAgents/com.apple.iconservices.iconservicesagent.plist` and
  `/System/Library/LaunchDaemons/com.apple.iconservices.iconservicesagent.plist`) and crashes periodically in hosted
  sessions. With the `virglrenderer` patches above, those crashes no longer wedge `gpu worker` or crash `krunkit`.

## Verified soak results

On an Apple M3 Ultra (28 cores, 96 GB RAM) running 3 concurrent Ubuntu 24.04 HWE (`7.0.0-44-generic`) VMs
(`--cpus 4 --memory 14336` each) with hosted macOS 27.2 (`26B123`, `GPU=auto`, `vm16k=1`) and
`tools/krunkit/build-libkrun.sh`:

- **31-minute concurrent Electron GPU spec soak:** 175 consecutive runs of
  `api-browser-viewport-presentation.spec.ts` + `api-browser-viewport-frame-presentation.spec.ts` across 3 VMs
  (57 + 57 + 61 runs; 3,643 individual tests passed, **0 failed**, **0 wedges**, **0 `krunkit` crashes**, 0 bytes in
  `krunkit.log`).
- **Post-soak Metal performance:** `649–749 GFLOP/s` compute and `643–718 fps` 1280×800 render (`Virtio-GPU Venus`).
- **Host physical `footprint`:** `5.66–6.11 GB` idle post-soak (`6.0–7.0 GB` active), flat across the entire 31-minute
  run with no memory growth.
