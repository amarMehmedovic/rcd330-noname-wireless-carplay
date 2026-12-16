# Phase 3: the radio's AirPlay server (what a wired iPhone talks to)

Static analysis of software 5614: `/opt/lib/libAirPlay.so` (AirPlay 210.81, identified by its
revision string), `/opt/lib/libAirPlaySupport.so`, `/opt/carplayd`, `libCarPlayPlatformMFI.so`,
`libmfi.so`. Nothing was run. This file describes behaviour only (code addresses stay out of the repository).

Markers:
- **[V]** read in the radio's code (static reading, nothing run).
- **[I]** inferred.
- **[P]** public knowledge or the `vendor/ncm_carplayd/receiver_core` code of
  [lvalen91/carplayd](https://github.com/lvalen91/carplayd) (an external project; `scripts/build/fetch-deps.sh` clones it
  into the gitignored `carplayd/`), not checked against these binaries.

Read `phase3-device-plugin.md` first. It explains how `carplayd` gets to `startServer`.

## 1. Short answer

- **Port.** The server listens on **TCP 5000**, IPv4 and IPv6, on **all interfaces**. If 5000 is taken, it
  falls back to a random port. **[V]**
- **No HomeKit.** It has no `/pair-setup`, `/pair-verify` or `/fp-setup`. The control channel is plain
  RTSP. **[V]**
- **`/auth-setup` is optional.** It does not gate the session. **[V]** It only matters if SETUP carries
  `et=16` with an `ekey`.
- **Screen keys.** Video frames are **always** decrypted with AES-128-CTR. The key is derived from a 16-byte
  session key: the `ekey` if one was given, otherwise **16 zero bytes**. **[V]**
- **Audio is not decrypted at all.** It arrives as plain RTP. **[V]**
- **The translator controls every key on the radio side.** It never needs the iPhone's keys there. It must
  decrypt what the iPhone sends (ChaCha20) and re-encrypt only the video body (AES-CTR).
- **Correction to an early finding** ("no Curve25519"). MFi-SAP does use Curve25519, inside
  `libAirPlaySupport` under an obfuscated (non-descriptive) function name, recognisable by the Curve25519
  constant 121665. **[V]** Ed25519, ChaCha20, HKDF and pairing are still absent. **[V]** (No import, no string.)

## 2. Listening, address family, Bonjour

### TCP listener

- `AirTunesServer_EnsureCreated` creates the HTTP server:
  - with one big request handler (§3);
  - it stores the listen port **−5000** in the HTTP server object. **[V]**
- `_HTTPServerControl` calls `ServerSocketPairOpen(SOCK_STREAM, TCP, −5000, …)`. **[V]**
- `ServerSocketOpen`:
  - binds the wildcard address;
  - sets `SO_REUSEADDR`, and `IPV6_V6ONLY` on the v6 socket;
  - for a negative port, tries |port| first and **retries with port 0** if bind fails. **[V]**
- `ServerSocketPairOpen` fails only if **both** the v4 and the v6 socket fail. A kernel
  without IPv6, like the emulator, still gets an IPv4 listener. **[V]**
- **No `SO_BINDTODEVICE` or address filter on the listener.** It also accepts connections from 127.0.0.1 or
  `::1`. **[V]** for the bind, **[I]** for "no filter".
