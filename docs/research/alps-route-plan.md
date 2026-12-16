# The Alps route: wireless CarPlay's Bluetooth start over the radio's own Bluetooth

Implementation plan, 15 Dec 2026. Nothing here is built. Nothing has run on a radio.
It builds on [alps-bluetooth-research.md](alps-bluetooth-research.md) (two rounds of static research) and on one
native-emulator boot made for this plan.

Marks: **[V]** = read in the radio's code or data; **[E]** = seen in our emulator; **[P]** = seen by another public
project with a real iPhone; **[I]** = inferred; **[A]** = assumed, not checked.

## 1. Summary

**Goal.** Today the USB dongle does two jobs: Wi-Fi (the CarPlay session) and Bluetooth (the start: pairing, iAP2,
Wi-Fi handover). The Alps route moves the Bluetooth start onto the radio's own Bluetooth module (Alps C210). The dongle
then only gives Wi-Fi.

**Why:**
- One Bluetooth car on the iPhone, not two. Calls, music and CarPlay all belong to the same car entry.
- Any Wi-Fi-only stick will do (cheaper and smaller, e.g. RTL8811CU, which our driver already lists).
- No dongle Bluetooth: no Linux Bluetooth stack to load, no pairing agent, and no Bluetooth/Wi-Fi sharing one antenna
  on a combo chip.

**How (one paragraph).**
1. The radio's Bluetooth program already offers Apple's iAP2 serial service on the Alps module **[V]**.
2. It passes the iPhone's iAP2 bytes over the radio's message bus to the media program **[V]**. Any program on the bus
   can read them and send replies **[V]**.
3. `wcpd` reads and answers them through our existing bus helper. A small hook inside the media program keeps the
   media program from answering the same link while `wcpd` owns it.
4. From the Wi-Fi handover on, everything is today's translator path, unchanged.

**Verdict: feasible in principle. Confidence that it works end to end, given the dongle route works: about 40–50 %
(judgment).** Two car-only unknowns decide most of it:
- whether the iPhone opens iAP2 to the radio by itself at every start;
- whether iOS offers wireless CarPlay when the Bluetooth side cannot carry the wireless-CarPlay marker that dongles
  put in their Bluetooth advertisement.

A third one comes from boot order: the iPhone opens iAP2 seconds after power-on, long before `wcpd` runs. The plan
holds that link for `wcpd` (§3.2), but whether the iPhone still answers late is unknown.

A zero-code car check (Phase 0) answers the first, mostly, before any building.

**Effort: about 3–4 weeks of work plus 2–4 car runs (judgment).** The dongle route stays the default until the Alps
route has passed at the car.

## 2. Architecture

### Before (today, dongle Bluetooth)

```
 iPhone ──BT (pair, iAP2 RFCOMM)──► dongle BT ─► Linux BT stack ─► wcpd (iAP2: auth via direct chip read,
   │                                                                     identify, Wi-Fi handover)
   │                                                                       │
   └──Wi-Fi (AirPlay, encrypted)──► dongle Wi-Fi ─► hostapd ─► wcpd translator ──TCP──► carplayd ─► screen/audio
                                                                    │
                                                                    └─ VMF bus (wcp-vmf) ─► HMI / connect_mgr

 iPhone ──BT (calls, music)──► Alps module ─UART─► bt ─VMF─► HMI, audio      (separate car entry on the phone)
                                                    └─VMF─► media (iPod over BT, stock)
```

### After (Alps route)

```
 iPhone ──BT (calls, music, iAP2 SPP)──► Alps module ─UART─► bt ──VMF──┬─► media  [hook: deaf to the iAP2 link
                                                                       │           while wcpd owns it]
                                                                       └─► wcp-vmf ─► wcpd (iAP2 over VMF:
                                                                                      auth via mfid, identify,
                                                                                      Wi-Fi handover)
                                         wcpd ──VMF "send SPP data"──► bt ─► Alps ─► iPhone
   │
   └──Wi-Fi (AirPlay)──► Wi-Fi-only stick ─► hostapd ─► wcpd translator ──► carplayd   (unchanged)
                                                           └─ VMF ─► HMI: CarPlay launch → drops HFP,
                                                                     closes the iAP2 link, sets the CarPlay audio mode
```

What does not change:
- the translator, the dual-mode plug-in and the cable path;
- `bt` itself (no VW file is replaced);
- the stock step-aside, fired by the HMI.

## 3. The open gaps, answered as far as possible

### 3.1 Does the iPhone open the iAP2 link to the car by itself? (gap 1)

