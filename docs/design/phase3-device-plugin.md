# Phase 3: the device plug-in (`libCarPlayPlatformDevice.so`)

What the radio's CarPlay software expects from `opt/lib/libCarPlayPlatformDevice.so` (software 5614,
CarPlay 210.81, file dated 15 May 2017, identified by its revision string).
Goal: write a C stand-in for the **emulator** that makes `carplayd` start its AirPlay server without a
cable. This file describes behaviour and interfaces only. The radio's binaries stay out of the repo.

Marks used below:
- **[V]** read in the radio's code (static reading, nothing run).
- **[I]** inference, not yet run anywhere.

## 1. Short answer

- The plug-in is small. In this "STDPlus" build most functions are stubs. The real work is one
  `system("ifconfig <if> up")` and one netlink thread that watches for "link running". **[V]**
- Events reach `carplayd` through **one callback**, passed to `CarPlayPlatformDeviceInit`.
  No globals or polling are used for this. `DeviceGetEvent` is a stub that returns 0. **[V]**
- On a fresh device the state machine starts in the **Activate** machine, state 2, not in "Connection".
  It skips USB attach, role switch and iAP2 entirely. **[V]**
- To get from `CarPlayStart` to "AirPlay server started", the plug-in only has to:
  1. return 0 from `Init`, `StartBonjour`/`StopBonjour` and `ActivateNetwork`;
  2. call the callback once with event **0x1004** ("network ready") after the second
     `ActivateNetwork(…, 1)`. **[V]**
- Nothing else is needed from the plug-in: no 0x1000 (attach), no role switch, no `Iap2AuthSuccess`.
  On the stock radio, iAP2 runs in `iap2d`/`carplay_App`, outside `carplayd`. **[V]** for `carplayd`;
  **[I]** for where iAP2 really happens.

## 2. Who calls what

```
carplay_App --TCP 3722, IPC "CarPlayCreate"/"CarPlayStart"--> carplayd
carplayd     -> libCarPlayDevice.so  (CarPlayDeviceCreate / Activate / Deactivate / Destroy)
libCarPlayDevice.so -> libCarPlayPlatform.so (same-name wrappers)
libCarPlayPlatform.so -> dlopen("libCarPlayPlatformDevice.so", RTLD_LAZY) + dlsym
plug-in -> callback(ctx, event, value) -> libCarPlayDevice state machine -> carplayd "Device Status"
```

- Only `libCarPlayDevice.so` imports the `CarPlayDevice*` and `CarPlayPlatformDevice*` functions.
  `carplayd` imports only `CarPlayDeviceCreate/Activate/Deactivate/Destroy`. **[V]** (checked every ELF file
  in the update.)
- Nothing in the update imports `get_uevent`, `open_uevent`, `CheckDeviceConnected`, `getNetworkInfo`,
  `IAP2_*`, `gbDeviceConnected` or `gbSendActivationEvent`. **[V]**

### The `libCarPlayPlatform.so` wrappers [V]

- `CarPlayPlatformDeviceInit` does `dlopen("libCarPlayPlatformDevice.so", 1)`. It then does
  `dlsym` on these 11 names and stores them in a table:
  `CarPlayPlatformDeviceInit`, `CarPlayPlatformDeviceDeInit`, `CarPlayDeviceGetInfo`,
  `CarPlayDeviceGetUSBMode`, `CarPlayDeviceSetUSBMode`, `CarPlayDeviceActivateNetwork`,
  `CarPlayDeviceStartBonjour`, `CarPlayDeviceStopBonjour`, `CarPlayDeviceOpenIAP2`,
  `CarPlayDeviceCloseIAP2`, `CarPlayDeviceSendRoleSwitchCmd`.
- If `dlopen` fails, or **any** of the 11 symbols is missing, the call logs an assert and returns -1.
  The stand-in must export all 11. `CarPlayDeviceGetType` is not looked up.
- After loading, it calls the plug-in's Init with the same 4 register arguments plus the 5th
  (stack) argument.
- The other wrappers pass every argument through unchanged. If the slot is NULL they return -1
  (`GetUSBMode` returns 0).
- **Bug:** the Bonjour slots are swapped. The wrapper `CarPlayDeviceStartBonjour` calls the plug-in's
  `CarPlayDeviceStopBonjour`, and the other way round. Both should return 0 in the stand-in.

## 3. Function by function

`h` is the plug-in handle. Callers treat it as an opaque pointer: they only pass it back. **[V]**