- **All other sockets are ephemeral** (port 0), in the **family of the control connection's peer**
  (kept in the session object):

  | Socket | Type |
  |---|---|
  | timing | UDP |
  | events | TCP listen |
  | screen | TCP listen |
  | audio | UDP |

  **[V]** (in each socket's setup code)

### Bonjour

`_UpdateBonjourAirPlay`:

- Registers through `libdns_sd` (`DNSServiceRegister`), so `/opt/mdnsd` must be running:
  - type `_airplay._tcp.`, domain `local.`;
  - port = the real listen port (`AirTunesServer_GetListenPort`);
  - flags 0x800;
  - interface index = `if_nametoindex(interfaceName)` if `interfaceName` is set, else 0 (all
    interfaces). **[V]**
- TXT keys: `deviceid`, `features`, `flags`, `fv` (only if the platform supplies it), `model`,
  `srcvers=210.81`. **[V]** There is **no `pk`/`pi`**, so no pairing is advertised.
- `features` = platform value OR `0x1_44440B80` (a fixed value in libAirPlay). **[V]** The low word
  equals the genuine CarPlay head-unit value noted in `receiver_core/crates/receiver/src/info.rs` (lvalen91/carplayd,
  external). That file
  reads bit 26 as "audio AES MFi-SAPv1" and the high word bits as Car(32), CarPlayControl(37),
  HKPairing(38). This radio sets only bit 32 itself, so **no HomeKit-pairing bit**. **[I]** The bit names
  come from that file, not from this binary.
- On failure it logs "Bonjour failed, retrying" and retries. **[I]** A failure probably does not stop the
  server. Prefs `bonjourDisabled`, `enabled`, `denyInterruptions`, `qosDisabled`, `timeoutDataSecs`,
  `clientOSBuildVersionMin` exist (via `AirPlaySettings`, `/etc/airplay.conf`). **[V]** strings,
  **[I]** effects.
- **Consequence for the translator.** If `carplayd` leaves `interfaceName` empty, or sets it to `wlan0`,
  and `mdnsd` runs, the iPhone on Wi-Fi may see the radio's own `_airplay._tcp` next to the translator's.
  Set `interfaceName` to `lo` or a dummy interface. This is the `accNetworkInterface` key in
  `phase3-device-plugin.md` §11.

## 3. Request handlers (one big function)

- Each request is answered in its own protocol: `RTSP/1.0`, or `HTTP/1.1` when the request line says
  HTTP. **[V]**
- Headers that are read: `CSeq`, `X-Apple-Device-ID` (else the device ID is taken from the peer address),
  `X-Apple-Client-Name`. **[V]**
- Every reply carries `Server: AirTunes/210.81`. **[V]**
- There is **no authentication check before dispatch**. The Digest `WWW-Authenticate` branch only runs for
  one status code that no handler sets. **[V]** for the code, **[I]** "dead".

| Method + path | What it does | Needs |
|---|---|---|
| `OPTIONS *` | Replies with `Public: ANNOUNCE, SETUP, RECORD, PAUSE, FLUSH, TEARDOWN, OPTIONS, GET_PARAMETER, SET_PARAMETER, POST, GET`. **ANNOUNCE, PAUSE and FLUSH are advertised but not handled (404).** | — |
| `GET /info`, `POST /info` | `AirPlayCopyServerInfo`, binary plist. Optional `qualifier` (plist array or URL variable). `X-Apple-ProtocolVersion` → `SessionSetUserVersion`. | — |
| `GET /log` | Rejected ("non-internal build"). | — |
| `POST /auth-setup` | MFi-SAP, see §4. Empty body → 400. | — |
| `POST /command` | Plist `{type, params}` → `AirPlayReceiverSessionControl`. Types compared there: `modesChanged`, `requestUI`, `updateFeedback`. | a session |
| `POST /feedback` | Optional plist → `SessionControl("updateFeedback")`; the result dict is merged into a plist reply. This is the iPhone's keep-alive. **[I]** | a session |
| `POST /diag-info` | 200, empty. | — |
| `SETUP` | §5. Body must be `application/x-apple-binary-plist` or `text/x-apple-plist+xml`, otherwise 400. | — |
| `RECORD` | Parses `X-Apple-Durations` (`au`, `sa`, `ss`, …), calls `AirPlayReceiverSessionStart`, starts a network-change listener. | a session, else 455 |
| `GET_PARAMETER` | `text/parameters`; `name` → device name. | a session, else 455 |
| `SET_PARAMETER` | `text/parameters`, or plist `{property, qualifier, value}` → `AirPlayReceiverSessionSetProperty`. | a session, else 455 |
| `TEARDOWN` | Optional plist (selected streams) → `AirPlayReceiverSessionTearDown`. A full teardown ends the session and sets server `playing` false. | — |
| anything else | 404 | — |

All rows **[V]**, except where marked **[I]**.

### Also seen in the handler

- **Second-client policy (`_requestProcessSetupPlist`).** A second client's SETUP either takes over the
  existing session ("Hijacking connection") or is refused ("Denying interruption"), depending on
  `denyInterruptions`. **[V]** strings, **[I]** policy.
- **`playbackAllowed`.** Before SETUP, the server asks the platform for `playbackAllowed`. It refuses
  ("Setup denied because playback is not allowed") only if the property returns 0 **without** an error.
  **[V]** for the branch, **[I]** that the stock platform returns an error, which means "allowed".
- **Network-change listener.** After RECORD it re-checks the interface of the **control
  socket**. It kills the session if the interface flags lack `IFF_RUNNING` (0x40), or if a second status
  bit is clear ("Interface %s is inactive"). **[V]** If the translator connects over `lo`, this second check
  is a risk (§7, E10). **[I]**

## 4. `/auth-setup` (MFi-SAP v1)

### Flow

- The handler:
  - keeps one SAP object per connection, plus a done flag;
  - calls `APSMFiSAP_Create(…, 1)` and `APSMFiSAP_Exchange`;
  - replies `application/octet-stream`. **[V]**
- Request body: exactly **33 bytes**, `<1: version = 1><32: client Curve25519 public key>`. Anything else is
  an error. **[V]**

### What the radio computes

The radio:

1. makes 32 random bytes, then its Curve25519 public key, then `shared = X25519(priv, clientPub)`;
2. computes `AES key = SHA1("AES-KEY" ‖ shared)[0:16]` and `IV = SHA1("AES-IV" ‖ shared)[0:16]`;
3. asks the Apple chip to sign `SHA1(serverPub ‖ clientPub)` (20 bytes; `APSMFiPlatform_CreateSignature`);
4. fetches the chip certificate (`APSMFiPlatform_CopyCertificate`);
5. encrypts the signature with **AES-128-CTR** (key, IV). The CTR context is kept in the SAP object.
   **[V]**

### Response body

`<32: serverPub><4: BE certLen><cert><4: BE sigLen><AES-CTR(signature)>` **[V]**

### Who proves what

- Only the radio proves itself to the client. The client is never checked; it only does ECDH. **[V]**
- The signature buffer is a fixed **128 bytes**. This fits an RSA-1024
  (CP 2.0-class) chip. **[I]**

### Where the signature comes from

`libAirPlaySupport` → `CarPlayMFICreateSignature` / `CarPlayMFIGetCertificate`
(`libCarPlayPlatformMFI.so`) → `MFI_CreateSignature` / `MFI_GetCertificate` (`libmfi.so`) → RPC to `mfid`
over `/tmp/MFISocket` → I²C chip. **[V]** for the import chain and the socket path string.

### Rate limit

Repeated exchanges are slowed down: up to 4 steps of `SleepForUpTicks`. **[V]**, **[I]** timings.

### Keys and the CTR offset

- `APSMFiSAP_Decrypt` and `APSMFiSAP_Encrypt` run the **same** CTR context, so the keystream continues
  after the signature bytes. A client that wants to send an `ekey` must:
  1. run AES-CTR(key, IV) over `sigLen` bytes, i.e. decrypt the signature or just skip that much keystream;
  2. then encrypt the 16-byte `ekey` with the next keystream bytes. **[V]**
- If this offset is wrong, the radio gets a wrong key, and the video turns to garbage with no error.
- `APSMFiSAP_DeriveAESKey` (SHA-512 of salt ‖ shared) exists but has **no caller** in `libAirPlay.so`.
  **[V]**

### Is it mandatory?

**No.** The SETUP code only touches the SAP object when `et == 16`. **[V]** See §5.

## 5. SETUP

Session and streams can come in one SETUP or in several. The first SETUP on a connection creates the session.

### Session-level keys read

| Key | Type | Use |
|---|---|---|
| `deviceID` | 6-byte hardware address | client ID **[V]** |
| `macAddress` | 6-byte hardware address | **[V]** |
| `name` | string ≤ 0x80 | **[V]** |
| `sessionUUID` | data, must be **16 bytes** if present (else error) | the first 8 bytes become the session ID in logs **[V]** |
| `sourceVersion` | string → `TextToSourceVersion` | **[V]** |
| `et` | int | missing or 1: no key; **16: MFi-SAP**; anything else: "Bad ET" error **[V]** |
| `ekey` | data | `et=16` only: `APSMFiSAP_Decrypt` (fails if `/auth-setup` was not done on **this connection**) **[V]** |
| `eiv` | data, must be 16 bytes | `et=16` only **[V]** |
| `timingPort` | int | the client's NTP port; default **6002** if ≤ 0 **[V]** |
| `osBuildVersion` | string | compared with `clientOSBuildVersionMin`; rejected if too old **[V]** |
| `modelCode`, `udid` | string | passed to the screen code **[V]** |
| `streams` | array | §5.2 |

- `ekey`, `eiv` → `AirPlayReceiverSessionSetSecurityInfo`. **[V]** It:
  - sets up an AES-CBC "frame" context in the session, which nothing ever uses;
  - copies the key and the IV into the session (the key is the screen's master key below).
- The session object is zeroed at creation (`memset`). **[V]** So without `ekey` the master
  key is 16 zero bytes.
- Not read: `timingProtocol`, `eventPort` from the client, `groupUUID`, or any HomeKit-era key. **[V]** (no
  such strings)

### Session reply

- `timingPort` = the radio's own UDP port. **[V]**
- The radio **connects that socket to the client's `timingPort`** and sends NTP-style requests: it is the
  timing *client* ("AirPlayTimeSyncClient"). **[V]**
- `eventPort` = a TCP port the radio listens on. **[V]**

### 5.2 Stream SETUP (each `streams[]` entry)

| `type` | Meaning | Request keys | Radio socket | Reply |
|---|---|---|---|---|
| 100 | main audio (phone calls, Siri: two-way) | `audioFormat` (bitmask → "PCM/16000/16/1" … "AAC-ELD/48000/2"), `audioLatencyMs`, `dataPort` = the client's port for the radio's microphone RTP | UDP | `{type, dataPort}` |
| 101 | alt audio (prompts, alerts) | `audioFormat`, `audioLatencyMs` | UDP | `{type, dataPort}` |
| 110 | screen (H.264) | **`streamConnectionID` (int64, must be non-zero, else error)** | TCP listen | `{type, dataPort}` |
| anything else (for example 102 buffered audio, 120, 130) | — | — | — | **skipped silently**: logged "Unsupported stream type", no reply entry, no error **[V]** |

- The audio buffer depth comes from `audioBufferMainAltWiredMs` or `audioBufferMainAltWiFiMs`, chosen by
  the transport type. So the code knows about Wi-Fi. **[V]**
- There is **no separate RTCP or control port** for audio. **[V]** (no such key)
- All of the above **[V]** (the stream SETUP code). After the streams, `AirPlayReceiverSessionPlatformControl`
  runs (the platform hook). **[V]**

### Stream encryption on the radio

**Screen.** `AirPlay_DeriveAESKeySHA512ForScreen` **[V]**:

```
key = SHA-512("AirPlayStreamKey" + decimal(streamConnectionID) ‖ masterKey16)[0:16]
iv  = SHA-512("AirPlayStreamIV"  + decimal(streamConnectionID) ‖ masterKey16)[0:16]
```

- This is called **unconditionally** for every type-110 stream, with `masterKey16` = the session's key (the `ekey`, or zeros). **[V]**
- The context is AES-128-CTR (`AirPlayReceiverSessionScreen_SetSecurityInfo`).
- `eiv` plays no part in the screen key.
- This is the same derivation UxPlay uses for legacy mirroring, without UxPlay's extra mixing with the
  pair-verify secret. **[P]** for UxPlay.

**Screen wire format.** **[V]** (the screen receive loop)

- The data is a repeated 128-byte header plus a body.
- Header bytes 0–3: body size (LE). Byte 4: opcode.
- **Only opcode 0 (video frame) bodies are decrypted**: `AES_CTR_Update`, in place, with **one continuous
  keystream across all frames**. Then `ScreenStreamProcessData`.
- Headers and the other opcodes (1 = avcC config, …) are plain. **[V]** for "opcode ≠ 0 takes another
  branch"; **[P]** for the opcode names.
- Idle with no data: "Sender went dead. Stopping." (heartbeat timeout). **[V]**

**Audio (100/101).** **[V]**

- `libAirPlay.so` imports no `AES_CBCFrame_Update` and no other AES or ChaCha decrypt call for audio.
- The CBC context from `SetSecurityInfo` is only read by a debug printer.
- So **RTP audio payloads are used as received (plain)**.

## 6. Radio → iPhone direction (event channel and others)

- **Event channel.**
  - The radio listens on `eventPort`. It accepts with `SocketAccept` and `HTTPClientCreateWithSocket`.
  - Once the client connects (logged "Events started on port %d to port %d"; that this happens at
    RECORD is **[I]**), the radio is the **HTTP client**. It sends `POST /command RTSP/1.0` with a binary plist.
    **[V]**
  - It is plain text. **[V]**
- **Commands the radio sends** (strings in the send paths and the HID code). **[V]**
  for the strings, **[I]** for the exact set on the wire:

  | Command | Contents |
  |---|---|
  | `changeModes` | `{params: {appStates[…appStateID, state, speechMode], resources[…resourceID, transferType, transferPriority, takeConstraint, borrowConstraint, unborrowConstraint]}, reasonStr}` |
  | `requestUI` | optional `url` |
  | `forceKeyFrame` | — |
  | `requestSiri` | `siriAction` |
  | `setNightMode` | `nightMode` |
  | `setLimitedUI` | `limitedUI` |
  | `hidSendReport` | `{uuid, hidReport}`: touch and buttons from the virtual HID devices |

- **iPhone → radio.**
  - `POST /command` with `modesChanged` (the iPhone's view of screen, audio, phone, speech and turn-by-turn
    ownership), `requestUI`, `updateFeedback`. **[V]**
  - `POST /feedback` (keep-alive). **[V]**
  - `SET_PARAMETER` (properties). **[V]**
- **Timing.** The radio sends UDP NTP-style requests to the client's `timingPort`. The client answers.
  **[V]** for the direction; **[I]** for the packet format, the classic AirPlay NTP timing packets.
- **Microphone uplink.** Type 100 RTP from the radio goes to the client's `dataPort`. **[V]** (`SockAddrSetPort`
  in the stream setup)
- **Every return path goes to the control connection's peer address.** If the translator is the client,
  everything comes back to the translator, never straight to the iPhone. **[V]** (the session's peer address is
  copied for every socket)

## 7. Wireless iPhone vs. this server, and the translator

### What a wireless iPhone does [P]

Sources:
- `vendor/ncm_carplayd/receiver_core` in [lvalen91/carplayd](https://github.com/lvalen91/carplayd) (external):
  `crates/pairing/src/{setup,verify}.rs`,
  `crates/receiver/src/{server,stream,session,events}.rs`, `crates/mfi/src/sap.rs`;
- shairport-sync / owntone `pair_ap` (the labels `wcpd/src/hap.rs` already uses);
- pyatv (HomeKit-style AirPlay pairing and HKDF labels);
- the openairplay AirPlay 2 notes (features bits, `/info`, `/auth-setup`);
- UxPlay (screen packet header, legacy AES-CTR mirroring keys);
- mofman's wcp (Bluetooth, iAP2 and Wi-Fi handover only; on the Desay radio the receiver itself does the
  pairing).

The steps:
- Discovery: Wi-Fi details come over Bluetooth iAP2, then mDNS `_airplay._tcp`. The TXT has `pk` and the
  features include HomeKit pairing.
- Then `GET /info`, `POST /pair-setup` (SRP-6a, or transient, or MFi-signed) and `POST /pair-verify`
  (X25519 + Ed25519).
- Control channel after pair-verify:
  - ChaCha20-Poly1305 frames `[len u16 LE][ciphertext][tag]`, with a counter nonce for each direction;
  - keys = HKDF-SHA512(shared, `Control-Salt`, `Control-Read/Write-Encryption-Key`).
- SETUP has no `et`/`ekey`. The event channel uses `Events-Salt`.
- Streams use HKDF-SHA512(shared, `DataStream-Salt<streamConnectionID>`,
  `DataStream-Output/Input-Encryption-Key`):
  - screen: ChaCha20-Poly1305 per frame, AAD = 128-byte header, nonce = 4 zero bytes + a 64-bit LE frame
    counter;
  - audio: ChaCha20-Poly1305 per RTP packet, laid out `[ct][tag16][nonce8]`, AAD = RTP bytes 4–12.

### Translator design table

| Wireless step | Translator, iPhone side | Translator, radio side | Radio expects |
|---|---|---|---|
| Discovery | Advertise `_airplay._tcp` on `wlan0` with `pk` and its own features (`probe.rs`, port 7000) | Make the radio's own Bonjour stay off `wlan0` (`interfaceName` = `lo`/dummy, or no `mdnsd`) | nothing |
| `GET /info` | Answer itself: the radio's `/info` plus pairing bits, `pk`, the translator's `deviceID` | Fetch `GET /info` from `127.0.0.1:5000` once | no auth **[V]** |
| pair-setup / pair-verify | `hap.rs` (done; MFi pair-setup uses the chip through `mfid`) | — | radio has none **[V]** |
| Encrypted RTSP | Decrypt and re-encrypt with the `hap.rs` `Channel` | Plain RTSP to TCP 5000, one connection per iPhone session | plain RTSP/1.0 **[V]** |
| (none on the iPhone side) | — | Optional `POST /auth-setup` with the translator's own X25519 key; ignore or verify the signature | 33-byte body **[V]** |
| SETUP (session) | Read the iPhone's plist; reply with the **translator's** `eventPort`/`timingPort` | Forward it with `timingPort` = the translator's relay port; add `et=16` + `ekey` (CTR after `sigLen` bytes) + `eiv`, or leave all three out (zero key) | §5 **[V]** |
| Timing | Relay radio NTP requests to the iPhone's timing port and replies back (UDP proxy) | Answer on the translator's `timingPort` | radio = NTP client **[V]** |
| Event channel | Accept the iPhone on the translator's `eventPort`; encrypt with `Events-*` keys **[P]** | Connect to the radio's `eventPort`; relay the radio's `POST /command` (and the replies) | plain **[V]** |
| `/command`, `/feedback`, SET/GET_PARAMETER, RECORD, TEARDOWN | Decrypt and forward | Forward unchanged | §3 **[V]** |
| Stream 110 | Accept the iPhone on its own `dataPort`; ChaCha20-Poly1305 open per frame **[P]** | Connect to the radio's `dataPort`; same 128-byte header; body re-encrypted AES-128-CTR (continuous stream) with the §5 key, same `streamConnectionID` | **[V]** |
| Streams 100/101 | Open ChaCha20-Poly1305 per packet **[P]** | Send plain RTP to the radio's UDP `dataPort`; relay the radio's mic RTP back, encrypted with the input key | plain RTP **[V]** |
| Stream 102 (buffered media audio) | Do not advertise 102 in the `/info` the translator serves | — | ignored **[V]** |

### Hard parts and risks

1. **Will iOS start *wireless* CarPlay on a 210.81-era session?** **[I]** The translator fakes `/info`,
   but the radio still drives the session. Examples of possible gaps: `modes`, missing `enabledFeatures` in
   the SETUP reply, no type 102, NTP rather than PTP timing, old `sourceVersion`. If iOS needs something
   210.81 never sends, the translator has to synthesise it. This is the biggest risk.
2. **Re-encrypting media.** Video needs ChaCha20-Poly1305 open plus AES-CTR, both in software on one
   Cortex-A9. Audio only needs the open. **[I]** Probably fine at CarPlay bitrates (a few Mbit/s), but it is
   untested.
3. **`lo` and the "interface inactive" check** after RECORD (§3) could kill sessions. Fallback: a dummy or
   veth interface that reports as active.
4. **One Apple chip, two users.** `hap.rs` MFi pair-setup (through `mfid`) and the radio's `/auth-setup`
   both sign with the chip. Both go through `mfid`, so they are serialised. **[I]** The translator can avoid
   the second use by leaving out `et` (zero key).
5. **The iAP2 control path over Wi-Fi** (wireless CarPlay also carries iAP2 messages) is outside this
   server. It is handled separately (`wcpd`, `carplay_App`).

## 8. Experiments for the emulator (once a session starts there)

These need the phase-3 stand-in plug-in and `cpclient` so that `startServer` runs.

- **E1.** After `Device Status: 3`, read `/proc/net/tcp` and `/proc/net/tcp6`. Expect a listener on 5000
  (0x1388), v4 only in the emulator.
- **E2.** `GET /info RTSP/1.0` with `CSeq: 1` from the guest to 127.0.0.1:5000. Save the plist: keys,
  `features`, `displays`, `audioFormats`, `hidDevices`.
- **E3.** `POST /auth-setup` with a 33-byte body. With no chip in the emulator, expect an error status.
  Then try a stub `libCarPlayPlatformMFI.so` that returns a fixed cert and 128 bytes, and check the response
  layout and the CTR offset rule.
- **E4.** Session SETUP **without** `et`. Expect 200 with `eventPort` and `timingPort`. Check that NTP
  requests arrive at our `timingPort` and answer them.
- **E5.** Stream SETUP 110 with `streamConnectionID`. Connect, send opcode 1 (avcC) and an opcode-0 frame
  encrypted with the zero-key derivation. Watch `AirPlayReceiverSessionScreen` logs and the screen
  plug-in. The emulator has no VPU, so expect a decoder error, not a picture.
- **E6.** Repeat E5 with `et=16`, `ekey`, `eiv` (needs the E3 stub). Prove the `sigLen` keystream offset.
- **E7.** Stream SETUP 100/101 with plain RTP. Check the audio plug-in logs and the mic RTP to our
  `dataPort`.
- **E8.** Stream type 102. Confirm the reply lacks it and nothing fails.
- **E9.** RECORD, then connect to `eventPort`. Log the radio's `POST /command` bodies (`changeModes`,
  `requestUI`, `hidSendReport` after a touch in the VNC window) and answer 200.
