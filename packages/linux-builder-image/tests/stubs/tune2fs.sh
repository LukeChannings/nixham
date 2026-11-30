printf '%s %s\n' tune2fs "$*" >>"$CALLS"
[ -r "$STATE/features" ] || exit 1
echo "Filesystem volume name:   <none>"
echo "Filesystem features:      $(cat "$STATE/features")"
