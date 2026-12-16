# Dual-mode device plug-in: wired CarPlay as stock, wireless on request

**Nothing here has run on the real radio.** Built and unit-tested on the build machine only (13 Dec 2026).
The emulator test plan is written but has not been run.

Software 5614, CarPlay 210.81. The code is in `plugin/`. This file describes behaviour only. No code or listings
from the radio are in it. The local disassembly is in `build/re/dis/devplugin/` (git-ignored), with notes in
`build/re/NOTES.md`.

Marks:
- **[V]**: read in the radio's code.
- **[E]**: seen in the emulator.
- **[B]**: checked on the build machine (`plugin/build.sh`, `plugin/test/`).
- **[I]**: inferred; nobody has seen it.

## 1. Short answer

- **The problem.** Cable-free CarPlay only works in the emulator because `devshim` *replaces*
  `libCarPlayPlatformDevice.so`. On the car that would break wired CarPlay.
- **The fix: `wcpdev.so`, a wrapper.**
  - It loads the stock plug-in and passes **every** call through to it unchanged.
  - Its one addition is the "network ready" event (0x1004), the one devshim sends. It adds it only when all of
    these hold:
    - the translator has just asked for it;
    - the Wi-Fi dongle is there;
    - no iPhone is on USB;
    - `usb0` does not exist.
  - There is no wireless flag by default, so by default the wrapper does nothing but pass calls through.
- **How it goes in: two bind mounts, made at boot by `wcpbind`.** Nothing is written to flash.
  - The wrapper is laid over `/opt/lib/libCarPlayPlatformDevice.so`.
  - The stock file stays reachable at `/tmp/wcp/stock/…`.
  - A reboot without our `launch.sh` line gives a fully stock radio.
- **Timing looks feasible [I].** Our `launch.sh` line runs about 6–15 s before the CarPlay programs start (emulator
  timing). If it is late, the stock plug-in is used for that boot, which is safe.
- **Biggest risk.** If the wrapper ever cannot load the stock plug-in, CarPlay (wired too) does not start until the
  next reboot. `wcpbind` checks every condition before it binds, and binds nothing if one fails (§7).
- **Seen on the car (16 Dec 2026, W004 card test, no cable, no dongle) [car]: `usb0` exists from boot**, operstate
  `unknown` at the first decision (10.68 s, nothing on USB), and `up` during a cable CarPlay session (57.66 s).
  Since W005 the wrapper and the translator count `usb0` as wired only when it is in use: present with an operstate
  other than `unknown`, `down`, `lowerlayerdown` or `notpresent` (unreadable counts as in use). W004 and earlier
  treated any `usb0` as wired, so wireless could never have fired on this radio. The earlier note follows.
- **Likely blocker for wireless (safe side) [V]+[I]: `usb0` probably exists from boot on the car.**
  - `launch.sh` loads `g_iap_ncm_eap.ko` at every boot. The module carries the `usb%d` interface name.
  - On the radio's real USB device controller it will probably register `usb0` at load, with no phone. In the
    emulator it fails with "No such device".
  - The wrapper (and the translator's guard) treat "`usb0` exists" as wired. So wireless would never fire, while
    wired stays safe.
  - WCPTEST7's `wcp-result.txt` ("== network") will tell. The plug-in log records `usb0`, its `operstate` and any
    05ac device at every decision. Once the car shows what tells a wired session apart, the rule can move to
    `usb0`'s state.

## 2. How the stock plug-in works (5614)

The full ABI is in `docs/design/phase3-device-plugin.md` §2–§8. New here:

- **Who loads it, and when [V].**
  - `libCarPlayPlatform.so` calls `dlopen("libCarPlayPlatformDevice.so", RTLD_LAZY)` on **every**
    `CarPlayPlatformDeviceInit`, so once per `CarPlayCreate`.
  - It never calls `dlclose`.
  - It looks up the 11 names, then calls the plug-in's Init with exactly 5 arguments (4 registers and 1 on the
    stack). Every other slot gets registers r0–r3 only.
  - If the plug-in is missing, or any of the 11 names is missing, Init returns -1.
- **carplayd's first `CarPlayCreate` comes from carplay_App, at boot [V][E].** carplay_App sends no interface,
  so the plug-in uses `usb0`. `CarPlayStart` comes for each session (after HMI 129:20).