- **E10.** With a session on `lo`, bring a dummy interface up and down (a network-change event). Does
  "inactive; killing session" fire?
- **E11.** `POST /feedback` every 2 s. Does the session survive without it, and how long until "Sender went
  dead" with no screen data?
- **E12.** Run `mdnsd` and see whether `_airplay._tcp` is registered, on which interface and port. Then
  repeat with `interfaceName=lo`.
- **E13.** Which `carplayd` delegate calls and `carplay_App` resource requests follow SETUP and RECORD.
  Does `playbackAllowed` ever deny?
- **On the car** (WCPTEST6 listen test): does the iPhone over Wi-Fi go straight to `/pair-setup` and
  `/pair-verify`? With which method and flags (transient? MFi?), and which SETUP keys does it send?
  Optionally advertise exactly this radio's features (no pairing bit) once, to see whether iOS falls back to
  `/auth-setup` over Wi-Fi. If it does, a much simpler translator becomes possible.

## 9. Open questions

- Is the network-change "inactive" bit set for `lo` or a dummy interface? (E10)
- What exactly does the platform return for `playbackAllowed`, and do other platform properties gate SETUP?
- What does iOS require from a *wireless* session that 210.81 lacks (§7 risk 1)? Only a real iPhone can
  answer that.
- Do `carplay_App` and `carplayd` need anything from iAP2 (for example the iAP2 session callback) before the
  screen and audio are granted to CarPlay?
- The exact NTP packet format and the timing tolerance over Wi-Fi RTT through a relay.
- The `fv` TXT key and `statusFlags`: what the platform supplies.

## 10. Emulator results (step 3)

Everything in this section is **[emulator]**: the stock 5614 `carplayd`, `libAirPlay.so` and
`libAirPlaySupport.so` running in the whole-radio emulator. Three stand-ins were used: the device plug-in
(`devshim`), the MFi plug-in (`mfishim`: dummy 608-byte certificate, all-zero signature) and, from run 9 on,
the screen plug-in (`screenshim`). Nothing here proves anything about the real radio or a real iPhone.

### Set-up

- **`test/full-emulator/phase3/apclient.c`** (+ `bplist.c`, `apcrypto.c`) plays a wired iPhone against
  127.0.0.1:5000:
  - plain RTSP;
  - its own bplist writer and reader;
  - its own AES-128-CTR and SHA-512 (FIPS vectors checked at start with `-S`);
  - an NTP responder thread, an event-channel thread and a mic/RTP receive thread.
  - It was first tested against a Python mock (`plistlib` + `cryptography`) in the build container.
- **`aptrace.c`** is preloaded into `carplayd`. It logs four calls that `libAirPlay` imports from
  `libAirPlaySupport` (this is the oracle):
  - `AES_CTR_Init` (key, nonce);
  - `AES_CTR_Update` (decrypted output);
  - `SHA512_Update_compat` (inputs of 48 bytes or less);
  - `ScreenStreamProcessData` (input and result).
- **`screenshim.c`** stands in for `libCarPlayPlatformScreen.so`.
  - The stock plug-in fails in the emulator: `Error in opening firmware binary file` (no VPU firmware),
    then `[ASSERT] VpuWrapperCreate` and `[ASSERT] CarPlayScreenCreate`. After that `carplayd` closes the
    screen data connection at once (run 8).
- **The test video frame** is one 800×480 baseline IDR, made with Ubuntu's `x264` by `make_frame.sh`. It
  lives in the git-ignored `build/phase3/`.
- **`phase3.sh` pass D** (now the default):
  1. starts `carplayd` with `devshim` + `aptrace` (+ `screenshim`);
  2. runs `cpclient -t 400 lo` (Create + Start) and waits until :5000 listens (13 s);
  3. runs `apclient -L 1 -T 30 -Q 20` (full run);
  4. runs `apclient -L 2 -U -D -a [-M] -T 8` (variants on a second connection).
- **Logs:** `build/phase3-runs/run8.log` (stock screen plug-in), `run9.log` (screenshim),
  `run10.log` (+ `modesChanged`).
- **Screenshots:** `run8/9/10-shot-*.png`. All 15 are byte-identical: the HMI stays on the FM page.
  `cpclient` is not `carplay_App`, so nothing asks the HMI to show CarPlay.

### Per request

| Request | Sent | Came back [emulator] |
|---|---|---|
| `GET /info` | no body | 200, bplist with 18 keys. See the `/info` content below. |
| `POST /info` | bplist `{qualifier:[txtAirPlay]}` | 200, the same keys plus `txtAirPlay` (99 bytes: the Bonjour TXT record, `deviceid=00:00:00:00:00:00`, `features=…`) |
| `POST /auth-setup` | 33 bytes: `01` + 32 random bytes | 200, `application/octet-stream`, 776 bytes = serverPub 32 + certLen 608 + cert + sigLen 128 + sig. **Layout in §4 confirmed.** `aptrace` showed an `AES_CTR_Init` plus one 128-byte `AES_CTR_Update`, so the signature is AES-CTR encrypted. No rate-limit delay on the first call. |
| `SETUP` session | bplist `deviceID`, `macAddress` (string "02:AA:…"; run 9/10 second client: 6-byte data), `name`, `model`, `sessionUUID` (16-byte data; second client: UUID string), `sourceVersion` "770.8.1", `osBuildVersion`, `osName`, `osVersion`, `timingProtocol` "NTP", `timingPort`. **No `et`/`ekey`/`eiv`.** | 200, `{eventPort, timingPort}`, nothing else. Console: `[AirPlay] HID started`. No variant was rejected: string and data `deviceID`, string and data `sessionUUID`, and an unknown modern `sourceVersion`. Not rejected is not the same as parsed. The `D=0x02aabbccddee` in the session log may come from the `X-Apple-Device-ID` header (always sent), and a wrong-typed key may simply be ignored. |
| `SETUP` stream 110 | `{streams:[{type:110, streamConnectionID:20015998341291}]}` | 200, `{streams:[{type:110, dataPort}]}`. **At this moment the radio derives the screen key; see below.** |
| `SETUP` stream 100 | `audioFormat` 0x4, `audioLatencyMs` 50, `audioType` "default", `dataPort` | 200 with `dataPort`. Console: `Main audio setting up PCM/8000/16/1 for default, input no, loopback no, volume no`, then `[AudioStream] MainAudio: resourceStatus: false`. |
| `SETUP` stream 101 | `audioFormat` 0x800, `audioLatencyMs` 50 | 200 with `dataPort`. Console: `Alt audio setting up PCM/44100/16/2`; the ALSA device `hw:1,2` opened (44100 → 48000 ASRC). |
| `RECORD` | no body | 200. `AirPlay session started: From=apclient D=0x02aabbccddee A=127.0.0.1:… T=Enet …`. `cpclient` got `resourceRequest resource=2 requestType=1`, `notification 4` and the start completion (status 0). `Main/Alt: Starting audio in 50 ms`. |
| `POST /command` `modesChanged` (run 10) | `{type:modesChanged, params:{appStates:[], resources:[{resourceID:1, entity:1}, {resourceID:2, entity:2}]}}` | 200. Console: `Modes changed: screen controller, mainAudio accessory, speech n/a (n/a), phone n/a, turns n/a`. Then `cpclient` got `getPlatformInfo resource=1`, `resourceRequest resource=1 requestType=-1` (answered 0) and `resourceChanged screenEntity=2 audioEntity=2`. What 2 means in the client's enum is not reversed; "accessory" is a guess **[I]**. |
| Screen data | 128-byte header + body. Opcode 1: avcC, width and height as floats at +16 and +20. Opcode 0: AVCC frame, AES-CTR encrypted. Opcode 2: empty heartbeat, every 1 s. IDR repeated every 3 s. | Stock plug-in: connection closed (VPU, above). With `screenshim`: connection accepted, `[ScreenStream] Screen stream Strated` [sic]. **Every frame decrypted correctly** (below). But `ScreenStreamProcessData` returned **−6774** for every frame, and the plug-in was never called. Neither `ProcessHeader` nor `ProcessData` ran: `[ScreenStream] Screen: resourceStatus: false`. |
| Audio RTP | 100 plain RTP packets each to the main and alt `dataPort` (PT 96, silence, 10 ms each) | No error. Nothing observable came back: no mic RTP (main audio was set up with `input no`). |
| `POST /feedback` | no body, every 2 s | 200, bplist `{streams:[{type:100, sr:8000.0}, {type:101, sr:44100.0}]}` (`sr` is a real number) |
| `GET_PARAMETER` | `text/parameters` "name\r\n" | 200, `name: CarPlay` |
| `SET_PARAMETER` | `text/parameters` "volume: -15.000000" | **451 Parameter Not Understood**. The text form is not taken. The plist form was not tried. |
| `TEARDOWN` | no body | 200. `Teardown`, HID stopped, main and alt audio torn down, `AirPlay session ended: Dur=51s Reason=0/0x0 noErr`, `Screen stream stopped`, `Finalize session`. The radio closes the event connection. **`carplayd` survives, and a second client right after gets a full new session.** |

### `/info` content [emulator]

- **Keys:** `manufacturer`, `model`, `name` ("CarPlay"), `firmwareRevision`, `hardwareRevision`, `OSInfo`,
  `bluetoothIDs`, `rightHandDrive`, `nightMode`, `keepAliveSendStatsAsBody` = true, `protocolVersion`
  "1.0", `sourceVersion` "210.81", `statusFlags` 4.
  - The values come from `cpclient`'s `accInfo`. On the car they come from `carplay_App`.
- **`deviceID` and `macAddress` are both "00:00:00:00:00:00"** with interface `lo`. The radio takes them
  from the interface, so on the car expect the real interface's MAC. **[I]**
- **`features` = 0x144440B80.** This matches §2 exactly.
- **`audioFormats`:**
  - type 100: input 0x54, output 0x8854;
  - type 101: output 0x8800.
