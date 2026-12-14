#!/bin/sh
# Takes the "Phones" button (WCPPHONES) off again: the pwr_agent line of launch.sh back as the radio has it, our
# check.sh line gone, the folder and its notes removed. Used alone (WCPPHONESREMOVE) and as the first part of
# WCPREMOVE. launch.sh is replaced only if the result checks out. R is only used to test this script off the radio.
WF=${R}/opt/launch.sh
WSTOCK='./pwr_agent -o -v &'
wcpui_without() {
    while IFS= read -r l || [ -n "$l" ]; do
        case "$l" in
            *'/opt/wcpui/'*'pwr_agent'*) printf '%s\n' "$WSTOCK" ;;
            *'/opt/wcpui/'*) ;;
            *) printf '%s\n' "$l" ;;
        esac
    done < "$1"
}
# the radio's launch.sh, and the copy the wireless package keeps of it (it may have been saved with our lines in it)
for f in $WF ${R}/opt/wcp/launch.sh.orig; do
    if [ -f $f ] && grep -q '/opt/wcpui/' $f; then
        rm -f $f.wcpui-new
        cp -p $f $f.wcpui-new &&
        wcpui_without $f > $f.wcpui-new &&
        ! grep -q '/opt/wcpui/' $f.wcpui-new &&
        head -n 1 $f.wcpui-new | grep -q '^#!/bin/sh' &&
        [ "$(grep -c '^\./pwr_agent -o -v &$' $f.wcpui-new)" = 1 ] &&
        [ "$(grep -c '' $f.wcpui-new)" = "$(($(grep -c '' $f) - 1))" ] &&
        { sync; mv $f.wcpui-new $f; }
        rm -f $f.wcpui-new
    fi
done
# If the wireless package's saved copy now differs from the radio's own launch.sh (as noted at our install) only by
# empty lines at the end, the noted one is put back, byte for byte.
WR=${R}/opt/wcpui/launch.sh.radio
WO=${R}/opt/wcp/launch.sh.orig
if [ -f $WR ] && [ -f $WO ] && ! grep -q '/opt/wcp' $WR && ! grep -q '/opt/wcp' $WO && [ "$(cat $WO)" = "$(cat $WR)" ]; then
    cat $WR > $WO
fi
# The folder goes only when launch.sh no longer names it (otherwise the line simply finds nothing and starts
# pwr_agent as before, but the next try at removing still has work to do).
if [ ! -f $WF ] || ! grep -q '/opt/wcpui/' $WF; then
    rm -rf ${R}/opt/wcpui ${R}/pss2/wcpui
else
    rm -f ${R}/pss2/wcpui/enabled        # at least switched off
fi
sync