- **carplay_App also links the plug-in directly [V].**
  - It is a `DT_NEEDED` of carplay_App, but carplay_App calls nothing in it.
  - Through it, carplay_App also loads `libusb-1.0`, `libasound` and `libmfi`.
  - Nothing else in the update names the plug-in or its other exports (`get_uevent`, `gbDeviceConnected`, …).
- **USB [V].** This build does no role switch, no iAP2 and no USB detection inside `carplayd`:
  - `GetUSBMode` returns 2;
  - `SetUSBMode` and `OpenIAP2` only send events (0x1002; 0x100a and 0x1008);
  - `SendRoleSwitchCmd` always fails with -156;
  - the uevent and USB-scan code is dead.

  The real USB work happens in `connect_mgr` / `media` / carplay_App (`phase3-airplay-server.md` §13–§14).
- **Network [V].**
  - `ActivateNetwork(h,x,1)` runs `system("ifconfig <if> up")` (the interface is `usb0` on the car).
  - From the 2nd call on (the counter is static and shared by all handles), it arms a global flag.
  - If an earlier link-up was already seen, it sends 0x1004 at once, from inside the call.
- **Netlink thread, started by Init [V].**
  - It reacts to `RTM_NEWLINK` on **any** interface:
    - **RUNNING:** it logs "Interface usb0 is Link Up" (its own name, not the real one), waits in 100 ms steps
      until the flag is armed, then sends 0x1004;
    - **not RUNNING:** it clears "link seen".
  - If the socket fails, it sends 0x1005.
- **Events [V].** All events go through one callback, `cb(ctx, event, value)`, which `libCarPlayDevice` queues
  asynchronously. In SM3, 0x1004 is used in state 0 only. A second 0x1004 in state 1 is ignored.