**Known:**
- **The radio's Bluetooth program cannot dial the phone's iAP2 service.** It only accepts a link the phone opens,
  and only one at a time **[V]**. The stock iPod-over-Bluetooth feature therefore relies entirely on the iPhone
  opening iAP2 by itself. VW shipped it, and the iAP UUIDs are registered at every start **[V]**. So the radio's makers
  expected iPhones to do this **[I, strong]**.
- **A public project's log with a real iPhone shows it:** right after pairing and an SDP lookup, the iPhone opened the
  RFCOMM link to the accessory's iAP2 channel itself **[P]**. That accessory also set a hands-free class of device
  and a Bluetooth advertisement (EIR) with the iAP2 UUID plus a wireless-CarPlay marker UUID.
- **Our dongle route dials.** A comment in the code `wcpd` inherits says a manual Bluetooth connect was needed at
  each start. That is a report of unclear origin, not something we saw. The dongle offers only iAP2, not hands-free,
  so iOS would have no reason to reconnect it by itself **[I]**.
- **The Alps module's advertisement is the module's own.** No program on the radio sets it, and the CarPlay marker
  UUID is in neither the module firmware nor any radio program **[V: byte search]**. The SDP record does carry the
  iAP2 UUID **[V]**.

**Assumed [A]:**
- After the radio's normal hands-free reconnect at ignition, iOS opens iAP2 to a car whose SDP lists it. That is how
  iPod-over-Bluetooth cars behave, but it has not been seen on this radio.
- iOS offers wireless CarPlay ("Use CarPlay with …?") based on the iAP2 identification (the wireless-CarPlay transport
  component), even without the marker in the advertisement. The marker probably matters only for the iPhone's
  "Available cars" list before pairing.
- Apple's accessory specification is not public. Nothing here is read from it.

**Consequences:**
- Pairing happens through the radio's normal Bluetooth menu, as for calls.
- The SDP record needs nothing new: the fixed iAP2 record is enough for iAP2 **[I]**.
- The advertisement cannot be changed without changing `bt`'s start-up (out of scope; see §10).
- **Phase 0 checks all of this at the car before any code.** If iOS never opens iAP2, or never offers CarPlay without
  the marker, the Alps route stops there. Nothing is lost: the dongle route is unchanged.

### 3.2 The hook in `media`

**Where.** `media` reads the iPhone's iAP2 bytes and the "link up/down" news from one bus receive call **[V]**.
- It imports that call from the bus library, so a preloaded library can wrap it.
- The call is used from several threads, so the wrapper filters by message content (group and type), not by caller.
- No code inside `media` is patched.
- Details: `build/re/alps/PLAN-NOTES.md`.

**What it does:**
- While a link is **ours**, the wrapper swallows the Bluetooth program's "iAP link up/down" and "iAP data" messages
  and returns the next message instead. `media` never learns of the link; this is the same blocking behaviour as
  stock.
- As a second layer, it drops any "send iAP data" that `media` itself tries to send while the link is ours.
- Everything else passes untouched: the radio's own Bluetooth address, the phone info, the send confirmations, and
  all other groups.

**How it is loaded:**
- `media` is started by the radio's power manager, not by `launch.sh` **[V]**. So the preload has to be in the power
  manager's environment, as the Phones add-on does for `hmi`.
- To keep the Phones add-on's exact-line check and its byte-exact restore intact, WCPFULL does **not** rewrite the
  power-manager line. It adds two lines around it:
  1. A gated line just before it **prepends** our stub to `LD_PRELOAD` (shell built-ins only, nothing waits).
  2. A line just after it puts the old value back.
- The Phones line, if installed, already prepends its own stub to whatever `LD_PRELOAD` holds, so both compose.
- Removers:
  - WCPREMOVE takes our two lines out and checks that undoing gives the stock bytes back.
  - WCPPHONESREMOVE is unchanged: it only touches the power-manager line.
  - A WCPFULL reflash resets `launch.sh`, as today.
- The stub, like the Phones stub, does nothing at all unless the program is exactly `/opt/media`. There it loads the
  add-on with every symbol resolved at once; any failure leaves `media` stock.

**Card gate (the SD card is mounted only after `launch.sh` runs).** Reuse the restart WCPTEST8 already makes:
1. Boot 1 with `wcp-test` on the card already writes a marker and reboots once.
2. If the card's `wcp-bt.txt` says `alps`, boot 1 also writes an Alps marker holding boot 1's id.
   Before writing it, boot 1 checks the hook files against `MANIFEST.sha256` (our busybox has `sha256sum`). If they
   do not match, there is no marker and the log says why.
