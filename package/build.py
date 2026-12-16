#!/usr/bin/env python3
"""Builds the USB update packages WCPTEST8 and WCPREMOVE, and WCPPHONES and WCPPHONESREMOVE (the "Phones" button).

usage: build.py <your radio's 5614 update .tar> <folder with the built files> [output folder]

The folder must hold: the nine .ko modules, hostapd, wcp-eject, busybox, wcpd-audio, rtk-btfw, dropbearmulti (SSH),
rtl8821c_fw.bin and rtl8821c_config.bin (Realtek Bluetooth firmware from linux-firmware), wcp-vmf
(radio/vmf/build.sh) and plugin/wcpdev.so + plugin/wcpbind (plugin/build.sh).
On the radio's flash (/opt/wcp, the root file system, where room is short: docs/dev/DEVELOPING.md "Flash budget") only what
is needed before the card test unpacks the rest: run.sh, boot.sh, busybox, plugin/ (bound early in the test boot),
MANIFEST.sha256 and ONE compressed archive, programs.tar.xz, with every other file (modules, wcpd, hostapd, Dropbear,
firmware, small tools) and a manifest of its own. run.sh unpacks it into a RAM disk at the start of a card test.
wcpd (in the archive) is wcpd-audio: wcpd with the translator's audio decoders (scripts/build-all.sh codecs wcpd_audio; FFmpeg
aac_fixed + libopus, docs/research/audio-format-research.md §9). Without wcp-audio.txt on the card it behaves exactly like the
plain build (build/out/wcpd, kept for tests); the build refuses a wcpd-audio without the decoders.
The radio's own stdplus.ini is copied from your update file with only AP_VER changed, so the
updater accepts the package; it is never installed on the radio (only opt/wcp is listed).
WCPTEST7 was built by the previous version of this file (git history); its package is kept as it is.
WCPPHONES needs <folder>/../wcpui (wcpui/build.sh: libwcpui.so, libwcpui-hmi.so, check.sh); without it only the
other three packages are built. WCPREMOVE also takes WCPPHONES off (phones_remove.sh runs first in its script).
"""
import hashlib, io, lzma, os, sys, tarfile
here = os.path.dirname(os.path.abspath(__file__))
fw, built = sys.argv[1], sys.argv[2]
out = sys.argv[3] if len(sys.argv) > 3 else '.'
MODULES = ['arc4', 'hmac', 'sha256_generic', 'ccm', 'cfg80211', 'bluetooth', 'rfcomm', 'btusb', '8821cu']
OURS = ['run.sh', 'boot.sh']   # from package/
# uncompressed on flash: needed before (or for) the unpacking
FLASH = OURS + ['busybox', 'plugin/wcpdev.so', 'plugin/wcpbind']
# inside programs.tar.xz: unpacked into RAM (/tmp/wcp/bin) by run.sh at the start of a card test
PACKED = [m + '.ko' for m in MODULES] + ['hostapd', 'wcp-eject', 'wcpd', 'rtk-btfw',
    'rtl8821c_fw.bin', 'rtl8821c_config.bin', 'wcp-vmf', 'dropbearmulti']
ARCHIVE = 'programs.tar.xz'
def src(n):
    if n in OURS:
        return os.path.join(here, n)
    if n == 'wcpd':   # the build with the audio decoders, shipped under the same name
        return os.path.join(built, 'wcpd-audio')
    sub = os.path.join(built, 'modules', n)  # build-all.sh keeps modules in a subfolder
    return sub if os.path.exists(sub) else os.path.join(built, n)
# The shipped wcpd must carry the decoders (the C glue's version text is only linked in with them).
_w = open(src('wcpd'), 'rb').read()
assert b'FFmpeg libavcodec %u.%u.%u aac_fixed' in _w and b'libopus ' in _w, src('wcpd') + ': no audio decoders in it'
orig = tarfile.open(fw).extractfile('opt/stdplus.ini').read()
assert orig.count(b'AP_VER=7.4.0.3') == 2, 'expected a 5614 update file (AP_VER 7.4.0.3)'
# Same value as WCPTEST7: the package's stdplus.ini is never installed, so the radio keeps 7.4.0.3 and 7.4.9.9
# still differs from it (the updater only needs a different version).
INI = orig.replace(b'AP_VER=7.4.0.3', b'AP_VER=7.4.9.9', 1)
CONFIG = b'kernel_update:0\nbootloader_update:0\nvip_update:0\nbt_update:0\nmiddleware_update:1\n[file]:[opt/wcp]\n'
BEFORE = b'#!/bin/sh\necho before: nothing to do\n'
# The plug-in's settings: logs in RAM (/tmp/wcp/devplugin.log, run.sh copies it to the card), every event logged.
PLUGIN_CONF = b'events=1\n'
def script(*names):   # the scripts one after the other, as one (the first one's #!/bin/sh line only)
    parts = [open(os.path.join(here, n), 'rb').read() for n in names]
    for p in parts: assert p.startswith(b'#!/bin/sh\n') and p.endswith(b'\n')
    return parts[0] + b''.join(p[len(b'#!/bin/sh\n'):] for p in parts[1:])