- **The stock plug-in's own internal calls [V].**
  - It calls `Device*` and `CarPlayPlatformDeviceDeInit` (from Init's failure path) through its PLT.
  - It reaches `gbDeviceConnected` / `gbSendActivationEvent` through its GOT.
  - So the global scope comes first for these names. In carplayd, `CarPlayPlatformDeviceDeInit` binds to
    `libCarPlayPlatform`'s export, which calls back into the slot.
  - So the wrapper must not export any of these names.
- **In the emulator [E]:**
  - run 6: the stock plug-in with the stock MFi plug-in aborted (libiap2 mutex assertion);
  - run 7: with `mfishim`, the stock plug-in did a clean Create/DeInit (`cpclient`, interface `lo`).

  Every later run used devshim.

## 3. The wrapper (`plugin/wcpdev.c`)

### What it guarantees with a cable

1. **Every call is forwarded, always, first.**
   - Init gets the same 5 arguments; the other 10 get the same r0–r3 **[B]**.
   - Each return value comes back unchanged **[B]**.
   - The caller gets the **stock plug-in's own handle**. The wrapper keeps a small side table keyed by that
     handle: callback, context, call count. It does not wrap the handle.
2. **No added event unless all of these hold [B]**, checked at the moment of the 2nd or later successful
   `ActivateNetwork(on)` of that handle:
   - `/tmp/wcp/wireless-session` exists and was written in the last 60 s (by `/proc/uptime`);
   - its `pid=` is alive;
   - its `if=` interface exists in `/sys/class/net`;
   - **`usb0` is not in use** (since W005: absent, or operstate `unknown`/`down`/`lowerlayerdown`/`notpresent`;
     before: did not exist);
   - **no USB device has vendor 05ac**;
   - `/sys/bus/usb/devices` is readable.

   On any doubt the answer is "stock". A wired session has an Apple device before the role switch and `usb0` after
   it **[I]**. Either one blocks the event.
3. **What it never does.**
   - It never sends any other event and never drops or delays one.
   - It never fixes the Bonjour swap.
   - It starts no thread and has no constructor. This matters because carplay_App loads the file too.
   - It exports exactly the 11 names, and so never shadows the stock plug-in's own symbols **[B]**.
4. **Same libraries [B].**
   - The wrapper's `DT_NEEDED` is the stock list, in the same order, plus `libdl`.
   - carplay_App and carplayd already load `libdl`, so both load exactly the same set of libraries as stock.
   - It has the same soname.
   - It references glibc symbols up to version 2.4 only. Every symbol it needs is checked against the radio's own
     libraries.
5. **Stock plug-in events.**
   - With `events=1` (the default, for the owner's car logs), the stock plug-in gets a relay in place of
     carplayd's callback. The relay logs the event, then calls carplayd's callback with the same event, value and
     context, in the same thread **[B]**.
   - The only differences on the cable path are one extra function call, one log line and an `fsync` per event.
     A session has only a few events.
   - `events=0` hands carplayd's callback straight to the stock plug-in, exactly as stock **[B]**. Use it if the car
     ever shows a difference.
   - The choice is made at Init, which is carplay_App's `CarPlayCreate` at boot. So it must be in the
     **installed** file `/opt/wcp/plugin/plugin.conf`. The `/tmp` file written later by `run.sh` only overrides it
     for the next Init **[B]**.

### The wireless path

The added event is the same one devshim sends:
- after the stock `ActivateNetwork(h,x,1)` returned 0;
- not on the first such call of the handle (that one is inside `CarPlayCreate`);
- the event is `cb(ctx, 0x1004, 1)`.

Then carplayd moves to status 3 and runs `startServer`, and port 5000 listens, as in runs 12–23 **[E with devshim]**.
- The stock plug-in still runs `ifconfig usb0 up`, which fails harmlessly with no `usb0`.
- It also keeps its own counters, so its state stays as stock for the next cable session.
- If the stock code sends 0x1004 too, the second one is ignored (SM3 state 1).

**Interface and addresses.** The plug-in reports no interface or address to carplayd:
- `GetInfo` returns an empty string;
- the interface name comes from the client (`carplay_App`: none);
- the AirPlay server listens on `0.0.0.0` / `::` **[E]**.

So the translator only has to say which Wi-Fi interface must exist. It has no address to hand over.

## 4. How the translator says "wireless"

**A state file in RAM, tied to the translator process.**
- `plugin/wcp-radio-hook.sh` is the translator's `WCP_RADIO_HOOK` (`translator-design.md` §6).
- **`begin`:**
  1. writes `/tmp/wcp/wireless-session` (`pid=<wcpd>`, `if=wlan0`, `up=<uptime>`), with write-then-rename;
  2. runs `$WCP_HOOK_START`, the VMF part of `phase3-airplay-server.md` §14 (200:1, 201:8, 129:14, 129:20);
  3. waits for TCP 5000 to listen.
- **`end`:** removes the file, then runs `$WCP_HOOK_STOP`.
- **Why a file:** carplayd's environment is not ours, and a socket would need a thread in carplayd.
- **The contract is the file, not the script.** Another helper is adding a built-in VMF radio control to wcpd
  (`WCP_RADIO_HOOK=vmf`, `wcpd/src/translate/vmf.rs`; not read here). If that replaces the script, wcpd must write
  the same file itself:
  - in `begin`, **before** it sends 129:20;
  - three lines `pid=<own pid>`, `if=<Wi-Fi interface>`, `up=<first field of /proc/uptime>`;
  - written to a temporary name, then renamed;
  - removed in `end`.

What happens in each case:

| Case | What happens |
|---|---|
| Cable iPhone, no translator activity | No file. Pure stock path. |
| Translator crashed and left the file | `pid=` is dead → stock. Also, after 60 s the file is stale → stock. |
| Dongle pulled mid-session | `wlan0` is gone. The translator's guard tears the session down and calls `end`. |
| Cable plugged in mid-wireless-session (hub only; the car has one port) | The translator yields (its guard sees 05ac or `usb0`), sends TEARDOWN and calls `end`. The plug-in sends nothing more: it acts only inside `ActivateNetwork`. carplay_App then closes the session, and the next `CarPlayStart` (the cable's) finds an Apple device or `usb0` and no file → stock. **[I]** Untested: carplay_App ignored 129:14 while busy (run 19), so the cable may need a re-plug if the HMI does not repeat it. |
| A wireless session follows a wired one | The flag is written fresh. `usb0` must be gone by then (cable out). |

## 5. Logs (for the car runs)

| File | Written by | Default | Configured by |
|---|---|---|---|
| plug-in log, e.g. **`wcp-plugin.txt`** on the SD card | `wcpdev.so` inside carplayd | `/tmp/wcp/devplugin.log` | `log=<absolute file>` in `/opt/wcp/plugin/plugin.conf` (installed; read at boot), overridden by `/tmp/wcp/plugin.conf` (run.sh). Both are re-read at every Init and `ActivateNetwork(on)`. If the file cannot be opened (card gone), it falls back to `/tmp`. |
| **`wcp-bind.txt`** | `wcpbind` | `/tmp/wcp/wcpbind.log` | `WCP_BIND_LOG=<file>`. wcpbind runs before the card is found, so run.sh copies the `/tmp` file to the card later. |
| **`wcp-hook.txt`** | `wcp-radio-hook.sh` | `/tmp/wcp/hook.log` | `WCP_HOOK_LOG=<file>` |

**What the plug-in log holds:**
- Init (interface, result, handle, whether events are relayed) and DeInit;
- every forwarded call with its result;
- every `ActivateNetwork` with **the mode chosen (stock / WIRELESS) and why** (for example "first call, from
  CarPlayCreate", "no wireless flag", "usb0 exists", "Apple USB device present", or the flag's pid/if/age);
- every event: the stock plug-in's (relayed) and ours (added);
- errors (cannot load the stock plug-in, …).

Each line starts with the uptime, pid and thread. Writes are not buffered. Each file stops at **1 MiB**. Mode
decisions, events and errors are `fsync`'ed; the plain stock forwarding lines are not, to keep the cable path cheap.
Decision lines also carry what the car showed: `[usb0=yes oper=up apple05ac=no]`.

**Recommendation: keep the plug-in log in RAM on normal (wired) boots,** with no `log=` and the default
`/tmp/wcp/devplugin.log`.
- An SD log means an `fsync` on the card from carplayd's own threads at each decision and event. A slow or dying
  card would stall the device state machine.
- `run.sh` copies the RAM log to the card when it runs.
- Point `log=` at the card only for test boots.

## 6. Build

```
docker run --rm -v "$PWD":/work -v rcd330-build:/work/build -v ~/rcd330:/fw:ro -w /work rcd330-build plugin/build.sh
docker run --rm -v "$PWD":/work -w /work rcd330-build plugin/test/run_host_test.sh
```

- `build.sh` writes `build/plugin/wcpdev.so`, `wcpbind` and `wcp-radio-hook.sh`. It links against the radio's
  libraries from the update, or from the emulator's file system. It does not touch the emulator.
- It checks:
  - `DT_NEEDED` equals the stock list plus `libdl`;
  - the soname;
  - no INIT/FINI, TEXTREL or RPATH;
  - the exports are exactly the 11;
  - no stock-internal name is exported;
  - Init passes its stack argument;
  - every symbol and version resolves in the radio's library closure (only `GLIBC_2.4`).

  All passed **[B]**. Sizes: `wcpdev.so` 17.8 kB, `wcpbind` 9.8 kB.
- Two traps the checks caught: Ubuntu's headers turn `strtol` / `fscanf` into `__isoc23_*`, which glibc 2.13 does
  not have. The code avoids both.
- `run_host_test.sh` builds the wrapper natively against a stand-in "stock" plug-in and checks 68 cases **[B]**:
  - the radio's loading order: both files carry the stock soname, the wrapper is opened by bare name through
    `LD_LIBRARY_PATH`, and the stand-in is loaded by the wrapper's first Init under the alias path. A second
    bare-name `dlopen` (the next `CarPlayCreate`) must return the wrapper, not the stand-in. That this matches glibc
    2.13 is **[I]** (host glibc 2.39);
  - argument and return pass-through of all 11 calls;
  - the handle is the stock one;
  - `events=0` from the installed base file gives the exact callback;
  - `events=1` from the `/tmp` file (which overrides it) relays the same event and context, and the log goes to the
    configured file;
  - no event without the flag;
  - exactly one 0x1004 on the 2nd and later on-calls with the flag;
  - none on the 1st call, on an "off" call, after a failed call, or for an unknown or freed handle;
  - none with a flag that is stale (61 s) or from the future, a dead pid, pid 1, a missing or bad interface,
    `usb0`, an Apple device, or unreadable USB;
  - the self-load guard (a wrapper pointed at itself refuses with -1).

  This tests the logic only. The stand-in is ours, not the radio.

## 7. Installation proposal (superseded: WCPTEST8 does it)

**WCPTEST8 implements this** with a one-boot marker and an automatic restart, because the SD card is mounted
only after `launch.sh` (see `package/run.sh`, `package/boot.sh`, `docs/car/WCPFULL-STEPS.md`). The text below is
the original proposal.

### Mounts

1. `mount(<stock file>, /tmp/wcp/stock/libCarPlayPlatformDevice.so, MS_BIND)`: the stock file under a second
   name, in RAM. It is not a copy, so it cannot go stale.
2. `mount(/opt/wcp/plugin/wcpdev.so, /opt/lib/libCarPlayPlatformDevice.so, MS_BIND)`.

Both are done by `plugin/wcpbind on`, which calls `mount(2)` itself:
- the radio's own busybox could not be checked (the emulator replaced it, and its `/bin/mount` is a shim);
- our package busybox has no `mount`.

**Before binding, wcpbind refuses (and leaves the radio stock) if any of these holds:**
- update mode: a `/sysupdate/flag.ini` line equal to `FLAG_UPDATE_HOST`, `FLAG_UPDATE_VIP` or
  `FLAG_UPDATE_HOST_ERROR`, as `rcS` decides. It is not a substring match, because `sysupdate` also writes
  normal-state values such as `FLAG_UPDATE_SUCCESS` **[V]**;
- the path is already a mount point;
- **any process already maps the plug-in** (too late for this boot);
- the stock file is not the 5614 one (its size and revision string, read from your update file when `wcpbind` is built);
- the wrapper lacks its marker, or is not exactly the file built with it (size and SHA-256, also built in).

**After each bind, it reads the file back:**
- the alias must equal the stock file byte for byte;
- the stock path must show the wrapper.

If either check fails, it undoes everything.

Why this is safe for the stock files:
- `/opt` sits on the root file system, which `rcS` remounts read-only before `launch.sh`. A bind mount writes
  nothing to it **[V]**.
- `/tmp` is a 5 MB tmpfs that allows exec **[V]**.
- `/usr/lib/libCarPlayPlatformDevice.so` is a symlink to the `/opt/lib` file, so it follows the bind.
- No earlier `LD_LIBRARY_PATH` folder (`/opt`, …) holds the name **[V]**.
- glibc tells the two files apart by inode, so the wrapper loading "the stock plug-in" really gets the stock file.
  It also refuses to load itself **[B]**.

### Timing

- `rcS` runs `launch.sh` only in normal mode. In update mode it starts `sysupdate` directly **[V]**. So:
  - no bind ever exists while the updater backs up `/opt`;
  - an `FLAG_UPDATE_HOST_ERROR` restore can never write the wrapper into `/opt/lib`.
- In normal mode, `launch.sh` starts `pwr_agent` in the background. Later, `pwr_agent` runs `start_carplay.sh`
  (`iap2d`, `carplayd`, `carplay_App`). In run 19 that came after the HMI reached `WS_RUNNING`, at roughly 15–25 s
  kernel time; `launch.sh` itself ended at about 9 s **[E]**.
- The plug-in is mapped when carplay_App starts (`DT_NEEDED`) and when carplayd handles `CarPlayCreate`. Both come
  after `start_carplay.sh`. So a bind made by the line we append at the end of `launch.sh` comes about 6–15 s
  before it is needed in the emulator. On the car this is **[I]**.
- **`run.sh` cannot do it as written.** It sleeps 5 s before anything and exits without the SD trigger. The bind
  must be a separate, synchronous step.

### Proposed changes for a later package (not made)

- **Files:** `/opt/wcp/plugin/{wcpdev.so,wcpbind,wcp-radio-hook.sh,plugin.conf,enable}`. `plugin.conf` holds
  `events=1` and no `log=` (RAM log).
- **`after_install.sh`:** append one more `launch.sh` line **before** the `run.sh` line, and not backgrounded
  (`wcpbind` takes milliseconds):
  ```
  [ -f /opt/wcp/plugin/enable ] && [ -x /opt/wcp/plugin/wcpbind ] && /opt/wcp/plugin/wcpbind on >/dev/null 2>&1
  ```
  The `enable` file is a second opt-in, so a package can carry the plug-in switched off.
- **`run.sh`, after it finds the card:**
  - copy `/tmp/wcp/devplugin.log` (boot Init and call 1) to `$C/wcp-plugin-boot.txt`;
  - on test boots only, write `/tmp/wcp/plugin.conf` with `log=$C/wcp-plugin.txt`. Later lines go there; on
    normal boots, copy the RAM log again at the end instead;
  - copy `/tmp/wcp/wcpbind.log` to `$C/wcp-bind.txt`;
  - log `wcpbind status` and `ls /sys/class/net` (WCPTEST7 already logs the latter) into `wcp-result.txt`;
  - point `WCP_HOOK_LOG` at `$C/wcp-hook.txt` when it starts the translator.
- **Translator:** `WCP_RADIO_HOOK=/opt/wcp/plugin/wcp-radio-hook.sh` and `WCP_HOOK_START`/`STOP` with the VMF
  sequence. A VMF sender for the radio does not exist yet; `vmftool` is emulator-only.
- **WCPREMOVE:** it already removes the `launch.sh` line and `/opt/wcp`. After its reboot there is no bind and no
  file, so the radio is stock. It runs in update mode, where no bind exists. If someone runs it in normal mode
  anyway, removing `/opt/wcp` while bound is harmless: the mount keeps the inode alive until reboot.
- **To switch off without an update:** delete `/opt/wcp/plugin/enable` (UART), or `wcpbind off` (lazy unmount;
  processes that already loaded the wrapper keep it until restart).

## 8. Test plan

### Build machine: done **[B]**

`plugin/build.sh` and `plugin/test/run_host_test.sh`, both green (§6).

### Emulator (not run; `test/full-emulator/` not changed, proposal only)

**Layer additions:** in `emu3.sh layer`, after the `mkdir -p "$O/layer/opt/lib" …` line, add:

```sh
    "$ROOT/plugin/build.sh" >/dev/null                      # build/plugin/{wcpdev.so,wcpbind,wcp-radio-hook.sh}
    mkdir -p "$O/layer/opt/wcp/plugin"
    install -m 755 "$B/plugin/wcpdev.so" "$B/plugin/wcpbind" "$B/plugin/wcp-radio-hook.sh" "$O/layer/opt/wcp/plugin/"
    printf 'events=1\n' > "$O/layer/opt/wcp/plugin/plugin.conf"
    : > "$O/layer/opt/wcp/plugin/enable"
```

Run it with `P3_PASSES=W emu3.sh layer lo`. `mfishim` and `screenshim` stay as they are.

**New pass in `phase3.sh`, `passw`.** It is like `passm`, but with the stock plug-in and the wrapper:

```sh
passw() {
    $B killall -9 carplayd 2>/dev/null; sleep 1
    $B cp /opt/phase3/stock-device.so "$PLUG"          # undo any devshim copy: the real stock file
    [ "${P3_STOCK_SCREEN:-0}" = 1 ] || $B cp /opt/phase3/screenshim.so /opt/lib/libCarPlayPlatformScreen.so
    mkdir -p /tmp/wcp; echo "log=/tmp/wcp/wcp-plugin.txt" > /tmp/wcp/plugin.conf
    [ "${P3_WRAP:-1}" = 1 ] && /opt/wcp/plugin/wcpbind on    # P3_WRAP=0: pure stock, for the A/B compare
    /opt/wcp/plugin/wcpbind status; ls /sys/class/net
    /opt/phase3/vmftool spy 129 194 195 130 141 200 201 202 114 > /tmp/vmf.log 2>&1 &
    cd /opt; LD_PRELOAD="$LD_PRELOAD /opt/phase3/liblocktrace.so" _=/opt/carplayd ./carplayd; sleep 2
    ( LD_PRELOAD="$LD_PRELOAD /opt/phase3/libapplog.so" ./carplay_App > /tmp/app.log 2>&1 ) &
    echo "P3 W: ready. p3 help"
}
```

Plus `W) passw ;;` in the pass loop. Note that carplay_App now gets the stock library set (with `libmfi`), never
seen before. The restart loop of `passm` (which waits for "Init" in `/tmp/devshim.log`) would look for "Init" in
`/tmp/wcp/wcp-plugin.txt`.

**`p3` additions:**

```sh
wireless) S=${2:-30}   # flag + VMF start through the real hook, the fake iPhone, end
    $B sleep 600 & K=$!                                  # stands in for wcpd (the flag's pid)
    WCP_FLAG_PID=$K WCP_WIFI_IF=lo WCP_HOOK_LOG=/tmp/wcp/hook.log \
      WCP_HOOK_START="/opt/p3 plug; sleep 1; /opt/p3 auth; sleep 2; /opt/p3 connected; sleep 2; /opt/p3 start" \
      /opt/wcp/plugin/wcp-radio-hook.sh begin && echo "hook begin OK" || echo "hook begin FAILED"
    "$0" phone "$S"; sleep 3
    WCP_HOOK_STOP="/opt/p3 unplug" /opt/wcp/plugin/wcp-radio-hook.sh end; kill $K ;;
noflag) S=${2:-30}     # the same messages without the flag: the stock path must NOT open port 5000 by itself
    "$0" plug; sleep 1; "$0" auth; sleep 2; "$0" connected; sleep 2; "$0" start; sleep "$S"; "$0" unplug ;;
linkup) $B ip link add p3d0 type dummy && $B ip link set p3d0 up   # any link RUNNING: the stock netlink path
    sleep 3; $B ip link set p3d0 down; $B ip link del p3d0 ;;
stale) $B sleep 600 & echo "pid=$!" > /tmp/wcp/wireless-session; echo "if=lo" >> /tmp/wcp/wireless-session
    read u r < /proc/uptime; echo "up=$(( ${u%.*} - 120 )).00" >> /tmp/wcp/wireless-session ;;
pluglog) $B tail -n "${2:-30}" /tmp/wcp/wcp-plugin.txt ;;
```

**What to expect.**

**(a) No flag, so the wrapper must behave as stock.**
1. Run once with `P3_WRAP=0` (pure stock) and once with `P3_WRAP=1`, same steps. Compare carplayd's
   `[PlatformDevice]`, `Device Status`, `Event=… State=… StateMachine=…` lines and the VMF log. They must
   match, apart from timing and the plug-in log. Expect:
   - "Activating Network Interface: usb0" and a harmless `ifconfig` error (no `usb0` in the emulator);
   - plug-in log: `Init ifname=(null) -> 0 … (events relayed)`, then `ActivateNetwork(on) … call 1 … mode stock
     (first call, from CarPlayCreate)`.
2. `p3 noflag 30`: 129:20 → `ActivateNetwork(on) call 2 … mode stock (no wireless flag)`. **No port 5000**
   (status 3 never comes). carplay_App's start timeout handling has not been seen yet; note what it does.
3. During `noflag`, `p3 linkup`: the **stock** netlink thread should send 0x1004 itself. Expect the plug-in log
   line `event 0x1004 network-ready … from the stock plug-in`, then status 3 and port 5000. This proves the stock
   path, including its own events, passes through. One caveat: `lo` going up at the start of `phase3.sh` happens
   before Init and is not seen.
4. Expected risk: the earlier abort was the stock **MFi** plug-in (run 6). With `mfishim`, the stock device
   plug-in survived Create (run 7). carplay_App with `libmfi` loaded has never been run. If it misbehaves, that
   is an emulator finding about the stock library set (the car loads the same set), not about the wrapper. Check
   it with `P3_WRAP=0`.

**(b) Flag set, so the wrapper must behave like devshim.**
- `p3 wireless 40` should:
  1. log the hook `begin: flag written`;
  2. log the plug-in `call 2 -> 0: mode WIRELESS (flag pid=… if=lo age=…)`;
  3. reach status 3 and port 5000 within a second of 129:20, with `begin: port 5000 listening`;
  4. show CarPlay page 29 for the session (as M4);
  5. log `end: flag removed`.
- A second `p3 wireless` must work the same.
- The emulator kernel must show `/sys/bus/usb/devices` (probably: `usbnet`/`cdc_ncm` load at boot, so usbcore is
  there; not checked). If the
  folder is missing, the plug-in says "Apple USB device present (or USB unreadable)" and stays stock. That is the
  safe answer, but (b) would then need the folder checked first (`ls /sys/bus/usb/devices` in `passw`).
- Then the negative checks:
  - `p3 stale` followed by `p3 noflag` must give `mode stock (wireless flag stale…)`;
  - a flag naming a dead pid must give `translator not running`;
  - `mkdir` cannot fake `/sys/class/net/usb0` in the emulator, so the `usb0` and 05ac checks stay
    build-machine-only.

**(c) Only the car can show:**
- that a cable session works as before with the wrapper in place. Compare `wcp-plugin.txt` with the expected
  stock sequence: Init, call 1 at boot; then per session call 2 `mode stock (usb0 exists …` or `Apple USB
  device present)`, and the stock 0x1004 relayed from the netlink thread once `usb0` links;
- whether `usb0` exists from boot. `launch.sh` loads `g_iap_ncm_eap.ko`, which may create it with no phone. The
  WCPTEST7 `wcp-result.txt` "== network" line answers this. If it is always there, wireless is blocked (safe), and
  the rule must move to `usb0`'s carrier;
- the real role-switch timing (does the 05ac device vanish before `usb0` appears?);
- the real `launch.sh` → `start_carplay.sh` gap;
- that `mount(2)` binds work on the radio's root file system;
- the cable-plugged-mid-session order.

## 9. Risks for wired CarPlay, and how each is prevented

| # | Risk | Prevention | State |
|---|---|---|---|
| 1 | The wrapper cannot load the stock plug-in → Init returns -1 → no CarPlay at all until reboot | `wcpbind` binds only after it has bound the alias and read it back byte for byte. It checks the stock file's size and revision. It binds only before any process maps the plug-in. The wrapper retries the load at every Init, logs the error, and refuses to load itself. Recovery: reboot without the `launch.sh` line, or delete the `enable` file (UART). | [B] logic, car untested |
| 2 | A stale or forged flag turns a cable session wireless | The event is only *added*. Even then: it needs a fresh flag (≤ 60 s), a live pid, the Wi-Fi interface present, no `usb0` and no 05ac. A cable session has 05ac or `usb0` **[I]**. The 2nd-call rule matches stock. A spurious 0x1004 in a cable session would only start the AirPlay server earlier than the link-up would. | [B] |
| 3 | The relay (events=1) changes event delivery | Same thread, same arguments, called before return; costs one log line plus `fsync` per event. `events=0` gives the exact stock path. | [B] |
| 4 | The library set or symbol resolution in carplay_App/carplayd differs | Same `DT_NEEDED` order plus `libdl` (both already load it), only the 11 names exported, no constructor, same soname. Checked by `build.sh`. | [B] |
| 5 | A bind exists during an update → the wrapper ends up in `/opt/lib` (backup/restore) | `rcS` does not run `launch.sh` in update mode **[V]**. `wcpbind` also refuses when `flag.ini` says update. | [V] |
| 6 | Bind too late → mixed state | `wcpbind` refuses if any process maps the plug-in; the boot stays stock. | [B] logic |
| 7 | The stock plug-in's interposed `DeInit` call path | The handle is not wrapped, so a DeInit coming back from `libCarPlayPlatform` gets the stock handle unchanged. The wrapper holds no lock across forwarded calls. | [V] + [B] |
| 8 | Multiple device objects (a second IPC client) | Side table with 8 slots, keyed by the stock handle. Past 8: stock only, events not logged. | [B] |
| 9 | Not caused by the wrapper: our Wi-Fi interface's link events reach the stock netlink thread (any interface counts) | `wlan0` going RUNNING arms a stock 0x1004 for the next `CarPlayStart`. After the dongle is swapped for a cable, a stale "link up" could start the server before `usb0` links. The wrapper does not change this; it is stock behaviour with our dongle present. | [V], effect [I] |
| 10 | Logging slows the cable path | Plain forwarding lines: one unbuffered `write`, no `fsync`. 1 MiB cap. Decisions and events are `fsync`'ed: on a slow or failing **SD card** that would stall carplayd's device thread, so wired boots log to RAM (§5) and run.sh copies the log. If the card is missing, the log goes to `/tmp`. | [B]; SD timing [I] |
| 11 | `usb0` exists from boot (gadget loaded by `launch.sh`; its module has the `usb%d` name) | Then wireless never activates (safe side). Read the WCPTEST7 log first; the plug-in logs `usb0` and its state at every decision. | **likely**, [V]+[I] |

## 10. Files

- `plugin/wcpdev.c`: the wrapper.
- `plugin/wcpbind.c`: the bind tool.
- `plugin/wcp-radio-hook.sh`: the translator hook (flag and logs).
- `plugin/build.sh`: the ARM build and its checks.
- `plugin/test/`: the build-machine test (`stub_orig.c`, `harness.c`, `run_host_test.sh`).
- Build output (git-ignored): `build/plugin/`, in the `rcd330-build` volume.
- RE notes: `build/re/NOTES.md` ("dual-mode device plug-in"), with disassembly in `build/re/dis/devplugin/`.
