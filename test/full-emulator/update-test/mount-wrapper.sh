#!/bin/sh
case "$*" in *mntPoint*) /bin/busybox mount "$@"; r=$?; echo "TEST: mount $* -> $r" > /dev/console; exit $r ;; esac
case "$*" in
    *"-t ubifs"*|*ubi[0-9]:*|*remount,ro*)
        exit 0
        ;;
esac
for target in /proc /sys /dev /tmp; do
    case " $* " in
        *" $target "|*" $target/"*)
            if grep -q " $target " /proc/mounts 2>/dev/null; then
                exit 0
            fi
            ;;
    esac
done
exec /bin/busybox mount "$@"