def build(name, after, payload, dirs, folder='opt/wcp'):
    files = [('config.txt', CONFIG.replace(b'opt/wcp', folder.encode())), ('opt/stdplus.ini', INI), ('script/before_app_update.sh', BEFORE),
             ('script/after_app_update.sh', after if isinstance(after, bytes) else script(after))] + payload
    with tarfile.open(os.path.join(out, name), 'w', format=tarfile.GNU_FORMAT) as t:
        for d in ['opt', folder] + dirs + ['script']:
            i = tarfile.TarInfo(d); i.type = tarfile.DIRTYPE; i.mode = 0o755; i.mtime = 1797000000; t.addfile(i)
        for n, data in files:
            i = tarfile.TarInfo(n); i.size = len(data); i.mode = 0o755; i.mtime = 1797000000; t.addfile(i, io.BytesIO(data))
def manifest(pairs):    # sha256sum format
    return b''.join(b'%s  %s\n' % (hashlib.sha256(d).hexdigest().encode(), n.encode()) for n, d in pairs)
# The archive: a plain tar (ustar, fixed dates and owners, so the same files give the same bytes) of the PACKED files
# and their own MANIFEST.sha256, as xz. Made for busybox's small decoder (our busybox on the radio unpacks it):
# CRC32 check, plain LZMA2 (no ARM filter: that decoder is built without it), 8 MiB dictionary (the whole tar fits,
# and unpacking needs about that much memory).
packed = [(n, open(src(n), 'rb').read()) for n in PACKED]
_t = io.BytesIO()
with tarfile.open(fileobj=_t, mode='w', format=tarfile.USTAR_FORMAT) as t:
    for n, data in packed + [('MANIFEST.sha256', manifest(packed))]:
        i = tarfile.TarInfo(n); i.size = len(data); i.mode = 0o755; i.mtime = 1797000000; t.addfile(i, io.BytesIO(data))
assert len(_t.getvalue()) < 8 << 20, 'the tar no longer fits the 8 MiB dictionary'
XZ = lzma.compress(_t.getvalue(), format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32,
                   filters=[{'id': lzma.FILTER_LZMA2, 'preset': 9 | lzma.PRESET_EXTREME, 'dict_size': 8 << 20}])
assert lzma.decompress(XZ) == _t.getvalue()
print('programs.tar.xz: %d files, %d -> %d bytes' % (len(packed), len(_t.getvalue()), len(XZ)))
# Every file of opt/wcp with its SHA-256 (sha256sum format, names relative to /opt/wcp), as opt/wcp/MANIFEST.sha256
# (the archive is one of them); the manifest's own SHA-256 and line count go into after_app_update.sh, which adds no
# launch.sh line unless every file on the radio matches (a full /opt can leave a file short).
P8 = [('opt/wcp/' + n, open(src(n), 'rb').read()) for n in FLASH] + [('opt/wcp/plugin/plugin.conf', PLUGIN_CONF),
                                                                     ('opt/wcp/' + ARCHIVE, XZ)]
MANIFEST = b''.join(b'%s  %s\n' % (hashlib.sha256(d).hexdigest().encode(), n[len('opt/wcp/'):].encode()) for n, d in P8)
INSTALL = script('after_install.sh')
for k, v in ((b'@MANIFEST_SHA256@', hashlib.sha256(MANIFEST).hexdigest().encode()), (b'@MANIFEST_LINES@', b'%d' % len(P8))):
    assert INSTALL.count(k) == 1, k
    INSTALL = INSTALL.replace(k, v)
build('std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPTEST8.tar', INSTALL, P8 + [('opt/wcp/MANIFEST.sha256', MANIFEST)], ['opt/wcp/plugin'])
build('std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPREMOVE.tar', script('phones_remove.sh', 'after_remove.sh'), [('opt/wcp/removing', b'')], [])
# The Phones button: its own folder and packages; config.txt lists only opt/wcpui.
build('std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONESREMOVE.tar', 'phones_remove.sh', [('opt/wcpui/removing', b'')], [], 'opt/wcpui')
ui = os.path.join(os.path.dirname(os.path.abspath(built)), 'wcpui')
UI = ['libwcpui.so', 'libwcpui-hmi.so', 'check.sh']
if all(os.path.exists(os.path.join(ui, n)) for n in UI):
    build('std_plus_pss-6.5inch_5614_VW_PQ_ROW_WCPPHONES.tar', 'phones_install.sh',
          [('opt/wcpui/' + n, open(os.path.join(ui, n), 'rb').read()) for n in UI], [], 'opt/wcpui')
else:
    print('note: no', ui, '(wcpui/build.sh): WCPPHONES not built')
