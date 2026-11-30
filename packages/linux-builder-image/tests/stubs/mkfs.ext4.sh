printf '%s %s\n' mkfs.ext4 "$*" >>"$CALLS"
# What a real mkfs does to the volume, which is the point of the kept paths.
find "$PERSIST" -mindepth 1 -delete
[ ! -e "$STATE/mkfs-fails" ] || exit 1
