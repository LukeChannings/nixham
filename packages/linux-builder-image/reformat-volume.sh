# reformat-volume.sh <mountpoint> <staging> <feature,...> [keep...]: give the
# store volume an ext4 that can hold a Nix store. The runtime formats its
# volumes with its own minimal writer, so they come without the features a
# store directory needs; when any of <feature,...> is missing, each <keep>
# (a name directly under <mountpoint>) is copied to <staging>, the volume is
# unmounted, remade with mkfs.ext4 and mounted back, and the kept names
# restored. Everything else on it is destroyed, which is the point.
#
# The staged copy is in RAM, so a kill between the mkfs and the restore loses
# it; every other point leaves the volume as it was, or empty. Nothing is left
# half-converted, because the features are read back from the volume itself.
#
# Run as root, before anything has opened the volume.
set -euo pipefail

if [ "$#" -lt 3 ]; then
  echo >&2 "usage: $0 <mountpoint> <staging> <feature,...> [keep...]"
  exit 2
fi
mount_point=$1 staging=$2 features=$3
shift 3

log() { echo "linux-builder: $*" >&2; }

[ -n "$features" ] || exit 0
mountpoint -q "$mount_point" || exit 0

device=$(findmnt -n -o SOURCE "$mount_point")
present=$(tune2fs -l "$device" 2>/dev/null | grep -m1 '^Filesystem features:') || present=""
if [ -z "$present" ]; then
  log "WARN could not read the ext4 features of $device; leaving the store volume as it is"
  exit 0
fi

missing=""
for feature in $(printf %s "$features" | tr , ' '); do
  case " $present " in
  *" $feature "*) ;;
  *) missing="$missing $feature" ;;
  esac
done
[ -n "$missing" ] || exit 0

label=$(e2label "$device" 2>/dev/null) || label=""
log "reformatting the store volume $device, which is missing$missing"

rm -rf -- "$staging"
mkdir -p -- "$staging"
for keep in "$@"; do
  [ ! -e "$mount_point/$keep" ] || cp -a -- "$mount_point/$keep" "$staging/$keep"
done

# Past the umount the volume is unreadable until the mount below; leaving it
# that way would cost the next boot its store without it ever knowing.
trap 'mountpoint -q "$mount_point" \
  || mount "$device" "$mount_point" 2>/dev/null \
  || log "ERROR $device is no longer mounted at $mount_point; THE STORE IS EPHEMERAL"' EXIT

started=$SECONDS
umount "$mount_point"

options=(-q -F -O "$features")
[ -z "$label" ] || options+=(-L "$label")
mkfs.ext4 "${options[@]}" "$device"

mount "$device" "$mount_point"

for keep in "$@"; do
  [ ! -e "$staging/$keep" ] || cp -a -- "$staging/$keep" "$mount_point/$keep"
done
rm -rf -- "$staging"

log "reformatted $device with $features in $((SECONDS - started))s"