- **`audioLatencies`:** 17 entries, each with `type`, `audioType` (default, media, telephony,
  speechRecognition, alert), `sr`, `ss`, `ch` and in/out latency. Together with the console's
  "PCM/8000/16/1" for 0x4 and "PCM/44100/16/2" for 0x800, this fixes the bit meanings in use:
  - 0x4 = 8k mono;
  - 0x10 = 16k mono;
  - 0x40 = 24k mono;
  - 0x800 = 44.1k stereo;
  - 0x8000 = 48k stereo.
  - The other bits are **[I]**.
- **No `displays` and no `hidDevices` key in `/info`.** The screen (800×480, 60 FPS) and the 3 HID devices
  are registered inside `carplayd` (console `[Screen] Registered screen …`, `[HID] Registered HID …`).

### Screen encryption: the zero-key hypothesis is confirmed [emulator, seen]

- **`aptrace`, at stream SETUP 110:**
  - `SHA512_Update "AirPlayStreamKey20015998341291"`, then 16 zero bytes;
  - `SHA512_Update "AirPlayStreamIV20015998341291"`, then 16 zero bytes;
  - `AES_CTR_Init key=f3c38455eaa6daef6a4dbb57ae639bcd nonce=8a6f14aaba037e28f23e89434edca3fd`.
- **These are byte-identical to apclient's own derivation.** The `streamConnectionID` is printed in
  unsigned decimal, and the master key is 16 zero bytes when `ekey` is absent.
- **`AES_CTR_Update`, all 16 frames over 2 sessions:** the output starts
  `00 00 08 46 65 88 84 04 …`. That is exactly apclient's plaintext (AVCC length 0x846 + IDR NAL header
  0x65).
  - The frame body is 2122 bytes, not a multiple of 16. So frames 2–12 start mid-block. They still decrypted
    correctly. This confirms two things:
    - **one continuous keystream across frames**, with the partial block carried over;
    - a big-endian counter. Only about 1600 blocks were used, so only a carry into the second-lowest
      byte was exercised. That apclient's full 128-bit increment matches beyond that is **[I]**.
- **Opcode 1 (avcC) is not run through AES. [V]** Only opcode-0 bodies reach `AES_CTR_Update` (the
  count of `AES_CTR_Update` calls equals the number of opcode-0 frames).
- **Correction to §5.** The decrypt in `ProcessFrames` is gated by a flag in the screen object, which
  `SetSecurityInfo` sets when `AES_CTR_Init` succeeds. Since the derivation always runs for type 110, it is
  effectively always on. **[V]** The flag, **[emulator]** "always on".

### Timing [emulator, seen]

- The radio sends classic AirPlay NTP requests from its `timingPort` to ours: 32 bytes,
  `80 d2 00 07`, transmit time at +24.
  - The very first request at RECORD has a non-wall-clock transmit time (`83aa7e80…`). Later ones use wall
    clock.
- apclient's reply is `80 d3`, originate = their transmit, receive = transmit = now. The radio then asked
  about once a second (54 requests in 52 s).
- In run 9 only, `carplayd` logged once `### Time sync receive error: -6710 kRangeErr` and
  `Time negotiate receive error: -6710` at the start. The session went on normally. Probably a reply to
  the first, odd request. **[I]**

### Other observations [emulator]

- **The event channel stays silent.** The radio never sent a `POST /command` (no `changeModes`, no
  `requestUI`, no `forceKeyFrame`) in five sessions, including after `modesChanged`.
  - The TCP connect to `eventPort` succeeded. But the log line "Events started on port …" never appeared
    (its log category may simply be off). So it is **not shown** that the radio's event client is
    attached.
  - One pointer that it is not: on −6774 (below), `ProcessFrames` calls
    `AirPlayReceiverSessionScreen_SendCommand(102)` every 16th frame. 102 = 'f', probably force key
    frame. **[V]** The literal in that code is −6774. **[I]** That this should reach the iPhone as
    `forceKeyFrame`. Still, no event arrived.
  - So either the event channel is not working, or that command stays inside the screen code.
    **Open (N4).**
- **The `lo` "interface inactive" check (E10) did not fire.** There was no "inactive" log in about 50 s
  after RECORD per session (3 runs) on `lo`. No network-change event was triggered, so E10 is only
  partly answered.
- **Dead sender (E11).** With `screenshim`, apclient sent no screen data for 20 s. Over those 20 s there
  was no "Sender went dead" log, and the session ended only at TEARDOWN.
  - apclient's "screen connection still open" lines only mean that it did not try to send. The socket
    state was **not checked**.
  - Either the timeout is longer than 20 s, its log category is off, or it does not run while the screen
    resource is not owned. **[I]**
- **`playbackAllowed` never denied SETUP (E13).** The `cpclient` callbacks are listed in the table above.

### What is still blocking a picture

- Frames now reach `ScreenStreamProcessData` decrypted.
- That function calls the plug-in only when two fields of the stream are set **[V]**:
  - a byte written by `_ScreenStreamSetProperty`, among others;
  - the plug-in handle.
- Otherwise it takes another path that returns −6774. Its caller treats −6774 as "not an
  error" (no log) **[V]**.
- That this property byte is the one behind `[ScreenStream] Screen: resourceStatus: false` is **[I]**.
  It fits the log line and `AirPlayReceiverSessionSetScreenResourceState`.
- `modesChanged` with screen = controller was accepted, but `carplayd` resolved it to `screenEntity=2`.
- Something on the accessory side must set the screen resource state. Probable candidates:
  - **[I]** `carplay_App` calling `CarPlayAvailableResource` / `CarPlayAcquireResource` /
    `CarPlayReleaseResource` (exported by `libCarPlayClient.so`, not reversed yet);
  - **[I]** the HMI's VMF path, ending in `AirPlayReceiverSessionSetScreenResourceState`.
- The same is likely true for main audio (`MainAudio: resourceStatus: false`).

### Claims checked

| Claim (section) | Result |
|---|---|
| TCP 5000, no auth before dispatch, plain RTSP (§1, §3) | confirmed |
| `/auth-setup` optional; reply layout (§4) | confirmed (session without it; layout 32 + 4 + cert + 4 + 128) |
| SETUP without `et`: master key 16 zero bytes; screen key = SHA-512(label+decimal id ‖ master)[0:16] (§5) | **confirmed byte for byte** |
| One continuous CTR keystream across opcode-0 frames; headers and opcode 1 plain (§5) | confirmed |
| `sessionUUID` must be 16-byte data (§5) | a UUID string is **not rejected**; not shown to be parsed |
| `deviceID` as hardware address (§5) | string and 6-byte data both **not rejected**; not shown to be parsed (the header carries the same ID) |
| Session reply = `eventPort` + `timingPort`; the radio is the NTP client (§5, §6) | confirmed; classic `0xd2`/`0xd3` packets |
| Stream replies `{type, dataPort}` (§5.2) | confirmed for 110, 100, 101 |
| Audio not decrypted (§5) | consistent: no `AES_CTR_Update` for RTP. No audio path observed past the resource state. |
| `POST /feedback` is the keep-alive (§3) | 200 with stream stats; whether it is *required* is not tested |
| `SET_PARAMETER` text/parameters (§3) | 451 for "volume" |
| Event channel: radio sends `POST /command` (§6) | not seen (silent) |
| `lo` "inactive" kills the session (§3, §7 risk 3) | did not happen in ~50 s without network events |

### For the translator's radio side (from these runs; items marked [I] or [V] are not from them)

1. One plain RTSP connection to 127.0.0.1:5000. `GET /info` works without anything first.
2. SETUP the session with the iPhone's keys passed through. No `et`/`ekey`. String or data forms of
   `deviceID`/`sessionUUID` were not rejected; whether they are parsed is untested.
3. Answer NTP on our own `timingPort` (classic 32-byte packets).
4. Connect to `eventPort` at once and answer 200. **[I]** Whether the radio actually uses it is
   open; see above.
