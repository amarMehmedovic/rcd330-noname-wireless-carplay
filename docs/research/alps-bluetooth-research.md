# Could the radio's own Bluetooth module start wireless CarPlay?

Research note, 15 Dec 2026. Static reading of the radio's 5614 programs and the Bluetooth module's firmware from the
owner's own update file. Nothing here has run on a radio or in the emulator. No product code was changed.
[V] = read in the radio's code or data, [I] = inferred, [E] = seen in our emulator logs.

A second round (same day) looked at option B in detail and at what the radio does with its own Bluetooth during
CarPlay. It is in §8 and corrects parts of §1, §3 and §4; read §8 first.

The implementation plan for option B (the "Alps route") is [alps-route-plan.md](alps-route-plan.md).
Findings from a community analysis of the module firmware (Dec 2026) are in [alps-route-plan.md §11](alps-route-plan.md#11-findings-from-a-community-module-analysis-dec-2026).

## 0. Short answer

A community member suggested using the radio's built-in Bluetooth module (Alps, "C210") for the Bluetooth part of
the wireless CarPlay start, so a Wi-Fi-only dongle would do and the iPhone would see only one car.

- **The module runs its own Bluetooth stack** (embedded stack) **[V, high confidence]**. Linux on the radio has no
  Bluetooth at all; the radio's Bluetooth program sends the module high-level commands over a serial line. So
  Linux cannot open its own RFCOMM channel through the module. Only what the module's firmware offers is possible.
- **The module does offer a serial-port (SPP) service whose 128-bit UUID the radio's program chooses** **[V]**. The
  stock program registers exactly Apple's two iAP UUIDs (iAP1 and **iAP2**). So the iPhone can already find iAP2
  over the radio's own Bluetooth.
- **But the radio's media program already speaks iAP2 on that link** **[V]**, for its own iPod-over-Bluetooth
  features. It has no wireless-CarPlay identification and no Wi-Fi handover **[V]**. A second program speaking iAP2
  on the same link would clash.
- **No Android Auto wireless UUID anywhere** (module firmware, Bluetooth program, Android Auto programs) **[V]**.
  Whether the module would take extra or arbitrary UUIDs is unknown: plausible, since the program sends the UUIDs
  as data, but no stock code ever does it.

**Round 2 in three lines (§8):** no setting switches `media`'s iPod-over-Bluetooth off, so option B still needs a
hook in `media` (about 2–3 weeks plus car runs). The radio's own "Bluetooth steps aside for CarPlay" logic is
started by the HMI, and our translator sessions already trigger it. Today's design probably needs no extra fix;
the first car run checks it.

**Recommendation: keep the dongle's Bluetooth (option A).** Using the Alps module is possible in principle, but
only by changing how stock programs behave (a hook inside `media` or `bt`), and a mistake there costs calls and
Bluetooth music. Revisit after the first car run, if the double Bluetooth entry turns out to be a real problem.

## 1. Architecture

- **Which process:** `bt` (in `/opt`, started by `pwr_agent`). In normal running it is the only program that
  talks to the module **[V: the only other program that opens that kind of serial line is the updater, which also
  carries the module's firmware update]**. `bt` also keeps the phone book and messages database.
- **Which line:** a UART, `/dev/ttymxc4` (the i.MX6's fifth UART), at 921600 baud, opened via the radio's HAL
  library **[V]**. The console is a different UART. The module's reset line is a GPIO driven by `bt`.
- **No Linux Bluetooth:** the radio kernel is built without Bluetooth, and `bt` links no BlueZ library **[V]**.
  Our own kernel modules (built for the dongle) are not used by any stock program.
- **Embedded stack:** the module firmware (an ARM Cortex-M image) contains the protocol layers themselves: L2CAP,
  RFCOMM, SDP, OBEX, AVRCP, BNEP, plus hands-free, phone book (PBAP), messages (MAP), serial port, network (PAN)
  and secure simple pairing **[V]**. The radio's `bt` program contains none of these layers. It sends
  profile-level commands ("connect device", "register SPP UUIDs", "send SPP data", "move call audio") in a
  vendor serial protocol and gets profile-level events back **[V]**. No raw HCI pass-through was found.
  (Correction, round 2: `bt` writes its commands as text internally, but a parser inside `bt` turns them into
  binary frames with a checksum before they reach the serial line. The public emulator model of the module, see
  §8.6, documents that framing.)

## 2. Profiles

From the firmware and `bt`: hands-free (calls), A2DP sink and AVRCP (music and controls, browsing), PBAP (phone
book), MAP (messages), SPP (serial port), PAN/BNEP, iAP over SPP **[V]**. Bluetooth Low Energy appears only as a
"disable" step in the module's factory test text **[I]**.

- **SPP with a 128-bit UUID:** yes. At start-up `bt` hands the module two UUID records, iAP1
  `00000000-deca-fade-deca-deafdecacafe` and iAP2 `00000000-deca-fade-deca-deafdecacaff` **[V]**. They come from a
  fixed table inside `bt`; no message lets another program change them **[V]**.
- **Raw data:** binary-safe for iPhones (up to about 1 KB per message), text-only for Android phones **[V]**.
- **Android Auto wireless UUID:** not present **[V]**. This radio's Android Auto (1.3.0) is cable-only.

## 3. How other programs use the Bluetooth service

(Round 2, §8.3, gives the full message path and answers the open points below. `media` answers regardless of state,
and `bt` itself accepts the phone's SPP link.)

- `bt` talks to the rest of the radio over VMF, the radio's message bus (the same bus our translator already uses)
  **[V]**. Data that the iPhone sends on the iAP SPP channel goes from `bt` to `media` as VMF messages. `media`
  sends its replies back the same way, and `bt` passes them to the module **[V]**.
- VMF copies every message to every program that listens to its group (seen in the emulator). So a third program
  could **listen** to the iPhone's SPP data and could **send** data as if it were `media` **[I, from the bus
  behaviour; not tried with `bt`]**.
- **The blocker:** `media` sets up a Bluetooth iAP2 endpoint as part of its normal iAP2 start-up **[V]**, and `bt`
  passes the iPhone's SPP data to it **[V]**. So `media` would most likely answer the same iPhone at the same time
  as our program **[I: what exactly gates `media`'s answer, and `bt`'s own checks on which phone may open the SPP
  link, were not traced]**. Two iAP2 link layers on one channel break each other. Stopping `media`
  from answering needs a hook inside `media` (or `bt`), loaded the way the Phones add-on is loaded. That counts as
  changing stock behaviour, even though no VW file is replaced.
- **What could break:** if `bt` is disturbed, there are no calls, no Bluetooth music and no phone book. If `media`
  is disturbed, USB/iPod music and cable CarPlay (also `media`'s iAP2) are at risk.

## 4. Coexistence with CarPlay

(Round 2 answers most of the open points here: §8.2. The trigger is the HMI, our translator sessions already fire
it, and the HMI itself drops the hands-free link.)

- **Cable CarPlay today:** the stock code has a "CarPlay connected" path in `bt`. It records CarPlay as active,
  resets its auto-connect state, and closes the iAP SPP link if one is open **[V]**. A hands-free or A2DP disconnect
  is **not** visible in that path statically; whether the phone link drops is a car check. Which program triggers
  the path, and with which message, was not traced **[I: `carplay_App` or `connect_mgr`]**.
- **Phone's "disable Bluetooth" request:** `carplayd` receives it from the iPhone and passes it on through
  `carplay_App` to the HMI **[V]**. That the HMI then tells `bt` to drop the phone is **[I]**.
- **So there is stock "CarPlay on → Bluetooth steps aside" logic** **[V: SPP close in `bt`, the request chain in
  `carplayd` and `carplay_App`]**. That it ends the phone's hands-free and music link is **[I]**.
- **Wireless CarPlay with the dongle (option A):** the iPhone may stay connected to the radio's Alps module for
  calls and music while CarPlay runs over Wi-Fi. Calls and audio must go through CarPlay, so the radio's own
  hands-free and A2DP link to that iPhone should be dropped during a wireless session **[I]**. Today the translator
  answers the iPhone's "disable Bluetooth" request itself and only logs it. Whether the stock "CarPlay connected"
  path in `bt` already fires for a translator session is unknown. Check this at the first car run.
- **Wireless CarPlay over the Alps module (B or C):** the same stock path would close the very SPP link that
  started the session. That is fine once the Wi-Fi session runs, since the iPhone no longer needs it **[I]**.

## 5. Options

(Round 2: the efforts in this table are superseded by §8.5. Option A's "disable Bluetooth" work is mostly done by
the stock HMI already, §8.2.)

| Option | What | Feasibility | Effort (judgment) | Risk to calls/music |
|---|---|---|---|---|
| **A** dongle Bluetooth (today) | `wcpd` + Linux Bluetooth on the dongle | Built; tested in the emulator with a simulated iPhone | 0 (plus handling "disable Bluetooth" for the Alps link, ~1–2 days) | Low. Stock `bt` untouched. The iPhone sees two Bluetooth cars |
| **B** Alps via the stock Bluetooth program | listen and send on VMF, plus a hook that keeps `media` off the iPhone's iAP2 link | Possible in principle. `wcpd` registers only the iAP2 UUID, and the module already advertises exactly that one [V] | 2–4 weeks: trace the message ids, write the hook, add an iAP2-over-VMF transport in `wcpd`. Each guess needs a car run | Medium. A bad hook in `media` can break iPod/cable CarPlay; `bt` is unchanged |
| **C** take over the Alps link | replace `bt`, or hook its serial line to inject our own commands | Replacing `bt`: needs the vendor serial protocol and a rebuild of calls, music, phone book and HMI messages. Hooking: tap or inject on the serial line | Replace: months. Hook: 3–6 weeks, mostly reverse engineering without a module to test on | High. Any mistake means no calls, no Bluetooth music |

Option B or C would make a Bluetooth-capable dongle unnecessary. But the dongle is already ordered (Wi-Fi +
Bluetooth). Dropping its Bluetooth saves little hardware cost.

## 6. Emulator

(Round 2: this is out of date. The emulator now has a public model of the module, §8.6. It does not model SPP yet.)

The emulated radio has no Alps module. `bt` runs without a partner on its serial line.

- **For option B,** the emulator can still help: our VMF tools can play `bt`'s part (SPP connected, SPP data)
  towards `media` and the translator. That tests the hook and the message flow, but not the module.
- **A module stand-in** (a script on the emulated UART5) needs the vendor serial protocol first: its framing,
  start-up handshake and replies. That is a few weeks of reverse engineering with no real module to check against.

## 7. Cheap checks on the real radio

1. **No flashing:** from a laptop or an Android phone (an SDP browser app), list the radio's Bluetooth services.
   Is the iAP2 UUID there? Any other serial-port service?
2. **Over SSH during a card test:** check which serial device `bt` holds open (its `/proc/<pid>/fd`). Run our VMF
   helper in listen-only mode on the `bt` ↔ `media` groups while the iPhone connects over Bluetooth and while cable
   CarPlay starts. This shows whether the SPP link opens, whether `media` answers, and which message tells `bt`
   that CarPlay is active.
3. **Same run:** see whether the radio's own Bluetooth link to the iPhone stays up during a wireless session.

## 8. Round 2: option B in detail, and the radio's own Bluetooth during CarPlay

Static reading again (plus our existing emulator logs, marked [E]). No emulator run, nothing changed.

### 8.1 Is there a switch that keeps `media` off the iPhone's iAP2 link?

**No usable switch was found [V for each place checked].**

- **Coding and ini files:** `feature_config.ini` has one Bluetooth flag for the whole feature, and the coding value
  in `stdplus.ini` is the module's coding. Neither has an "iPod over Bluetooth" or "iAP over Bluetooth" part.
  `bt`'s own coding file is only read and written as a whole value. Nothing tells `bt` to leave out the iAP UUIDs:
  registering them is a fixed step of its start-up, and no bus message changes the UUIDs or the SPP service bit.
- **`bt`'s one gate:** `bt` accepts a phone's SPP connection only if the radio's project byte says "rest of world",
  and only while no SPP link is open. Otherwise it rejects it. The byte comes from a project-info message on the bus
  at start-up. The same byte also picks the contacts search mode (Chinese pinyin or not) and a signal-strength
  setting. That it means "rest of world" on this radio is **[I, medium]**: the config file lists the projects as
  NP, GP, ROW, but the message's sender and the byte's meaning were not read. Until the message arrives, the byte is
  0, so SPP is refused. Faking that message would stop SPP
  for **everyone**, including option B itself, and would change contacts search, so it is not a switch.
- **The module's SPP service itself** is switched on at start-up only if bit 0 of a service value inside `bt` is
  set. If that value is 0, `bt` uses a default without SPP **[V]**. Where the value comes from was not found. A
  public note on the newer 5624 software describes a Bluetooth coding mirror whose default has that bit set, so the
  value may come from coding **[I]**. If so, coding could switch iAP over Bluetooth off, but for **everyone**,
  option B included. The car's service list (§8.5 step 1) shows whether SPP is on.
- **`media`:** it starts its Bluetooth iAP code once at boot, whatever the settings. When the SPP link opens it
  loads a "Bluetooth iPod". If a cable iPhone is already active, it only marks the Bluetooth one as waiting.
  The code that reads incoming data checks no device, CarPlay or project state **[V]**, so it most likely answers
  the phone's first iAP2 bytes in any state **[I: the next step, inside the Bluetooth device's own handler, was not
  traced]**. The only other way to put `media` in a different state is the iOS cable
  message, which shows "Loading iPod…" (seen in earlier runs). So that is no switch either.
- **`bt` in CarPlay mode** closes the iAP SPP link once (§8.2) but does not refuse a new one afterwards **[V]**.

So option B still needs a hook in `media` (or `bt`), as in round 1.

### 8.2 What makes the radio step aside during CarPlay (also for today's design)

- **The trigger is the HMI [V].** When the HMI launches CarPlay itself, in a routine the cable path and our translator
  path share, it does these things in order:
  1. It remembers which phones had hands-free and music connected.
  2. It tells `bt` to **disconnect hands-free** on every connected phone that has it. This is an ordinary "disconnect
     this profile" command on the bus.
  3. It tells `bt` "CarPlay session on" (an audio flag only).
  4. It tells `bt` "CarPlay connected".
- **`bt` on "CarPlay connected" [V]:**
  - it stops and blocks auto-connect;
  - it closes the iAP SPP link if one is open;
  - it rejects incoming music (A2DP) connections, and drops music when a phone connects it by itself;
  - it skips one notification to the HMI during pairing, probably the pairing pop-up **[I]**.

  `bt` itself drops no hands-free link; step 2 above does that. Whether music that was already connected before
  CarPlay started is dropped is **[I: probably not by this path]**. The HMI has a separate "drop music of the phone
  whose name matches the cable device" helper, but it is called from media and audio events, not from the CarPlay
  launch.
- **At the end of the session [V]:** the HMI sends "CarPlay not connected" with the phones it remembered. `bt` then
  starts auto-connect again for them.
- **Our translator already fires all of this [E].** In every translator session in the emulator logs, the HMI logs
  "CarPlay connected" and "session on" before the "Connecting" page, and the "off" versions at the end. It also logs
  the "remember hands-free/music" step, which finds no phone there because the emulator has no Bluetooth phone.
- **What is left for a car check:**
  - whether hands-free really drops on the iPhone, and stays off;
  - whether the iPhone reconnects hands-free by itself while CarPlay runs. A separate check for that exists in `bt`
    and was not traced;
  - whether music that was connected before stays up.

  If any of these goes wrong, the translator can send the same "disconnect this profile" command itself, for the
  iPhone's address only.
- **The phone's own "disable Bluetooth" request** goes `carplayd` → `carplay_App` → HMI **[V]**. The HMI has no log
  line for it, and the step-aside above does not depend on it.
- **Consequence for option B:** the stock step-aside closes the iAP SPP link when the HMI launches CarPlay. So the
  Wi-Fi handover over the Alps link must be finished before the translator starts the CarPlay recipe **[I, by design]**.

### 8.3 The message path (option B)

- **Phone → radio [V]:** `bt` sends one bus message per piece of SPP data that the module delivers. Each message
  carries a 3-byte head (type, length) and at most about 1 KB. `bt` cuts anything longer and does not split it.
  A separate message says "SPP link up/down", and others give the radio's own Bluetooth address and the phone's.
- **The bytes are raw iAP2 link-layer packets [V]:** `media` looks at the first 6 bytes for the iAP2 "detect"
  sequence. If they match, it runs its iAP2 link layer on the stream; otherwise it treats the stream as old iAP1.
- **Radio → phone [V]:** whoever wants to send writes "send SPP data" (type, length, up to about 1 KB) to `bt`'s
  media-input group. `bt` passes it to the module (hex-coded on the serial line) for iPhones.
- **Receivers and senders [V]:** the bus copies each message to every program that registered the group. So a third
  program can listen to the phone's data, as our helper already does for other groups. `bt` only looks at the
  group and the message type, never at the sender. So a third program can also send to the phone.
- **Who accepts the channel [V]:**
  - `bt` itself accepts the phone's SPP connection (§8.1); nothing from `media` is needed;
  - `media` later reports its iAP authentication result to `bt`, and a failure changes nothing there;
  - if two programs answer, the phone gets two iAP2 link layers on one channel. That breaks the link, hence the hook.
- **Flow control [V]:**
  - towards the phone, `bt` answers each send with a confirm message carrying a status, and `media` ignores it;
  - towards `media` there is nothing; the module and its RFCOMM layer do the rest.
- **Sizes [V]:**
  - `media` drops bus messages over about 600 bytes;
  - `media`'s internal copy keeps only the low byte of the length (cut at 256), so it is unclear how it copes with
    large pieces;
  - our VMF helper connects with a 1 KB buffer. Option B must raise that to about 1.1 KB.

### 8.4 The Apple chip

- **`media`'s iAP2 authentication** goes through the chip service `mfid` **[V]**. `media` also has a second
  authentication routine that opens the chip directly through the radio's hardware library. It checks an iAP2 flag
  and the Bluetooth link state, so it may be used for Bluetooth too **[V: the code exists; which path Bluetooth
  takes is not settled]**.
- **No lock between processes [V]:** `mfid` and the hardware library each lock only inside their own process.
- **`wcpd` reads the chip directly.** If it signs while `mfid` or `media` is signing, the chip's register steps can
  interleave and one signature fails **[I]**. In option B `media` stays off the link (hook), so the only other user
  during the handshake would be a cable CarPlay or iPod start at the same moment. The same race already exists in
  today's design, because `wcpd`'s Bluetooth authentication reads the chip directly too. It is rare. Signing through
  `mfid` (a small helper linked to the radio's chip library, like the VMF helper, about 1 day) serialises against
  `mfid`'s users, but not against `media`'s direct routine.

### 8.5 Plan and effort

There is no switch, so option B means a hook. The order of work:

1. **Car check first, no new code.** During a card test with SSH:
   - list the radio's Bluetooth services from a laptop;
   - run the VMF helper listening on the `bt` ↔ `media` and HMI ↔ `bt` groups while the iPhone connects over the
     radio's Bluetooth, while cable CarPlay starts, and during a wireless session.

   This shows real piece sizes, whether `bt` accepts the phone's SPP link here, whether `media` answers, and the
   hands-free drop. About ½ day to prepare.
2. **The hook in `media`** (only `media`, exact-binary check, start marker, never blocks, like the Phones add-on).
   It drops the phone's SPP data and link up/down messages before `media` reads them, only while `wcpd` owns the
   link (a flag file). It is loaded the way the Phones add-on is. 3–5 days with the fail-safes.
3. **`wcpd`: an "iAP2 over VMF" transport:**
   - the existing iAP2 link layer and identification, fed from the helper;
   - the Bluetooth transport component carries the radio's own Bluetooth address, which `bt` announces on the bus.

   2–3 days.
4. **Chip through `mfid`**, about 1 day.
5. **Emulator rehearsal (native):**
   - inject `bt`'s messages (link up, the radio's address, iAP2 data from the simulated iPhone) to the hooked `media`
     and to `wcpd`;
   - check that `media` stays silent and that `wcpd` answers through `bt`'s input.

   1–2 days. Through the real `bt`, only after the module model learns SPP (§8.6).
6. **Car runs.** Each wrong guess costs one.

**Risk not in the list above:** today `wcpd` *dials* the iPhone's iAP2 service over the dongle. Through `bt`, only
a phone-initiated SPP link is seen in the code; no bus command makes `bt` dial the phone **[V: none found]**. So
option B depends on the iPhone opening iAP2 to the radio by itself after pairing. That is normal for iPhones, but
it has to be seen at the car.

**Total: about 2–3 weeks of work, plus car runs [judgment].** The big unknowns are car-only: whether iOS starts
wireless CarPlay when the Bluetooth side is a different chip from the Wi-Fi side (normal on real head units, but not
proven here), and the real data sizes.

**Fix for today's design (dongle Bluetooth):** most of it is already there (§8.2).
- Remaining work, only if the car check shows it is needed: when the iPhone asks to "disable Bluetooth", send the
  stock "disconnect hands-free and music" command for the iPhone's address only. That needs the device number `bt`
  gives the phone, read from `bt`'s connection messages.
- Effort: 2–3 days with an emulator rehearsal. The module model below can fake a connected phone with hands-free
  and music.

### 8.6 The public emulator model of the Alps module

dmaniaa's QEMU fork now has a model of the module on UART5. It is also in our native emulator source.
- **It covers:**
  - the serial framing (binary frames with sequence numbers and a CRC) and the start-up handshake;
  - `bt`'s whole start-up configuration sequence, voice/echo settings and audio paths;
  - a simulated phone, driven by text commands on the emulated VIP's control port: connect with hands-free and
    music, disconnect, incoming call, answer, hang up, music titles.
- **SPP is not modelled:** the "set SPP UUIDs" and "send SPP data" commands get a plain OK. There is no
  "authorise", no "SPP link up" and no "SPP data" event.

  So an option-B rehearsal through the real `bt` needs those three events added to the model: about 2–4 days,
  mostly reading their formats out of `bt`.
- **Not checked for this radio:** its author checked it against the 5624 software. Nothing shows a 5614 `bt`
  start against it, and no emulator was run for this note. The 5614 `bt` uses the same command numbers for the
  parts compared here (authorise reply, set SPP UUIDs, send SPP data), so a 5614 start against it is likely to work
  **[I]**.