3. On boot 2, the gated line preloads the stub only if all of these hold. It uses shell built-ins only (`read`,
   `[`, parameter expansion, redirection), so nothing on it can hang:
   - the Alps marker holds a boot id that is not the current one (planned by an earlier boot);
   - uptime is under 30 s;
   - the stub file exists;
   - `/pss2/wcp/alps/disabled` is absent.
4. The same line consumes the marker by truncating it (a redirection) and writes the attempt marker. So the hook
   rides along on exactly one boot, even if nothing else of ours runs on it. A marker that was never consumed (boot 2
   died within seconds) arms the next boot once, and is consumed there.

On every other boot the line does nothing, and `media` runs without any of our code.

**The boot-order problem, and the hold rule.** On boot 2, `bt` reconnects the paired iPhone within seconds of power-on,
and the iPhone may open iAP2 at once. `wcpd` only starts once the SD card is mounted and the access point is up, which
is tens of seconds later. A rule that needs a live `wcpd` at "link up" would hand that first link to `media` every
time. `bt` allows only one iAP link, so Alps mode would fall back on every start. So:

1. **Hold (armed boot, before `wcpd`).** On a boot where the hook loaded, every iAP link that comes up is held. `media`
   does not see it, and the hook notes it in `/tmp/wcp/alps-held`: link up, uptime, number of data pieces swallowed.
   The hold ends at a deadline (planned: 5 minutes of uptime) if `wcpd` has not claimed it. After that the hook stops
   holding new links for the rest of the boot. A link already held stays held until "link down", and the next link
   goes to `media` (fail open).
2. **Claim.** `wcpd` takes a held link over by writing the owner file and starts its iAP2 session on it at once.
   `wcpd`'s session already sends the iAP2 start bytes and the link setup itself; it does not wait for the phone.
   Whether the iPhone still answers on a link that was silent for tens of seconds is unknown **[A]**.
   If it does not answer within about 10 s, `wcpd` logs it and waits for the next link. That needs Bluetooth off/on on
   the phone, or a way to make `bt` reconnect the phone (open question, §8).

**When ours owns a new link (rules, checked at the moment the "link up" message passes the hook, after the hold
window):**
1. The owner file `/tmp/wcp/alps-own` exists. It holds `wcpd`'s pid and the current boot id, and the pid is alive.
   A dead or stale owner fails open: `media` gets the link.
2. `wcpd` writes that file only when all of these hold:
   - Alps mode is on;
   - the access point is up;
   - no cable iPhone is connected;
   - the radio is not in standby;
   - no CarPlay session is running.
   It removes the file the moment any of these stops holding (the cable rule is the same yield `wcpd` already has).
3. Ownership is **latched per link**: decided at "link up" and kept until "link down", so neither side ever sees half
   a link.
4. Phone filter:
   - First version: while armed, every iPhone's iAP2 link goes to `wcpd`.
   - Later, if Phase 0 shows that the phone-info message comes before "link up": only phones in the known-phones list
     (plus "pair a new one" mode).

**Fail-safes (as the Phones add-on, all proven pattern there):**
- exact-binary SHA-256 of `/opt/media`, baked in at build time from the owner's file;
- start/attempt marker on `/pss2/wcp/alps/`, so a start that never reported back counts as failed;
- a crash handler writes `disabled` synchronously and lets `media` die as it would have;
- a reason file `why`;
- no thread, no lock and no file I/O on `media`'s hot path except one `stat` and `kill(pid, 0)` per "link up", and
  one small write to the held-link note;
- the hook never blocks longer than stock.

**What a hook mistake costs:**
- **Worst case:** `media` misbehaves for that one card-test boot: USB music, iPod and possibly cable CarPlay.
- **Recovery:** a power cycle (the marker is consumed). A crash also disables the hook permanently until WCPREMOVE or
  a reflash.

### 3.3 `wcpd` changes

**Session layer:** `session.rs` already separates the iAP2 session from its byte transport (`Transport`) and from
the chip (`Platform`), so the session code stays as it is.

**`alps.rs` (new, the "iAP2 over the bus" transport):**
- receives: the iAP data messages from `bt`, appended to a byte stream that the existing frame resynchroniser reads;
- sends: chunks of at most about 1 KB as "send iAP data" to `bt`, one in flight, waiting for `bt`'s confirmation
  (the module line runs 921,600 baud, hex-coded);
- reads "link up/down", the radio's Bluetooth address and the phone's address from the same bus group;
- writes and removes the owner file.

**`main.rs`:**
- mode `alps` replaces `bluetooth()`;
- no Linux Bluetooth bring-up, no pairing agent, no SDP server and no dialling;
- the phone's Bluetooth address (from `bt`'s phone info) feeds the known-phones list and the `WCP-<address>` ID, as
  today.

