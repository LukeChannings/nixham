# The script against stubbed util-linux and e2fsprogs: what it calls, in which
# order, and what is left on the volume after a mkfs that really does empty it.
{
  makeTest,
  coreutils,
  findutils,
  gnugrep,
}:
makeTest {
  name = "linux-builder-reformat-volume";
  inputs = [
    coreutils
    findutils
    gnugrep
  ];
  helpers = [
    ''
      reformat() {
        bash ${../reformat-volume.sh} "$persist" "$staging" "$@" 2>&1
      }

      called() {
        grep -q "^$1" "$CALLS"
      }

      call_order() {
        cut -d' ' -f1 <"$CALLS" | uniq | tr '\n' ' '
      }

      # What the volume's ext4 answers tune2fs with; no file, no answer.
      features_are() {
        printf '%s\n' "$*" >"$STATE/features"
      }
    ''
  ];
  setup = ''
    persist="$BATS_TEST_TMPDIR/persist"
    staging="$BATS_TEST_TMPDIR/staging"
    mkdir -p "$persist/ssh" "$persist/upper/store/p0"
    echo "a host key" >"$persist/ssh/ssh_host_ed25519_key"

    export CALLS="$BATS_TEST_TMPDIR/calls" STATE="$BATS_TEST_TMPDIR" PERSIST="$persist"
    : >"$CALLS"
    features_are has_journal ext_attr filetype extent 64bit
    echo linux-builder-store >"$STATE/label"

    stub ${./stubs}
  '';
  tests = {
    "a volume that already carries every feature is left alone" = ''
      features_are has_journal dir_nlink large_dir
      run reformat dir_nlink,large_dir ssh
      assert_success
      refute_output
      refute called umount
      refute called mkfs.ext4
      assert [ -d "$persist/upper/store/p0" ]
    '';
    "the last feature of the list counts too" = ''
      features_are has_journal extent dir_nlink
      run reformat dir_nlink,large_dir ssh
      assert_output --partial "which is missing large_dir"
      assert called mkfs.ext4
    '';
    "a missing feature reformats, keeping the keys and nothing else" = ''
      run reformat dir_nlink,large_dir ssh
      assert_success
      assert_output --partial "reformatting the store volume /dev/vdb, which is missing dir_nlink large_dir"
      assert_output --partial "reformatted /dev/vdb with dir_nlink,large_dir"
      assert_equal "$(cat "$persist/ssh/ssh_host_ed25519_key")" "a host key"
      assert [ ! -e "$persist/upper" ]
      assert [ ! -e "$staging" ]
    '';
    "the volume is unmounted before it is remade, and mounted before it is refilled" = ''
      reformat dir_nlink,large_dir ssh
      assert_equal "$(call_order)" "mountpoint findmnt tune2fs e2label umount mkfs.ext4 mount mountpoint "
    '';
    "mkfs is given the features and the volume's label" = ''
      reformat dir_nlink,large_dir ssh
      run grep '^mkfs.ext4' "$CALLS"
      assert_output "mkfs.ext4 -q -F -O dir_nlink,large_dir -L linux-builder-store /dev/vdb"
    '';
    "a volume with no label is remade without one" = ''
      : >"$STATE/label"
      reformat dir_nlink,large_dir ssh
      run grep '^mkfs.ext4' "$CALLS"
      refute_output --partial " -L "
    '';
    "an empty feature list never reformats" = ''
      run reformat "" ssh
      assert_success
      refute_output
      refute called mountpoint
    '';
    "a mountpoint with nothing mounted on it is left alone" = ''
      touch "$STATE/unmounted"
      run reformat dir_nlink,large_dir ssh
      assert_success
      refute_output
      refute called umount
    '';
    "a volume whose features cannot be read is left alone, loudly" = ''
      rm -f "$STATE/features"
      run reformat dir_nlink,large_dir ssh
      assert_success
      assert_output --partial "WARN could not read the ext4 features of /dev/vdb"
      refute called mkfs.ext4
      assert [ -d "$persist/upper/store/p0" ]
    '';
    "a volume that will not unmount is left whole" = ''
      touch "$STATE/umount-fails"
      run reformat dir_nlink,large_dir ssh
      assert_failure
      refute called mkfs.ext4
      assert_equal "$(cat "$persist/ssh/ssh_host_ed25519_key")" "a host key"
      assert [ -d "$persist/upper/store/p0" ]
    '';
    "a volume whose mkfs fails is mounted again anyway" = ''
      touch "$STATE/mkfs-fails"
      run reformat dir_nlink,large_dir ssh
      assert_failure
      assert_equal "$(call_order)" "mountpoint findmnt tune2fs e2label umount mkfs.ext4 mountpoint mount "
    '';
    "a missing argument is a usage error" = ''
      run bash ${../reformat-volume.sh} "$persist" "$staging"
      assert_failure 2
      assert_output --partial usage
    '';
  };
}