| Function | Arguments | Returns | What the stock plug-in does |
|---|---|---|---|
| `CarPlayPlatformDeviceInit` | `void **out`, `const uint8_t *cfg`, `const char *ifname`, `cb_t cb`, 5th arg on stack `void *ctx` | 0 OK; -4 out of memory; -1 `DeviceInit` failed | Allocates a handle. Copies `ifname` (or `"usb0"` if `ifname` is NULL, printing `usbIntError : Making usb0 as default`). Copies part of `cfg` if `cfg` is set (never read again). Stores `cb` and `ctx`. Starts the netlink thread (`getNetworkInfoSTDPlus`). Writes `*out = h`. |
| `CarPlayPlatformDeviceDeInit` | `h` | 0; -2 if `h` is NULL | Stops and joins the netlink thread (clears its running flag). Frees the handle. |
| `CarPlayDeviceGetInfo` | `h`, `uint32 unused`, `int *type_out`, `char *info_out` (128 bytes) | 0; -1 if `h` is NULL | `*type_out = 1` (if not NULL). Copies (`strncpy`, 128 bytes) an info string from the handle into `info_out`. **Nothing ever writes that string**, so the result is empty. It does **not** return the interface name. |
| `CarPlayDeviceGetUSBMode` | `h`, `uint32 unused` | always 2 | Calls the stub `DeviceGetUSBMode`, which returns 2. |
| `CarPlayDeviceSetUSBMode` | `h`, `uint32 unused`, `int mode` | 0 | Calls the stub `DeviceSetUSBMode` (returns 0), then `cb(ctx, 0x1002, 1)`. On failure it would send 0x1003 and return -151. No USB or `/proc` access. |
| `CarPlayDeviceActivateNetwork` | `h`, `uint32 unused`, `int on` | 0; -2 if `h` is NULL; -153 if `DeviceActivateNetwork` fails | See section 4. If `on` is set, runs `system("ifconfig <ifname> up")`. Nothing is done when `on` is 0. |
| `CarPlayDeviceStartBonjour` | `h` | 0 | Nothing. |
| `CarPlayDeviceStopBonjour` | `h` | 0 | Nothing. |
| `CarPlayDeviceOpenIAP2` | `h`, `uint32 unused`, `const char *strs[6]`, `void **iap2_out` | 0 | Does **not** touch iAP2. Sends `cb(ctx, 0x100a, 1)` ("identified"), then `cb(ctx, 0x1008, 1)` ("auth OK"). It does not write `*iap2_out`. |
| `CarPlayDeviceCloseIAP2` | `h`, `uint32`, `void *iap2` | 0 | Nothing. |
| `CarPlayDeviceSendRoleSwitchCmd` | `h` (other arguments unused) | 0 if the handle's `bDevConnectedFlag` is set, otherwise -156 | `bDevConnectedFlag` is only ever cleared (in Init). So the stock version **always fails** with -156. On success it would send `cb(ctx, 0x1001, 1)` and note that the command was sent. |

The `unused` second argument is the `value` of the event that started the device machine
(kept in the device object, see section 6). In the active flow it is 0.

### Callback type [V]

```c
typedef void (*cb_t)(void *ctx, uint32_t event, uint32_t value);
```

- `libCarPlayDevice` passes a small function that does
  `CarPlayDeviceSendEvent(ctx, event, value, 0)`. The last 0 means **asynchronous**: the event goes into a
  queue on the `DeviceSM` dispatch queue.
- So the plug-in may call `cb` from any thread, including from inside `ActivateNetwork` itself. The event is
  handled after the current handler returns and the state has changed.
- `ctx` is the `libCarPlayDevice` device object.

### Handle layout (stock, for reference only) [V]

The stand-in can use its own struct. Callers never look inside.

The stock handle holds: the netlink thread and its running flag; a "role switch command sent" flag and
`bDevConnectedFlag` (never set); the malloc'd interface name; a pointer passed to the `Device*` stubs (never
set); the 128-byte info/serial string returned by `GetInfo` (never written); `ctx` and the callback `cb`;
two mutexes (USB, iAP); the copy of part of `cfg`; the `DeviceInit` object (4 bytes, value 1); and a copy of
three constants `{1, 100, 1}` (meaning unknown).

## 4. Network activation, netlink and the two globals [V]

`ActivateNetwork(h, x, on)`:

1. Prints `Sending Device Activate 370:CarPlayDeviceActivateNetwork`.
2. Calls `DeviceActivateNetwork`. If `on` is set, it builds `"ifconfig " + ifname + " up"` in a
   100-byte buffer and calls `system()`. This is the only `system()` call in the plug-in.
3. Updates a static call counter `n` (0 on the first call):
   - `on` and `n > 0`: `gbSendActivationEvent = 1`.
   - not `on` and `n > 0`: `gbSendActivationEvent = 0`.
   - `n == 0`: no change. The first call (made inside `CarPlayDeviceCreate`) never arms the event.
4. If `gbDeviceConnected` and `n > 0` and `on`: `cb(ctx, 0x1004, 1)` straight away.
5. `n++`, return 0.

Netlink thread `getNetworkInfoSTDPlus`:

- It opens `socket(AF_NETLINK, SOCK_RAW, NETLINK_ROUTE)`, non-blocking, and binds to groups 0x111
  (`RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV6_IFADDR`). It reads every 100 ms while its running flag is set.
- `RTM_NEWLINK` with `IFF_RUNNING` (0x40) in `ifi_flags`: logs `Interface <ifname> is Link Up`. It then
  **blocks** (polls every 100 ms) until `gbSendActivationEvent != 0`. Then it calls `cb(ctx, 0x1004, 1)` and
  sets `gbDeviceConnected = 1`.