**`proto.rs` identification:** the Bluetooth transport component carries the **Alps module's** address, so iOS ties
CarPlay to the car it already knows. The wireless-CarPlay component is unchanged.

**Chip (`mfi.rs` → backend):**
- new helper `radio/mfi/wcp-mfi` (glibc, linked to the radio's own chip library, like `wcp-vmf`; `wcpd` is static
  musl and cannot load it);
- it asks the chip service `mfid` for the certificate and signature;
- this serialises against `mfid`'s other users (cable CarPlay, `media`'s Bluetooth iAP2) instead of racing them on
  the I2C bus;
- the direct read stays as the fallback, and the log says which backend was used.

**`wcp-vmf`:**
- connect buffer from 1 KB to at least 1.1 KB;
- a longer input line, or a hex send command, for 1 KB payloads;
- the extra bus group added to the spy list of the translator's existing instance (no second helper needed, although
  several instances already coexist in emulator runs).

**Unchanged:** the Wi-Fi handover message, the translator, the recipe, the standby handling and the logs.

**Order of events at the car:**
1. iAP2 over Alps: auth, identification, Wi-Fi handover.
2. The iPhone joins Wi-Fi and AirPlay starts.
3. The translator sends the recipe.
4. The HMI launches CarPlay and the stock step-aside closes the Alps iAP2 link **[V]**.

The handover must be finished by step 4, and it is by design. Whether iOS keeps the Wi-Fi session after the Bluetooth
iAP2 link closes is **[I, likely]**: today the translator already tunnels iAP2 over the AirPlay session.

### 3.4 Coexistence

| Function | With the Alps route |
|---|---|
| **Calls (HFP)** | Stay on the Alps module. When CarPlay launches, the HMI drops hands-free on every connected phone and sets `bt`'s "CarPlay connected" state (blocks auto-connect and new music links) **[V]**; our translator sessions already fire this **[E]**. Calls then go through CarPlay audio. After the session the HMI reconnects the remembered phones **[V]**. |
| **Music (A2DP)** | Not touched by the hook. During CarPlay, `bt` refuses new music links **[V]**. Whether one that was already up stays up is a car check. |
| **Mic echo cancelling (ECNR)** | Done in the Alps module's audio path. `bt` sets a CarPlay audio mode when the HMI reports "CarPlay session on" **[V]**. That message comes from the HMI's CarPlay launch, which both routes trigger **[E]**. So ECNR does not depend on which Bluetooth did the handshake **[I]**. A call test in Phase 2 confirms it. |
| **Cable CarPlay** | Must keep working. The hook is only loaded on a card-armed boot. Even then it is inert unless `wcpd` owns a link, and `wcpd` drops ownership when a cable iPhone appears. Cable CarPlay uses USB iAP2, which the hook never filters. |
| **iPod over Bluetooth** | Stock on every normal boot. On a card-armed Alps boot, while ownership is armed, the radio's own iPod-over-Bluetooth extras are off for iPhones (first version). Calls and A2DP music are separate profiles and unaffected **[I]**. |
| **Phones add-on** | Works unchanged for "select" and "forget". In Alps mode "+ Add phone" means "pair in the radio's Bluetooth menu" (small follow-up: hide or relabel it). |

### 3.5 Emulator

