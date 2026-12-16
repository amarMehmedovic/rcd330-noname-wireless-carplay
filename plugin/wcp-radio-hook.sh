#!/bin/sh
# Translator radio hook (WCP_RADIO_HOOK, see docs/design/translator-design.md section 6) for the dual-mode device
# plug-in. NOT RUN ON THE REAL RADIO YET. See docs/design/dual-mode-plugin.md, "How the translator says wireless".
#
#   wcp-radio-hook.sh begin   write the wireless flag, run $WCP_HOOK_START (the VMF part, e.g. the
#                             200:1 / 201:8 / 129:14 / 129:20 sequence of phase3-airplay-server.md section 14),
#                             then wait up to $WCP_HOOK_WAIT seconds (default 30) for TCP 5000 to listen.
#   wcp-radio-hook.sh end     remove the flag, then run $WCP_HOOK_STOP (e.g. 201:8 [3 0], 200:1 remove).
#
# The flag says "a wireless iPhone is waiting; the next CarPlayStart is for it". The plug-in honours it
# only for FLAG_MAX_AGE (60) seconds after it was written, only while the process named by pid= lives,
# only while the Wi-Fi interface exists, and never while an Apple USB device or usb0 exists.
# wcpd starts this script directly, so $PPID is wcpd. WCP_FLAG_PID overrides it (emulator tests).
# Log: $WCP_HOOK_LOG (run.sh may point it at the SD card), default /tmp/wcp/hook.log, stops at 1 MiB.
F=/tmp/wcp/wireless-session
IF=${WCP_WIFI_IF:-wlan0}
LOG=${WCP_HOOK_LOG:-/tmp/wcp/hook.log}
# our package busybox (cat, grep, ls) if present: the radio's own applets are not all known
B=; [ -x /opt/wcp/busybox ] && B=/opt/wcp/busybox
log() {
    m="$*"; s=0; [ -f "$LOG" ] && set -- $($B ls -ln "$LOG" 2>/dev/null) && s=${5:-0}
    case "$s" in *[!0-9]*|'') s=0 ;; esac
    [ "$s" -lt 1048576 ] && { read u r < /proc/uptime; echo "$u hook[$$] $m" >> "$LOG"; } 2>/dev/null
}
case "$1" in
begin)
    mkdir -p /tmp/wcp || exit 1
    read up rest < /proc/uptime || exit 1
    # written to a temporary name and renamed, so the plug-in never reads half a file
    printf 'pid=%s\nif=%s\nup=%s\n' "${WCP_FLAG_PID:-$PPID}" "$IF" "$up" > "$F.new" && mv "$F.new" "$F" \
        || { log "begin: cannot write $F"; exit 1; }
    log "begin: flag written (pid=${WCP_FLAG_PID:-$PPID} if=$IF up=$up); usb0: $([ -e /sys/class/net/usb0 ] && echo yes || echo no)"
    [ -n "$WCP_HOOK_START" ] && { sh -c "$WCP_HOOK_START" || { log "begin: start command failed"; rm -f "$F"; exit 1; }; }
    i=0
    while [ $i -lt "${WCP_HOOK_WAIT:-30}" ]; do
        # TCP 5000 (0x1388) in state 0A (LISTEN), IPv4 or IPv6
        $B cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | $B grep -q ':1388 [0-9A-F:]* 0A ' && { log "begin: port 5000 listening after ${i}s"; exit 0; }
        sleep 1; i=$((i+1))
    done
    log "begin: port 5000 not listening after ${i}s; flag removed"
    rm -f "$F"
    exit 1 ;;
end)
    rm -f "$F"
    log "end: flag removed"
    [ -n "$WCP_HOOK_STOP" ] && sh -c "$WCP_HOOK_STOP"
    exit 0 ;;
*)
    echo "usage: $0 begin|end" >&2; exit 2 ;;
esac
