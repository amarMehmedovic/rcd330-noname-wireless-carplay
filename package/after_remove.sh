#!/bin/sh
# WCPREMOVE: takes WCPTEST7, WCPTEST8 or WCPFULL's wireless part off again: our lines in launch.sh, the version mark, the folder, the saved
# pairing and the one-boot marker (/pss2/wcp). R is only used to test this script off the radio.
F=${R}/opt/launch.sh
O=${R}/opt/wcp/launch.sh.orig
if [ -f $F ] && grep -q '/opt/wcp/' $F; then
    grep -v '/opt/wcp/' $F > $F.base
    # the copy saved at install time, byte for byte, if it is the same text (it also has no empty line of ours)
    if [ -s $F.base ] && [ -f $O ] && ! grep -q '/opt/wcp/' $O && [ "$(cat $O)" = "$(cat $F.base)" ]; then
        cat $O > $F.base
    fi
    head -n 1 $F.base | grep -q '^#!/bin/sh' &&
    cp -p $F $F.new &&
    cat $F.base > $F.new &&
    ! grep -q '/opt/wcp/' $F.new &&
    { sync; mv $F.new $F; }
    rm -f $F.new $F.base
fi
# Puts the software version back (5614-WCPT, 5614-WCP8 or 5614-WCPF -> 5614); only those two lines change.
P=${R}/pss1/stdplus.ini
CR=$(printf '\r')
if [ -f $P ] && grep -q '=5614-WCP' $P; then
    cp -p $P $P.new &&
    while IFS= read -r l || [ -n "$l" ]; do
        e=; case "$l" in *"$CR") e=$CR; l=${l%"$CR"} ;; esac    # keep the file's line endings (\r\n or \n)
        case "$l" in
            CUSTM_PQ=5614-WCPT|CUSTM_PQ=5614-WCP8|CUSTM_PQ=5614-WCPF) l=CUSTM_PQ=5614 ;;
            CUSTM_MQB=5614-WCPT|CUSTM_MQB=5614-WCP8|CUSTM_MQB=5614-WCPF) l=CUSTM_MQB=5614 ;;
        esac
        printf '%s%s\n' "$l" "$e"
    done < $P > $P.new &&
    [ "$(grep -c '' $P)" = "$(grep -c '' $P.new)" ] &&
    [ "$(grep -v '^CUSTM_' $P)" = "$(grep -v '^CUSTM_' $P.new)" ] &&
    ! grep -q '=5614-WCP' $P.new &&
    { sync; mv $P.new $P; }
    rm -f $P.new
fi
rm -rf ${R}/opt/wcp ${R}/pss2/wcp
sync