**What exists (the emulator author's module model in our native QEMU):**
- the module's serial framing and start-up;
- `bt`'s whole configuration sequence, echo cancelling and audio paths;
- a simulated phone with hands-free, music and calls, driven from the control port.

**SPP is only acknowledged.** There is no authorise request, no "link up" and no "data" event.

**Tried for this plan (one native boot) [E]:**
- the stock **5614** `bt` opens the module's serial line;
- it completes its start-up configuration against the model (about 20 commands, name and echo cancelling set);
- it answers a simulated phone connect;
- the FM page is normal.

So 5614 works with the model as it is. Only SPP has to be added.

**To add (2–4 days, as a patch in `scripts/emulator/patches/`, applied by the native build):**
- the authorise request for the SPP service (and checking `bt`'s accept);
- SPP "link up/down" events;
- data events from a host socket (a fake iPhone);
- `bt`'s "send SPP data" frames forwarded to that socket;
- control-port words such as `BT SPP CONNECT` and `BT SPP DOWN`.

The fake iPhone (`test/sim/fake-iphone-rs`) needs a socket transport instead of RFCOMM (about 1 day).

## 4. Components to build

| # | Component | Files (new or changed) | Size | Depends on | Tests |
|---|---|---|---|---|---|
| C1 | `media` hook: stub + add-on | `wcpalps/` (`stub.c`, `hook.c`, `build.sh`, `check.sh`), build-time data in `build/re/alps/` | ~400–600 lines C; 4–6 days | radio's glibc 2.13 sysroot (as `wcpui/`) | host unit test of the filter (packets in, packets out); emulator: hash refusal, crash → `disabled`, dead-pid owner → stock, cable → stock, ownership latch, early link held then claimed, hold deadline fails open |
| C2 | `wcpd` Alps transport | `wcpd/src/alps.rs`, `main.rs` (mode), `proto.rs` (address source), `translate/vmf.rs` (spy group) | ~400 lines Rust; 3–4 days | C4 | `cargo test`: chunking, confirm wait, stream resync over pieces, owner file; mock bus (`test/sim/mock_wcp_vmf.py` extended); emulator end-to-end |
| C3 | `mfid` client | `radio/mfi/wcp-mfi.c`, `radio/mfi/build.sh`, `wcpd/src/mfi.rs` (backend switch) | ~150 lines C + 60 Rust; 1–2 days | radio's chip library (linked at build, never shipped) | emulator with a stand-in chip service; real signature only at the car |
| C4 | `wcp-vmf` limits | `radio/vmf/wcp-vmf.c` | ~30 lines; ½ day | – | existing phase-3 passes plus a 1012-byte round trip |
| C5 | Package + `launch.sh` | `package/after_install.sh` / `full_after.sh` (two gated lines around the power-manager line), `package/after_remove.sh`, `package/run.sh` (`wcp-bt.txt`, Alps marker on boot 1, no dongle Bluetooth in Alps mode, log `wcp-alps.txt`), `package/boot.sh` (consume marker), `MANIFEST.sha256` | 2–3 days | C1, C2 | `package/rehearse.sh` new checks (stock bytes after undo, `/bin/sh -n`, Phones on/off in every order, reflash); native updater: WCPFULL install + WCPREMOVE → stock md5 |
| C6 | Emulator Alps SPP | `scripts/emulator/patches/qemu-alps-spp.patch`, socket bridge for the fake iPhone | 2–4 days + 1 | – | 5614 `bt` accepts SPP, `media` hooked/unhooked, `p3 alps-*` passes |

Package rules ([DEVELOPING.md](../dev/DEVELOPING.md) §6) all hold:
- WCPFULL stays the only install package;
- stock members are byte-identical;
- every runtime step is card-gated;
- every `launch.sh` line uses shell built-ins, is time-limited and does nothing unless our files check out;
- WCPREMOVE restores stock bytes;
- no radio binary or radio data is shipped (hashes and offsets stay in gitignored build data, baked in at build time).

## 5. Mode selection

**`wcp-bt.txt` on the card, first line:**
- `dongle` (**default**, also when the file is missing or unreadable): today's behaviour.
- `alps`: the Alps route.
- `auto`: Phase 3 only. Try `alps` first, then fall back.

**Automatic fallback in `alps` mode, logged in `wcp-alps.txt`.** `wcpd` removes its owner file and, if the dongle has
Bluetooth, starts today's dongle Bluetooth path when any of these happens:
- the hook did not load (`why` file, or no "hook ready" note);
- `bt` never announces the radio's Bluetooth address;
- the SPP link never opens within 90 s of the access point coming up;
- identification is rejected twice.

With a Wi-Fi-only stick the fallback is simply "no wireless this time; cable works".

## 6. Phased plan

### Phase 0: car listen-only check over SSH (no new code; ½ day preparation; rides on the first WCPFULL car run)

Uses the shipped WCPFULL and the combo dongle: a card test with `wcp-listen` (so the access point and SSH come up),
then the shipped bus helper by hand over SSH.

**Limits:**
- SSH only exists once the dongle's access point is up, tens of seconds into the test boot. A link that the iPhone
  opens at power-on happens before anyone can listen. So Phase 0 sees Bluetooth reconnects inside the SSH window,
  not the ignition case.
- The ignition case is measured in Phase 2 by the hook's held-link note. If it is wanted earlier, add a small spy
  started from the early boot script on an armed boot (about ½ day, a package change).
- The shipped helper connects with a 1 KB buffer, so the largest data pieces may not show. Link up/down, small pieces
  and the order of messages do show. Full sizes only after C4.

**Steps:**
1. From a laptop, list the radio's Bluetooth services (SDP browse: Linux `sdptool`, an Android SDP app, or macOS
   Bluetooth Explorer). Is the iAP2 record there (module SPP service on)?
2. With the iPhone paired to the radio normally, start the spy on `bt`'s groups. Then, three times: switch Bluetooth
   off and on on the iPhone (or disconnect and reconnect the car in its Bluetooth menu).

   Record whether "iAP link up" and iAP2 data appear without any further action, how long after hands-free connects,
   the order of "phone info" vs "link up", who sends first, and whether `media` answers (iPod over Bluetooth live).
3. Optional, same session: start cable CarPlay and watch `bt`'s step-aside messages and the link close.

**Exit:**
- **Go** if the iPhone opens iAP2 by itself on 3 of 3 reconnects and the record is present.
- **Stop (stay on the dongle)** if it never does.

**Partial (only at pairing time):** go on, but plan a reconnect trigger. For example, the translator asks the HMI to
reconnect the phone, which makes iOS reopen iAP2 **[A]**.

### Phase 1: emulator (3–4 weeks: building C1–C6 and testing them; the components add up to 14–20 days)

**1a. Bus level (no QEMU change).** Play `bt`'s messages with our VMF tools to the hooked `media` and to `wcpd`.

**1b. Through the real `bt`.** Use the C6 model extension and the fake iPhone over the socket.

**Exit:**
- `media` stays silent on an owned link and behaves stock on an unowned one (the stock iPod-over-Bluetooth start is
  seen in its log);
- `wcpd` does auth (stand-in chip service), identification and Wi-Fi handover through `bt`;
- translator session → CarPlay page;
- a cable add makes it yield;
- **a link that comes up before `wcpd` starts** (the fake phone connects at boot, `wcpd` started 60 s later) is held,
  claimed and finished; with no `wcpd` at all, the hold ends at its deadline and the next link goes to `media`;
- killing `wcpd` hands the next link to `media`;
- the crash and bad-hash variants disable the hook;
- the native updater installs WCPFULL and WCPREMOVE gives stock bytes back;
- the rehearsal passes.

### Phase 2: car test behind the card switch (2–4 car runs, ~1 h each, plus 2–5 days of fixes)

Flash the rebuilt WCPFULL. Card: `wcp-test` + `wcp-bt.txt` = `alps`, using the combo dongle (so the fallback exists).

**Exit:**
- wireless CarPlay starts with the Bluetooth start over Alps on 3 ignition cycles;
- one call in CarPlay with good echo cancelling;
- music fine afterwards;
- cable CarPlay works on the same day;
- a normal boot (no card) shows stock iPod-over-Bluetooth and calls;
- `wcp-alps.txt` shows no fallback.

### Phase 3: Alps as the default (2–3 days, after about 2 weeks of clean use)

- `auto` becomes the default inside card tests.
- A Wi-Fi-only stick is listed as supported.
- The dongle Bluetooth path stays as the fallback.
- Running without the card trigger at all is a separate owner decision. It would change the safety rule "nothing
  runs without the card", for the hook as well.

**Exit:** two weeks without a fallback or a `media` incident. The owner agrees.

## 7. Risks and how each is contained

| Risk | Containment |
|---|---|
| **iOS does not open iAP2 at later starts, or does not offer wireless CarPlay without the advertisement marker** | Phase 0 before any code. The dongle stays the default. A later option is the open `bt` (§10), which could add the marker. |
| **Boot order: the iPhone opens iAP2 seconds after power-on, long before `wcpd` runs** | The hold rule (§3.2): an armed boot holds early links for `wcpd`, with a deadline that fails open. Unknown: whether the iPhone answers on a link that was silent that long; tested with a late `wcpd` in Phase 1 (fake phone) and at the car in Phase 2. Fallback: Bluetooth off/on on the phone, or a reconnect trigger (§8). |
| **The hook breaks `media`** (USB music, iPod, cable CarPlay) | Loaded only on a card-armed boot, exact binary hash, inert without a live owner, crash → `disabled`, power cycle → stock, WCPREMOVE. |
| **The stock step-aside closes the Alps iAP2 link and iOS drops CarPlay with it** | The handover finishes before the recipe (by design). iAP2 runs on in the AirPlay tunnel. Seen in Phase 2; if it fails, fall back to the dongle. |
| Chip race (two programs signing at once) | `mfid` client (C3); the direct read only as a fallback. |
| Piece sizes: `bt` cuts at about 1 KB, and `media`'s own limits | `wcpd` sends at most 1 KB per piece with one in flight. Phase 0 measures real sizes. |
| SPP refused by `bt` (region byte, or the module SPP service off in the coding) | Phase 0 step 1 (SDP list) and the "link up" check. Nothing to fix if it is on (the radio is a ROW unit **[I]**). |
| A slow handshake over the 921,600-baud hex line | The handshake is a few KB; about 50 KB/s raw is plenty **[I]**. Timed in Phase 2. |
| The Phones add-on and the Alps lines on the same line | Separate lines that compose; rehearsal covers every install/remove order. |
| iPod-over-Bluetooth extras are off during an armed test | Accepted for card tests. The per-phone filter comes later. |

## 8. Open questions and the cheapest answer

| Question | Cheapest answer |
|---|---|
| Does the iPhone reopen iAP2 at each reconnect? At ignition? | Reconnect: Phase 0, step 2. Ignition: the hook's held-link note in Phase 2 (or an early spy, ½ day). |
| Who sends the first iAP2 bytes on a Bluetooth link, and how long does the iPhone wait for an answer? | Phase 0 spy (first piece after "link up"); waiting time in Phase 2 (held link claimed late). |
| Can the radio be made to reconnect the phone (so iOS reopens iAP2) without the user? | Read `bt`'s HMI commands for a profile connect (static, ½ day), then try it in the emulator model. |
| Does iOS offer wireless CarPlay without the advertisement marker? | Phase 2 first run, or earlier: any wireless-CarPlay OEM head unit's advertisement, compared with a phone scanner app. |
| Is the module's SPP service on in this car's coding? | Phase 0, step 1 (SDP browse from a laptop). |
| Does phone info arrive before "link up" (needed for the per-phone filter)? | Phase 0 spy log. |
| Does the music link that was up before CarPlay stay up? | Phase 2, or the first dongle car run. |
| Which chip path does `media` use for Bluetooth iAP2? | Irrelevant once `media` is kept off the link; `wcpd` uses `mfid`. |
| Does `bt` accept SPP while a hands-free call is active? | C6 model plus Phase 2. |

## 9. Hardware: Wi-Fi-only sticks

**Candidates:**
- **RTL8811CU** sticks: 1×1 802.11ac, 2.4 and 5 GHz, no Bluetooth. Our RTL8821CU driver lists the 8811CU USB IDs and
  drives it with the same code **[V: the driver's ID table; never run]**. This is the natural choice: same driver,
  same access-point mode, same 5 GHz channel plan.
- **Not recommended:**
  - other chips (RTL8812BU/8822BU, MediaTek MT7610U/MT7612U) need other drivers or newer kernels than the radio's
    3.0;
  - 2.4 GHz-only chips (RTL8188EU, MT7601U) lose 5 GHz.
- **Watch out for** sticks that first show up as a driver CD (a separate USB ID) and need a mode switch, as some
  8821CU sticks do too.

**Pros:**
- one Bluetooth car on the iPhone;
- cheaper and smaller sticks;
- no Bluetooth/Wi-Fi antenna sharing;
- fewer kernel modules;
- the pairing UI is the radio's own.

**Cons:**
- relies on a hook inside a stock program;
- no Bluetooth fallback on a Wi-Fi-only stick;
- iPod-over-Bluetooth extras off during armed tests;
- unproven at the car.

**Advice:** keep the ordered combo dongle for development (it can run both modes). Switch to a Wi-Fi-only stick only
after Phase 2 passes.

## 10. If the open `bt` arrives

The emulator's author plans an open-source recreation of `bt`, aimed at the newer 5624 software.

**What it could give:**
- `wcpd` could get the iPhone's iAP2 bytes directly (a socket), and `media` never sees them: **no `media` hook**;
- a third UUID record or the wireless-CarPlay marker could be registered;
- possibly an outgoing iAP2 connect (dialling the phone), which removes the reconnect unknown;
- the bus transport in `wcpd` would become one more `Transport` behind the same session code (design C2 that way).

**What it would cost:**
- replacing `bt` means owning calls, phone book and music control: a much bigger blast radius than a filter in `media`;
- the community's unverified wireless Android Auto over Alps suggests that a `bt`-level change can work.

**5614 vs 5624:**
- the recreation is checked against 5624's `bt`, bus messages and HMI;
- for this radio's 5614 it would need porting or at least a full re-check;
- the comparisons so far show the same command numbers for the SPP parts **[I]**;
- WCPFULL is 5614-only by the owner's decision, and moving the radio to 5624 would change other stock programs too
  (CarPlay version unknown).

**Until it exists and is proven on 5614, the hook route is the smaller change.**

## 11. Findings from a community module analysis (Dec 2026)

A community member read out the Bluetooth module of a sister radio over its serial line and published a static
analysis of the module firmware. We checked three things ourselves:
- the module program in that readout is byte-identical to the one in this radio's 5614 update;
- the recorded serial traffic is well formed;
- its framing matches our own reading of the radio's Bluetooth program.

Everything else below is the analysis's static reading, checked here only where it says so. Nothing has run on our
radio.

**Now known (was assumed or open):**
- **The module never looks inside iAP2.** It is a plain serial service whose UUIDs the radio's program sets. The
  radio's program publishes the accessory-side iAP2 UUID, and the module hands the raw bytes up in pieces of about
  1 KB. This confirms the basis of §3.2 and §3.3.
- **The module can open a serial link to the phone itself.** Its generic "connect this device with these
  profiles" request has a serial-port branch, and the radio's program already gives the module the iPhone's own
  iAP2 UUID as the search target. Earlier we found no way to make the radio dial (§3.1, §8). That holds for a
  dedicated command, but this generic path was not checked then.
  - **Follow-up check (16 Dec 2026, static, in our own copy of the radio's program): the radio's program does not
    use it.** The inner function that was still unread turns the HMI's "connect this phone" request into module
    functions using only two inputs: calls (hands-free) and music. Every other bit, including the serial-port one, is
    dropped before the request is built. Every connect path goes through that step: known phone, new phone after
    pairing, and reconnect. Link-loss reconnects also only cover calls and music.
  - **Verdict: the radio does not dial the iPhone's iAP2 link through any message we can send.** The §3.1/§8 answer
    ("no way to make the radio dial") stands. The only way would be a hook inside the Bluetooth program, the same kind
    and risk as the advertisement-marker hook below.
  - One stored list (the power-on auto-connect order) is not filtered the same way, and its contents on a real
    radio are unread. It cannot be triggered by a message. Phase 0 at ignition already shows whether an iAP link
    appears without the phone opening it.
  - No emulator test was run. A silent result would not tell "dropped" from the request's other reasons to stay
    silent, and the static result already settles it.
- **The CarPlay audio mode in the module is switched by the HMI** when CarPlay audio starts and stops. Our emulator's
  wireless sessions show the HMI sending that message. The Bluetooth program's and the module's reaction is read in
  code only. So the module's call routing does not depend on which Bluetooth did the
  handshake. This firms up §3.4. Whether the CarPlay microphone physically passes through the module, and with echo
  cancelling, is still a car check.
- **This route sends the module nothing new.** The radio's Bluetooth program keeps talking to the module exactly as
  stock, so the route adds no risk to the module's own flash. Pairing keys appear to be kept by the radio's program,
  not by the module, but that is not settled.

**The advertisement marker (§3.1, §10): possible, at a known cost.** The module can take a complete advertisement
written by the host, and that could carry the wireless-CarPlay marker. But:
- the radio's Bluetooth program cannot send that request;
- the module rebuilds its own advertisement whenever the name or the profile set changes, so it would have to be
  re-sent after each rebuild.

That means a hook inside the Bluetooth program, which also runs calls, at about 1–2 weeks. Only worth it if the first
car run shows iOS needs the marker. The module has no Bluetooth Low Energy support in its stack.

**Not a better route: Linux Bluetooth (BlueZ) on the built-in radio.**
- The module's normal protocol can pass single raw controller commands, but not the data channel that BlueZ needs.
  Using it also blinds the module until a reset.
- A test mode chosen by a pin at reset probably connects the controller straight to the serial line. It would switch
  off everything the stock Bluetooth program does:
  - calls, music, phone book and the pairing menu;
  - and the controller's start-up (patches, calibration, audio setup) would be ours to redo.
- The mode is reversible by a normal reset, but it is no replacement for the `media` hook.
- Two programs cannot share the module's serial line. The analysis's own read-out method pauses the radio's
  Bluetooth program for the duration.

**Plan changes:**
- The ½–1 day check ("does the radio's connect path let the serial-port bit through?") is done: **no** (see the
  follow-up above). So:
  - no "dial" step in C2;
  - the hold logic in C1 stays the primary design (§3.2);
  - Phase 0 gets no dial step. It keeps its ignition watch, which also covers the one unfiltered stored list.
- **Effort:** unchanged at about 3–4 weeks plus 2–4 car runs. The marker, if ever needed, is about +1–2 weeks.
  A dial through a hook in the Bluetooth program would cost about the same as the marker, with the same risk.
- **Confidence:** back to about 40–50 %. The two iOS-side unknowns in §1 are untouched by this analysis, and the
  dial option that had raised it is gone.
- **Risks (§7):**
  - the boot-order risk is unchanged: the hold rule carries it;
  - "iOS needs the marker" now has a defined fallback;
  - new risk, only for that fallback (or a hook-based dial): a hook in the Bluetooth program puts calls in the blast
    radius.
