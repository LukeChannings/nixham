# The stubs stand in for util-linux and e2fsprogs; $STATE holds the volume's
# answers and $CALLS the sequence the script put them in.
printf '%s %s\n' mountpoint "$*" >>"$CALLS"
[ ! -e "$STATE/unmounted" ]