- `RTM_NEWLINK` without `IFF_RUNNING`: logs "Link Down" and sets `gbDeviceConnected = 0`.
- **It does not check which interface the NEWLINK is for.** Any interface going up or down counts.
- `RTM_NEWADDR` (IPv6 on our interface) and `RTM_DELADDR`: only logged. No callback.
- If the socket or bind fails: `cb(ctx, 0x1005, 1)` (network error), then the thread ends.

So the names are misleading:
- `gbDeviceConnected` means "some link went RUNNING after activation". It does not mean "USB device
  attached".
- `gbSendActivationEvent` means "`carplayd` asked for the network".

The older `getNetworkInfo` reacts to an IPv6 address instead. It is exported but not used.

## 5. Dead code: uevents and USB detection [V]

These are present and exported, but nothing calls them (no call sites in the plug-in, no importers in
the update):

- `open_uevent`: a `NETLINK_KOBJECT_UEVENT` socket.
- `get_uevent(fd, ?, char *serial_out)`: parses `ACTION=`, `DEVPATH=`, `DEVTYPE=`, `PRODUCT=`
  and so on. Returns:
  - **0x1000** for `add` of a `usb`/`usb_device` whose `PRODUCT` contains `5ac` and `12a8`. Apple's USB ID
    05ac:12a8. It also reads `/sys<DEVPATH>/serial` into `serial_out`.
  - **0x1001** for `remove` of that device, or of a DEVPATH containing `ipodout`.
  - **0x1002** for `add` of `ipodout` (the role-switched gadget).
- `CheckDeviceConnected`: scans `/sys/bus/usb/devices/*/idVendor` and `idProduct`, and reads
  `serial`.
- `IAP2_IdentificationEnded/AuthenticationEnded` (would send 0x100a/0x100b and 0x1008/0x1009) and the
  `…Started` stubs.

These codes show what the events mean (0x1000 attach, 0x1001 detach, 0x1002 role switch done). But the
stock 5614 plug-in never sends 0x1000. The real USB detection and role switch are elsewhere:
- `opt/connect_mgr` contains `add@/devices/virtual/ipodout/ipodout0` and "Detected iOS roleswitch". **[V]**
  (strings only)
- `carplay_App` contains "Creating ipodout node". **[V]** (strings only)
- `carplay_testmode.sh` writes `/proc/driver/usbroleswitch/0/mode` and loads `g_iap_ncm.ko`. **[V]**

## 6. `libCarPlayDevice.so`: the state machine

### Create, Activate, Deactivate, Destroy [V]

`CarPlayDeviceCreate(dev **out, params *p, cbs *c)`:
- Allocates a device object.
- Keeps the callbacks `{ctx, statusCb, iap2Cb}`.
- Retains six identity strings from the parameters, used only by `OpenIAP2`.
- Sets the start state: **state 2, machine 3 (Activate)**.
- Calls `CarPlayPlatformDeviceInit` with the configuration data, the interface name from the parameters, an event
  forwarder and the device object.
