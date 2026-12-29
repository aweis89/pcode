# shellcheck shell=sh disable=SC2154
# Sourced by build.sh and ios.sh with $repo set to the checkout root.
cache_root="$HOME/Library/Caches/pcode"
slots_root="$cache_root/build-slots"
slot_count="${PCODE_BUILD_SLOTS:-2}"
case "$slot_count" in
    *[!0-9]* | 0*) echo "error: PCODE_BUILD_SLOTS must be a positive integer" >&2; exit 2 ;;
esac
# wait_turn <root> <count> <what>: sets $slot once this build owns one of them.
# Xcode's python3: the one on PATH may be a version manager's shim that fails here.
wait_turn() {
    waiting=""
    while :; do
        rc=0
        slot=$(/usr/bin/python3 "$repo/app/scripts/build_slot.py" "$1" "$2" $$ "$repo") || rc=$?
        [ "$rc" = 0 ] && break
        [ "$rc" = 75 ] || exit "$rc"
        if [ "$slot" != "$waiting" ]; then
            echo "waiting for $3 ($slot)..." >&2
            waiting=$slot
        fi
        sleep 2
    done
}