5. SETUP streams 110 (same `streamConnectionID` as the iPhone's), 100 and 101; then RECORD; then forward
   the iPhone's `modesChanged`.
6. Video:
   - keep the 128-byte headers;
   - re-encrypt only opcode-0 bodies;
   - use AES-128-CTR with key/IV = SHA-512("AirPlayStreamKey"/"AirPlayStreamIV" + decimal id ‖ 16 zero
     bytes)[0:16];
   - one keystream for the whole connection.
7. Audio: plain RTP to the `dataPort`s. **[V]** This is from the static analysis. The RTP sent here
   was never observed being used (main audio `resourceStatus: false`).
8. The radio itself must also be put into "CarPlay owns the screen". This is outside the AirPlay
   connection (carplay_App/HMI side).

### Next experiments

- **N1.** Reverse `CarPlayAvailableResource` / `CarPlayAcquireResource` in `libCarPlayClient.so` and how
  `carplay_App` calls them. Call them from `cpclient` after RECORD. Expect `Screen: resourceStatus: true`
  and `screenshim` `ProcessHeader`/`ProcessData` calls with the plaintext AVCC frame.
- **N2.** Once frames reach the plug-in:
  - send a P-frame;
  - send a wrong-key frame, to see how a bad key shows up (garbage at `screenshim` vs. an error);
  - redo E11 (dead sender).
- **N3.** E10 properly: bring up a dummy interface and toggle it during a session.
- **N4.** `SET_PARAMETER` as a plist `{property, value}`; `POST /command requestUI`; and the radio's own
  `changeModes` after N1.
- **N5.** On the car (WCPTEST6): the iPhone's real SETUP keys over Wi-Fi, to compare with what this
  server accepted.

## 11. Step 3b results

Everything observed here is **[emulator]**: run 11, `build/phase3-runs/run11.log`. It used the same stand-ins
as §10, `screenshim` included. Static findings are marked **[V]**. Nothing here is shown for the real radio.

### What changed in the test kit

- **`cpclient`** now does carplay_App's resource part (see `phase3-device-plugin.md` §11, "Resources and the
  screen grant"):
  - `-P` sets how each screen request is answered: `d` = return 0, then call `CarPlayAvailableResource` 1 s
    later; `i` = return 1.
  - `-A` is the return value for audio requests.
  - `-x S:T:ACTION` runs an action T seconds after session S started: take, untake, borrow or unborrow,
    `avail`, `applaunch`.
- **`apclient`**:
  - `-m S,A` sets the entities in its `modesChanged`.
  - `-W N` sends picture N with a wrong key, but keeps the keystream position.
  - `-E` answers the radio's `changeModes` with a matching `modesChanged`, as an iPhone would.
  - It sends the avcC before every IDR.
  - It cycles through IDR, P, P (`make_frame.sh` now makes 3 pictures), one per second.
- **`aptrace`** also logs `AirPlayReceiverSessionSendCommand` (with the session's event client),
  `HTTPClientSendMessage`, `ChangeModes`, `RequestUI`, `Set{Screen,Audio}ResourceState` and
  `Screen_SendCommand`.
- **`phase3.sh` pass D**:
  - cpclient runs with `-P di -A 1`, plus the actions `applaunch` at 8 s, take screen at 12 s, untake at 18 s,
    borrow audio at 22 s and unborrow at 26 s.
  - apclient session 1 runs with `-m 1,1 -W 5 -E`.
  - It adds network-change events on `lo` (N3).

### N1: the screen reaches the plug-in

**Cause of run 10's block.** cpclient returned 0 to the screen request and never called
`CarPlayAvailableResource`. For carplayd a 0 means "not now", so the request stayed pending. **[V]**

Run 11 sequence:

1. **Start.** `SetScreenResourceState(1)` and `SetAudioResourceState(1)` at session creation: the accessory
   owns both, from `CarPlayStart` transfer 1.
2. **RECORD.** Audio request `resourceRequest(2, 1)`. cpclient returned 1. The radio logged
   `MainAudio: resourceStatus: true` and `resourceChanged screenEntity=2 audioEntity=1`.
3. **`modesChanged`** (screen 1, audio 1). The radio logged `Modes changed: screen controller, mainAudio
   controller`, then sent `getPlatformInfo(1)` and `resourceRequest(1, -1)`. cpclient returned 0.
   - The screen stream started with `Screen: resourceStatus: false`.
   - The first IDR got −6774.
4. **About 1 s later.** cpclient called `CarPlayAvailableResource(h, 1)`, which returned 0. Then:
   - `SetScreenResourceState(0)`;
   - `Screen_SendCommand('r')`;
   - `Screen: resourceStatus: true`;
   - `resourceChanged screenEntity=1 audioEntity=1`;
   - screenshim `Start`.
5. **Frames reach the plug-in.**
   - First `ProcessHeader` (36 bytes): SPS/PPS in Annex B form. The radio converts the avcC.
   - Then `ProcessData` (1754 bytes): the IDR, also in Annex B form (`00 00 00 01 65 88 84 09 …`, equal to
     apclient's plaintext after the start code).
   - That first IDR was sent **before** the grant and had been refused with −6774, yet it was delivered right
     after the grant. So the stream keeps the last config and keyframe and replays them when the screen is
     granted. **[I]** The translator does not have to force a key frame at this moment.
   - From then on `ScreenStreamProcessData` returned 0. The plug-in got every picture: 31 data calls in
     session 1 for 31 pictures sent, and one `ProcessHeader` for each IDR. screenshim's "NOT a valid AVCC"
     label on the header lines is its own misreading of Annex B.
6. **Second request** (after the untake, below). Policy `i` returned 1 and the screen was granted at once:
   `SetScreenResourceState(0)`, `resourceStatus: true`, `screenEntity=1`.
7. **Session 2** (no `modesChanged`) **inherited** the granted state. carplayd keeps its screen and audio resource
   state between sessions, and only `CarPlayStart` resets them. **[V]** Session 2 started with `Screen: resourceStatus:
   true`, and frames went straight to the plug-in.

**Taking the screen back does not stop the frames.**

- After take-screen, the radio's `changeModes` and our answering `modesChanged` (screen accessory) led to
  `SetScreenResourceState(1)`. But there was no `resourceStatus: false`. `ProcessHeader` calls went on, and
  `ScreenStreamProcessData` kept returning 0.
- This matches the code: `SetScreenResourceState` only sends the `'r'` command for state 0.
  **[V]**
- So on the car, hiding CarPlay is the HMI's job (the video layer), not the stream's. **[I]**

### N2: P-frames, wrong key, dead sender

- **P-frames.**
  - `ProcessData` 211 and 182 bytes, `00 00 00 01 41 9a …`, equal to the plaintext.
  - CTR stays continuous across IDR and P bodies of different sizes, with partial blocks.
- **Wrong key (picture 5).**
  - The plug-in got 211 bytes of garbage (`b2 33 df d3 …`). `ScreenStreamProcessData` returned 0.
  - There was no error and no log.
  - The next picture decrypted correctly again, because the keystream position was kept.
  - **So a wrong key on the radio side fails silently.** The translator has to check its own derivation
    (aptrace or screenshim in the emulator).
- **Dead sender, with the screen granted.**
  - 20 s with no pictures (heartbeats stopped too, because the -Q phase sends nothing on the screen
    connection): no "Sender went dead". The session ended normally at TEARDOWN.
  - Either the timeout is over 20 s, or its log category is off. Still open.

### N4: the event channel works; it was only idle

- The radio sends on the event channel as soon as something asks it to. aptrace shows
  `AirPlayReceiverSessionSendCommand … eventClient=<set> … -> 0` and `HTTPClientSendMessage -> 0`.
- The "Events started" log line never appears; its log category is off **[I]**.
- Run 10 was silent because nothing on the accessory side asked for a command. Only `carplay_App` (absent)
  triggers them.

| Trigger (cpclient) | Radio → apclient on the event channel (`POST /command RTSP/1.0`, bplist) |
|---|---|
| `CarPlayAppLaunch(h, NULL, NULL, NULL)` | `{type: "requestUI"}` (no url) |
| `CarPlayAcquireResource(h, 1, Take, {2,2,1})` | `{type: "changeModes", params: {resources: [{resourceID 1, transferType 1, transferPriority 500, takeConstraint 500, borrowConstraint 100}]}}` |
| `CarPlayReleaseResource(h, 1, Untake)` | `changeModes`, resources `[{resourceID 1, transferType 2}]` |
| `CarPlayAcquireResource(h, 2, Borrow, {2,0,3})` | `changeModes`, resource 2, transferType 3 |
| `CarPlayReleaseResource(h, 2, Unborrow)` | `changeModes`, resource 2, transferType 4 |

- **Wire values.** On the wire the priorities and constraints are carplayd's table values (500, 100, …), not the
  1..3 indices the client passes (a table lookup in carplayd). **[V]**, **[emulator]**
- **The loop closes.** After each `changeModes`, apclient answered with `modesChanged`. The radio logged the
  new owner and changed the resource state:
  - Take → screen accessory, state 1;
  - Untake → screen controller, a new `resourceRequest(1, -1)`, then grant;
  - Borrow audio → state 1, `audioEntity=2`;
  - Unborrow → `MainAudio: resourceStatus: true`.
- **Not seen.** No `forceKeyFrame`, `hidSendReport`, `setNightMode` or `requestSiri` in this run. The internal
  `'f'` command did not show either, because no frame got −6774 after the grant. HID needs a touch, which was
  not tried.

### N3: network changes on `lo`

- `ifconfig lo:1 127.0.0.9 up`, then `down`, about 35 s into session 1 (while the session was idle): **no
  "inactive" log, no session kill**. The session went on to a normal TEARDOWN.
- `ip link add … type dummy` failed: the emulator's kernel has no dummy interface. So a dummy interface going
  down is still untested.

### What the translator's radio side must also do (adds to §10's list)

1. **Take carplay_App's place towards carplayd** with `libCarPlayClient` (cpclient is the model):
   - Create and Start (transfer 1);
   - answer `resourceRequest`: screen 0, then `CarPlayAvailableResource(1)` once the HMI shows CarPlay, or
     return 1 to grant at once; audio 1.
   - On the car `carplay_App` already does this and also drives the HMI. **Whether the translator should
     replace `carplay_App`, or let it run and only feed carplayd an AirPlay session, is the next design
     question.** **[I]** Letting it run keeps the HMI page switching and the VMF wiring.
2. **Relay the event channel both ways.** The radio's `changeModes` and `requestUI` must reach the iPhone, and
   the iPhone's `modesChanged` must come back as `POST /command`. Otherwise screen ownership never moves.
3. **Expect state to carry over between sessions.** A reconnecting iPhone inherits the last screen and audio
   owner until `CarPlayStart` runs again.
4. **Check the video key yourself.** A wrong key gives silent garbage, not an error.

### Next experiments

- With `carplay_App` running (the stock start, not cpclient), does the HMI switch to a CarPlay page when the
  screen request comes in? Take screenshots and look at the VMF `HMI_CARPLAY_*` traffic.
- **Dead sender** with a longer silence (60 s or more), and with the heartbeats also stopped.
- A touch in the VNC window during a granted session, to look for `hidSendReport` on the event channel.
- **N3** with a real second interface: the emulator lacks dummy support; try `veth`, or a `usb0` gadget if the
  kernel has one.
- **N5** on the car (unchanged).

## 12. Step 3c results: the stock `carplay_App` beside our stand-ins

Everything below is **[emulator]** unless marked: runs 12–23, `build/phase3-runs/run12.log` … `run23.log`,
screenshots `build/phase3-runs/runNN-*.png`. Good boots (reached `VPowerProxy::WS_RUNNING`, HMI alive): 12–15,
19 and 23. Runs 16, 17, 18, 20, 21 and 22 never reached `WS_RUNNING` (black screen). 16, 17, 18 and 20 had
another `rcd330-build` container (a cargo build) running during the boot; 21 and 22 had none, so CPU
contention is not the whole story. The test layer is also ruled out as far as the logs go: runs 16–19 used
the identical layer (19 good), and in every black boot the HMI's start-up stops (right after
`wakeState=1`, before `GetPwrWakeupReasonStateToPowerAgent` and the PSS reads) while `phase3.sh` is still in
its first `sleep 40`, before it touches VMF or starts anything. Cause unknown; it is the "occasional boot
that never reaches WS_RUNNING" from the emulator notes, but much more frequent since run 16. Two leads, not
tested: (1) the emulated VIP keeps a data flash file between boots (`build/cache/<fw>/vip_dflash.bin` in the
build volume, passed as `dflash-file`); every run rewrites it (run 23 changed 148 bytes), and the stall is on
the power/VIP side (it stops right after `wakeState=1`; the black run 20 later reported power standby).
Run 15 was the first run that drove the HMI into CarPlay/App-Connect, and it was killed there. (2) The
owner's desktop emulator window (`rcd330_gui`) reconnects to the VIP control port at every boot and may
send commands during start-up. Next test: one boot without that window connected. Static findings are **[V]** (read in the radio's code). Nothing here is shown for the
real radio. VMF and carplay_App message details: `phase3-device-plugin.md` §12.

### What changed in the test kit

- **`vmftool`** (emulator only), built against the radio's own `libvmf_client.so` from the unpacked firmware
  (never copied into the repo): `spy G…` prints every VMF message of the given groups, `send G S [B…]` sends
  one, `key CODE` writes a key press into the HMI's input device.
- **`applog.c`** (preloaded into carplay_App only): carplay_App's own log (`log_optional`) goes to the console
  as `app[sev] func:line: msg`; heartbeats are dropped. Its `/pss1/config` switch did nothing.
- **`phase3.sh` pass E**: devshim + screenshim as before, `carplayd` started as usual, then the **stock
  `carplay_App`** from `/opt` (as `start_carplay.sh` does, restarted up to 3 times if it hangs before
  `CarPlayCreate`), the VMF spy, and the HMI messages injected with `vmftool`. Sessions come from `apclient`
  as in §10–11; a second IPC client is `cpclient -n`.

### Q1: does carplay_App survive in our layer?

- **Yes.** It ran through every run (12–21) with no crash. It links `libiap2` but not `libmfi` **[V]**, so
  the RPC clash that killed `carplayd` with the stock MFi plug-in (§ step 1–2) does not hit it.
- Start-up: it asks the HMI for accessory info (195:16 → HMI answers 129:13 with "5614", "VW370", "VW PQ"),
  calls `CarPlayCreate` **without a network interface** (devshim gets `usb0`, its fallback), sends 195:22
  (initialisation complete), then waits in `DISCONNECTED`.
- **It does nothing more on its own**: no Start, no HMI request, with no USB event.
- **Hang seen once (run 13)**: it sat before `CarPlayCreate` (its event thread missed the accessory-info
  reply, **[I]** a lost wake-up). It happened again in run 16 (bad boot) and run 20. Pass E restarts it.
- Stock start (**[V]**): `pwr_agent` runs `./start_carplay.sh`; its `cd /carplay/bin` fails, so it runs
  `./iap2d &`, `./carplayd &`, `./carplay_App &` from `/opt`.

### Q2: two IPC clients; carplay_App drives Create/Start

- **carplayd accepts a second client on TCP 3722** (`cpclient -n`, runs 12 and 15): Create returned 0,
  carplayd made a second device object (second devshim Init, second screen/HID registered) and removed it on
  Destroy. carplay_App's connection stayed up.
- **carplay_App drives Create and Start with devshim itself.** With no interface from carplay_App the server
  still listens on 0.0.0.0/:: port 5000, so `apclient` on 127.0.0.1 got a full session (runs 14, 15, 19).

### Q3: no USB event → no HMI request; playing the HMI works

- Without a USB/iPhone event carplay_App never sends anything that starts CarPlay, and the HMI never sends
  129:1/129:20. Sending **129:1 (REQ_START_CARPLAY) alone does nothing** (ignored in `DISCONNECTED` and in
  `CONNECTED`) **[V]** + seen.
- **The start sequence that works** (runs 15, 19):
  1. `129:14` NOTIFY_CONNECTED → carplay_App `DISCONNECTED` → `CONNECTED` (creates `ipodout` node, touches
     `/tmp/iPhone_Connected`).
  2. `129:20` REQ_ESTABLISH_CARPLAY → `CarPlayStart` → devshim `ActivateNetwork` call 2 → event 0x1004 →
     port 5000 listens at once → `STARTING` (12 s timer for the session).
  3. The phone (`apclient`) connects. From here **carplay_App and the real HMI do the rest without help**:
     - audio request → 195:9 REQ_RELEASE_AUDIO → the HMI switches audio → main audio granted;
     - session up → 195:21 RES_ESTABLISH_CARPLAY (HMI logs `==CARPLAY_HMI_RES_ESTABLISH_CARPLAY==`);
     - screen request → 195:5 REQ_RELEASE_SCREEN → HMI answers 129:4 (0 = released), 129:11, 129:23 →
       carplay_App logs **`call CarPlayAvailableResource() - VIDEO, (CMD_CPS_RELEASE_VIDEO_SUCCESS)`** →
       `ACTIVE` → screen `resourceStatus: true`, frames reach the screen plug-in;
     - 195:4 RES_START_CARPLAY → HMI `CARPLAY_MODE_ENTER VIDEO`, `ShowPage 4` (App-Connect), then
       **`ShowPage 29`** (the CarPlay page **[I]**).
- **The HMI then leaves the CarPlay page by itself**, within about a second:
  `VAppConnectProxy::ReleaseAppVideo bottemPageId=249 isAppVisible=0 cruPageId=29` → `ShowPage 4` → 129:2
  REQ_RELEASE_SCREEN → carplay_App `CarPlayAcquireResource VIDEO TAKE` (changeModes to the phone) → `BG`.
  Frames still reach the screen plug-in, but the screen belongs to the car again.
  - Screens: FM page before (`run19-e2-idle.png`), **one black frame** during the switch
    (`run19-burst-a-6.png`; page 29 is black where the video layer would be **[I]**; the emulator has no
    video layer), then the App-Connect page "Welcome to App-Connect. Please connect a device using the USB."
    (`run19-burst-a-7.png` … `-10`, `run19-e5…e7`; also `run15-e5…e7`).
  - Likely cause **[I]**: the App-Connect page decides visibility from the device state it is told about
    (the HMI's `VAppConnectProxy` logs VMF group 114 messages; `connect_mgr` sends groups 200, 201 and 140
    **[V]**; who sends 114 is not known). With no USB device, `isAppVisible = 0`, so the HMI releases the
    video. Not solved here.
- **Session close**: carplay_App sends 195:14, 195:7, 195:18; the HMI answers 129:15 NOTIFY_DISCONNECTED;
  carplay_App calls `CarplayStop`, sends 195:2 and is `DISCONNECTED` again. **Every new phone session needs
  129:14 + 129:20 again** (run 19, session B worked the same way).
- **Bad boot (run 20, no `WS_RUNNING`)**: the session still ran, but the HMI sent 129:18 (standby) and
  carplay_App went to `STANDBY` with video and audio "not available". A real run needs a healthy HMI.

### The App key (owner's way to the CarPlay page)

- The emulator's VIP control port (4444) takes one client, and it was held by the owner's desktop emulator
  window (`rcd330_gui`) in every run, so `BTN APP` never reached the VIP. Not stopped (not ours).
- Pass E therefore writes the key (evdev code 4 = APP on PQ, from dmaniaa's VKeyDriver notes) into the
  HMI's input device with `vmftool key`. Run 20 wrote to `/dev/event0` and failed (-1); run 22 wrote
  `/dev/input/event0` (32 bytes each, accepted); both were black boots. Run 23 (good boot) pressed it twice
  after both sessions, while the App-Connect page was already showing: **no HMI log line, no VMF message,
  no screen change** (`run23-k-app-after-sessions-1.png`). So either code 4 is not what this HMI reads for
  App (5624's remap may not hold for 5614), or the key does nothing on its own page. **Pressing App from the
  FM page is untested**; the owner can try it with the desktop window's App button.
- What we did see: the CarPlay session itself brings up the App-Connect page (page 4) and returns to it.

### Emulated cable plug during a wireless session

- Real USB cannot be plugged in the emulator. What the HMI would send on a cable, 129:14, was injected while
  session A was running in run 19: carplay_App was in `BG` and **ignored it** (no state change, the wireless
  session went on). (In run 15 the same injection came after session 1 had closed: carplay_App was
  `DISCONNECTED` and went to `CONNECTED`, the normal start.) Only BG was tried, not ACTIVE.
- So on a real cable plug during a wireless session **[I]**: `connect_mgr` would see the iPhone, iap2d and
  carplayd's device plug-in would start a wired session on the same `carplayd`, while carplay_App ignores
  "connected". Who wins is unknown. Untested.

### Replace or beside? (recommendation, [I])

**Beside.** Keep the stock `carplay_App`, `carplayd`, `iap2d`, `connect_mgr` and HMI unchanged. **One stock
part cannot stay as it is: the device plug-in.** Every start seen here used devshim, which reports the
network up (event 0x1004) on the 2nd `ActivateNetwork`. The stock plug-in brings the interface up and waits
for "link running" on `usb0` **[V]** (§ device plug-in notes), which never happens over Wi-Fi. devshim as it
is would break wired CarPlay (no USB attach, role switch, iAP2). So beside needs **a dual-mode device
plug-in** (stock behaviour when a cable is in, devshim behaviour for the translator), or a fake `usb0` that
the translator brings up.
- carplay_App already does the whole HMI/VMF part (audio and screen handshake, `AvailableResource`, page
  switch, session close). Replacing it means re-implementing that and keeping it right for wired.
- **Wired keeps working only if carplay_App stays.** It is the only program that turns the HMI's messages
  into `CarPlayStart` for a cable session.
- The translator then needs: that dual-mode plug-in, a way to make carplay_App start (129:14 then 129:20, sent by the
  translator as if from the HMI, or better, a way to make the HMI send them), and the AirPlay session on
  port 5000 (the iPhone side re-keyed, §10–11).
- Open problem: the HMI's App-Connect logic drops the CarPlay page when no USB device is known. The
  translator will probably have to make `connect_mgr` (or the HMI) believe a CarPlay device is present.
  Not solved.

### Radio side of the translator, in order (from these runs)

1. Wait for carplay_App's `CarPlayCreate` (it happens at boot; devshim/stock plug-in `Init`).
2. When the iPhone is ready over Wi-Fi: VMF **129:14** (HMI_CARPLAY_NOTIFY_CONNECTED), ~1–6 s later
   **129:20** (HMI_CARPLAY_REQ_ESTABLISH_CARPLAY), both group 129, 4 zero payload bytes as the HMI sends.
3. The device plug-in must report the network up on carplay_App's `ActivateNetwork(…,1)` (devshim: event
   0x1004 on the 2nd call) so carplayd starts the AirPlay server; port 5000 is then open. For wired to keep
   working this must be a dual-mode plug-in (stock path when a cable is in).
4. Connect to port 5000 as the "wired" iPhone and relay (§10–11). carplay_App + HMI handle audio/screen.
5. When the iPhone leaves: TEARDOWN; carplay_App/HMI close by themselves (129:15 from the HMI).
6. Keeping the HMI on the CarPlay page: solved in the emulator, see §13 (200:1 + 201:8 before 129:14).

### Untested

- Anything on the real radio. Real USB plug (wired session) with our layer present; a cable during a
  wireless session. Whether the stock device plug-in (instead of devshim) reports the network for a
  Wi-Fi session. The App key (see above). What `connect_mgr` tells the HMI for a CarPlay iPhone (groups
  114/200/201 contents). Whether the HMI would keep page 29 with a device present.

## 13. Keeping the CarPlay page

Static reading of the radio's 5614 `hmi`, `connect_mgr` and `media` binaries (**[V]**), checked against the
page log of run 19 and then tested in runs M2 and M3 (**[E]**, `build/phase3-runs/runM2.log`, `runM3.log`,
`runM2-*.png`, `runM3-*.png`). Behaviour notes only; no code from the radio here.

**Result [E]: with two extra VMF messages before the session (200:1 "iPhone added in CarPlay USB mode", 201:8
"authenticated"), the HMI keeps the CarPlay page for the whole session** (runs M2 and M3, three sessions of
30–48 s each: `InsertPage 7` → `ShowPage 29`, no `InsertPage 9`, no `SendReqReleaseScreen` / 129:2 during
the session; carplay_App then keeps the screen **[I]**: screen `resourceStatus: true` and no release
request were seen, its ACTIVE state line was not captured).
It goes to App-Connect only when the session ends, as it should.

### Why the HMI leaves page 29 (answer to §12 Q3)

The HMI keeps a flag in its App-Connect object: **"CarPlay iPhone authenticated over USB"**. Two places look
at it, and both send the HMI to the App-Connect page (page 4) when it is not set:

1. **When CarPlay asks for its display page.** After 195:4 the CarPlay side inserts display page 7
   (= page 29). A hook in that step checks the flag; when it is 0 it inserts display page 9 (= page 4,
   App-Connect) instead. That is the `ShowPage 4` that comes right **before** `ShowPage 29` in run 19.
2. **When page 29 itself opens.** Its enter code checks the flag again. When it is 0 it inserts display page
   9 on top. That is the second `ShowPage 4`. Only then does the page-change code call
   `ReleaseAppVideo(bottom 29, visible 1, new page 4)`, which sends **129:2** (REQ_RELEASE_SCREEN). carplay_App
   then takes the screen back (`BG`). So `ReleaseAppVideo` and `isAppScreenVisible` are the consequence, not
   the trigger.

Details of the other names in the run 19 log:

- **`isAppScreenVisible`** is worked out on every page change: 1 when page 29 is the current page or in the
  page stack **and** `m_bCarPlayScreenOn` is 0. (Same checks exist for Android Auto, page 28.)
- **`m_bCarPlayScreenOn`** is a "CarPlay page is coming" flag in the HMI's CarPlay object. It is set when 195:4
  (RES_START_CARPLAY) reports success, just before the HMI inserts display page 7, and cleared as soon as page
  29 is shown (and on reset).
- **`ReleaseAppVideo(bottom, visible, new)`** sends 129:2 only when page 29 is the bottom page, it was visible,
  and the new page is not 29 and does not keep the CarPlay video. Moving onto page 29 never releases.
- The "authenticated" flag is written only at start-up (0), by 201:8 step 2 (1) and step 3 (0), and by the
  two "removed" paths (0); there is also a plain setter with no direct caller. `ReleaseAppVideo` does not
  touch it.

### What sets the flag on a real wired iPhone

The messages come from `connect_mgr` (it is a VMF sender on groups 200/201). Group 114 and 140 are not part
of this: per dmaniaa's message table they carry PSS coding traffic, not device presence (this corrects the
guess in §12).

1. **200:1 "device event"**, 5 data bytes `[event, type, usb_mode, apps, x]`:
   - event 0 = added, 1 = removed; type 1 = iOS, 2 = Android;
   - usb_mode 1 = the iPhone is in USB **device** mode (CarPlay), 0 = host mode (iPod music);
   - apps = bit field of what the phone offers. `connect_mgr` sets bit 3 always and bit 1 when the phone
     supports CarPlay, so a CarPlay iPhone gives 0x0a **[V]** (exact meaning of each bit **[I]**; **corrected in
     §15**: the HMI reads bit 4 (16) as CarPlay and bit 1 (2) as CarLife, so a cable CarPlay iPhone gives 0x18);
   - x: one byte from `connect_mgr`'s device record, not identified (the HMI does not use it for this flag
     as far as read). We send 0.
   - The HMI stores usb_mode and the apps. At boot it receives `[1,1,0,255]` and `[1,2,0,255]` (iOS and
     Android "removed") **[E]**.
2. **201:8 "iOS link step result"**, 2 data bytes `[step, avail]`. `media` (which runs iAP2 on
   `/dev/ipodout0`) reports each step to `connect_mgr` on VMF group 202, and `connect_mgr` forwards it as
   201:8. avail = 1 means "CarPlay available". Steps:
   - **2 = authentication success**: if the stored usb_mode is 1, **the flag is set**;
   - 3 = authentication failed: flag cleared;
   - 5 = identification success: with usb_mode 1 the HMI marks the phone identified and **sends 129:14 to
     carplay_App itself**; if carplay_App is ready it may also send 129:20 (start) on its own;
   - 6 = identification failed.
3. **200:1 removed** (`[1,1,…]`): clears the flag and the identified mark.

Order matters: the add (200:1 with usb_mode 1) must come before step 2, otherwise step 2 goes to the
iPod-music flag instead.

On the car **[I]**: with an iPhone that already switched to CarPlay mode (USB device mode), `connect_mgr`
sends the add with usb_mode 1, `media` does the iAP2 authentication, step 2 sets the flag, and the HMI later
keeps page 29. Our cable-free session never sent any of this, so the flag stayed 0.

### Test kit (pass M)

- (Changed after M3, see §14: `p3 plug`/`unplug`/`carplay` now use type 0; the commands below are now
  `p3 plug-ios`, `p3 unplug-ios`, `p3 carplay-ios`.)
- `p3 plug` sends 200:1 `[0 1 1 10 0]` (iOS added, USB device mode, CarPlay + media), `p3 auth` sends 201:8
  `[2 1]`, `p3 ident` sends 201:8 `[5 1]` (optional), `p3 unplug` sends 200:1 `[1 1 0 10 0]`.
- `p3 carplay [s]` now does: plug, auth, 129:14, 129:20, the fake iPhone session, unplug.
  `p3 carplay-nodev [s]` is the old way, to compare.
- `ident` is left out of `p3 carplay` on purpose: it makes the HMI send 129:14 / 129:20 itself, which mixes
  two changes in one test. Try it separately (`p3 plug`, `p3 auth`, `p3 ident`, then `p3 phone`). Never run yet.
- The VMF spy of pass M now also logs group 202.
- Seen after `p3 plug` [E]: the HMI asks `connect_mgr` for the device name and serial (130:2, 130:3) and the
  emulator's `connect_mgr` answers with empty 201:3 / 201:4 (the HMI then compares an empty plist, no harm
  seen). The HMI also sends 130:9 (510 bytes, not identified). No role-switch or USB-reset request
  (130:8 / 130:7) in M2 or M3. `vmftool` sends 201:8 with 4 data bytes
  (`connect_mgr` sends 2); the HMI reads only the first two.

Manual check (pass M layer, normal boot; **superseded by §14**, where `p3 carplay` no longer shows "Loading
iPod..."; the text below describes what is now `p3 carplay-ios`): wait for `P3 M: ready`, press Enter, type `p3 carplay 40`. Expect
"Loading iPod..." in the status bar, then a black page (with the flickering test band, if the repaint
works) for about 40 s, then App-Connect, then the status bar clears. `p3 vmf 60` must show no 129:2 between
129:4 and the session end. `p3 carplay-nodev 20` shows the old behaviour (App-Connect within a second).
- **What the screen shows [E]**: after `p3 plug` the HMI shows page 201, a "Loading iPod..." status bar with
  a spinner over the current page (FM still visible under it in `runM2-02.png`; whether the audio source
  changes is unknown), until `p3 unplug` (the radio's `media` process answers the add with an
  iPod mount; `p3 plug 2`, without apps bit 3, did the same in M3). During the session page 29 is all black
  under that status bar (`runM2-03.png` … `-12`). After the session: App-Connect page; after unplug the
  status bar is clear again (`runM2-16-end.png`).
- **Test pattern** (emulator only): `screenshim` paints a dark blue band across the middle of the screen
  with a bar that moves on each picture (green = key frame, orange = other) and a row of 16 blocks counting
  pictures in binary. It paints only while the screen below the status bar is black (the empty page 29); on
  FM or App-Connect it paints nothing. `p3 pattern off` turns it off (file `/tmp/p3-nopattern`, checked at
  every repaint).
  - M2: the check also looked at the status bar, so it never painted. M3 (fixed): the log says it painted
    (`screenshim: picture 2: … painting test pattern`), but **the screenshots stayed black**: the HMI never
    reads the screen back, yet while the "Loading iPod..." spinner turns it redraws whole frames and wipes
    the band at once; pictures arrive only about once a second.
  - Now (after M3, **not yet run**): a small thread repaints the band every 50 ms from the first picture
    until Stop. Expect flicker. If the band still does not show, the HMI redraws faster than that; the page
    log above is the reliable check.

### What the translator's radio side must send (adds to §12's list, [I])

**Superseded by §14** (same messages, but type 0 in both 200:1, and step 3 before the remove).

Before 129:14 / 129:20 (or instead of them, with step 5):

1. 200:1 `[0, 1, 1, 0x0a, 0]` (iOS added, device mode, CarPlay);
2. 201:8 `[2, 1]` (authentication success), then 129:14 and 129:20 as in §12. (201:8 `[5, 1]`,
   "identified", would make the HMI send 129:14 / 129:20 itself; **never run**. The function it reaches asks
   for a USB role switch when usb_mode is not 1 **[V]**, so keep usb_mode 1. One more role-switch caller in
   the HMI was not read.)
3. when the iPhone leaves: 200:1 `[1, 1, 0, 0x0a, 0]`.

These pretend to be `connect_mgr`. On the real radio that has risks, not tested:

- `connect_mgr` keeps its own idea of the USB port. A later real cable plug makes it send its own add/remove,
  which may clash with ours. With the dongle in the only USB port, no cable can be in at the same time
  anyway, but the order "wireless session ends → cable goes in" needs a test.
- The radio's `media` process reacts to the add as to an iPod (the "Loading iPod..." status, an iPod source).
  On the car it would look for `/dev/ipodout0`, which a Wi-Fi session does not have. What it does then, and
  whether it later sends its own failure step (201:8 step 3 would clear the flag), is unknown.
- With usb_mode 1 the HMI does **not** ask for a role switch from the three places read (two on the
  App-Connect side, one in the CarPlay start path); they ask only when usb_mode is not 1, via group 130 to
  `connect_mgr`, which would run `usbroleswitch` on the port where the dongle sits. A fourth caller was not
  read. Keep usb_mode 1. None was seen in M2/M3 [E].
- On the car, wired CarPlay stays on the stock path: the translator sends nothing while a cable is in.

## 14. No iPod mount for a wireless iPhone

Static reading of the 5614 `media`, `connect_mgr`, `hmi` and `libCarPlayAudio.so` (**[V]**), the owner's manual run
of 13 Dec 2026 (`build/phase3-runs/manual.log`, **[E]**) and run M4 (below). Behavioural notes only.

### What starts the iPod mount and the error page

- **Our own 200:1 add.** `media` registers VMF group 200 itself (a client named like connect_mgr's output), so
  every 200:1 reaches it directly; no connect_mgr → media message is involved **[V]**. Its handler returns
  unless the type byte is 1 (iOS). For an iOS add it starts its iPod/iAP2 loader: USB device mode (usb_mode 1)
  means iAP2 on `/dev/ipodout0`, host mode means the iPod path; apps bit 4 (CarPlay offered, see §15) and the last byte
  (1 = found by connect_mgr's boot-time scan, 0 = hot plug) only change details **[V]**.
- `media` then reports "device 3 (iPod), mount mode 1 = loading" to the HMI (`MSG_MEDIA_APP_DEVICE_MOUNT_MODE_RET 3 1`),
  which shows page **201**: the "Loading iPod..." status bar with a spinner over the current page **[E]**
  (`runM2-02.png`). The HMI's `reqDataTransferPopUpShow` is called with 0 on every add and only logs **[V]**.
- Later `media` sends `ERROR_TYPE_RET 3 1` and `MOUNT_MODE_RET 3 8` (mount failed) and the HMI shows page
  **119** on top of page 29 **[E]**: in the owner's run about 20 s after page 29 opened (the add was typed by hand
  well before that). Runs M2 and M3 (sessions of 30–48 s, no `p3 ident`) never got it. Cause **[I]**: the iAP2
  attempt failing with no iPhone behind `/dev/ipodout0` (in the owner's run, `p3 ident` made the HMI send 129:14
  itself; carplay_App creates the `ipodout` node on 129:14, §12). Page 119 is the media "device error" page
  **[I]**; the HMI's error handler has an "iPod not supported, CarPlay = 1" branch (not read). The screen was not
  released (no 129:2). The VMF 61:1 message logged just before it (`[192, 3, …]`, also seen at boot) is not
  identified.
- `media`'s authentication failure does **not** report a link step: `media` sends connect_mgr only step 2
  (authentication success) and step 5 (identified), as 202:2 `[45, step]`; connect_mgr relays them as 201:8 and
  is the only 201:8 sender **[V]**. So nothing on the radio sends step 3 by itself: the "authenticated" flag
  is not cleared by `media`, but on the car an iOS-typed add without a phone would still give the error page.

### What a real cable iPhone sends

`connect_mgr`, once `/dev/ipodout0` exists after the role switch, logs "ipodout0 EXIST. CONNECT MGR NOTIFY MEDIA
DEVICE ADD" and sends 200:1 `[0, 1, 1, 8 | A<<1 | B<<4, cold]` **[V]**, the same shape as `p3 plug-ios` (the last
byte is 1 only when the phone was already plugged at boot). This section first read A as CarPlay and B as CarLife;
§15 corrects it: the HMI names bit 4 (B) CarPlay and bit 1 (A) CarLife, so a CarPlay iPhone sends 0x18, and the
0x0a in the kit offers CarLife. So on
the car `media` also starts on a CarPlay iPhone: it runs the iAP2 link on `/dev/ipodout0`, and its
authentication and identification results are the 201:8 steps that set the HMI's flag. With a real phone that
succeeds, so there is no error page. Why the car shows a CarPlay message instead of "Loading iPod..." was not
settled: for an iPod mount the HMI's handler checks whether CarPlay is offered (apps bit 4, §15) and switched on in
the settings and picks its page from that, which would explain it **[I]**.
The translator cannot use this path: there is no `/dev/ipodout0` without a cable.

### The fix: the same messages with type 0

The HMI stores the USB mode from every 200:1 **before** it looks at the type, and step 2 (201:8) checks only that
stored USB mode **[V]**. `media` ignores any type except 1 **[V]**. So:

| when | message | effect |
|---|---|---|
| phone ready | 200:1 `[0, 0, 1, 0x0a, 0]` (added, type 0, USB device mode, CarPlay) | HMI: USB mode 1 (0x0a offers CarLife, not CarPlay, §15; page 29 does not need either); device type 0, so the iOS-only add branch is skipped. `media`: nothing |
| then | 201:8 `[2, 1]` (step 2, CarPlay available) | HMI "CarPlay iPhone authenticated" flag = 1 |
| then | 129:14, 129:20 (§12) | session; page 29 stays |
| phone gone, after the session | 201:8 `[3, 0]` (step 3) | flag = 0 (a type-0 remove does not clear it; step 3 does while the USB mode is still 1). avail 0 changes nothing |
| then | 200:1 `[1, 0, 0, 0x0a, 0]` (removed, type 0) | HMI: USB mode 0; App-Connect page if page 29 is still up. `media`: nothing |

**Result [E], run M4** (`build/phase3-runs/runM4.log`, `runM4-*.png`, good boot, `p3 carplay 40`): no
`MOUNT_MODE_RET`, no `ERROR_TYPE_RET`, no page 201 or 119 in the whole run. Step 2 logged
`MEDIA_IPOD_AUTHENTICATION_SUCCESS m_ios_usb_mode=1`; `InsertPage 7` → `ShowPage 29`, which stayed for the whole
47 s session with no 129:2; after TEARDOWN the HMI went to App-Connect (page 4) by itself; step 3 logged
`MEDIA_IPOD_AUTHENTICATION_FAIL m_ios_usb_mode=1`; the type-0 remove reached the CarPlay page object
(not current, nothing done). The screen test band was visible for the first time (`runM4-116-t16.png`), since
no "Loading iPod..." spinner redraws over it; end screen App-Connect, status bar clear (`runM4-41-end.png`).
Not checked in M4: a second session after the unplug.

**Run M5** (`runM5.log`, `runM5-*.png`, good boot) **[E]**:
- A, the owner's order with the new messages (`p3 plug`, `p3 auth`, `p3 ident`, `p3 start`, `p3 phone 30`,
  `p3 unplug`): step 5 made the HMI send 129:14 itself (`SendCarPlayConnectStatus Onoff=1`); page 29 held for
  the whole 37 s session; no mount, no page 201/119 (`runM5-a2.png`: test band, no status bar). The step 5 handler
  checks only the stored USB mode, not the device type **[V]**.
- B, a second `p3 carplay 25` after the unplug: the same, page 29 for the whole 32 s session.
- C, the old set in the owner's order (`plug-ios`, auth, ident, start, phone 60): "Loading iPod..." (page 201)
  over page 29 for the whole 67 s session (`runM5-c4.png`), but **no error page 119** this time. So the error in
  the owner's run is not reproducible on demand; its trigger stays **[I]**.

Kit (pass M): `p3 plug` / `p3 unplug` / `p3 carplay` now send this set; `p3 unauth` sends the step 3 alone. The
old iOS-typed set is kept as `p3 plug-ios`, `p3 unplug-ios`, `p3 carplay-ios`; `p3 carplay-nodev` is unchanged.

Side effects not checked: the HMI's CarLife object also logs 200:1; a type-0 remove skips the iOS-only reset of
the "identified" marks (we never send step 5, so they stay 0).

### CarPlay audio does not go through `media`

**Bypasses `media` [V] + [E], with one unresolved VMF message on stream stop.** CarPlay main and alt audio are played by carplayd's audio plug-in straight into ALSA
(`pcm.carplay_defoutput`, `hw:1,2` in the runs; it also knows `pcm.carplay`, `hw:0,2`). The audio source
switch is HMI ↔ carplay_App (195:9) ↔ the HMI's audio proxy (CarPlay channel 12) ↔ VIP. Neither links or talks to
`media`. The plug-in has its own VMF client and sends one VMF message when a stream stops (target group not
resolved). In run M4 `media` never saw a device and main audio still opened (`MainAudio: resourceStatus: true`,
`pcm.carplay_defoutput` and `hw:1,2` opened) **[E]**. The HMI does tell `media` about CarPlay (screen-on and
App-Connect status notices), as it does on every session.

### Radio side of the translator (replaces §13's list)

1. 200:1 `[0, 0, 1, 0x0a, 0]`; 2. 201:8 `[2, 1]`; 3. 129:14, then 129:20 (§12); 4. session (§10–11);
5. when the phone leaves and the session is closed: 201:8 `[3, 0]`, then 200:1 `[1, 0, 0, 0x0a, 0]`.
(0x0a is what M4/M5 ran with. To also get the car's "connecting" screen, step 1 needs apps 0x18 plus a serial
and step 5; see §15, untested.)

Risks **[I]**, untested on the car:
- The HMI overwrites the stored USB mode on **every** 200:1, of any type. A later 200:1 from `connect_mgr` (a
  cable, or anything it reports at boot) resets it; re-send step 1 before step 2 each time, and do it after the
  radio has finished starting.
- The dongle sits in the only USB port. If `connect_mgr` reports it (it reports iOS/Android phones; what it does
  with a Wi-Fi stick is not read), that 200:1 would clash with ours.
- Pretending to be `connect_mgr` remains: its own idea of the port is unchanged by our messages.
- If anything sends an iOS-typed add without a phone, `media` will try `/dev/ipodout0` and show the error page.
- On a cable, `media`'s iAP2 link also carries non-audio services (its strings show location, power,
  external-accessory and Bluetooth-pairing messages). A wireless session has none of that on the radio side;
  what the car loses by it (for example the phone's charge/location exchange) is not known.

## 15. The "connecting" screen of a wired CarPlay iPhone

On the car, a cable CarPlay iPhone shows a "CarPlay connecting" screen before the CarPlay page; the cable-free
runs (M4, M5) never did. Static reading of the HMI only, **not run** (no boot left in this step).

### What it is

- An HMI pop-up page, **page 113**: the App-Connect "connecting" page (`vappconnectconnection.cpp` in the HMI's
  own source names). It is pop-up 157 in the HMI's pop-up table, which maps to page 113 (the same table maps
  "Loading iPod..." to page 201, as seen in M2) **[V]**. It is a page, not the status-bar line.
