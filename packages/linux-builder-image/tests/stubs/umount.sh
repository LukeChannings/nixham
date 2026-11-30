printf '%s %s\n' umount "$*" >>"$CALLS"
[ ! -e "$STATE/umount-fails" ] || exit 1
touch "$STATE/unmounted"
