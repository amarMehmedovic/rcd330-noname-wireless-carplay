---
name: Test report / bug
about: Report a test run on a real radio, or a problem
title: ''
labels: ''
assignees: ''
---

<!--
Before you post: remove personal data from everything below and from attached logs.
That means your phone's name, Bluetooth and Wi-Fi (MAC) addresses, serial numbers, the Wi-Fi password and SSH keys.
Never attach files from your radio's update (firmware, stdplus.ini, binaries).
-->

**Radio**
- Part number (e.g. 6RD035187B):
- Software version before flashing (System information, e.g. 5614):
- Version mark after flashing (e.g. 5614-WCP8):

**Package**
- Package flashed (WCPFULL build number / WCPPHONES / WCPPHONESREMOVE / plain VW update):
- Built from commit:

**Dongle**
- Make and model:
- USB ID (from `wcp-result.txt` or `lsusb`, e.g. 0bda:c820):

**Phone**
- iPhone model and iOS version:

**SD-card options used** (`wcp-airplay.txt`, `wcp-audio.txt`, `wcp-nokey`, `wcp-listen`, …):

**What you did and what happened**

**What you expected**

**Logs**
Attach `wcp-result.txt` (required) and the other `wcp-*.txt` files from the SD card (`wcp-pairing.txt`,
`wcp-wifi.txt`, `wcp-translate.txt`, `wcp-vmf.txt`, …), with personal data removed. Never attach
`wcp-wifi-password.txt`.