- Calls `CarPlayDeviceStartBonjour(h)`. This reaches the plug-in's Stop because of the swap.
- Calls `CarPlayDeviceActivateNetwork(h, 0, 1)` (the start event's value, 0 here). This is the first call, so it runs
  `ifconfig up` but does not arm 0x1004.
- If any of these returns non-zero, Create fails and destroys the device.

Other entry points:
- `CarPlayDeviceActivate(dev)` sends event **1**, asynchronously (queued).
- `CarPlayDeviceDeactivate(dev)` sends event **2**, synchronously (`dispatch_sync_f`).
- `CarPlayDeviceDestroy` calls `ActivateNetwork(h, x, 0)`, then `StopBonjour` (reaches the plug-in's
  Start), then `CarPlayPlatformDeviceDeInit`.

Handler lookup (`CarPlayDeviceStateHandler`):
- It uses `gasStateMachine[machine][state]`, an array of `{event, fn, nextState, nextMachine,
  timerList}`. The list ends at event 0.
- Events not in the list are **dropped**.
- The next state is set **even if the handler returns an error**. The error is only logged:
  `[%d]State [%d]Event handler error: %d`.

### Event numbers

| Event | Meaning (from code and log strings) | Sent by |
|---|---|---|
| 0x0001 | Activate | `CarPlayDeviceActivate` (`carplayd`) |
| 0x0002 | Deactivate | `CarPlayDeviceDeactivate`, `Disconnected()` |
| 0x1000 | USB device attached | (plug-in: never) / IAP2 retry path |
| 0x1001 | detached; in the role switch machine also "role switch command sent" | plug-in (`SendRoleSwitchCmd`) |
| 0x1002 | role switch done | plug-in (`SetUSBMode`), role switch handler |
| 0x1003 | role switch failed | plug-in |
| **0x1004** | **network ready** | **plug-in (netlink thread or `ActivateNetwork`)** |
| 0x1005 | network error | plug-in (netlink thread) |
| 0x1006, 0x1007 | role switch timeouts (timers 1 and 3, 1000 ms) | timers |
| 0x1008 / 0x1009 | iAP2 auth OK / failed | plug-in (`OpenIAP2`) |
| 0x100a / 0x100b | iAP2 identification OK / failed | plug-in (`OpenIAP2`) |
| 0x100c | identified (internal) | a state handler (SM2) |
| 0x100d | start role switch (internal) | a state handler (SM0), timer 4 |
| 0x100e | open iAP2 (internal) | a state handler (SM1) |
| 0x100f–0x1012 | retry and failure timers | timers 2/4/5/6/7 |

### Machines and states [V]

- **SM0 Connection.**
  - s0: 0x1000 → `GetInfo`, check type 1..3, then send 1. Go to s1.
  - s1: 1 → send 0x100d. Go to SM1 s0.
  - s2 and s3: idle and wait states for detach.
- **SM1 RoleSwitch.**
  - s0: 0x100d → `SendRoleSwitchCmd` (type 1). Go to s1, start timer 1.
  - s1: 0x1001 → `GetUSBMode`. Mode 2 → send 0x1002; mode 1 → `SetUSBMode(2)`. Go to s2.
  - s2: 0x1002 → send 0x100e. Go to SM2 s0.
  - s3: retry state.
- **SM2 IAP2.**
  - s0: 0x100e → `OpenIAP2(h, x, strs[6], &dev->iap2)`.
  - s0: 0x100a → send 0x100c. Go to SM3 s0.
  - s0: 0x1008 → `Iap2AuthSuccess`.
  - s1 to s3: failure and retry states.
- **SM3 Activate.** This is the only machine used by the stock flow.

| SM3 state | Event | Handler | Next |
|---|---|---|---|
| **s2 (start)** | 1 | log `Activate`, `ActivateNetwork(h, x, 1)` | s0 |
| s2 | 0x1001 | `Disconnected` | SM0 s2 |
| s0 | **0x1004** | `statusCb(ctx, 3, 0)` | **s1** |
| s0 | 0x1005 | `statusCb(ctx, 4, 0)` | s0 |
| s0 | 0x1008 | `Iap2AuthSuccess`: `iap2Cb(ctx, dev->iap2)` | s0 |
| s0 | 0x100c | `statusCb(ctx, 1, <device info string>)` | s0 |
| s0 | 1 | the Activate handler again | s0 |
| s0 | 2 | `Deactivate`: `ActivateNetwork(h, x, 0)`, and the USB/iAP2 cleanup only if type is 1 | s2 |
| s0 | 0x1001 | `Disconnected`: stop timers, send 2, `statusCb(ctx, 2, 0)` | SM0 s2 |
| s1 (active) | 2 | `ActivateNetwork(h, x, 0)` | s2 |
| s1 | 0x1001 | stop timers, `statusCb(ctx, 2, 0)` | SM0 s2 |
| s1 | 0x1005 | `statusCb(ctx, 4, 0)` | s0 |

- 0x1004 has no entry in s2. So a 0x1004 that arrives before `CarPlayDeviceActivate` is lost. That is
  why the stock plug-in only arms it after the second `ActivateNetwork` call.
- The device's type and info string are only filled by `GetInfo` in SM0. In the SM3 flow they stay 0.
  So the `Deactivate` cleanup skips `GetUSBMode`, `SetUSBMode` and `CloseIAP2`.

## 7. `carplayd` side [V]

- IPC `CarPlayCreate` from the client (`carplay_App` via `libCarPlayClient`, TCP 3722) carries a plist.
  The CFString key `accNetworkInterface` (log: `Fetched Plist Data - accessory intefaceName`) becomes the
  interface name.
- The create function:
  - calls `CarPlayDeviceCreate(&ctx->device, params, {ctx, statusCb, iap2Cb})`;
  - then calls `AirPlayReceiverServerCreate(&ctx->server)`;
  - then sets the server property `interfaceName` to the same string.
- **The caller chooses the interface, not the plug-in.**
- `statusCb` (`_CarPlayDeviceStatusChanged`): puts `{carplayHandle, status, serialNum}` in a dict
  and handles it on carplayd's queue:
  - logs `Device Status: %d`;
  - status **3**: `AirPlayReceiverServerControl(server, 1, "startServer", …)`. If carplayd's start flag
    is set, this runs in a new thread that then runs `CFRunLoopRun` and sends `stopServer` when
    it returns. It then marks the server as running;
  - status **2 or 4**: fails or cleans up the pending start request;
  - it always forwards `(status, serialNum)` to the client (IPC "Device Status Changed").
- `iap2Cb`: forwards `{carplayHandle, iap2Handle}` to the client (IPC "IAP2 Session").
  It is only reached if the plug-in sends 0x1008.
- CarPlayStart:
  - calls `CarPlayDeviceActivate`;
  - starts a timer of about 30 s (1 s leeway);
  - in synchronous mode it waits on a semaphore until the session is created or fails.
  - The meaning of the timer is not traced. **[I]** It looks like a start timeout.
- CarPlayStop stops the server and calls `CarPlayDeviceDeactivate`.

## 8. What a stand-in must do

Minimum for "AirPlay server started" in the emulator. **[I]** for the whole flow, built from **[V]**
pieces.

| Function | Stand-in behaviour |
|---|---|
| `CarPlayPlatformDeviceInit(out, cfg, ifname, cb, ctx)` | malloc a handle; keep `cb`, `ctx` and `ifname` (default `"usb0"`); `*out = h`; return 0. No thread is needed. |
| `CarPlayPlatformDeviceDeInit(h)` | free; return 0. |
| `CarPlayDeviceActivateNetwork(h, x, on)` | Count the calls. If `on` and this is **not the first** call, call `cb(ctx, 0x1004, 1)`. Optionally do the same as the stock code (`ifconfig <if> up`). Always return 0. |
| `CarPlayDeviceStartBonjour` / `StopBonjour` | return 0. |
| `CarPlayDeviceGetInfo(h, x, int *type, char *info)` | `*type = 1`; copy a short string (for example a fake serial) into `info`; return 0. Not used in the SM3 flow. |
| `CarPlayDeviceGetUSBMode` | return 2. |
| `CarPlayDeviceSetUSBMode` | `cb(ctx, 0x1002, 1)`; return 0. |
| `CarPlayDeviceSendRoleSwitchCmd` | `cb(ctx, 0x1001, 1)`; return 0. Unlike the stock code, this one should work. |
| `CarPlayDeviceOpenIAP2(h, x, strs, out)` | Like the stock code: `cb(0x100a)`, `cb(0x1008)`; set `*out` to a non-NULL dummy if `carplay_App` needs an iAP2 handle; return 0. |
| `CarPlayDeviceCloseIAP2` | return 0. |

The stand-in must:
- export all 11 names;
- be built for ARM EABI soft-float against glibc 2.13;
- be loadable by name `libCarPlayPlatformDevice.so` from the library path (`/opt/lib`).

Optional, to test unplug: call `cb(ctx, 0x1001, 1)` (in SM3 that means "disconnected" and leads to
status 2). Do **not** send it while the role switch machine is active, because there it means
"command sent".

Expected log line in `carplayd` when it works:
`[Event=1004 in State=0 in StateMachine=3]`, then `Device Status: 3`.

### Possible shortcut without a stand-in [I]

With the stock plug-in, any `RTM_NEWLINK` with `IFF_RUNNING`, on **any** interface, after
`CarPlayDeviceActivate`, makes the netlink thread send 0x1004. For example, bring a dummy interface up
after CarPlayStart. A link-up between Create and Activate also works: the thread waits for
`gbSendActivationEvent` and fires as soon as Activate sets it. Worth one try in the emulator before
writing the shim.

## 9. Still needed after "network ready"

- From the plug-in: nothing more for the server to start. **[V]**
- From the client side, `carplayd` needs the IPC calls `CarPlayCreate` (with `accNetworkInterface`)
  and `CarPlayStart`, either from `carplay_App` or from our own client linked against
  `libCarPlayClient.so`. **[V]** for the message names; **[I]** for the exact plist contents.
- `Iap2AuthSuccess` (0x1008) is **not** needed in the SM3 flow. In this build it can only come from the
  plug-in's own `OpenIAP2`, not from `iap2d` (`/tmp/RPCSocket`) or `carplay_App`. **[V]**
- On the real radio, iAP2 authentication and the USB role switch are probably done by
  `carplay_App`/`iap2d`/`connect_mgr` before `carplay_App` sends CarPlayStart. **[I]** Not traced.

## 10. Open questions

- Which AirPlay port opens after `startServer`. It is not in these files; look in `libAirPlay.so` or
  watch it in the emulator.
- The exact plist keys and types of IPC `CarPlayCreate`/`CarPlayStart`. Only `accNetworkInterface` and
  the delegate data were traced.
- What the part of `cfg` that the plug-in copies holds. It never reads the copy.
- Where `carplay_App` gets the interface name. It logs `InterfaceName = %s`, but the value is not a
  literal in the binary.
- What the 30 s timer in CarPlayStart does when it fires.
- Whether `mdnsd`/`libdns_sd` must be running for `AirPlayReceiverServerControl(startServer)` to succeed.

## 11. Client side (libCarPlayClient)

The test client is `test/full-emulator/phase3/cpclient.c`. Its header, `cpclient.h`, declares the
client functions and the structures they take. `build_client.sh` builds it, in the container, into
`build/phase3/cpclient`. This section describes what the fields and callbacks mean; the exact memory layout is
only in the header.

### Transport [V]

- `CarPlayCreate` itself does `IPCClientCreate` and `IPCClientStart` from `libAirPlaySupport.so`, which
  connects to TCP 127.0.0.1:3722. Nothing has to happen before Create.
- If the connection fails, Create returns -1 and the library logs `[CPIPCClient] status: -1`. This was
  seen under qemu-user with the radio's own glibc and no server.
- Requests are binary plists, sent with a synchronous reply. Opcodes: 10001 Create, 10002 Start,
  10003 Stop, 10008 Destroy.
- `carplayd` calls back with opcodes 20000–20012.
  - The library runs each callback on its own dispatch queue ("ClientCallback").
  - The caller needs no CFRunLoop and no `dispatch_main`. `carplay_App` imports neither.
- `libCarPlayClient.so` does not list `libAirPlaySupport.so` as NEEDED, but uses its IPC, CF and
  dispatch functions. A client must link it explicitly.

### `CarPlayInfoInit` and the `accInfo` keys [V]

`CarPlayInfoInit` fills the info structure with defaults. `CarPlayCreate` sends one `accInfo` key per field.

| Key | Type | carplay_App value |
|---|---|---|
| accPlatform | data + length | "AirPlayVirtualTouchScreen", 25 |
| accConfigFile | string | — |
| accBluetooth | list of 6-byte addresses | 1 address |
| accName | string | name, upper-cased |
| accModel | string | |
| accFirmware | string | |
| accHardware | string | |
| accManufacturer | string | |
| accSerial | string | |
| accUniqueId | 6-byte data | NULL |
| accOemIcon | list of icons (`accOemIconInfo` + `accOemIconPath`) | 1 icon, 104×104 |
| accOemIconLabel | string | "Volkswagen" or "Skoda" |
| accOemIconEnabled | bool | 1 |
| accOSInfo | string | "LINUX_3.0.10_ARM" |
| accRightHandMode | bool | |
| **accNetworkInterface** | string, skipped if NULL | **NULL** |
| accSettingsIcon | string | NULL |
| accScreenParams | 16 bytes | 480, 800, 85, 142, 60, 0, 1 |
| accLimitedUI | bool | 0 |
| accLimitedUIElements | number | 0 |
| accHIDLanguages | list of strings | — |
| accInputMask | number | 0x3a (default 0x12) |
| accTouchInfo | 16 bytes | |
| accKnobInfo | 8 bytes | NULL |
| accPlayKeysInfo | 12 bytes | |
| accTelKeysInfo | 12 bytes | |
| accTouchpadInfo | 24 bytes | NULL |
| accHIDGenericInfoArray | list of HID devices | 1 (a 57-byte HID descriptor) |

- **`carplay_App` sends no interface name** (it leaves the field NULL).
  - `carplayd` accepts a missing key.
  - So on the stock radio the plug-in gets NULL and falls back to `usb0`.
  - This answers the section 10 question "where `carplay_App` gets the interface name": it does not; its
    log line prints `(null)`.
- The meanings of the screen fields come from key names only. **[I]**
- Other `carplay_App` values: "VW MQB", "MIB2-G", "9976", "007", "123456". These are only
  used when its own config leaves the fields empty.

### Delegate (third argument of Create) [V]

The delegate holds a context, passed back as the first argument of every callback, and 12 callback slots:

| Callback | Opcode | Arguments after ctx | carplay_App |
|---|---|---|---|
| device status changed | 20001 | `int status` (accStatus), `const char *serial` (accSerialNum, may be NULL) | **NULL** |
| iAP2 session | 20002 | `u32 iap2handle` | set |
| set input mode | 20003 | `const void *` (12 bytes, accHIDInputMode) | **NULL** |
| disable Bluetooth | 20004 | `const uint8_t addr[6]` | set |
| resource request | 20005 | `int resource` (1 screen, 2 audio), `int requestType`; **returns int**, passed back unchanged. **1 = grant now, anything else = not now** (corrected in step 3b, see below) | screen: returns 0, grants later with `CarPlayAvailableResource`; audio: returns 1 |
| resource changed | 20006 | `int screenEntity`, `int audioEntity` | set |
| app state changed | 20007 | `int appState`, `int entity`, `int speechMode` | set |
| native UI launch | 20008 | — | set |
| duck audio | 20010 | `int durationMs`, `int volumedB` | set |
| unduck audio | 20011 | `int durationMs` | set |
| notification | 20009 | `int notify`, `p1`, `p2`, `p3` (p3 on the stack) | set |
| get platform info | 20012 | `int resource`, `void *data`, `u32 len`; the buffer is sent back as the reply | set |

- Create sends `accDelegateInfo`: the client id and one "slot present" flag per callback.
  - `carplayd` installs a forwarder only for the slots that are flagged.
  - The library only ever sets those flags and never clears them. For NULL slots, the stock
    client therefore sends whatever happened to be in that memory.
  - This is harmless, because the library checks every slot for NULL before calling it.
- Because the device-status slot is NULL in `carplay_App`, **the stock app never sees "Device Status: 3"**. `cpclient` fills
  all 12 slots by default; `-c` gives the stock pattern.
- `*handle_out` must be NULL before Create, or Create returns -100.
- The handle is opaque to callers.

### CarPlayStart(handle, start*, done, userData) [V]

If the start pointer is NULL, no `accInfo` is sent. Otherwise one key per field:

| Key | Type |
|---|---|
| accNightMode | int |
| phoneAppState | bool |
| turnbyturnAppState | bool |
| accSpeechMode | int |
| accAudioTransfer, accAudioTransferInfo | int, three ints (sent only if both are set) |
| accScreenTransfer, accScreenTransferInfo | int, three ints |

- `carplay_App` normally sends night mode from its state, 0/0/0, audio 1 `{1,1,1}`
  and screen 1 `{1,1,1}`.
  - In standby, RVC or mute it sends 3 with `{2,0,3}` / `{2,0,2}`.
  - 1 = Take, 3 = Borrow (carplayd log strings, step 3b). **[V]** The 12-byte info is the same
    `{priority, takeConstraint, borrow/unborrowConstraint}` triple as in `CarPlayAcquireResource` (below).
- `done` and `userData` travel as int64 `accCallback` / `accUserData`.
  - When the start finishes, `carplayd` sends opcode 20000 carrying `userData`, the status and `done`.
  - The library calls `done(userData, status, blob)`.
  - If `done` is 0, `carplayd` takes another branch with no completion. This is probably the
    synchronous mode of section 7. **[I]**
- The return value is `AccRetStatus` from `carplayd`'s reply (0 = OK), or -1 on an IPC error.
- `CarPlayStop(handle)` and `CarPlayDestroy(handle)` take only the handle.

### Expected cpclient output (with the stand-in plug-in) [I]

1. `CarPlayCreate -> 0`.
2. After `-w` seconds (default 3), `CarPlayStart -> 0`.
3. `CB deviceStatusChanged … status=3 (NETWORK READY …)`. This is when `carplayd` runs `startServer`.
4. `CB start completion … status=0`.
5. Possibly resource-request or platform-info callbacks.

A line `alive: …` repeats every 10 s.

### Resources and the screen grant (step 3b) [V], [emulator]

Read in `carplayd`, `libCarPlayClient.so`, `carplay_App` and `libAirPlay.so`; tried in run 11 (see
`phase3-airplay-server.md` §11). Declarations are in `test/full-emulator/phase3/cpclient.h`.

**Values.**

- Resource: 1 screen, 2 main audio.
- Transfer type: 0 None, 1 Take, 2 Untake, 3 Borrow, 4 Unborrow.
- Priority: 1 NiceToHave, 2 User.
- Constraint: 1 Anytime, 2 User, 3 Never.
- Entity, in `resourceChanged`: 0 none, 1 controller (the iPhone), 2 accessory.
- Resource state, inside `carplayd` and `libAirPlay`: 0 means CarPlay may use the resource, 1 means the accessory uses it.

**`CarPlayStart`.**

- `screenTransfer`/`accAudioTransfer` 1 or 3: the accessory starts as owner. The entity is 2 and the state is 1.
- Any other value: the iPhone starts as owner. The entity is 1 and the state is 0.
- `carplay_App` sends 1, so at the start the radio owns the screen and main audio.

**The phone asks for the screen** (its `modesChanged` gives screen to the controller while the accessory holds it).
What `carplayd` does:

1. `getPlatformInfo(1)`.
2. Its "screen request pending" flag is set.
3. The delegate's `resourceRequest(1, -1)`.
   - Return **1**: granted at once (state 0, entity 1).
   - Return **anything else**: the request stays pending until the client calls `CarPlayAvailableResource(h, 1)`.

`carplay_App` returns 0. It posts a state-machine event, which makes the HMI switch to the CarPlay page. On
`CMD_CPS_HMI_SUCCESS` it calls `CarPlayAvailableResource(VIDEO)`.

**Audio.**

- The phone's `modesChanged` with main audio = controller is granted **without** asking the client.
- An audio stream's own request at RECORD (`resourceRequest(2, audioType)`, audioType 1 = default) needs the return
  value **1**. Otherwise AirPlay gets −6721 and the request stays pending.
- `carplay_App` returns 1 here, after the HMI has released audio.

**Client calls** (all return −103 while no AirPlay session runs, tracked by a carplayd flag):

| Call | Op | Accepted | Effect |
|---|---|---|---|
| `CarPlayAcquireResource(h, res, type, const int32 c[3])` | 10054 | type 1 Take or 3 Borrow; `c` = {priority 1..2, take 1..3 (0 for Borrow), borrow/unborrow 1..3}, or NULL for defaults | `changeModes` to the phone (Take: `transferPriority`, `takeConstraint`, `borrowConstraint`); state becomes 1 when the phone confirms |
| `CarPlayReleaseResource(h, res, type)` | 10055 | type 2 Untake or 4 Unborrow | `changeModes` to the phone (only `resourceID`, `transferType`) |
| `CarPlayAvailableResource(h, res)` | 10059 | res 1 or 2 | grants a pending phone request (async in carplayd) |
| `CarPlayAppLaunch(h, appType or NULL, done, userData)` | 10005 | — | `requestUI` to the phone (carplay_App: all NULL) |

`carplay_App`'s calls (from its log strings):

- VIDEO Take {2,2,1} on `CMD_HMI_EXIT_CARPLAY`.
- VIDEO/AUDIO Borrow {2,0,3} in standby, RVC or mute.
- Unborrow when the resource is available again.
- `CarPlayAppLaunch` with "unborrow screen + requestUI" when CarPlay is launched.

### Still open (client side)

- Whether `carplayd` cares about the order or the delay between Create and Start.
- What the three ints of the transfer info mean. **Answered in step 3b**: {priority, take constraint, borrow constraint}.
- Whether any callback arrives before an iPhone connects.
- Whether `startServer` succeeds with interface `lo`.

## 12. carplay_App and the VMF bus (step 3c)

Software 5614. **[V]** = read in the radio's code, **[E]** = seen in the emulator (runs 12–21), **[I]** =
inferred. Results and screenshots: `phase3-airplay-server.md` §12.

### VMF (`/opt/vmf`, client `libvmf_client.so`) [V], [E]

- Packet: 26-byte header, byte 0 = 2 (basic message), 0x14 = group, 0x15 = message id, u16 LE payload length
  at 0x18, payload from 0x1a. carplay_App/HMI messages carry 4 payload bytes.
- Calls: `nw_vmf_connect(name, 0, 0, 100, 1024)` → handle; `nw_vmf_register_msg_group(h, n, groups)`;
  `nw_vmf_send_basic(h, pkt)`; `nw_vmf_receive(h, pkt, size)`; `nw_vmf_disconnect(h)`. The library uses
  `librt`/`libpthread` without listing them (link them yourself).
- A group goes to **every** client that registered it [E]: a spy sees the traffic and the real receivers
  still get theirs; anyone can send as "the HMI".
- Groups: **129** HMI → carplay_App; **195** carplay_App → HMI (194 other carplay_App → HMI); **215**
  pwr_agent → carplay_App (200 start, 217 health check); connect_mgr sends 200, 201, 140 [V]; the HMI's
  App-Connect page logs group **114** [E]. `connect_mgr` → HMI **200:1** (device added/removed) and **201:8**
  (iOS link step) decide whether the HMI keeps the CarPlay page; `media` → `connect_mgr` **202:2** carries
  the iAP2 step results [V]. Payloads: `phase3-airplay-server.md` §13.

### HMI → carplay_App, group 129 (message id → carplay_App event) [V], [E]

| id | name (carplay_App log) | event / effect |
|---|---|---|
| 1 | HMI_CARPLAY_REQ_START_CARPLAY | 16; ignored in DISCONNECTED and CONNECTED [E] |
| 2 | REQ_RELEASE_SCREEN | 17 → `CarPlayAcquireResource VIDEO TAKE` (car takes the screen) [E] |
| 3 | REQ_ACQUIRE_SCREEN | 23 |
| 4 | RES_RELEASE_SCREEN | data[0] 0 → 18 (→ `CarPlayAvailableResource` VIDEO) [E], 1 → 19 |
| 5 | RES_ACQUIRE_SCREEN | 25 / 26 |
| 11 | NOTIFY_RESOURCE_NOW_AVAILABLE | 33 |
| 13 | accessory info reply (64 bytes: "5614", "VW370", "VW PQ") | 45 [E] |
| 14 | NOTIFY_CONNECTED | 1: DISCONNECTED → CONNECTED [E]; ignored in BG [E, run 19] (ACTIVE not tried) |
| 15 | NOTIFY_DISCONNECTED | 4 → `CarplayStop`, → DISCONNECTED [E] |
| 18 | standby | data 0 → 51 STANDBY_MODE_ON [E, bad boot only] |
| 19 | heartbeat, every second | — |
| 20 | REQ_ESTABLISH_CARPLAY | 60: CONNECTED → `CarPlayStart` → STARTING [E] |
| 23 | resume | 77 |
| 6, 7, 21, 22 | (not named here) | 20, 27, 73, 76 |

### carplay_App → HMI, group 195 (seen) [E]

16 version request ("210.81") at start; 22 initialisation complete; 9 REQ_RELEASE_AUDIO (data 1); 13 alt
audio start; 21 RES_ESTABLISH_CARPLAY (data 1); 5 REQ_RELEASE_SCREEN; 4 RES_START_CARPLAY; 14, 7, 18 at
session close (main audio stop, alt audio stop, session closed [I] from the log order); 2 NOTIFY_DISCONNECT. carplay_App never sends a
"start CarPlay" request to the HMI by itself.

### carplay_App states [V], [E]

DISCONNECTED 0, CONNECTED 1, STARTING 2, ACTIVE 3 (CarPlay owns the screen), BG 4 (session up, car owns the
screen), STANDBY 6. DISCONNECTED accepts events 1, 25, 28, 32, 33, 44, 45, 51, 52; CONNECTED accepts 4, 60,
32, 33, 51, 52 [V].

### carplay_App towards carplayd [E]

- At start: `CarPlayCreate` with no network interface (device plug-in gets `usb0`) and `ActivateNetwork(…,1)`
  call 1. On 129:20: `CarPlayStart` → `ActivateNetwork` call 2 (devshim sends 0x1004 here).
- It answers the screen request with "wait", asks the HMI (195:5), and calls `CarPlayAvailableResource`
  (VIDEO) after 129:4 data 0, as §11 described for the client ABI.
- The stock start (`start_carplay.sh`, run by `pwr_agent`) runs `iap2d`, `carplayd`, `carplay_App` from
  `/opt` [V].
