printf '%s %s\n' mount "$*" >>"$CALLS"
rm -f "$STATE/unmounted"