- The HMI hands the page an app key ("CP" for CarPlay) **[V]**. The text itself is not resolved; the HMI's
  language table holds "Connecting with" and "Connecting through %2." **[I]**.
- The pop-up table gives it a 20 s limit **[V]**; what the HMI does when that expires was not read.

### What shows it (none of it is a single message)

No VMF message puts page 113 up directly **[V]**. The HMI shows it itself, in the same place where it starts CarPlay on
its own ("launch CarPlay": 129:14, then 129:20 to `carplay_App`):
1. **Identification success** (201:8 step 5), when all of these hold **[V]**:
   - stored USB mode 1 (as before);
   - CarPlay offered: 200:1 apps **bit 4 (16)**. The HMI's own log calls that flag `CM_CARPLAY`; bit 1 (2) is CarLife.
     So a cable CarPlay iPhone sends 0x18, and the kit's 0x0a never offered CarPlay. This corrects §13/§14;
   - CarPlay switched on in the App-Connect settings;
   - the phone's serial number (201:4, sent by `connect_mgr`) is in the HMI's App-Connect phone list with
     "CarPlay" as its chosen app;
   - no Bluetooth-call or power block, and the page was not already shown by (2).
2. **The user confirms a new phone.** For a serial that is not in the list, with CarPlay offered and switched on,
   the HMI shows page 115 when the serial arrives: "Apple CarPlay: New device detected. Do you want to connect
   with Apple CarPlay? ...". Its connect button shows page 113 and launches CarPlay **[V]**. The answer is
   presumably what gets stored as the chosen app **[I]**.
