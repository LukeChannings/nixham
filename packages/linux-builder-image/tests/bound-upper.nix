{
  makeTest,
  coreutils,
  findutils,
}:
makeTest {
  name = "linux-builder-bound-upper";
  inputs = [
    coreutils
    findutils
  ];
  helpers = [
    ''
      bound() {
        bash ${../bound-upper.sh} "$persist" "$1" 2>&1
      }

      # <n> store paths, plus the .links the store keeps beside them.
      fill() {
        local n=$1 i=0
        mkdir -p "$persist/upper/store/.links"
        while [ "$i" -lt "$((n - 1))" ]; do
          mkdir -p "$persist/upper/store/p$i"
          echo "$i" >"$persist/upper/store/p$i/out"
          i=$((i + 1))
        done
      }

      discarded() {
        echo "$persist"/discard/*/upper
      }
    ''
  ];
  setup = ''
    persist="$BATS_TEST_TMPDIR/persist"
    mkdir -p "$persist/upper/store" "$persist/work" "$persist/ssh"
  '';
  tests = {
    "a store under the limit keeps its upper, and the count is logged" = ''
      fill 9
      run bound 10
      assert_success
      assert_output --partial "the store upper holds 9 entries (limit 10)"
      refute_output --partial "reset the store upper"
      assert [ -d "$persist/upper/store" ]
      assert [ ! -e "$persist/discard" ]
    '';
    "a store at the limit retires the upper and the work into discard" = ''
      fill 10
      run bound 10
      assert_success
      assert_output --partial "the store upper holds 10 entries (limit 10)"
      assert_output --partial "reset the store upper at 10 entries"
      assert [ ! -e "$persist/upper" ]
      assert [ ! -e "$persist/work" ]
      assert [ -d "$(discarded)/store/p0" ]
      assert_equal "$(cat "$(discarded)/store/p0/out")" 0
      assert [ -d "$persist"/discard/*/work ]
    '';
    "the retired upper is the only thing the volume loses" = ''
      fill 10
      echo key >"$persist/ssh/ssh_host_ed25519_key"
      bound 10
      assert_equal "$(cat "$persist/ssh/ssh_host_ed25519_key")" key
    '';
    "dotted entries count towards the bound" = ''
      fill 10
      run bound 10
      assert_output --partial "holds 10 entries"
      assert [ -d "$(discarded)/store/.links" ]
    '';
    "a limit of 0 only reports" = ''
      fill 50
      run bound 0
      assert_success
      assert_output --partial "the store upper holds 50 entries (limit 0)"
      assert [ -d "$persist/upper/store" ]
    '';
    "a volume with no upper store yet is left alone and says nothing" = ''
      rm -rf "$persist/upper"
      run bound 10
      assert_success
      refute_output
      assert [ ! -e "$persist/discard" ]
    '';
    "a second reset warns that the first is still outstanding, and keeps both" = ''
      fill 10
      bound 10
      first="$(discarded)"
      mkdir -p "$persist/upper/store" "$persist/work"
      fill 10

      run bound 10
      assert_success
      assert_output --partial "is not yet reclaimed"
      assert [ -d "$first" ]
      assert_equal "$(find "$persist/discard" -mindepth 2 -maxdepth 2 -name upper | wc -l)" 2
    '';
    "a missing argument is a usage error" = ''
      run bash ${../bound-upper.sh} "$persist"
      assert_failure 2
      assert_output --partial usage
    '';
  };
}
