# The persistent store volume: the builder's /nix outlives both container
# restarts and image upgrades by living in an overlay whose writable upper is
# on the apple/container volume mounted at /persist.
#
# All of it happens in stage 2's postBootCommands, after activation and
# before systemd is exec'd, so nothing that touches /nix (nix-daemon, GC
# roots via tmpfiles, sshd-keygen, …) can start before the overlay is up.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    concatStringsSep
    mkBefore
    mkForce
    mkOption
    types
    ;

  persist = "/persist";

  # Where ./bound-upper.sh parks the uppers it has retired, and where
  # reclaimDiscard deletes them from.
  discard = "${persist}/discard";

  # Names under ${persist} that survive a reformat. The host key is the
  # builder's identity to every client that has pinned it.
  keep = [ "ssh" ];

  # In RAM, and only for the seconds the reformat takes.
  staging = "/run/linux-builder-volume";

  # Written into the image root by ./default.nix. Unlike
  # docker-container.nix's register-nix-paths it is never consumed: the DB it
  # seeds may live on the volume, and a fresh volume under the same image needs
  # seeding again.
  registration = "/nix-path-registration";

  # Which system the Nix DB was last seeded (and reconciled) for. It sits next
  # to the DB, so it lives exactly as long as the DB does: on the volume when
  # persistent, in the container's rootfs when not. Only a hint all the same:
  # see the registration check below.
  seededStamp = "/nix/var/nix/linux-builder-seeded-system";

  # Written through /nix by the shutdown hook, so it lands in the overlay's
  # upper: by then systemd has unmounted /persist itself (the overlay holds
  # only a private clone of it), but the volume is still reachable via /nix.
  cleanMarker = "var/nix/linux-builder-clean-shutdown";

  nixBin = "${config.nix.package.out}/bin";

  storeMountOpts = concatStringsSep "," config.boot.nixStoreMountOpts;

  boundUpper = pkgs.writeShellScript "linux-builder-bound-upper" (builtins.readFile ./bound-upper.sh);

  reformatVolume = pkgs.writeShellScript "linux-builder-reformat-volume" (
    builtins.readFile ./reformat-volume.sh
  );

  # Deleting a retired upper costs one unlink per store path, far more than
  # the on-demand proxy's start deadline allows at boot, so it happens here
  # instead -- behind every build, and resumable across the idle stops that
  # interrupt it, because rm frees as it goes.
  reclaimDiscard = pkgs.writeShellScript "linux-builder-reclaim-discard" ''
    set -u
    export PATH=${lib.makeBinPath [ pkgs.coreutils ]}

    for dir in ${discard}/*; do
      [ -e "$dir" ] || continue
      echo "linux-builder: reclaiming $dir" >&2
      rm -rf -- "$dir" || echo "linux-builder: WARN could not fully reclaim $dir" >&2
    done
    rmdir ${discard} 2>/dev/null || true
  '';

  persistStore = pkgs.writeShellScript "linux-builder-persistent-store" ''
    set -u
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.util-linux
        pkgs.e2fsprogs
        pkgs.gnugrep
      ]
    }
    # Nothing here builds, and userborn has yet to create the nixbld group.
    # `store = local` because systemd is yet to start: `auto` resolves to the
    # daemon whenever /nix/var/nix is unwritable and a socket inode survives
    # on the volume, and the seeding below then fails against a daemon that
    # cannot exist yet, leaving the system unregistered on every boot.
    export NIX_CONFIG=$'build-users-group =\nstore = local'

    log() { echo "linux-builder: $*" >&2; }

    # /nix as an overlay: the image's /nix (bind-mounted aside) is the
    # read-only lower, the volume holds upper and work. Stage 2 already applied
    # the store mount options to the image's /nix/store; the overlay hides
    # that mount, so apply them again on top.
    persistent=""
    if mountpoint -q ${persist}; then
      # Before anything reads the volume: it may not be the same filesystem
      # afterwards.
      ${reformatVolume} ${persist} ${staging} \
        "${concatStringsSep "," config.linuxBuilder.store.features}" ${toString keep} \
        || log "WARN could not reformat the store volume"

      # Left by the shutdown hook below. A used volume without it was last
      # torn down without systemd's shutdown path reaching the hook.
      if [ -d ${persist}/upper ] && [ ! -e ${persist}/upper/${cleanMarker} ]; then
        log "WARN the store volume's previous shutdown was not clean (no /nix/${cleanMarker})"
      fi
      rm -f ${persist}/upper/${cleanMarker}

      # The reformat lifts the link cap, not the volume: its inode count is
      # fixed at mkfs time and its size is the runtime's, so the upper's store
      # directory still has to be bounded -- by entries, which is what it runs
      # out of, rather than by the free disk min-free watches.
      ${boundUpper} ${persist} ${toString config.linuxBuilder.store.entryLimit} \
        || log "WARN could not bound the store upper"

      mkdir -p ${persist}/upper ${persist}/work /nix/.ro
      if mount --bind /nix /nix/.ro \
        && mount -t overlay overlay \
          -o lowerdir=/nix/.ro,upperdir=${persist}/upper,workdir=${persist}/work /nix; then
        persistent=1
        chown -f 0:30000 /nix/store
        chmod -f 1775 /nix/store
        ${lib.optionalString (storeMountOpts != "") ''
          mount --bind /nix/store /nix/store \
            && mount -o remount,${storeMountOpts},bind /nix/store \
            || log "WARN could not apply the store mount options (${storeMountOpts}) to the overlay"
        ''}
      else
        umount /nix/.ro 2>/dev/null || true
        log "ERROR could not mount the ${persist} overlay over /nix; THE STORE IS EPHEMERAL"
      fi
    else
      log "WARN ${persist} is not a mountpoint (no store volume attached); THE STORE IS EPHEMERAL and is lost when the container is removed"
    fi

    # Seed the DB with the image closure. Without it the baked closure is
    # unknown to the (possibly volume-backed) DB, and a GC would delete the
    # builder's own system out of the merged view. Only needed when the DB
    # has not yet been seeded for this system, which keeps it off every
    # same-image restart's path to sshd.
    #
    # The stamp cannot decide that alone: it and the DB merely share a
    # lifetime, so a DB that lost the registration behind a surviving stamp
    # would skip seeding for good. Registration in the DB -- what GC
    # consults -- has the last word, and a desynchronised stamp self-heals.
    #
    # A volume torn down dirty can also keep db/schema while losing the
    # db.sqlite beside it. Nix reads the schema as "already initialised" and
    # opens the DB without SQLITE_OPEN_CREATE, so every call fails for good
    # with `cannot open SQLite database`. The pair is all or nothing: drop
    # the orphan and let the seeding rebuild both.
    if [ -e /nix/var/nix/db/schema ] && [ ! -e /nix/var/nix/db/db.sqlite ]; then
      log "WARN the Nix DB kept its schema but lost db.sqlite; rebuilding it"
      rm -f /nix/var/nix/db/schema
    fi

    system="$(readlink -f /run/booted-system)"
    registered() { ${nixBin}/nix-store --check-validity "$system" 2>/dev/null; }
    if [ "$(cat ${seededStamp} 2>/dev/null || true)" != "$system" ] || ! registered; then
      log "seeding the Nix DB for $system"
      if ${nixBin}/nix-store --load-db < ${registration}; then
        # nixos-rebuild-style "system" profile; older generations point at
        # previous images' systems, which are gone from this image's store.
        ${nixBin}/nix-env -p /nix/var/nix/profiles/system --set "$system" \
          && ${nixBin}/nix-env -p /nix/var/nix/profiles/system --delete-generations old >/dev/null \
          || log "WARN could not set the system profile"

        # The volume outlives the image it is layered on: an image change swaps
        # the lower for different store paths, leaving the previous image's
        # paths valid in the persisted DB but absent from the store. Nix trusts
        # validity without re-hashing, so these phantoms would later surface on
        # the host as `hash mismatch importing path`. --repair without
        # --check-contents only stats paths: drop the ones nothing references,
        # re-substitute the ones still referenced.
        if [ -n "$persistent" ]; then
          log "reconciling the persisted Nix DB against the new image"
          ${nixBin}/nix-store --verify --repair || log "WARN DB reconcile incomplete"
        fi

        mkdir -p "$(dirname ${seededStamp})"
        printf '%s\n' "$system" > ${seededStamp}
      else
        log "ERROR could not seed the Nix DB from ${registration}"
      fi
    fi

    registered || log "ERROR $system is unregistered in the Nix DB; THE NEXT GC DELETES THIS BUILDER"
  '';

  # systemd, detecting a container, neither syncs nor unmounts file systems on
  # its way out (src/shutdown/shutdown.c): whatever is still in the page cache
  # when it exits is the runtime's to flush, and a volume torn down dirty has
  # Nix serving damaged store paths as valid (the hand-rolled image's `hash
  # mismatch importing path`). apple/container 1.1.0's vminitd does unmount
  # the volume cleanly once the container exits, but that is not a contract;
  # this is. The system-shutdown hooks run in containers too, after every
  # other process is gone and just before systemd-shutdown exits, so this is
  # the last word on the volume. It leaves the clean-shutdown marker the next
  # boot checks for.
  syncVolume = pkgs.writeShellScript "linux-builder-sync-volume" ''
    echo "$1" > /nix/${cleanMarker}
    ${pkgs.coreutils}/bin/sync
  '';
in
{
  options.linuxBuilder.store.features = mkOption {
    type = types.listOf types.str;
    default = [
      "dir_nlink"
      "large_dir"
    ];
    example = [ ];
    description = ''
      ext4 features the store volume must carry, which a boot that finds any
      of them missing gives it with `mkfs.ext4 -O`, keeping only `ssh`. The
      empty list leaves the volume as the runtime made it.

      The runtime formats its volumes with its own minimal writer, so they
      arrive without even mke2fs's defaults: no `dir_nlink`, which is what
      turns a store directory past 65000 links into `EMLINK` rather than a
      saturated link count, and no `dir_index`, so every lookup in it is a
      linear scan. Anything mke2fs enables by default comes along with the
      features named here.
    '';
  };

  options.linuxBuilder.store.entryLimit = mkOption {
    type = types.ints.unsigned;
    default = 20000;
    description = ''
      How many entries the overlay upper's `store` directory may hold before a
      boot retires it, leaving the next one to warm from the binary caches.
      0 disables the bound. It is read as a count of directory entries rather
      than of links so that it still holds on a volume whose ext4 saturates
      nlink instead of refusing to grow.

      The default leaves room for a retired upper to still be there: measured
      store paths run about 8MiB each, so a volume holds both this upper and
      the one being reclaimed well inside the 512GiB the runtime gives it, and
      both well inside ext4's 65000 links.
    '';
  };

  config = {
    # So that an operator, and the tests, can read back what the volume got.
    environment.systemPackages = [ pkgs.e2fsprogs ];

    boot.postBootCommands = mkBefore ''
      ${persistStore}
    '';

    # Superseded by the seeding above, which has to run against the overlay.
    systemd.services.register-nix-paths.enable = mkForce false;

    systemd.services.linux-builder-reclaim-discard = {
      description = "Reclaim the store uppers the boot-time bound retired";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      unitConfig.ConditionPathExists = discard;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = reclaimDiscard;
        Nice = 19;
        IOSchedulingClass = "idle";
      };
    };

    systemd.shutdown.linux-builder-sync-volume = syncVolume;
  };
}