3. `RequestAppConnectSession(CarPlay)`: the same launch and page 113 from the App-Connect side. Conditions:
   the last 200:1 was an add, CarPlay is offered and it is switched on **[V]**.

M5 fits: apps 0x0a (no CarPlay), and `connect_mgr`'s reply to the HMI's serial request was empty. That empty
serial matched an empty slot of the list with no chosen app (`m_isInPlist= 0`), so step 5 only sent 129:14 **[V]+[E]**.

### What clears it

The CarPlay page coming up removes it. `CARPLAY_HMI_RES_START_CARPLAY` (195:4) with a failure result also removes it
explicitly **[V]**. It is not cleared by any 200/201 message.

### In the cable-free flow (runs C1 and R1, emulator)

The HMI's own path works without the iPod mount **[E]**:
- Send a type-0 add with apps 0x18 (CarPlay offered), our own 201:4 serial, step 2, then step 5.
- **New serial (C1, R1):**
  1. Page 115 appears: "Apple CarPlay: New device detected… Cancel | Connect".
  2. Connect brings page 113: "Connecting through Apple CarPlay. The device can no longer be used as a source in 'Media'."
  3. The HMI sends 129:14 and 129:20 itself, and the CarPlay page follows.
- **Same serial again (R1):** `connectManagePlistCompare 1`, `m_isInPlist= 1`, no question. At step 5 the HMI starts
  CarPlay itself, and page 113 is shown until the CarPlay page comes up. Steps for this case:
  1. Do not send 129:14 or 129:20 yourself.
  2. Before the next session, send the iOS-typed remove (next list).

