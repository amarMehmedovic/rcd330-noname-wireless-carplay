#!/bin/sh
# WCPFULL (the radio's whole 5614 update plus the wireless files): script/after_app_update.sh of the package.
# 1. The radio's own after_app_update.sh from the update file runs first, unchanged (build_full.py keeps it, byte for
#    byte, as after_app_update.stock.sh next to this file), as its own process, the way the updater would run it.
# 2. Only if it ended with status 0: WCPTEST8's install steps, word for word (every opt/wcp file checked against the
#    manifest, then the two launch.sh lines; build_full.py puts them in below), then the version mark.
# The updater has already put the update file's own /opt/launch.sh in place (so our lines are added to that one) and,
# because the item list holds "opt", deleted /pss1/stdplus.ini. At the next start the radio's rcS copies
# /opt/stdplus.ini to /pss1, so the version mark goes into /opt/stdplus.ini. The updater writes the coding back into
# /opt/stdplus.ini after this script.
# The updater does not look at this script's exit status; it gets the radio's script's.
# R is only used to test this script off the radio.
case "$0" in */*) D=${0%/*} ;; *) D=. ;; esac
/bin/sh "$D/after_app_update.stock.sh"
ST=$?
echo "WCPFULL: the radio's after_app_update.sh ended with status $ST"
if [ "$ST" != 0 ]; then
    echo "WCPFULL: wireless steps skipped (launch.sh and the version mark left as the update file has them)"
    sync
    exit $ST
fi
@WCPTEST8_INSTALL_STEPS@
# Version mark (System information): CUSTM_PQ/MQB 5614 -> 5614-WCPF (plain 5614 if the files are not whole, see
# VERIFIED above; pwr_agent reads them into 10-byte fields, so 9 characters at most), and AP_VER back from the
# package's 7.4.0.4 (a different version, so the updater's menu accepts the package) to the radio's 7.4.0.3. Only
# those three lines change; the file's line endings are kept. /pss1/stdplus.ini is only there if the updater could
# not delete it; then it is the one the radio keeps, and it gets the same mark.
CR=$(printf '\r')
V=5614-WCPF; [ -n "$VERIFIED" ] || V=5614
for P in ${R}/opt/stdplus.ini ${R}/pss1/stdplus.ini; do
    [ -f $P ] && grep -q '^CUSTM_PQ=5614' $P || continue
    grep -qE "^CUSTM_PQ=$V$CR?\$" $P && ! grep -q '^AP_VER=7\.4\.0\.4' $P && continue
    rm -f $P.new
    cp -p $P $P.new &&
    while IFS= read -r l || [ -n "$l" ]; do
        e=; case "$l" in *"$CR") e=$CR; l=${l%"$CR"} ;; esac    # keep the file's line endings (\r\n or \n)
        case "$l" in
            CUSTM_PQ=5614|CUSTM_PQ=5614-WCPT|CUSTM_PQ=5614-WCP8|CUSTM_PQ=5614-WCPF) l=CUSTM_PQ=$V ;;
            CUSTM_MQB=5614|CUSTM_MQB=5614-WCPT|CUSTM_MQB=5614-WCP8|CUSTM_MQB=5614-WCPF) l=CUSTM_MQB=$V ;;
            AP_VER=7.4.0.4) l=AP_VER=7.4.0.3 ;;
        esac
        printf '%s%s\n' "$l" "$e"
    done < $P > $P.new &&
    [ "$(grep -c '' $P)" = "$(grep -c '' $P.new)" ] &&
    [ "$(grep -v -e '^CUSTM_' -e '^AP_VER=' $P)" = "$(grep -v -e '^CUSTM_' -e '^AP_VER=' $P.new)" ] &&
    grep -qE "^CUSTM_PQ=$V$CR?\$" $P.new &&
    { sync; mv $P.new $P; }
    rm -f $P.new
done
sync
exit 0
