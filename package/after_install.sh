#!/bin/sh
# WCPTEST8: adds two lines to the end of the radio's own launch.sh and marks the version as 5614-WCP8.
# Nothing else changes. Also fixes up a radio that has WCPTEST7 installed (its line is replaced).
# Both lines are backgrounded (&), so launch.sh never waits for them, and both do nothing unless our files
# are there. The first one names the one-boot marker's old place (/pss2/wcp/bind-next-boot); since the "watch" build
# (16 Dec 2026) nothing writes that file, so it is false: run.sh (second line) consumes the marker in /opt/wcp/state
# and calls boot.sh itself. Both lines stay byte for byte as they were, so WCPREMOVE finds and removes them unchanged.
# Only if every file of the package arrived whole (checked first, below); otherwise no line of ours stays in
# launch.sh and the version mark is plain 5614.
# R is only used to test this script off the radio.
F=${R}/opt/launch.sh
O=${R}/opt/wcp/launch.sh.orig
BB=${R}/opt/wcp/busybox
L1='[ -f /pss2/wcp/bind-next-boot ] && [ -f /opt/wcp/boot.sh ] && /bin/sh /opt/wcp/boot.sh </dev/null >/dev/null 2>&1 &'
L2='[ -f /opt/wcp/run.sh ] && /bin/sh /opt/wcp/run.sh </dev/null >/dev/null 2>&1 &'
chmod 755 ${R}/opt/wcp/run.sh ${R}/opt/wcp/boot.sh ${R}/opt/wcp/busybox ${R}/opt/wcp/plugin/wcpbind
# Every file must be whole before launch.sh points at any of them: a full /opt can leave one short, and a short
# wcpdev.so bound at boot would stop CarPlay altogether (carplay_App needs that file). build.py lists every file of
# opt/wcp with its SHA-256 in MANIFEST.sha256 and writes the manifest's own SHA-256 and line count into this script.
# Checked with the package's own busybox (the radio's busybox is not known to have sha256sum). Any doubt (missing
# or damaged file, manifest or busybox): VERIFIED stays empty.
MAN=${R}/opt/wcp/MANIFEST.sha256
MAN_SHA=@MANIFEST_SHA256@
MAN_LINES=@MANIFEST_LINES@
sha() { s=$($BB sha256sum "$1" 2>/dev/null) && echo "${s%% *}"; }
VERIFIED=
if [ -f $MAN ] && [ "$(sha $MAN)" = "$MAN_SHA" ] && [ "$(grep -c '' $MAN)" = "$MAN_LINES" ]; then
    n=0; bad=
    while read -r h f; do
        n=$((n+1))
        case "$f" in ''|/*|*..*) bad=1; break ;; esac
        { [ -f "${R}/opt/wcp/$f" ] && [ "$(sha "${R}/opt/wcp/$f")" = "$h" ]; } || { bad=1; break; }
    done < $MAN
    [ -z "$bad" ] && [ "$n" = "$MAN_LINES" ] && VERIFIED=1
fi
# run.sh's state folder (one-boot marker, history): made now, while the updater has the root file system writable
[ -n "$VERIFIED" ] && mkdir -p ${R}/opt/wcp/state
if [ -f $F ]; then
    # The radio's own launch.sh: the current one without any line of ours (WCPTEST7 or WCPTEST8). If the copy
    # saved at an earlier install is the same text, take that copy, byte for byte (WCPTEST7 also added an
    # empty line, which grep cannot tell from the radio's own).
    grep -v '/opt/wcp/' $F > $F.base
    if [ -s $F.base ] && [ -f $O ] && ! grep -q '/opt/wcp/' $O && [ "$(cat $O)" = "$(cat $F.base)" ]; then
        cat $O > $F.base
    fi
    # an empty line first, unless it surely ends with a newline (an extra empty line is harmless)
    NL=1; [ "$({ $BB tail -c 1 $F.base || tail -c 1 $F.base; } 2>/dev/null; echo .)" = "$(printf '\n.')" ] && NL=
    if [ -n "$VERIFIED" ]; then
        head -n 1 $F.base | grep -q '^#!/bin/sh' &&
        ! grep -q '/opt/wcp/' $F.base &&
        cp -p $F.base $O.new && { sync; mv $O.new $O; } &&
        cp -p $F $F.new &&
        cat $F.base > $F.new &&
        { [ -z "$NL" ] || echo "" >> $F.new; } &&
        echo "$L1" >> $F.new &&
        echo "$L2" >> $F.new &&
        [ "$(grep -c '/opt/wcp/' $F.new)" = 2 ] &&
        [ "$(grep -v '/opt/wcp/' $F.new)" = "$(cat $O)" ] &&
        { sync; mv $F.new $F; }
    elif grep -q '/opt/wcp/' $F; then
        # Files not whole: an earlier install's lines (WCPTEST7 or 8) would start them, so they come out too.
        head -n 1 $F.base | grep -q '^#!/bin/sh' &&
        ! grep -q '/opt/wcp/' $F.base &&
        cp -p $F $F.new &&
        cat $F.base > $F.new &&
        ! grep -q '/opt/wcp/' $F.new &&
        { sync; mv $F.new $F; }
    fi
    rm -f $F.new $F.base $O.new
fi
# Marks the radio's software version (System information): 5614 (or WCPTEST7's 5614-WCPT) -> 5614-WCP8. Only the
# two CUSTM_ lines of /pss1/stdplus.ini change; pwr_agent reads them into 10-byte fields, so 9 chars at most.
# Files not whole (see above): the mark is plain 5614 instead, so System information shows the install did not take.
P=${R}/pss1/stdplus.ini
CR=$(printf '\r')
V=5614-WCP8; [ -n "$VERIFIED" ] || V=5614
if [ -f $P ] && grep -q '^CUSTM_PQ=5614' $P && ! grep -qE "^CUSTM_PQ=$V$CR?\$" $P; then
    cp -p $P $P.new &&
    while IFS= read -r l || [ -n "$l" ]; do
        e=; case "$l" in *"$CR") e=$CR; l=${l%"$CR"} ;; esac    # keep the file's line endings (\r\n or \n)
        case "$l" in
            CUSTM_PQ=5614|CUSTM_PQ=5614-WCPT|CUSTM_PQ=5614-WCP8) l=CUSTM_PQ=$V ;;
            CUSTM_MQB=5614|CUSTM_MQB=5614-WCPT|CUSTM_MQB=5614-WCP8) l=CUSTM_MQB=$V ;;
        esac
        printf '%s%s\n' "$l" "$e"
    done < $P > $P.new &&
    [ "$(grep -c '' $P)" = "$(grep -c '' $P.new)" ] &&
    [ "$(grep -v '^CUSTM_' $P)" = "$(grep -v '^CUSTM_' $P.new)" ] &&
    grep -qE "^CUSTM_PQ=$V$CR?\$" $P.new &&
    { sync; mv $P.new $P; }
    rm -f $P.new
fi
sync