### How the radio remembers a phone

- **Key: the serial text, exact match.**
  - The HMI keeps a list of the last 10 phones, most recent first. Each entry holds the 201:3 name (10 bytes, only
    stored), the 201:4 serial (50 bytes), and the chosen app (0 none, 1 CarPlay, 2 CarLife, 3 Android Auto,
    4 MirrorLink) **[V]**.
  - Lookup is a plain string compare of the serial **[V]**.
  - 201:4 is read from data byte 0, up to 50 bytes, and must end in a zero byte.
- **Why C1 failed: the three serials really were different.**
  - The serials typed on the emulator console arrived garbled. The bytes sent were "WCPEMU" plus "???echo",
    "??" and "?2", not "WCPEMU02" **[E]** (runC1.log). So each run was a new phone, and page 115 was correct.
  - `p3 serial` now refuses odd characters and prints the bytes it sends. Use the default serial: leave the argument out.
- **When an entry is written** **[V]**, both times followed by a write to the persistent store:
  - When the user answers the question: the phone goes to the front with "CarPlay" chosen.
  - On every serial match: the entry moves to the front and keeps its choice.
  - No full session or end-of-session step is needed. R1: Connect, then the next plug was recognised.
- **Persistence.**
  - Within a boot the HMI uses its in-memory list, so the emulator remembers until it is switched off **[E]**.
  - The store is read only at start-up. In the emulator that read fails on every boot, even after successful
    writes, so the emulator forgets on reboot **[E]**. On the car the store is real; not tested there.
- **The "connecting" page needs an iOS-typed remove between sessions.**
  - When Connect has already shown the page, the HMI sets a flag so that step 5 does not show it again **[V]**.
  - Only a 200:1 remove with type 1 clears that flag (together with the authenticated flags) **[V]**.
  - After our type-0 unplug, the second known-phone start in R1 had no page 113 (straight to page 29).
  - After `p3 unplug-ios` it did **[E]**.
  - `media` gets that remove too; in R1 it caused no mount, no error and no page 201/119 **[E]**.
  - So the end of a session is: 201:8 `[3,0]`, then 200:1 `[1,1,0,…]` (`p3 unplug-reset`).
- **What a cable gives.**
  - `connect_mgr` reads the phone's USB serial-number string descriptor (up to 50 bytes) and sends it as 201:4 **[V]**.
  - For an iPhone that string is its UDID: 40 hex characters on older models, "0000xxxx-xxxxxxxxxxxxxxxx" (25
    characters) on newer ones **[I]**.
  - In the emulator, with no device, `connect_mgr` answers with an empty serial. The HMI then matches an empty
    slot and moves it to the front, which is harmless. Our serial must come after that (the kit waits 2 s).

### Which ID the translator should send

Send one fixed text per phone, derived from the **iPhone's Bluetooth address**, for example `WCP-` + 12 hex digits
(16 characters) **[I]**. Why:
- **Bluetooth address:**
  - Classic Bluetooth addresses are not randomised, so it is stable across drives and iOS updates **[I]**.
  - `wcpd` already has it before Wi-Fi starts (`bt.rs`, `phones.rs`), and it fits the 49-character limit.
- **HAP pairing identifier: avoid.**
  - The value seen in the real-iPhone test ends in 12 hex digits that read as a MAC-style address with the
    "locally administered" bit set (`…-xxxxxxxxxxxx`; the value itself is left out here). That looks like a
    private address, which iOS can change **[I]**.
  - It also exists only after pairing, and transient pairing may not give a stable one.
- **iAP2 identification data: no.** It describes the accessory (us), not the phone.
- **Share one entry with the cable? No.**
  - The cable key is the UDID, which the wireless side never sees. Without a cable, the radio has no way to learn it.
  - Separate entries are harmless: a phone uses at most 2 of the 10 slots.
  - They also let wired and wireless each keep their own choice. A distinct prefix keeps them from colliding.
- **Risk:** every new ID costs a slot. Never send random or per-session values, or the list fills and old phones
  drop out (10 entries, most recent first).

Kit (pass M layer rebuilt):
- `p3 serial [text]` sends 201:4.
- `p3 connecting [serial]`: type-0 plug with apps 24, serial, auth, ident; then waits up to 20 s for port 5000.
- `p3 carplay-connecting [s] [serial]`: the same, then connected+start only if the HMI did not start CarPlay, the
  session, and `unplug-reset`.
- `p3 unplug-reset`: unauth, then the iOS-typed remove.
- `p3 carplay` is unchanged.

Manual test for the owner (log to `build/phase3-runs/manual.log`; type no serial):

    p3 carplay-connecting 30    # new phone: page 115; tap Connect -> page 113 -> CarPlay page (test band) -> App-Connect
    p3 carplay-connecting 30    # known phone: no question; page 113 at ident, then the CarPlay page

Look for `connectManagePlistCompare` (1 = known), `m_isInPlist=` (1 = CarPlay chosen), `ShowPage 115`, `ShowPage 113`
and `SendEstablishCarPlay` in the log.
