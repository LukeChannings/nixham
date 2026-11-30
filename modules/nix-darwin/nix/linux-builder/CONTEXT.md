# linux-builder

A Linux Nix builder that macOS delegates Linux builds to over SSH, realised as a NixOS container image run under apple-container. Spans the image (`packages/linux-builder-image`), the ephemeral CLI (`packages/linux-builder`), and the resident nix-darwin module (`modules/nix-darwin/nix/linux-builder`).

## Language

**linux-builder**:
The builder itself: the container named `linux-builder` that serves `aarch64-linux` (and, via Rosetta, `x86_64-linux`) builds over SSH.
_Avoid_: darwin-builder, builder VM

**linux-builder-image**:
The OCI image of a NixOS system purpose-built to act as the linux-builder. Configured at boot via the /config contract, never by rebuild alone.

**/config contract**:
The image's runtime configuration surface: a read-only bind mount at `/config` (SSH `authorized_keys.d/<user>`, host key + optional cert, `trusted_user_ca_keys`, `nix.conf`) plus `NIX_CONFIG`/`NIX_CONFIG_*` environment variables, snapshotted once at boot into root-only RAM.

**volume features**:
The ext4 features the store volume must carry (`linuxBuilder.store.features`). The runtime formats its volumes with its own minimal writer, so a boot that finds any of them missing remakes the volume with `mkfs.ext4`, keeping only `/persist/ssh`. What the volume has is read back from the volume, so this happens once.
_Avoid_: tune2fs, which will not touch a filesystem the runtime never unmounted cleanly

**store bound**:
The cap on how many entries the overlay's upper store directory may hold (`linuxBuilder.store.entryLimit`). A boot over it retires the whole upper into a generation of `/persist/discard`, which `linux-builder-reclaim-discard` deletes behind later builds; the next overlay warms from the binary caches. Without it the upper outgrows what the runtime's ext4 volume can hold — 65000 directory links, and an inode count fixed at mkfs time.
_Avoid_: GC, which frees by disk space and so never fires on either limit

**shuttled nix.conf**:
The image's Nix settings, sent at boot as `NIX_CONFIG` instead of built into it. The image's own nix.conf is frozen to the base profile's, so changing Nix settings alone reuses the image; anything else rebuilds it.
_Avoid_: runtime nix.conf
