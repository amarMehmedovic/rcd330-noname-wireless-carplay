#!/bin/sh
# WCPPHONES: the "Phones" button on the App-Connect screen (folder /opt/wcpui; docs/WCPPHONES-STEPS.md).
# Changes two things in the radio's own launch.sh, each line carrying the tag /opt/wcpui/ :
#   1. the line that starts pwr_agent (which starts the radio's programs) becomes ONE line that starts it with our
#      small library in front, but only if every check on that line holds; otherwise it starts pwr_agent exactly
#      as before. pwr_agent stays in the background either way; the line uses shell built-ins only.
#   2. one background line at the end: check.sh (counts starts that went wrong).
# The line only uses what the wireless package's scripts and the radio's own scripts use (read from a file,
# ${x%%.*}, [ ], if/then/else on one line); a preload that is already set is kept behind ours. The 30 s limit
# keeps it from acting when launch.sh runs again at shutdown. It also stands down (plain stock start, no marker)
# when /pss2/wcp/bind-next-boot holds this boot's id: the wireless card test wrote that just before its own
# restart, and the restart's shutdown runs launch.sh once more, a few seconds after power-on.
# launch.sh is replaced only if the result checks out: undoing the two changes must give back the file as it
# was, and the radio's own shell must accept the new file (sh -n: read it, run nothing). On any doubt it is left
# untouched and the add-on stays off. The version mark is not touched (the wireless
# package owns it). R is only used to test this script off the radio.
F=${R}/opt/launch.sh
D=${R}/opt/wcpui
S=${R}/pss2/wcpui
SHN=${WCPUI_SH:-/bin/sh}      # the shell launch.sh runs under (WCPUI_SH: tests only)
STOCK='./pwr_agent -o -v &'
GATE='if [ -f /opt/wcpui/libwcpui.so ] && [ -f /opt/wcpui/libwcpui-hmi.so ] && [ -f /pss2/wcpui/enabled ] && [ ! -e /pss2/wcpui/disabled ] && [ ! -e /pss2/wcpui/attempt ] && read wcpui_up wcpui_x < /proc/uptime && [ "${wcpui_up%%.*}" -lt 30 ] && read wcpui_id < /proc/sys/kernel/random/boot_id && { wcpui_k=; [ ! -f /pss2/wcp/bind-next-boot ] || read wcpui_k wcpui_x 2>/dev/null < /pss2/wcp/bind-next-boot; [ "$wcpui_k" != "$wcpui_id" ]; } && echo "start $wcpui_id" > /pss2/wcpui/attempt; then LD_PRELOAD="/opt/wcpui/libwcpui.so $LD_PRELOAD" ./pwr_agent -o -v & else ./pwr_agent -o -v & fi'
CHECK='[ -f /opt/wcpui/check.sh ] && /bin/sh /opt/wcpui/check.sh </dev/null >/dev/null 2>&1 &'

# true if the file ends with a line end (shell built-ins only)
endnl() { _l=x; while IFS= read -r _l; do :; done < "$1"; [ -z "$_l" ]; }
# true if both files hold the same bytes (text files without NUL bytes): same line count, same text, same ending
same() { [ "$(grep -c '' "$1")" = "$(grep -c '' "$2")" ] && [ "$(cat "$1")" = "$(cat "$2")" ] && endnl "$1" && endnl "$2"; }
# $1 without our two lines: the pwr_agent line as the radio has it, the check.sh line gone
without() {
    while IFS= read -r l || [ -n "$l" ]; do
        case "$l" in
            *'/opt/wcpui/'*'pwr_agent'*) printf '%s\n' "$STOCK" ;;
            *'/opt/wcpui/'*) ;;
            *) printf '%s\n' "$l" ;;
        esac
    done < "$1"
}
# $1 (a launch.sh without our lines) with them
with() {
    while IFS= read -r l || [ -n "$l" ]; do
        if [ "$l" = "$STOCK" ]; then printf '%s\n' "$GATE"; else printf '%s\n' "$l"; fi
    done < "$1"
    printf '%s\n' "$CHECK"
}

chmod 755 $D/libwcpui.so $D/libwcpui-hmi.so $D/check.sh
done_ok=
if [ -f $F ] && [ -f $D/libwcpui.so ] && [ -f $D/libwcpui-hmi.so ] && [ -f $D/check.sh ]; then
    rm -f $F.wcpui-base $F.wcpui-new $F.wcpui-back
    # the launch.sh of before: the current one, minus our lines if an earlier install left them
    if grep -q '/opt/wcpui/' $F; then without $F > $F.wcpui-base; else cat $F > $F.wcpui-base; fi
    # The radio's own launch.sh, byte for byte, for the removers: the wireless package's saved copy if it is a clean
    # one, else the launch.sh of before if no wireless line is in it. (Needed in one odd order only: WCPTEST7, then
    # this package, then WCPTEST8, which then saves its copy with WCPTEST7's empty line in it.)
    RO=${R}/opt/wcp/launch.sh.orig
    if [ -f $RO ] && ! grep -q '/opt/wcp' $RO; then cat $RO > $D/launch.sh.radio
    elif ! grep -q '/opt/wcp' $F.wcpui-base; then cat $F.wcpui-base > $D/launch.sh.radio; fi
    head -n 1 $F.wcpui-base | grep -q '^#!/bin/sh' &&
    endnl $F.wcpui-base &&
    ! grep -q '/opt/wcpui/' $F.wcpui-base &&
    [ "$(grep -c '^\./pwr_agent -o -v &$' $F.wcpui-base)" = 1 ] &&
    [ "$(grep -c 'pwr_agent' $F.wcpui-base)" = 1 ] &&
    cp -p $F $F.wcpui-new &&
    with $F.wcpui-base > $F.wcpui-new &&
    [ "$(grep -c '/opt/wcpui/' $F.wcpui-new)" = 2 ] &&
    [ "$(grep -c '' $F.wcpui-new)" = "$(($(grep -c '' $F.wcpui-base) + 1))" ] &&
    without $F.wcpui-new > $F.wcpui-back &&
    same $F.wcpui-back $F.wcpui-base &&
    $SHN -n $F.wcpui-base &&
    $SHN -n $F.wcpui-new &&
    cat $F.wcpui-base > $D/launch.sh.before &&
    same $D/launch.sh.before $F.wcpui-base &&
    { sync; mv $F.wcpui-new $F; } &&
    done_ok=1
    rm -f $F.wcpui-base $F.wcpui-new $F.wcpui-back
fi
# Switched on only if launch.sh carries our lines; a fresh install also clears what an earlier one left
# (a "disabled" note, counters), so installing again is the way to switch the add-on back on.
if [ -n "$done_ok" ]; then
    mkdir -p $S &&
    rm -f $S/disabled $S/attempt $S/why $S/start-fails $S/draw-fails &&
    : > $S/enabled
fi
sync
