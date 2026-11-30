{
  scope,
  image,
  variant,
  ...
}:
let
  # Differs from image only by an /etc file: a different system, so a
  # different store-path closure under the same volume.
  imageB = variant [ { environment.etc.lbi-persist-b.text = "b"; } ];
  # The store controls turned down: a limit a single probe is certain to
  # exceed, and nothing demanded of the volume, which is how a test gets one
  # still formatted the way the runtime makes them.
  imageLoose = variant [
    {
      linuxBuilder.store.entryLimit = 2;
      linuxBuilder.store.features = [ ];
    }
  ];
in
scope {
  helpers = [ ./persist.sh ];
  setupFile = ''
    REF_A="$(load_image ${image})"
    REF_B="$(load_image ${imageB})"
    REF_LOOSE="$(load_image ${imageLoose})"
    export REF_A REF_B REF_LOOSE LBI_PROBE_DRV=${./probe-drv.nix}
    [ "$REF_A" != "$REF_B" ]
  '';
  # Every test has a fresh volume and container of its own.
  setup = ''
    CONTAINER="lbi-persist-$BATS_TEST_NUMBER" VOLUME="lbi-persist-$BATS_TEST_NUMBER"
    teardown
    container volume create "$VOLUME" >/dev/null
  '';
  teardown = ''
    container rm -f "$CONTAINER" >/dev/null 2>&1 || true
    container volume rm "$VOLUME" >/dev/null 2>&1 || true
    if [ -e "$BATS_TEST_TMPDIR/imported" ]; then
      xargs nix-store --delete <"$BATS_TEST_TMPDIR/imported" >/dev/null 2>&1 || true
    fi
  '';
  tests = {
    "image A boots on a fresh volume and seeds the Nix DB onto it" = ''
      boot "$REF_A"
      run logs
      refute_output --partial 'STORE IS EPHEMERAL'
      assert_output --partial 'seeding the Nix DB'
      run x 'cat /nix/var/nix/linux-builder-seeded-system'
      assert_output "$(x 'readlink -f /run/booted-system')"
      x '[ -s /persist/upper/var/nix/db/db.sqlite ]'
    '';
    "/nix is an overlay with its upper on the volume, and /nix/store stays read-only" = ''
      boot "$REF_A"
      run x 'findmnt -n -o FSTYPE /nix'
      assert_output overlay
      run x 'findmnt -n -o OPTIONS /nix'
      assert_output --partial upperdir=/persist/upper
      run x 'findmnt -n -o OPTIONS --direction backward --first-only /nix/store | tr , "\n"'
      assert_line ro
    '';
    "outputs survive stop + restart" = ''
      boot "$REF_A"
      out="$(probe persist)"
      x "[ -e /persist/upper/store/''${out#/nix/store/} ]"
      hostKey="$(x 'ssh-keygen -lf /persist/ssh/ssh_host_ed25519_key.pub')"

      stop
      boot "$REF_A"

      assert_clean_previous_shutdown
      x "nix-store --check-validity $out && nix-store --verify-path $out"
      run x 'ssh-keygen -lf /persist/ssh/ssh_host_ed25519_key.pub'
      assert_output "$hostKey"
      run logs
      refute_output --partial 'seeding the Nix DB'
    '';
    "an output built just before an idle stop imports on the host without a hash mismatch" = ''
      boot "$REF_A"
      out="$(probe dirty)"
      stop
      boot "$REF_A"
      assert_clean_previous_shutdown

      run env PATH="/usr/bin:$PATH" NIX_SSHOPTS="''${SSHO[*]} -i $SSH_KEY" \
        nix copy --no-check-sigs --from "ssh-ng://$SSH_USER@$(current_ip)" "$out"
      echo "$out" >"$BATS_TEST_TMPDIR/imported"
      assert_success
      refute_output --partial 'hash mismatch'
      x "nix-store --verify-path $out"
    '';
    "the next boot flags a teardown that never reached the sync hook" = ''
      boot "$REF_A"
      container kill "$CONTAINER" >/dev/null
      boot "$REF_A"
      run logs
      assert_output --partial "$uncleanWarning"
    '';
    "image B under A's volume drops A's phantom entries and keeps the volume's outputs" = ''
      boot "$REF_A"
      sysA="$(x 'readlink -f /run/booted-system')"
      out="$(probe image-change)"
      stop
      boot "$REF_B"

      assert_clean_previous_shutdown
      sysB="$(x 'readlink -f /run/booted-system')"
      assert_not_equal "$sysA" "$sysB"
      run logs
      assert_output --partial 'reconciling the persisted Nix DB'
      run x 'cat /nix/var/nix/linux-builder-seeded-system'
      assert_output "$sysB"
      x "[ ! -e $sysA ]"
      run x "nix-store --check-validity $sysA"
      assert_failure
      x 'nix-store --verify'
      x "nix-store --check-validity $out"
    '';
    "GC keeps the baked closure, and the builder reboots cleanly after it" = ''
      boot "$REF_A"
      garbage="$(probe garbage)"
      x 'nix-collect-garbage -d' >/dev/null
      x "[ ! -e $garbage ]"
      x 'nix-store -qR /run/booted-system | while read -r p; do [ -e "$p" ] || { echo "missing $p"; exit 1; }; done'
      x 'nix-store --verify --check-contents'
      stop
      boot "$REF_A"
    '';
    "the volume the runtime formatted is remade with the features a store needs, once" = ''
      boot "$REF_A"
      run logs
      assert_output --partial 'reformatting the store volume'
      assert_output --partial 'reformatted /dev/'
      run x 'tune2fs -l "$(findmnt -n -o SOURCE /persist)"'
      assert_output --partial dir_nlink
      assert_output --partial large_dir

      # It is on the path to sshd, which the on-demand proxy gives 300s.
      seconds="$(logs | sed -n 's/.*reformatted .* in \([0-9]*\)s.*/\1/p' | tail -1)"
      [ -n "$seconds" ] || fail "no reformat timing in the logs"
      echo "# the reformat took ''${seconds}s" >&3
      [ "$seconds" -lt 60 ] || fail "the reformat took ''${seconds}s of the proxy's 300s deadline"
      stop

      boot "$REF_A"
      run logs
      refute_output --partial 'reformatting the store volume'
    '';
    "a volume without those features is remade, and the persisted host key survives it" = ''
      boot "$REF_LOOSE"
      run logs
      refute_output --partial 'reformatting the store volume'
      run x 'tune2fs -l "$(findmnt -n -o SOURCE /persist)"'
      refute_output --partial dir_nlink
      hostKey="$(x 'ssh-keygen -lf /persist/ssh/ssh_host_ed25519_key.pub')"
      out="$(probe reformat)"
      stop

      boot "$REF_A"
      run logs
      assert_output --partial 'reformatting the store volume'
      run x 'ssh-keygen -lf /persist/ssh/ssh_host_ed25519_key.pub'
      assert_output "$hostKey"
      x "[ ! -e $out ]"
      run x 'tune2fs -l "$(findmnt -n -o SOURCE /persist)"'
      assert_output --partial large_dir
    '';
    "an upper over the entry limit is retired at boot, and reclaimed behind the next build" = ''
      boot "$REF_LOOSE"
      out="$(probe bound)"
      stop

      boot "$REF_LOOSE"
      run logs
      assert_output --partial 'reset the store upper'
      assert_output --partial 'seeding the Nix DB'
      x "[ ! -e /persist/upper/store/''${out#/nix/store/} ]"

      # The reclaim is part of the boot, so by now it has been and gone.
      run x 'journalctl -u linux-builder-reclaim-discard --no-pager'
      assert_output --partial 'reclaiming /persist/discard/'
      x '[ ! -e /persist/discard ]'
      x 'nix-store --check-validity /run/booted-system'
    '';
    "a DB that lost the closure behind a surviving stamp is re-seeded, and GC keeps the system" = ''
      boot "$REF_A"
      system="$(x 'readlink -f /run/booted-system')"
      x 'rm -f /nix/var/nix/db/db.sqlite*'
      run x 'cat /nix/var/nix/linux-builder-seeded-system'
      assert_output "$system"
      stop

      boot "$REF_A"
      run logs
      assert_output --partial 'seeding the Nix DB'
      x 'nix-collect-garbage -d' >/dev/null
      x 'nix-store -qR /run/booted-system | while read -r p; do [ -e "$p" ] || { echo "missing $p"; exit 1; }; done'
      stop
      boot "$REF_A"
    '';
  };
}
