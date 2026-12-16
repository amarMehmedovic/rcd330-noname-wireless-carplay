# Translator design: wireless iPhone ↔ the radio's wired-style CarPlay

The radio's CarPlay software (AirPlay 210.81) only does wired CarPlay. The translator (`wcpd --translate`,
code in `wcpd/src/translate/`) stands in the middle:

- **towards the iPhone**, over Wi-Fi, it is a wireless CarPlay receiver: pairing, encrypted control and
  event channels, encrypted media;
- **towards the radio**, on 127.0.0.1:5000, it is a wired iPhone: plain RTSP, the 16-zero-byte master key,
  AES-CTR video, plain audio.

Nothing here has run against a real iPhone CarPlay session or on the real radio. What *has* run: our
pairing code against a real iPhone (13 Dec 2026, AirPlay profile, not CarPlay), and the radio side against
the radio's own `carplayd` in the emulator (phase 3, runs 1–11). The translator itself has only run on the
build machine against test stand-ins (§9).

## 0. How every line is marked

| Mark | Meaning |
|---|---|
| **[W n]** | Seen on the wire, or in the receiver's plaintext debug log, of two **real wireless CarPlay sessions** (iOS 27, iPhone18,4, against a Carlinkit CPC200-CCPA head unit with AirTunes 320.17, captured 2026-06-10). Source: lvalen91/carplayd branch `legacy`, `docs/n_*.md` (n = 24–37; 36 is the summary). Read with `git -C carplayd show origin/legacy:docs/…`. |
| **[RC file]** | lvalen91/carplayd `vendor/ncm_carplayd/receiver_core/crates/…` code. This is a **wired** (USB-NCM) receiver, but it ran full sessions against live iOS 27. It is a protocol reference only; no code was copied. |
| **[FX]** | `…/receiver/tests/fixtures_setup_session.bin`: a captured iOS 27 session SETUP plist (wired). |
| **[E]** | Seen in **our emulator** with the radio's own 5614 `carplayd` (`docs/design/phase3-airplay-server.md` §10–§11). |
| **[V]** | Our static reading of the radio's binaries (phase-3 docs). |
| **[P13]** | Our real-iPhone pairing test, 13 Dec 2026 (`docs/car/airplay-pair-test.md`). |
| **[I]** | Inferred: nobody has seen it. |

Where sources disagree, both are given and the code handles both.

## 1. Short answers

- **What replaces FairPlay (`/fp-setup`) in a CarPlay session.** MFi-SAP `POST /auth-setup` on the
  encrypted control channel, right after pair-verify. The receiver answers with its Apple-chip certificate
  and a 128-byte chip signature (a ~1.5 s gap while the chip signs). It appears in both captured wireless
  sessions, and `/fp-setup` appears in neither. **[W 28, 34, 36 §7, 37]**
  - The wired reference shows the same order: pair-setup/verify → `/auth-setup` → SETUP.
    **[RC docs/MILESTONE_B_DATAPLANE.md, receiver/src/server.rs]**
  - Both of our real-iPhone runs ended at `/fp-setup` because they advertised an **Apple TV** profile
    (`features` without the Car bit 32 and the CarPlay bits 37/38). **[P13]**
  - **What this needs from the Apple chip:** one signature over `SHA1(serverPub ‖ clientPub)` (20 bytes),
    plus the chip certificate. That is exactly what the radio's own `/auth-setup` already does through
    `mfid` (AES-CTR-encrypted signature; 776-byte reply in the emulator with a dummy 608-byte certificate).
    **[V §4, E §10]**
  - **So the translator relays the iPhone's `/auth-setup` body to the radio's own `/auth-setup` and passes
    the reply back.** The chip stays behind `mfid`, and `wcpd` never talks to I²C at the same time as
    `mfid`. **[I]**
    - Nothing after `/auth-setup` uses its AES key: SETUP carries no `ekey`. **[W 36 §7, agent read of
      27/37]** So the translator needs nothing from that exchange.
  - Fallback `WCP_AUTH=chip`: `wcpd` answers itself with `mfi.rs`. **[I]**
- **Media keys on the iPhone side** come from the pair-verify X25519 shared secret.
  **[W 36 §5, RC receiver/src/stream.rs, rtsp/src/control.rs]**
  - The keys:
    - control: `Control-Salt`, swapped;
    - events: `Events-Salt`, not swapped;
    - each stream: `DataStream-Salt<streamConnectionID>` with info `DataStream-Output-Encryption-Key`
      (iPhone → car: screen and audio) and `…-Input-…` (car → iPhone: microphone).
  - Screen bodies and audio packets use ChaCha20-Poly1305 (§4).
  - The keys cannot be checked from the wire (no capture holds them). The reference ran full sessions with
    exactly these labels **[RC]**, and our `hap.rs` control channel matched a real iPhone **[P13]**.
- **Radio side: every key is ours.** No `ekey`, so the master key is 16 zero bytes. Screen key =
  SHA-512(label + decimal id ‖ master)[0..16], AES-128-CTR with one keystream per connection. Audio is
  plain. **[E, byte for byte]**

## 2. Who talks to whom

```
 iPhone ── Wi-Fi ──> wcpd --translate (port 7000) ── 127.0.0.1 ──> carplayd AirPlay server (port 5000)
   control  TCP  pair-verify, then ChaCha frames   │  plain RTSP, one connection per wireless session
   events   TCP  iPhone connects to our eventPort  │  we connect to the radio's eventPort
   screen   TCP  iPhone -> our dataPort            │  we connect to the radio's dataPort
   audio    UDP  iPhone -> our port; mic -> iPhone │  plain RTP to the radio's dataPort; mic from the radio
   timing   UDP  radio's NTP requests ────────────────── relayed to the iPhone's timingPort, replies back
```

The radio sends every return path to the control connection's peer, so it all comes back to the
translator, never straight to the iPhone. **[V §6]**

## 3. Message map

**Columns:** **Who** = who sends it; **iPhone side** = what happens on Wi-Fi; **Radio side** = what the
translator does towards carplayd. "fwd" means forwarded with our own CSeq; the iPhone gets the radio's
status and body under its own CSeq.

| # | Message | Who | iPhone side (keys) | Radio side | Source |
|---|---|---|---|---|---|
| 0 | Discovery | car → phone | **Two paths.** <br>• BT iAP2 0x4301 with IP/port/pk: mofman's way, what wcpd sends. <br>• The CCPA instead dials the phone's `_carplay-ctrl._tcp` with `GET /ctrl-int/1/connect`, `AirPlay-Receiver-Device-ID: <MAC as decimal>`; the iPhone then connects to :5000 about 37 ms later. | — | 0x4301: wcpd/proto.rs. <br>connect-out: **[W 29, 35, 37]** (0x4301 not seen there). |
| 1 | `GET /info` (plaintext, before pairing) | phone | answered locally (§5) | not contacted | **[P13]** (seen with the AppleTV profile; not seen in CarPlay captures) |
| 2 | `POST /pair-verify` ×2, plaintext, `X-Apple-HKP: 2` | phone | `hap.rs` (X25519 + Ed25519). After M4 the control channel is ChaCha20-Poly1305 with `Control-*` keys, swapped. | — | **[W 29, 30]**: bodies 37/159/125/3. **[P13]**: hap.rs passes against real iOS. |
| 2a | `POST /pair-setup` (SRP-6a, PIN 3939) | phone | `hap.rs` (normal/transient/MFi) | — | Not in the wireless captures (the BT layer set up the keys). Wired iOS 27 did M1–M6 with 3939 **[RC docs/IOS27_GAP_ANALYSIS.md]**. |
| 3 | `POST /auth-setup` (encrypted) | phone | decrypt; reply re-encrypted | **fwd** body to the radio's `/auth-setup` (needs a radio connection: the first point where the translator connects) | **[W 28, 34, 37]**. Radio side **[E]** (33-byte body, 776-byte reply). Relay **[I]**. |
| 4 | `SETUP` session (encrypted bplist) | phone | Keys **[W 27, FX]**: `features` [tokens], `model`, `osName`, `osVersion`, `osBuildVersion`, `sourceVersion`, `deviceID`, `name`, `sessionCorrelationUUID`, `sessionUUID` (string), `timingPort`, `keepAliveLowPower`, `macAddress`; [FX] also `statsCollectionEnabled`, `updateSessionRequest`, `internalBuild`, `diagnosticsAndUsage`. <br>**Reply to the iPhone:** our `eventPort`, our `timingPort` (iPhone-facing responder), `keepAlivePort` if asked. CCPA replied `eventPort`, `timingPort`, `enabledFeatures:["viewAreas"]` **[W 27]**; the translator echoes no features **[I]**. | **fwd** with these changes: <br>• `timingPort` = our radio-side relay port; <br>• `sessionUUID` string → 16 bytes of data (the radio reads data **[V]**; a string was not rejected **[E]**); <br>• no `et`/`ekey`/`eiv`. <br>Then the radio's reply `{eventPort, timingPort}` **[E]** → connect to its `eventPort` at once. | |
| 5 | Timing | **car → phone** | NTP-style `80 d2` 32-byte requests from the car's timingPort to the iPhone's; the iPhone answers `80 d3`, every 2–3 s. | The radio is the NTP client too **[E]**. **Relay**: the radio's requests go to the iPhone's `timingPort`, the replies come back to the radio, so the radio syncs to the iPhone's clock as with a cable. <br>If the iPhone never answers, the translator answers from its own clock (fallback) **[I]**. | **[W 29 §10, 35 §9c]**. The wired reference answers requests instead **[RC session.rs]**; the translator also answers any request on its iPhone-facing port. |
| 6 | Event connection | phone connects to the car | iPhone connects to our `eventPort` ~5 ms after the SETUP reply, before RECORD **[W 24 §5]**. Frames: ChaCha20-Poly1305 with `Events-*` keys, **not swapped** (car writes with `Events-Write`) **[RC rtsp/src/control.rs]**. | radio is the HTTP client on its event port **[E]** | |
| 7 | `GET /info` (encrypted) | phone | answered locally: the radio's `/info` + our identity + `displays`/`hidDevices`/`modes` (§5) | `GET /info` from the radio once (cached) | **[W 24, 30, 37]**: after the session SETUP, ~13 kB reply. |
| 8 | `RECORD` | phone | wait ≤5 s for the event connection, then **fwd** | radio starts the session; audio requests to the client **[E]** | **[W 27, 37]**: RECORD before every stream SETUP. Waiting **[RC session.rs]**. |
| 9 | `POST /command` `changeModes` / `requestUI` | **car → phone**, event channel | re-encrypted to the iPhone | read plain from the radio's event connection | **[W 27]**: initial modes, then `requestUI`. Radio sends them when its client asks **[E §11]**. |
| 10 | iPhone's reply on the event channel | phone | decrypt | **fwd** plain to the radio as the response (same CSeq) | **[W 24]**: 75-byte replies |
| 11 | `POST /command` `modesChanged` (control channel) | phone | decrypt | **fwd** | **[W 24]** (×3). Radio accepts **[E]**. |
| 12 | `SETUP` streams (after RECORD, on demand) | phone | see §4 for each stream | **fwd** with our ports in place of the iPhone's | **[W 24, 27]**: 110 after the first `modesChanged`; 102 when media starts; 100 for Siri/telephony; 101 for navigation. Radio handled streams *before* RECORD **[E]**; after RECORD is untested (§10 run step 1). |
| 13 | `POST /command` others (`duckAudio`, …) | phone | decrypt | **fwd**, status relayed. `disableBluetooth` is answered locally (200) and logged. | duckAudio: **[W 33]** (log only). `disableBluetooth`: not seen in the captures **[W agent]**; reported by carlink_linux **[RC docs 19]**. |
| 14 | `POST /feedback`, `GET_PARAMETER`, `SET_PARAMETER`, others | phone | decrypt | **fwd** | radio accepts `/feedback` and GET_PARAMETER **[E]** |
| 15 | `TEARDOWN` | phone | decrypt | **fwd**; a full teardown ends our session. If the iPhone just disappears, **we** send TEARDOWN. | **[W 28]** (graceful FIN). Radio survives and takes a second session **[E]**. |
| 16 | `POST /fp-setup` | phone | 404, logged loudly | — | should not happen with the CarPlay profile **[W]**; **[P13]** with the AppleTV profile |
| 17 | `OPTIONS` | phone | local | — | not seen **[W]** |

## 4. Streams and keys

| Stream | iPhone side (Wi-Fi) | Translator | Radio side | Sources |
|---|---|---|---|---|
| **110 screen** (TCP, iPhone connects to us) | Records = 128-byte header (bodySize LE at 0, opcode at 4) + body. <br>• Opcode 0 = video, body = ChaCha20-Poly1305(output key), AAD = the header as sent, nonce = 4 zero bytes + LE counter of opcode-0 frames, bodySize includes the 16-byte tag. <br>• Opcode 1 = avcC, plain. <br>• Opcode 5 = keep-alive with body, about one a second. | Opcode 0: open, set bodySize to the plaintext length, AES-CTR with the radio key (continuous), send. A frame that does not open is dropped (keystream unchanged). Opcodes 1 and 5: passed through unchanged. | We connect to the radio's `dataPort`. The radio decrypts only opcode 0, one keystream. | iPhone side **[W 25, 31]** (opcodes 0/1/5 on the wire), **[RC session.rs]** (AAD, nonce). Radio side **[E]**. Opcode 5 on the radio: **unknown** (the emulator only ever saw opcode 2 heartbeats) → §10. |
| **100 main audio** (UDP) | iPhone → us: RTP [12 header][ciphertext][tag 16][nonce 8 LE], AAD = header bytes 4..12, output key. PT 100. `input:true` + `dataPort` = where the car sends the microphone. | Decrypt → plain RTP to the radio's `dataPort`. Radio mic RTP (plain, to our radio-side port) → encrypt with the input key, nonce = our counter → iPhone `dataPort`. | `dataPort` in the request = our radio-side port **[E]** | **[W 25, 27, 29]** (mic direction by port match), **[RC stream.rs, uplink.rs]** |
| **101 alt audio** (UDP) | as 100, PT 101, no input | as 100 | as 100 | **[W 25]** |
| **102 buffered media** | the iPhone sets it up if `/info` lists a 102 format (CCPA: AAC-LC 48k) | `pcm`/`pcm-typed` presets: **not offered.** The radio's `/info` has no 102 **[E]**, and the radio ignores 102 **[V]**. If asked anyway, it is left out of the reply. `opus` preset: decoded to PCM on the radio's 100 (§4a) | — / radio 100 as `media` PCM | **[W 27]** |
| other types | — | logged, left out | the radio also skips them **[V]** | |

The rows above are the `pcm` preset (the default). The `opus` preset changes 100, 101 and 102: §4a.

## 4a. Audio presets (`audio.rs`, `transcode.rs`, `audio_session.rs`, `codec.rs`; 14 Dec 2026)

The preset comes from `WCP_AUDIO_FILE` (a file), `WCP_AUDIO` (its text) or `wcp-audio.txt` in `WCP_CARD_DIR` (the SD
card, which WCPTEST8's `run.sh` already names in `ap.env`). Rules for the file:
- At most 4 KiB is read.
- The first word is the preset; optional lines `pcm_order=big|little`, `prebuffer_ms=40..1000` (default 200),
  `mic_bitrate=8000..64000` (default 24000).
- Anything not understood is logged and ignored. An unknown preset falls back to `pcm`.
- `opus` in a `wcpd` built without the decoders also falls back to `pcm`, with a note.

| Preset | `/info` audio | Streams | Decoder |
|---|---|---|---|
| `pcm` (default) | the radio's own lists, **byte-identical** (unit test compares the encoded plist) | relayed as before (§4) | none |
| `pcm-typed` | 8 typed PCM entries from the radio's masks: 100 compatibility/default/telephony/speechRecognition/alert/media, 101 compatibility/default; latencies unchanged | relayed as before | none |
| `opus` | 100 default/telephony/speechRecognition Opus 16k mono in+out, 100 alert and 101 default Opus 48k mono, 102 media AAC-LC 48k stereo, PCM only under `compatibility`; latencies = the radio's list plus six entries (Opus: radio's PCM latency + 20 ms; 102: + prebuffer) | below | FFmpeg `aac_fixed`, libopus (fixed-point) |
| `aac` | not built: the microphone would need an AAC-ELD encoder, and the only open one is fdk-aac (licence) | falls back to `pcm`, logged | — |

**Evidence for `opus` [S: mofman's Desay mod docs (public)]:** that mod (Desay 187B, AirPlay 280.33) saw the iPhone
refuse a PCM-only list over Wi-Fi (no audio). Opus-only on 100/101 and AAC-LC-only on 102 played music and carried
calls with the car's microphone in a real car. The mod also found that microphone packets must be whole 20 ms
Opus frames: 5 ms chunks were all refused ("decode error 'bada'"). This is strong evidence that `pcm` fails over
Wi-Fi. `pcm` stays the code default (rule); the owner's order at the car is `opus`, `pcm-typed`, `pcm`.

**The `opus` stream map** (the radio has only 100 and 101):

| iPhone | Translator | Radio |
|---|---|---|
| 102 media, AAC-LC 48k stereo, PT 96, 1024/packet, ~1 s ahead, `controlPort` | decrypt → reorder by timestamp (up to 3 s) → `aac_fixed` → **paced on our own clock** after a 200 ms prebuffer → 352-frame packets (1408 bytes), own seq/ts, **big-endian** | 100, `audioType` media, `audioFormat` 0x8000, `audioLatencyMs` 50, no input |
| 102 reply | `{type 102, dataPort, controlPort, streamConnectionID}`; `controlPort` drained and counted (`rtcp=`), not answered (as the reference receiver) | — |
| 100 voice (Siri, calls), Opus 16k mono, `input` | the radio's 100 is taken from media first (radio TEARDOWN `[100]`, media keeps decoding into nothing); Opus decoded as it comes (gaps up to 5 packets concealed), 320-frame packets (640 bytes) | 100, `audioFormat` 0x10, iPhone's `audioType`, input: our radio-side port |
| radio microphone (BE PCM 16k) | collected into **whole 20 ms frames** (`MicFramer`), Opus VOIP complexity 5 at `mic_bitrate`, sealed with the input key, PT 100, own seq/ts | — |
| 100 alert, Opus 48k mono | as voice; mono duplicated to stereo (the radio has no 48k mono) | 100, 0x8000 |
| 101 alerts, Opus 48k mono | as 100 alert | 101, 0x8000 |
| TEARDOWN `{streams:[100,…]}` | 100 → radio TEARDOWN 100, then media is set up on the radio's 100 again; 102 → radio TEARDOWN 100 if media held it; 101 → radio 101; nothing left → answered 200 here | |
| PCM chosen anyway (a `compatibility` format) | relayed as in `pcm` | |

- Packets to the radio carry at most 1460 bytes: the radio reads 1472-byte datagrams **[V]** (research §9.4).
- Nothing in these paths can end the session: a packet that does not open is counted (`aud_bad`); one that
  does not decode becomes silence of the same length (media) or of one frame (voice), counted (`dec=…/bad`).
- Media timing: one thread decodes just in time and sends on an absolute schedule (start time + frames sent).
  If the queue runs dry, it counts an underrun (`under=`) and buffers again. Units older than the play point are
  dropped. A hole of over 1 s jumps to what is queued.
- FFmpeg is built with `--disable-pthreads`, so its one-time table setup is not thread-safe. Every codec open and
  close takes one global lock (`codec::open_lock`). Without it, two decoders opened at once gave silent output.
- **Inferred, not seen [I]:**
  - that the radio's media path accepts `audioType` media on 100 from a client other than a wired iPhone;
  - that iOS accepts our 102 reply without `audioBufferSize`;
  - that the 50 ms `audioLatencyMs` suits media;
  - whether iOS sends SETRATEANCHORTIME for 102 (it would be relayed to the radio now). FLUSH is answered
    by the translator itself under `opus` (the radio answers 501 to FLUSH, native emulator).
- Emulator result: research §9.6.

**Keys, in one place:**

| Key | Derivation | Direction | Source |
|---|---|---|---|
| control read / write | HKDF-SHA512(shared, `Control-Salt`, `Control-Write…` / `Control-Read…`) | swapped: the car reads with Write | **[P13]** (hap.rs `Channel::accessory`) |
| event read / write | HKDF-SHA512(shared, `Events-Salt`, `Events-Read…` / `Events-Write…`) | not swapped | **[RC rtsp/control.rs]**; **[I]** for our use |
| stream output | HKDF-SHA512(shared, `DataStream-Salt`+id, `DataStream-Output-Encryption-Key`) | iPhone → car | **[RC]**, **[W 36 §5]** (labels only) |
| stream input | … `DataStream-Input-Encryption-Key` | car → iPhone | same |
| radio screen | SHA-512(`AirPlayStreamKey`/`AirPlayStreamIV` + id ‖ 16 zero bytes)[0..16], AES-128-CTR BE | translator → radio | **[E]**, unit test with the radio's own values |
| `shared` | pair-verify X25519 secret (32 bytes). After *transient* pair-setup it is the 64-byte SRP key. | | **[P13]**; using it as the stream/event IKM after transient is **[I]** |

Known-answer tests (`cargo test`, `translate::keys`):
- the radio key for id 20015998341291 **[E]**;
- NIST SP 800-38A F.5.1 (AES-CTR);
- RFC 8439 §2.8.2 (ChaCha20-Poly1305).

No published vector exists for the HKDF labels. These are pinned against Python `cryptography` only, which
proves the two implementations agree and nothing more.

## 5. The `/info` the iPhone gets

Base: the radio's own `/info`, fetched once and cached. Fallback: the values seen in the emulator **[E §10]**:
- type 100: in `0x54`, out `0x8854`;
- type 101: out `0x8800`;
- `keepAliveSendStatsAsBody`.

Replaced or added:
- `deviceID`, `macAddress`: the Wi-Fi MAC.
- `features`, `statusFlags`, `model`, `sourceVersion`: from the `wcp-airplay.txt` profile. The default is
  `carplay`, `0x44440B80,0x61`: the CCPA's value **[W 36 §2]**, which equals the radio's own plus bits 37/38.
- `pk`, `pi`.
- `name`, `txtAirPlay`.
- `keepAliveLowPower`.
- `displays`, `hidDevices`, `modes`: only if the radio gives none (it gives none **[E]**).
  - `displays`: one 800×480 display, 60 fps, `type:110`, uuid shared with the HID entry. Without `displays`
    the iPhone tears down at once **[W 12 l.73]**.
  - `hidDevices`: one touchscreen with the reference's descriptor scaled to 800×480 **[RC info.rs]**. This
    is a **placeholder**: the radio's own HID descriptor and its `hidSendReport` uuid are not known yet (§10).
  - `modes`: the car takes screen and main audio, NiceToHave/Anytime **[RC info.rs; W 27 "gInitialModes"]**.

**Big unknown: the audio formats.** The radio advertises PCM only, with no `audioType`. **[E]**
- Over Wi-Fi the CCPA advertised 8 entries with `audioType`s and AAC-ELD/AAC-LC, and the iPhone chose AAC.
  **[W 36 §2]**
- A receiver lacking the `telephony`/`alert` entries for 100 failed with `-6705` / `StartupFailed -17483`.
  **[W 12 l.414–486]**
- The wired reference got full sessions with a PCM-only catch-all over USB. **[RC info.rs]**
- Whether iOS accepts PCM-only over Wi-Fi is the first thing the car will tell us. **Update 14 Dec 2026:**
  mofman's Desay mod docs (public) report that the iPhone refused PCM-only over Wi-Fi. Opus on 100/101 plus AAC-LC
  on 102 worked in a real car. The translator's `opus` preset (§4a) does that, decoding on the radio's CPU. It is
  built and tested on the build machine and in the emulator, not in a car.

## 6. Code layout (`wcpd/src/translate/`)

| File | What |
|---|---|
| `mod.rs` | `--translate` entry, listener, one control connection = one session, request routing (§3), session end |
| `keys.rs` | every derivation and cipher of §4, with the known-answer tests |
| `media.rs` | timing relay and responder, screen re-wrap, audio relay and mic uplink |
| `events.rs` | event-channel bridge |
| `info.rs` | the iPhone's `/info` (§5) |
| `radio.rs` | plain RTSP client to :5000; `RadioControl` (getting carplayd ready, abstract for step 3c); `Guard` (wired CarPlay / dongle, §7) |
| `rtsp.rs`, `plist.rs` | message and binary-plist codecs |
| `vmf.rs` | `WCP_RADIO_HOOK=vmf`: the radio side by VMF messages, the dual-mode plug-in's flag file, the VMF log (§7a) |
| `stats.rs` | the timing and frame-rate log: one reporter thread per session, `/proc` and Wi-Fi readings, the `stat` lines (§7a "Logs") |
| `audio.rs` | audio presets: `wcp-audio.txt` parsing, format-bit table, `/info` per preset (§4a) |
| `codec.rs` | safe wrapper over `wcpd/codec/wcp_codec.c` (FFmpeg `aac_fixed`, libopus); `--codec-bench`; empty without `--features codecs` |
| `transcode.rs` | the `opus` preset's data paths: 102 jitter queue + paced AAC decode, Opus voice decode, microphone `MicFramer` + Opus encode |
| `audio_session.rs` | the `opus` preset's stream SETUP/TEARDOWN mapping and the radio-100 ownership (§4a) |

- `hap.rs` is **unchanged**.
- `probe.rs` only gained `advertise()` and `pairing()`, which reuse its identity, PIN, phone store and mDNS
  threads. `probe::start` and the `--listen-only` mode are unchanged.
- `main.rs` gained `--translate` and an off-by-default `WCP_TRANSLATE=1` in `ap.env`. It points the
  Bluetooth 0x4301 message at the translator, the same way `WCP_PROBE=1` points it at the listen test.
  In that mode the settings below are read from `ap.env` first, then from the environment.

**Settings** (environment, or `ap.env` with `WCP_TRANSLATE=1`; defaults are for the radio): `WCP_RADIO` (127.0.0.1:5000), `WCP_TRANSLATE_PORT`
(7000), `WCP_AUTH` (`relay` default, or `chip`), `WCP_RADIO_HOOK` (unset or `passive` = passive; `vmf` = built in,
§7a; anything else = a program run with `begin`/`end`), `WCP_GUARD_ROOT` (/; tests point it at a scratch tree), `WCP_STAT_ROOT`
(/; where `stats.rs` reads `proc/`), `WCP_STAT_SECS` (2; 1–60), `WCP_STATE_DIR` (/pss2/wcp: car key and
paired phones, shared with the listen test), `WCP_AIRPLAY`/`WCP_AIRPLAY_FILE` (profile, as `--listen-only`),
`WCP_AUDIO_FILE`/`WCP_AUDIO`/`WCP_CARD_DIR`'s `wcp-audio.txt` (audio preset, §4a).

**Build:** `scripts/build/build-all.sh codecs wcpd_audio` builds FFmpeg 9.0.3 (`aac_fixed` only, LGPL) and libopus 1.6.1
(BSD) from pinned, checksummed release tarballs, then `build/out/wcpd-audio` (`cargo build --features codecs`).
Since 15 Dec 2026 both stages are in the default build and the packages ship `wcpd-audio` as `/opt/wcp/wcpd`; with
no `wcp-audio.txt` it behaves like the plain `wcpd` (same `/info`, same session; the codec code is reached only by
the `opus` preset). The plain build (`build/out/wcpd`) is kept for tests.

## 7. Wired CarPlay coexistence

**Rule (owner, 13 Dec 2026):** wired CarPlay with a cable must keep working exactly as stock.
- The translator never changes the radio's files, plug-ins or `carplay_App` behaviour when a cable is used.
- It is active only when no wired session exists.

**Hardware (owner):** the car has **one** USB port, at the front. The Wi-Fi dongle and the iPhone cable
are **swapped**, not used together. A hub probably breaks wired CarPlay, because the radio does a USB
role switch. **[I, untested]**

### How the translator detects "wired"

`radio::Guard` reads only sysfs and `/proc`, every 0.5 s during a session and before every new session.
Wired is assumed if **any** of these holds:

1. **An Apple USB device is present** (`/sys/bus/usb/devices/*/idVendor` = `05ac`).
   - This covers any iPhone on the port, even one only charging.
   - It deliberately errs on the side of yielding. **[I]** (vendor ID: public USB ID list)
2. **`usb0` exists.**
   - This is wired CarPlay's network interface: the device plug-in's fallback name, and `carplay_App` sends
     no other. **[V phase3-device-plugin.md §11]**
   - That a wired session always brings up `usb0` is **[I]**.
3. **Someone else is connected to carplayd's TCP 5000.**
   - An ESTABLISHED socket with local port 5000 whose other end is not one of our own connections.
   - Same idea as `rx_connect.rs` `rtsp_session_active` **[RC]**.
   - This one catches a wired session even if 1 and 2 were wrong.
   - Our own connections are excluded, including an older wireless session's: a phone that comes back
     on a new connection ends its old session instead of being refused (tested, scenario 7).

Separately, **"no dongle"** = the Wi-Fi interface (`wlan0`) is gone from `/sys/class/net`.

### What the translator does

| Situation | What happens |
|---|---|
| A cable iPhone is plugged in (the dongle is then out: one port) | `wlan0` is gone. The translator accepts no session and never connects to :5000. The stock `carplay_App` → `carplayd` → wired path runs untouched. |
| A wired session is running and something reaches the translator anyway (hub case) | The guard says wired. The translator answers the iPhone's requests with `503` (the connection stays open; the phone may retry later). It does **not** connect to :5000. |
| **Dongle unplugged mid-wireless-session (the common case)** | Within 0.5 s the guard sees `wlan0` gone. The translator then: <br>1. sends `TEARDOWN` to carplayd and closes all its radio connections (control, event, screen, audio) and the iPhone side; <br>2. calls `RadioControl::end()`, which must release whatever `begin()` took (for example `CarPlayStop`/`CarPlayDestroy` of our IPC client, or nothing if `carplay_App` keeps that role). <br>carplayd survives a TEARDOWN and accepts the next client **[E]**. Nothing stock is unloaded. Our kernel modules stay loaded and idle. |
| Dongle plugged back in | `wlan0` returns (run.sh/hostapd must restart the access point; not the translator's job). The guard clears. The next iPhone connection starts a new session: `begin()` again. Session state carries over inside carplayd until the next `CarPlayStart` **[E §11]**. |
| A cable iPhone is plugged in mid-wireless-session (only possible with a hub) | The guard sees the Apple device (or `usb0`) and ends the wireless session as above. If instead it only sees **another client on :5000**, the wired iPhone may already have taken over carplayd's session, so the translator closes its sockets **without** sending TEARDOWN (it could end the wired session) **[I]**. Also, if the wired iPhone reaches carplayd first, carplayd's own second-client policy "hijacks" or "denies" the translator's session **[V §3]**. Since the translator never sends SETUP while the guard says wired, it can never hijack a wired session. |
| Hub with both plugged in, no wireless session running | Wired wins: the Apple device blocks the translator. Whether wired CarPlay works through a hub at all is unknown (role switch) **[I]**. |
| iPhone plugged in only to charge, CarPlay unwanted | The translator still yields (rule 1). Wireless is unavailable while any iPhone is on the port. This is a conscious trade-off. |

### What is inferred, and the open conflict

- **Inferred:** that `usb0` and the Apple vendor ID mark every wired session. That a TEARDOWN plus
  `RadioControl::end()` leave carplayd exactly as the stock `carplay_App` expects for the next cable
  session. That our modules (`btusb` with the Realtek class match, `cfg80211`, `8821cu`) never bind to an
  iPhone. The patched `btusb` matches Bluetooth interface classes; an iPhone exposes none, which still
  needs checking.
- **Open conflict to decide.** In the emulator, cable-less `startServer` needed a **stand-in device
  plug-in** (`devshim`) in place of the stock `libCarPlayPlatformDevice.so`, plus our own
  `CarPlayCreate`/`Start`. Replacing that plug-in violates the new rule. The options:
  1. **A pass-through wrapper.** It forwards every call to the stock plug-in and adds only the "network
     ready" event when the translator asks while no cable is present. It is a different file loaded, but
     the behaviour with a cable is unchanged.
  2. **Swap plug-in configurations** (restart carplayd) between wired and wireless. This is slow, and
     whether carplayd can choose the plug-in path is unknown.
  3. **Find a stock way** to make carplayd start its server without a cable.

  This is behind `RadioControl` (`begin`/`end`); the translator does not hard-code either. It belongs to
  step 3c and the owner.

## 7a. The radio side by VMF (`WCP_RADIO_HOOK=vmf`, `vmf.rs`)

The tested manual recipe of phase 3 (`p3`, `phase3-airplay-server.md` §12–§15, runs M4, M5, C1, R1), built into the
translator. **Not run in the emulator yet, not on the radio.** Off unless `WCP_RADIO_HOOK=vmf`; translation itself
stays off by default (`WCP_TRANSLATE`).

### VMF access: a small C helper, `wcp-vmf`

- `libvmf_client.so` is a glibc library; `wcpd` is static musl and cannot load it.
- Speaking VMF's own wire protocol from Rust was rejected: the docs describe only the 26-byte packet. The library
  (57 KB: per-client channels, semaphores, a connect/register handshake) would need fresh reverse engineering,
  and the result would be untested and put disassembly-derived detail into this public repository.
- So `radio/vmf/wcp-vmf.c`, linked exactly like `vmftool` (which worked in every phase-3 run), is started once by
  `wcpd` at translator start, spies on groups 200, 201, 129, 195, 130 and sends what `wcpd` asks:
  - to it: `send <grp> <sub> <byte> …` (decimal only);
  - from it: `ready …`, `msg <grp> <sub> <len> <hex> …`, `sent <grp> <sub> <len> <rc>`, `err …`; its stderr is logged.
  - Two processes since 14 Dec 2026, one connection each (as `vmftool` ran: one connection per process): the child
    spies, the parent reads stdin and sends at once (before, one process polled stdin between receives, and a send
    waited for the next spied message: minutes while CarPlay is on screen, see "Device name in the App-Connect
    tile"). Every line is one write(). `quit` or the end of stdin stops both; the child also stops when the parent
    dies (PR_SET_PDEATHSIG). If it dies, the next wireless start restarts it.
- Build: `radio/vmf/build.sh` in the rcd330-build container → `build/out/wcp-vmf` (dynamic, glibc ≤ 2.13 checked;
  links the firmware's own `libvmf_client.so` from the build volume, never copied into the repo). Default path on
  the radio: `/opt/wcp/wcp-vmf` (`WCP_VMF_HELPER`). Not in any package yet.

### Begin (first request after pairing that needs the radio, i.e. the iPhone's `/auth-setup`)

| # | What | Why |
|---|---|---|
| 0 | refuse, sending nothing, if a cable device is present (§7 guard: Apple USB device or `usb0`; or connect_mgr's own 200:1 add of type 1/2), the dongle is gone, there is no Bluetooth address for the phone, or the last start for this phone failed less than `WCP_VMF_RETRY_SECS` (120) ago | wired first; no made-up serials; no loops |
| 1 | write the plug-in flag `/tmp/wcp/wireless-session` (below); refreshed every 5 s while waiting | the dual-mode plug-in reports "network ready" only with a fresh flag (`dual-mode-plugin.md` §4) |
| 2 | 200:1 `[0,0,1,0x18,0]` | device added, type 0 (`media` ignores it), USB device mode 1, apps CarPlay (16) + always-set bit (8) |
| 3 | wait for connect_mgr's own 201:3 and 201:4 (20 zero bytes / empty without a device), at most `WCP_VMF_SERIAL_WAIT_MS` (2000) for both, then 0.3 s | its answers to the HMI's name and serial requests must come before ours |
| 3a | 201:3 the iPhone's name (below), only if known | the App-Connect tile shows it during the session; same order as a cable device (name, then serial) |
| 4 | 201:4 `WCP-` + the iPhone's Bluetooth address (12 upper-case hex digits, written order) + zero byte, e.g. `WCP-AABBCC0D0E0F` | the HMI's phone list (10 slots) is keyed on this exact text: same phone, same text, always |
| 5 | `WCP_VMF_STEP_MS` (1000) later: 201:8 `[2,1]`; again later: 201:8 `[5,1]` | authenticated; identified → the HMI decides |
| 6 | wait up to `WCP_VMF_START_SECS` (45) for 129:20 (or TCP 5000 starting to listen), then up to `WCP_VMF_PORT_SECS` (15) for a LISTEN row on TCP 5000 in `/proc/net/tcp{,6}` (never a probe connect) | known phone: page 113, the HMI sends 129:14 + 129:20 itself. New phone: page 115, the user presses Connect. The translator never sends 129:14/129:20 |
| 7 | connect to 127.0.0.1:5000 and relay as before | |

- **Every send and every wait re-checks** the cable signals (and the dongle); a cable stops everything at once and
  nothing more is sent.
- **Nothing starts in time:** logged with the likely reasons (no Connect pressed, CarPlay switched off in
  App-Connect, carplay_App busy, or no port 5000 = plug-in not in place), undone as at the end, `/auth-setup`
  answered 503, and the same phone is not tried again for `WCP_VMF_RETRY_SECS`. One start per phone, no loop.
- **Which phone:** the Bluetooth flow notes the phone that opened iAP2 (`main.rs` → `vmf::note_bt_phone`); that
  phone got the Wi-Fi details. `WCP_PHONE_BT` (tests and emulator only) overrides it. No address → no start.

### Device name in the App-Connect tile (14 Dec 2026)

During a session the App key shows the stock App-Connect "connected" screen (with Disconnect). With our device type 0
the HMI fills its device tile from the last VMF **201:3**: the text from byte 0 up to the first zero byte. connect_mgr
answers the HMI's name request after our 200:1 add with 20 zero bytes, so the tile used to stay empty. Page 113
"Connecting through Apple CarPlay" shows the same text as its first line (native emulator).

- **Name:** `WCP_PHONE_NAME` (tests, emulator), else the Bluetooth name the phones list learnt (`ui.rs` →
  `vmf::note_bt_name`), else the name in `/pss2/wcp/phones` (`WCP_PHONES_FILE`). Never the address. Unknown → no
  201:3 of ours (the tile stays empty, as before).
- **Bytes: UTF-8.** The static reading of the 5614 `hmi` suggested Latin-1, but on the native emulator's screen a
  Latin-1 0xFC drew as a box while the UTF-8 bytes of "Jürgen’s iPhone" drew correctly; Polish, Czech, Cyrillic and
  Chinese letters drew too, an emoji as two boxes, a tab as a box. So: control characters dropped; ‘ and ’ (iOS writes
  "Anna’s iPhone") become ' (the owner's rule; they would draw as well); characters outside the Basic Multilingual
  Plane (emoji) become ?; everything else is kept; spaces trimmed; a name of only ? and spaces counts as unknown.
  Then a zero byte, zero-padded to 20 bytes (connect_mgr's shape), at most 32 bytes with the zero byte (cut between
  characters). The HMI reads up to the first zero byte and sets no length of its own (its receive buffer is zeroed
  before every message); on screen the tile wraps to two lines and ends a longer text with "…" (47 and 64 characters
  tried), so 31 bytes always fit in full.
- **Order:** connect_mgr's 201:3 and 201:4, then ours: 201:3 name, 201:4 serial, as a cable device produces them.
- **During the session:** another 201:3 (connect_mgr sends one only after a 200:1 add) replaces our name live, so
  `tick` (from the translator's 0.5 s guard thread) sends ours again: at most every 2 s and 5 times a session.
  Never with a cable device present (connect_mgr's name for the real phone is the right one, and the session yields
  within 0.5 s), never after a yield to a wired session, never after the end. No 201:3 at the end of a session.
- **`wcp-vmf` now sends from its own process.** The helper used to poll stdin between receives, but
  `nw_vmf_receive` blocks until a spied message comes, and the HMI's heartbeat (129:19) stops while CarPlay is on
  screen: a re-sent name waited until the session's end (seen in the emulator). The helper is now two processes
  with one VMF connection each (as `vmftool` always ran): the child spies, the parent sends at once.
- Logs: `vmf: name for the App-Connect tile: …` at the start, every 201:3 in `wcp-vmf.txt` with its text and size.
- Tests (14 Dec 2026): unit tests (bytes, size, sources, re-send once, nothing after a cable or a yield), VMF e2e host +
  ARM (92 checks each: order connect_mgr's empty name < ours < our serial; foreign name re-sent once; cable mid-session:
  no 201:3; no name known: none sent). Native emulator: tile and page 113 show "Jürgen’s iPhone" (sent as UTF-8 with ');
  a foreign 201:3 replaced in 0.23 s (with the two-process helper; before: at the session's end); remembered phone
  (same serial) straight to 113; cable stand-in: nothing sent after the add; TERM: helper gone; parent KILLed (while
  the HMI's heartbeat ran): the spying child exits too (wcpd KILLs the helper only when it restarts it at a wireless
  start; otherwise it ends it with `quit` or by closing stdin, where the parent KILLs a lingering child after 1 s); standby: session ended in 465 ms; App-Connect after a session: Phones button as before.
  Car only: the real HMI and font with real iPhone names.

### End (TEARDOWN from the iPhone, the iPhone gone, the dongle pulled, a start that failed)

1. remove the plug-in flag;
2. if the session ended because another client holds carplayd's session (`Block::Foreign`, §7): **send nothing**;
3. after a real session: wait up to `WCP_VMF_CLOSE_WAIT_MS` (2000) for carplay_App's 195:2 (it has closed and told
   the HMI), so that the next start does not find carplay_App busy (it ignores 129:14 then). The tested kit waited
   3 s after the session. Cable checks go on meanwhile;
4. if a cable device is present now (sysfs Apple device or `usb0`, or connect_mgr's type 1/2 add): **send nothing**;
5. else 201:8 `[3,0]`, 0.3 s, re-check the cable, 200:1 `[1,1,0,0x18,0]` (the iOS-typed remove: only it clears the
   HMI's "connecting page shown" flag; harmless for `media` in R1).

**Why nothing with a cable (the choice asked for):** at that moment connect_mgr has just told the HMI and `media`
about the real device. Step 3 would clear the real phone's "authenticated" flag (a race with `media`'s own step 2);
the iOS-typed remove would reach `media` for the real phone and could stop its iAP2 loader; any 200:1 overwrites
the HMI's stored USB mode, which the real phone's step 2 depends on. What we leave behind (our "authenticated"
flag, our serial) is overwritten by connect_mgr's messages for the real phone, and its own remove clears it when
the cable goes. **[I]**, nothing of this was run with a real cable.

**Cable from VMF:** connect_mgr's 200:1 with event 0 and type 1 (iOS) or 2 (Android) = cable; its remove of that
type clears it (`WCP_VMF_CABLE_TYPES`, default `1,2`). It counts in the §7 guard too, so a running session is torn
down within 0.5 s (TEARDOWN, then End as above). Our own messages coming back from VMF (unknown whether it does
that) are matched against what we sent in the last 3 s and ignored for this. A cable add sent before the helper
started is missed; sysfs still catches iPhones, not Android phones.

### Stop (TERM or INT to `wcpd`; review fix, 14 Dec 2026)

`run.sh` ends a test with TERM, waits up to 12 s for `wcpd` to exit, then KILL. `wcpd` (main.rs: a signal handler that
only sets a flag, plus a watcher thread) then runs `translate::stop`:
1. no new wireless session starts from here (`STOPPING`), and a start still waiting for the radio (page 115, port)
   gives up at once and runs its own End (above);
2. the running session's iPhone connection is shut down, so its thread does the normal end: TEARDOWN to carplayd,
   then End (201:8 `[3,0]`, the iOS-typed remove, flag removed). Up to 8 s;
3. End once more (idempotent; removes the flag), then the helper is waited for until it has answered `sent` for every
   message, told `quit`, and `wcpd` exits 0. If the radio control is still busy after 1 s more, only the flag file goes.
The helper runs in its own process group, so a TERM or Ctrl-C to `wcpd`'s group does not end it before that.
Tested: `run_translator_vmf_e2e.py` scenarios 9 (TERM mid-session) and 10 (TERM while the start waits for the HMI),
host and ARM; native emulator `p3 wireless-vmf-term` (pass M, 14 Dec 2026: TERM 26 s into a session on page 29 →
TEARDOWN, 195:2, 201:8 `[3,0]`, iOS remove, page 4, wcpd gone after ~1 s, 124 frames 0 bad). Not on the radio.

### Standby (14 Dec 2026)

How our side sees standby (static: `build/re/NOTES.md` "Standby / power mode"; emulator: below): the radio's power
manager `pwr_agent` takes the VIP's power mode (VMF 16:1 `[3, mode, reason, acc]`) and broadcasts it as **12:1
PA_OUT_MODE_CHG** `[mode, reason, acc, 0]`, only when it changes (no replay to late listeners). Modes 2 STANDBY,
8 PARTIALRUN, 9 TRANSPORT are what `pwr_agent` itself treats as standby (everything but the gateway told to go idle);
3 RUN and 6 TEMP_ON are full run; 7 OFF_USER, 10, 11 keep everything running (we count them as awake); other values
are only logged.
- `wcpd --power-watch <state file> <wcp-vmf>` (`power.rs`, started by `run.sh` for the whole test) runs the VMF
  helper for group 12, assumes awake at start, logs every 12:1 with its raw bytes, and rewrites the state file
  (`state=awake|standby`, `mode=`, `up=`, `raw=`; tmp + rename) on a change. A dead helper is restarted after 5 s.
- The translator (`WCP_POWER_FILE`) polls that file every 0.5 s. Standby: no new session (`STANDBY`), the running
  session's iPhone connection is shut down as in Stop step 2, so it ends normally (TEARDOWN, 201:8 `[3,0]`, iOS remove,
  flag removed), up to 8 s; a start that is waiting fails without the 120 s retry block. Awake: sessions may start.
- `run.sh` keeps the access point, SSH and Bluetooth up for `WCP_STANDBY_GRACE` s (default 120, `wcp-standby.txt`
  0–3600); a wake within it changes nothing; after it: SSH, `wcpd` (TERM), `hci0` down (`wcpd --hci-down`), AP down.
  A later wake inside the test window brings AP, SSH and `wcpd` back. Every transition goes to `wcp-result.txt`.
- Tested: `run_translator_vmf_e2e.py` 8b/8c and the power-watch block (host + ARM), `package/rehearse.sh` (grace
  on/off/wake), native emulator `p3 wireless-vmf-standby` (pass M, 14 Dec 2026): 16:1 `[3,2,0,0]` injected into the
  real `pwr_agent` 30 s into a session on page 29 → 12:1 `02 00 00 00` → watcher `awake -> standby` → session ended in
  356 ms / 411 ms (two runs; TEARDOWN, 195:2, 201:8 `[3,0]`, iOS remove); 16:1 `[3,3,0,1]` → 12:1 `03 00 01 00` →
  awake; the next session (`p3 wireless-vmf-again`) ran 200 frames. In standby no radio process ended and VMF kept
  working. The shipped `run.sh` itself, under the radio's own `/bin/sh` with the real watcher and `wcp-vmf`
  (installed WCPTEST8 state, test boot, `R=` pointing at a stand-in root that fakes `wlan0`/`hci0`, `wcp-standby.txt`
  20): standby logged, after 20 s "Wi-Fi access point, SSH and Bluetooth off" (wcpd TERM, `hci0 down` tried), wake
  after 38 s → "come back" (wcpd started again), end of test: wcpd stopped, watcher stopped, its helper exited.
  Without a dongle the real test boot skips the main loop (and so the watcher), so the stand-in root was needed.
- **Emulator gap**: the emulated VIP never sends a power mode (`IGN 0`, `BTN POWER` on its control port change
  nothing), so the 16:1 was injected. **Car only**: whether the VIP sends STANDBY at ignition off as expected;
  whether Linux keeps running in standby or the VIP cuts power after `pwr_agent`'s "shutdown complete"; whether the
  USB port keeps the dongle powered.

### The dual-mode plug-in's flag (`dual-mode-plugin.md` §4)

- `/tmp/wcp/wireless-session` (`WCP_WIRELESS_FLAG`), three lines `pid=<wcpd>`, `if=<Wi-Fi interface>`,
  `up=<first field of /proc/uptime>`, written to `wireless-session.tmp` in the same folder and renamed.
- Written before step 2 (so before any 129:20), rewritten every 5 s while waiting (the plug-in accepts it only
  under 60 s old); a failed write ends the start before anything is sent.
- Removed on every exit: end, failed start, cable, dongle loss; and at `wcpd` start (stale file from a crash).
- The plug-in also refuses while `usb0` or an Apple (05ac) USB device exists; the translator's guard checks the
  same two things first and logs which one.

### Logs (car runs)

| File | What |
|---|---|
| the translator log (`WCP_TRANSLATE_LOG`, default `/tmp/run/wcp/translate.log`, or the `--translate` log argument) | everything, including every VMF send and every spied message except the 1/s heartbeat 129:19 |
| `wcp-vmf.txt` on the SD card (`<WCP_CARD_DIR>/wcp-vmf.txt` when `WCP_CARD_DIR` names an existing folder), else `/tmp/run/wcp/vmf.log`; `WCP_VMF_LOG` overrides | the VMF view only, uptime-stamped: settings, every send, every spied 200/201/129/195/130 message (heartbeats too), our own messages coming back, cable detection, the serial, the plug-in flag, timeouts, errors, the helper's stderr |
| `wcp-vmf.txt.1` | the previous part: at `WCP_VMF_LOG_MAX` (1 MiB) the file moves here, so at most 2 MiB on the card |

- Written without a buffer and synced at least every 2 s and after every send, error or cable event, so a run cut
  off by the ignition keeps all but the last 2 s of heartbeats.
- No card (or it cannot be written): `/tmp/run/wcp/vmf.log` only.

#### Timing and frame-rate lines (`stats.rs`, 14 Dec 2026)

One reporter thread per session writes a `stat` line every `WCP_STAT_SECS` (default 2 s) on its own clock (so
a frozen stream shows `fps_in=0` lines), into the translator log **only** (not stdout, so not doubled into
`wcpd.log` / `wcp-pairing.txt`). `end_session` adds one `stat end` summary (also on stdout). The data threads
only add to atomics in `media::Stats` (three clock readings per video frame, no lock, no allocation, no logging).
Example from the e2e run (host build, fake iPhone at ~20 fps, no carplayd, no Wi-Fi driver):

    [3] stat t=2 fps_in=18.0 fps_out=18.0 drop=0 mbit=0.10 rewrap_us=44/123 write_us=36/70 gap_ms=56 wait=96% block=0% aud_in=36 aud_out=0 aud_bad=0 hid=0 fb=1 cpu=0% wcpd=1% carplayd=- load=1.42 tot=36/36/0
    [3] stat end: 4 s, video 4 s; frames in 74 out 74 dropped 0; avg 18.9 fps, 0.11 Mbit/s; lowest 18.0 fps; rewrap avg 44 us max 138 us; write avg 39 us max 98 us; longest gap 60 ms; audio in 148 out 5 bad 0; hid 0; feedback 3

| Field | Meaning |
|---|---|
| `t` | seconds since the session started |
| `fps_in` / `fps_out` | video (opcode 0) frames per second received from the iPhone (incl. undecryptable) / written to the radio. Equal by construction (one thread reads, re-wraps, writes); use `wait`/`block` to find the bottleneck |
| `drop` | video frames that did not decrypt, this interval |
| `mbit` | Mbit/s received on the screen connection (headers included, all opcodes) |
| `rewrap_us` | avg/max µs in `rewrap_frame` per video frame (ChaCha20-Poly1305 open + AES-CTR): the translator's own cost |
| `write_us` | avg/max µs blocked in `write_all` to carplayd's screen socket (back-pressure from carplayd) |
| `gap_ms` | longest time between two video frames arriving (includes our own write time; a stutter); once video has started also the time since the last frame, so it keeps growing during a freeze or while CarPlay is in the background (the summary's "longest gap" counts only frames that arrived) |
| `wait` / `block` | share of the interval spent waiting for the iPhone's next frame / blocked writing to carplayd, counted when a frame completes. Low fps with high `block` = carplayd is the bottleneck; with high `wait` = Wi-Fi or the iPhone |
| `now` | only while the screen thread has been in one wait for over 0.5 s: `now=phone:6.1s` (waiting for the iPhone: Wi-Fi, or the iPhone stopped sending) or `now=radio:6.1s` (stuck writing to carplayd). During a freeze no frame completes, so `wait`/`block` read 0 and this field is the answer |
| `aud_in` / `aud_out` / `aud_bad` | audio packets/s iPhone→radio, microphone packets/s radio→iPhone, packets that failed to open or seal (count) |
| `hid`, `fb` | `hidSendReport` touch reports the radio sent, `/feedback` keep-alives from the iPhone (counts this interval) |
| `cpu` | whole machine busy % (all cores together), from `/proc/stat` deltas |
| `wcpd`, `carplayd` | that process's CPU, 100 % = one core (Δ utime+stime of `/proc/<pid>/stat` over Δ total jiffies / CPU count). `carplayd`'s pid is found by `comm` (zombies skipped), looked up again if it goes |
| `load` | 1-minute `/proc/loadavg` |
| `wifi` | every 5th line (10 s): the RTL8821CU driver's `/proc/net/rtl8821cu/<if>/sta_tp_info` per station `rssi%/our tx rate/phone's rx rate`; else `/proc/net/wireless` (`q<link>/<level>`; the radio's kernel has no WEXT, so it is not expected there); `-` if neither |
| `tot` | session totals so far: video frames in / out / dropped (the summary is lost if `wcpd` is killed) |
| `dec`, `dec_us` | only with the `opus` preset, once a codec runs (before `tot=`): packets decoded / failed this interval, µs per decode avg/max. Media AAC and voice Opus together |
| `enc`, `enc_us` | the same for the microphone's Opus encoder |
| `plc`, `under`, `rtcp` | lost packets filled (concealment or silence), media underruns, RTCP packets on the 102 control port (this interval) |

With a codec the `stat end` line adds `; audio decoder N packets, F failed, avg … us max … us; encoder …; concealed …;
underruns …; RTCP …`. At session start: `audio preset: opus (from file …): …, FFmpeg … aac_fixed, libopus …`
(only when a preset was chosen; nothing new is logged with no file).

- At session start: `stat: <n> processor(s), <model>, BogoMIPS …` (once per `wcpd` run, from `/proc/cpuinfo`) and
  `stat: a line every 2 s; carplayd pid …; Wi-Fi (<if>) from <source>`. The AP's channel is in `wcp-wifi.txt`.
- `/proc` is read under `WCP_STAT_ROOT` (default `/`; unit tests use a fake tree). Not `WCP_GUARD_ROOT`: the e2e
  tests and the emulator point that at a scratch tree without `proc/stat`. Every read error gives `-`; nothing in
  the reporter can end or slow a session.
- **Untested risk:** `sta_tp_info` has never been read on the real radio. The driver walks its station table
  without a lock while printing it (read-only, memory only, no register access), hence only every 10 s.
- **Log volume** (20-minute session at 60 fps): 600 `stat` lines of ~280 bytes (with the log prefix) ≈ 170 KB in
  `translate.log` only. Rate-limited at the same time: `/feedback` (every ~2 s; only the first 3 request/answer
  pairs logged, then `fb=`), `hidSendReport` events and the iPhone's 200 answers to them (first 5, then `hid=`),
  the per-600-frames "video frame #n" line (now only #1). Already capped before: packet log 600 lines, mDNS 300+300,
  timing every 60th, opcode pass-through first 3, audio first packet. Estimate for `translate.log`: ≈ 170 KB stat +
  ≤ 140 KB packet/mDNS + ~20 KB session lines ≈ 0.35 MB; `wcpd.log` gains one summary line per session.
- Tested 14 Dec 2026: `cargo test --release` 107 passed (10 new in `stats.rs`: `/proc` parsing with fake files, line
  and summary format, zero frames / zero elapsed, freeze `now=`, lowest fps); e2e 62/62 and 49/49 (host and ARM; the
  new checks: the `stat end` frame counts equal the frames the fake iPhone sent, `stat` lines carry every field);
  native emulator `p3 wireless-vmf`: 23 `stat` lines (~233 bytes each), `stat end … frames in 200 out 200 dropped 0;
  avg 5.0 fps; lowest 4.0 fps`, `carplayd` found and measured, `wifi=-` (interface `lo`); 8 taps on the CarPlay page
  gave 16 `hidSendReport`, 5 logged (and 5 answers), then `hid=`; after the fake iPhone's last frame `now=phone:2.4s`,
  `gap_ms` growing. That 48 s session: `translate.log` 86 KB (mostly the session's large plist lines), `wcpd.log`
  16 KB. Emulator numbers (~5 fps) prove only that the log works.
- The packet log no longer formats packets after its 600-line cap (it used to format every Wi-Fi packet, i.e.
  every video packet, and throw the text away).
### Tested (build machine only, 13 Dec 2026)

- `cargo test --release`: 97 passed (VMF: exact bytes, serial from the address, 49-character limit, settings, cable
  tracking, own-echo filter, log rotation, port detection, full known-phone sequence and end, no-start undo once and no
  retry, cable during start/at end, foreign session at end, wait for 195:2, dongle gone at end, flag content / rename /
  removal / stale flag).
- `test/sim/run_translator_vmf_e2e.py` with `test/sim/mock_wcp_vmf.py` (stand-in for the helper, connect_mgr and the
  HMI) and the mock radio: 45/45 checks, host `wcpd` and static ARM `wcpd` (ARM user-mode emulation in the build
  container). New phone + Connect, known phone, nothing starts + no retry, cable mid-session and before, dongle
  pulled, helper killed, own messages echoed. The older `run_translator_e2e.py` (passive): 56/56, host and ARM.
- `wcp-vmf` builds for ARM against the firmware's library (glibc 2.4 symbols only); its line protocol was checked on
  the build machine against a stand-in library. **Never run against the real VMF** (emulator or radio).

- WCPTEST8 (`package/run.sh`, `docs/car/WCPFULL-STEPS.md`) sets `WCP_TRANSLATE=1`, `WCP_RADIO_HOOK=vmf`,
  `WCP_VMF_HELPER=/opt/wcp/wcp-vmf` and `WCP_CARD_DIR=<card>` in `ap.env`, so `wcp-vmf.txt` goes to the card.

## 8. Translator-side choices that are inferred

- `sessionUUID` string → 16-byte data towards the radio.
- No `enabledFeatures` echo. The CCPA echoed `viewAreas` **[W]**; the radio has no view areas.
- Opcode-5 keep-alives are passed through to the radio.
- The timing fallback to the local clock.
- The event channel: iPhone *requests* (if any) are answered locally with 200; only *responses* go to the
  radio.
- One wireless session at a time. A second control connection that needs the radio ends the old session
  first (the iPhone left Wi-Fi without closing; TCP keep-alive also notices that after about 25 s).
- Audio 100/101 replies echo the stream's `streamConnectionID` when the radio's reply has none (the
  captured head unit's replies carried it **[W 27]**); the screen reply does not (neither did the CCPA's).
- `disableBluetooth` is answered locally.

## 9. Test stand-ins: what is sourced and what is guessed

All tests run on the build machine (`test/sim/run_translator_e2e.py`, seven scenarios: first pairing,
pair-verify only, dongle unplugged mid-session, cable present, back to Wi-Fi, cable appearing
mid-session through a hub, phone reconnecting on a new connection). The fake iPhone and the mock radio
are Python (`cryptography`, `plistlib`), written independently of the Rust code. **They are both written
by us**, so a passing run proves the translator agrees with our reading of the sources, not with a real
iPhone or radio.

**Results (13 Dec 2026, build machine only):**
- `cargo test --release`: 79 of 79 pass.
- `run_translator_e2e.py`: 56 of 56 checks pass, both with the host build and with the ARM build.
  - The image has no `qemu-arm`. ARM binaries run directly in the container: the Docker VM on the Mac
    executes them through user-mode emulation (presumably its `binfmt_misc`; not checked which).
  - That is a modern kernel, so it says nothing about the radio's 3.0.35.
- `fake_iphone_pairing.py` against `--listen-only`: passes in full, verify-only and transient modes
  (`hap.rs` unchanged).

**`test/sim/fake_wireless_iphone.py`**

| Behaviour | Source |
|---|---|
| Plaintext pair-verify first (and optional full pair-setup), `X-Apple-HKP: 2` | **[W 29, 30]**, pairing code as in `fake_iphone_pairing.py` (**[P13]**-proven) |
| Encrypted `/auth-setup` (01 + X25519 public key); checks the reply layout and decrypts the signature with SHA1("AES-KEY"/"AES-IV" ‖ shared) | **[W 28, 34]** (that it happens), **[E]** and **[RC mfi/src/sap.rs]** (layout) |
| Session SETUP keys and values | **[FX]**, **[W 27]** (values made up) |
| Event connection right after the SETUP reply; answers the car's `requestUI`/`changeModes` with 200 | **[W 24]** |
| `GET /info` after SETUP; checks `displays`, `audioFormats`, `features` | order **[W 24, 30, 37]**; key check **[W 12]** |
| RECORD, then `modesChanged`, then stream SETUPs (110 first, then 100 input and 101) | **[W 24, 27]** |
| Screen: opcode 1 avcC (plain), opcode 0 sealed (bodySize incl. tag, AAD header, counter nonce), opcode 5 keep-alive | **[W 25]**, **[RC session.rs]** |
| Audio RTP sealed `[ct][tag][nonce8]`, AAD ts‖ssrc, PT 100/101 | **[W 25]**, **[RC stream.rs]** |
| Answers the car's NTP requests on its own `timingPort` | **[W 29, 35]** |
| Decrypts mic RTP with the input key | **[W 29]** (direction), **[RC uplink.rs]** (layout) |
| `/feedback` every 2 s; TEARDOWN at the end | **guessed** (cadence not found **[W]**; TEARDOWN not named in the captures) |
| `modesChanged` plist shape | from apclient (which the radio accepted **[E]**), **guessed** for iOS |
| Frame contents (H.264-like bytes, PCM-like bytes) | **guessed** test patterns |

**`test/sim/mock_radio_airplay.py`** accepts only what the real radio was seen to accept **[E]**:
- `/info` → the emulator's keys;
- `/auth-setup` → 33-byte body, reply 32 + 4 + cert + 4 + 128 bytes, signature AES-CTR-encrypted;
- SETUP without `et` → `{eventPort, timingPort}`;
- streams 110/100/101 → `{type, dataPort}`, 102 skipped;
- NTP client with `80 d2` requests;
- event channel with `requestUI` and `changeModes`;
- the screen decrypted with the zero-key derivation and checked against the expected plaintext;
- the audio checked as plain RTP;
- mic RTP sent to the client's `dataPort`.

Not like the radio: no resource/HMI logic, and it accepts streams SETUP after RECORD, which the real radio
has not shown yet. Its `changeModes` carries no `params.resources` (the real radio's does, phase 3 §11 N4).

**`test/sim/fake-iphone-rs`: the same fake iPhone in Rust, for the emulator**

The emulated radio has no Python, so `fake_wireless_iphone.py` was ported to a small static program
(`fake-iphone`, 0.7 MB for ARM).
- **Same behaviour by default.** It sends the same requests in the same order, with the same pairing and
  test patterns, and writes the same result file. The source table above applies line by line, and the
  program's header keeps the same sourced/guessed notes.
- **The phone's key file is shared.** `.wireless-phone-key` in `$FAKE_IPHONE_STATE` or `--state` holds a raw
  32-byte Ed25519 seed, the same file the Python fake uses.
- **Not an independent check.** It was written from the Python fake and uses wcpd's crates at the same
  versions (`Cargo.lock` started as a copy of wcpd's; no other crates). Its only purpose is to run where
  Python cannot. The independent check stays the Python fake.
- Built from source in the `rcd330-build` image: `test/sim/fake-iphone-rs/build.sh` (host build and unit
  tests, then the ARM build and an ARM `wcpd`, into `build/fake-iphone/`).

| Extra option (emulator) | What | Source |
|---|---|---|
| `--seconds S`, `--fps F`, `--frames N` | session length and rate (the default is the Python fake's 30 frames at 20 fps) | — |
| `--streams screen,main,alt,media` | which streams are set up (default: all four; `media` is the 102 stream the translator must leave out) | — |
| `--pair auto\|setup\|verify`, `--state DIR`, `--pin` | first pairing, or pair-verify only with the stored key | as the Python fake |
| `--h264 FILE` | real pictures from an Annex B file, avcC (opcode 1) before every IDR | apclient (the radio decoded these **[E]**) |
| `--modes S,A`, `--answer-modes` | `modesChanged` with screen/main audio entities, and an answer to the car's `changeModes` | apclient `-m`/`-E` **[E]**; for iOS **guessed** |
| `--streams-before-record` | the wired order | apclient **[E]** |
| `--no-teardown` | close without TEARDOWN | — |
| `--timeout S` | control-connection timeout (default 15 s, as the Python fake) | — |
| `--silence` | zero audio payloads | — |

It also prints the first 24 plaintext bytes of the first 30 screen frames, so they can be compared with
aptrace's `AES_CTR_Update` lines.

**Results (13 Dec 2026, build machine only; `wcpd` built from commit 03fcb9d):**
- Unit tests: 6 of 6 pass (bplist against plistlib's bytes, TLV, the pattern against Python's, the framed
  channel).
- `FAKE_IPHONE_BIN=<fake-iphone> run_translator_e2e.py` (a new switch; the Python fake stays the default):
  - 56 of 56 checks pass with the host builds;
  - 56 of 56 pass with ARM `wcpd` and ARM `fake-iphone`.
  - The Python fake against the ARM `wcpd` also passes 56 of 56.
- **Same as the Python fake.** In scenarios 1, 2 and 5, the screen and audio plaintext hashes are identical
  to the Python run's. So are the SETUP reply keys, the stream replies (apart from ports), and the `/info`
  keys and features.
- **Key file and options** (a throwaway driver against the translator and the mock radio; 12 of 12 checks
  pass with the host builds and 12 of 12 with the ARM builds):
  - **Key file shared both ways.** A Python first pairing, then a Rust pair-verify only with that key file,
    works; so do a Rust `--pair setup` followed by a Python pair-verify only.
  - **`--h264 --modes 1,1 --answer-modes --streams-before-record --fps 10 --seconds 3 --silence`**:
    - the three stream SETUPs arrive before RECORD;
    - all 30 H.264 pictures decrypt on the radio side to what was sent;
    - avcC comes before each of the 10 IDRs;
    - both `modesChanged` messages (after RECORD, and the answer) reach the radio.
    - The mock's `changeModes` has no resources, so the answer repeats the same modes. The resource-based
      answer itself is untested here.
  - **`--no-teardown`**: the translator sends TEARDOWN itself.
  - **`--streams screen`**: only stream 110 reaches the radio, and no audio.
  - **`--pair verify` with no key**: fails cleanly (exit 1).
- `build.sh` rebuilt the ARM `wcpd` byte for byte (SHA-256 284b1300…).
- `--timeout` was added after those runs. With it, the e2e passed 56 of 56 again with ARM builds
  (`fake-iphone` SHA-256 4a742de2…).
- The uncommitted working-tree `wcpd` (with the VMF hook, host build, hook unset) also passes the 56 checks
  with the Rust fake.

## 10. Emulator end-to-end run (prepared 13 Dec 2026; not run yet)

Fake iPhone → translator → the radio's real `carplayd` → CarPlay page, all inside the emulated radio on `lo`:

```
fake-iphone (ARM, guest) ──> wcpd --translate lo (ARM, guest, port 7000) ──> carplayd 127.0.0.1:5000 ──> page 29
```

Nothing here has run in the emulator. The two programs have only run on the build machine (§9).

### What is ready

| File (build volume) | What | State |
|---|---|---|
| `build/fake-iphone/fake-iphone` | static ARM (musl) build of `test/sim/fake-iphone-rs` (§9), 0.7 MB | 56/56 e2e checks under ARM user-mode emulation |
| `build/fake-iphone/wcpd` | static ARM `wcpd` built from commit 03fcb9d (the translator as committed). The VMF hook that is being added to `radio.rs` in the working tree is **not** in it. | 56/56 e2e checks under ARM user-mode emulation |
| `build/phase3/frame.h264` | apclient's three 800×480 pictures (IDR + 2 P), already in the layer as `/opt/phase3/frame.h264` | used by apclient in runs M4/M5 |

- Rebuild both with `test/sim/fake-iphone-rs/build.sh`.
- Both are static, so they need nothing from the radio's glibc 2.13.
- Neither has run on the radio's 3.0.35 kernel. `wcpd` (as the listen test) has run on it in the bare-kernel
  emulator. `fake-iphone` uses only the same std features (threads, TCP/UDP sockets, files). **[I]**

### Layer: proposal for `emu3.sh` (not edited; another helper owns `test/full-emulator/`)

In `layer)`, next to the `cpclient` copy:

```sh
    # translator end-to-end (docs/design/translator-design.md §10): ARM wcpd + the Rust fake iPhone, both static musl
    for f in wcpd fake-iphone; do
        if [ -f "$B/fake-iphone/$f" ]; then install -m 755 "$B/fake-iphone/$f" "$O/layer/opt/phase3/$f"
        else echo "note: no build/fake-iphone/$f (test/sim/fake-iphone-rs/build.sh)" >&2; fi
    done
```

- Build the layer with `P3_PASSES=M emu3.sh layer lo`.
- No `ap.env` is needed. `ap.env` is read only in the Bluetooth flow (`WCP_TRANSLATE=1`); `wcpd --translate`
  takes its settings from the environment, set by `p3 wireless` below.
- **State folders** (in `/tmp`, so they are lost at every reboot):
  - `/tmp/wcp-state`: the translator's car key and paired phones;
  - `/tmp/fp-state`: the fake iPhone's key.
  - Because they start empty, the first session after each boot does pair-setup (like a new car), and later
    sessions do pair-verify only.
- **Guard tree** `/tmp/wcpt-g`: `sys/class/net/lo` plus links to `/proc/net/tcp` and `/proc/net/tcp6`. This is the
  scratch tree of the build-machine test, so the "dongle unplugged" and "cable iPhone" cases can be played by
  creating or removing directories.

### Console commands: proposal for `p3` (not edited)

These names do not clash with the current `p3` commands.

```sh
wireless-up)   # start the translator once per boot (docs/design/translator-design.md §10); guard tree in /tmp/wcpt-g
    G=/tmp/wcpt-g
    $B pidof wcpd >/dev/null && { echo "translator already running"; exit 0; }
    $B mkdir -p $G/sys/class/net/lo $G/proc/net /tmp/wcp-state /tmp/fp-state
    $B ln -sf /proc/net/tcp $G/proc/net/tcp; $B ln -sf /proc/net/tcp6 $G/proc/net/tcp6
    WCP_GUARD_ROOT=$G WCP_STATE_DIR=/tmp/wcp-state WCP_RADIO=127.0.0.1:5000 WCP_TRANSLATE_PORT=7000 \
        /opt/phase3/wcpd --translate lo /tmp/wcpt.log > /tmp/wcpt.out 2>&1 &
    i=0; while [ $i -lt 30 ] && ! $B grep -q "listening on port" /tmp/wcpt.out; do sleep 1; i=$((i+1)); done
    $B grep -m1 "translator:" /tmp/wcpt.out ;;
wireless) S=${2:-40}; [ $# -gt 0 ] && shift; [ $# -gt 0 ] && shift   # one fake-iPhone session of S s against the running translator;
    # the remaining words go to fake-iphone. Radio side first (plug/auth/connected/start), or use wireless-full.
    "$0" wireless-up >/dev/null
    /opt/phase3/fake-iphone 127.0.0.1 7000 /tmp/fp.json --state /tmp/fp-state --timeout 120 \
        --h264 /opt/phase3/frame.h264 --modes 1,1 --answer-modes --silence --fps 5 --seconds "$S" "$@" > /tmp/fp.out 2>&1
    echo "fake iPhone exit $? (0 = as expected)"; $B grep -v "screen frame #" /tmp/fp.out | $B tail -12 ;;
wireless-pair)  # pair-setup without touching carplayd: a pretend cable iPhone makes the translator refuse at
    # /auth-setup, after /info and pairing. Run once per boot before the first session (SRP is slow here)
    "$0" cable-in; "$0" wireless 5 --expect-refusal; "$0" cable-out ;;
wireless-full) "$0" plug; sleep 1; "$0" auth; sleep 2; "$0" connected; sleep 2; "$0" start
    "$0" wireless "${2:-40}" $3; sleep 3; "$0" unplug ;;
wireless-screen) "$0" wireless-full "${2:-40}" "--streams screen" ;;   # no audio streams at all
wireless-noteardown) "$0" wireless-full "${2:-25}" --no-teardown ;;
wireless-dongle) "$0" plug; sleep 1; "$0" auth; sleep 2; "$0" connected; sleep 2; "$0" start
    ( sleep 20; "$0" dongle-out ) &
    "$0" wireless 60 --expect-drop; sleep 3; "$0" unplug; "$0" dongle-in ;;
wireless-connecting) "$0" connecting; "$0" wireless "${2:-40}"; sleep 3; "$0" unplug ;;   # §15 flow, UNTESTED
wlog) $B tail -n "${2:-30}" /tmp/wcpt.out ;;            # translator log
flog) $B tail -n "${2:-30}" /tmp/fp.out ;;              # fake iPhone log (with the plaintext frame lines)
dongle-out) $B rmdir /tmp/wcpt-g/sys/class/net/lo && echo "guard: Wi-Fi interface gone" ;;
dongle-in) $B mkdir -p /tmp/wcpt-g/sys/class/net/lo && echo "guard: Wi-Fi interface back" ;;
cable-in) $B mkdir -p /tmp/wcpt-g/sys/bus/usb/devices/9-9 && echo 05ac > /tmp/wcpt-g/sys/bus/usb/devices/9-9/idVendor \
    && echo "guard: Apple USB device present" ;;
cable-out) $B rm -rf /tmp/wcpt-g/sys/bus/usb/devices/9-9 && echo "guard: Apple USB device gone" ;;
```

`wireless-full` passes its third word unquoted on purpose, so `"--streams screen"` reaches `fake-iphone` as two
words.

- `wireless-full` uses the same radio-side sequence as `p3 carplay`:
  - §14's type-0 plug, then step 2, then 129:14 and 129:20;
  - M4 and M5 used this with apclient.
- `p3 wireless` takes the place of `p3 phone`.
- `wireless-connecting` uses the §15 flow instead: plug offering CarPlay, then serial, then step 2 and step 5,
  so the HMI starts CarPlay itself. That flow is untested. A new serial first asks the new-device question.
- The fake's options are the emulator choices of §9:
  - real H.264 with avcC before each IDR;
  - `modesChanged` giving screen and main audio to the iPhone, then answering `changeModes`
    (`apclient -m 1,1 -E`);
  - silent audio;
  - 5 fps, because the emulator is slow;
  - a 120 s control timeout, because SRP-3072 on both ends is slow. Under ARM user-mode emulation
    pair-setup took 0.4 s; the system emulator is much slower.
- Everything is wrapped in named commands with defaults, because typed digits sometimes arrive garbled on the
  console (§15 of the phase 3 notes).
- All the applets used (`ln`, `rmdir`, `mkdir`, `rm`, `grep`, `tail`, `pidof`, `netstat`, `top`) are in
  `userland/busybox-full-emulator.config`.

### The run (owner, one boot)

Wait for `P3 M: ready`, then press Enter. Type the commands below; the log goes to `build/phase3-runs/`.

| # | Type | Expect |
|---|---|---|
| 0 | `p3 wireless-up`, then `p3 wireless-pair` | The translator line. The fake does pair-setup (slow), then `auth-setup refused with 503 … as expected` (exit 0). `p3 status` shows no connection to :5000. This is also design check 9: no session while a cable iPhone is present. |
| 1 | `p3 wireless-screen 40` | Screen only: pair-verify, then page 29 with the test band for about 40 s, then App-Connect. |
| 2 | `p3 wlog 60`, `p3 flog 40` | The checks below. |
| 3 | `p3 wireless-full 40` | The same with audio 100/101 (main with mic, alt), still silent. |
| 4 | `p3 wireless-noteardown` | The fake closes without TEARDOWN. The translator log must show `TEARDOWN sent to the radio`. |
| 5 | `p3 wireless-dongle` | About 20 s in, the guard's Wi-Fi interface disappears. Within about 0.5 s the translator logs `stopping the wireless session` and sends TEARDOWN; the fake reports `connection dropped` (exit 0). |
| 6 | `p3 wireless-full 30` | carplayd takes another session after all of that. |
| 7 | `top` during a session | CPU of `wcpd` (the re-key) and `carplayd` at 5 fps. |
| 8 | optional: `p3 wireless-connecting 40` | §15's "connecting" page, then page 29. |

### What to look for, in order (each is an open question)

1. **Translator up.** `/tmp/wcpt.out` shows `translator: iPhone side port 7000, radio 127.0.0.1:5000, auth-setup Relay,
   radio control passive, guard root /tmp/wcpt-g`.
   - `mDNS unavailable` would mean the guest's `mdnsd` holds 5353 (see 13).
2. **`/auth-setup` relayed.** The fake shows `auth-setup: certificate 608 bytes, signature 128 bytes, decrypts`.
   - The certificate is mfishim's dummy, so the signature is decrypted but not checked: there is no real chip
     in the emulator, and `--check-mock-signature` fits only the mock.
3. **Session SETUP.** The translator log shows `radio SETUP reply: {eventPort, timingPort}`.
   - The translator drops `timingProtocol`; 210.81 does not read it **[V]**.
4. **Stream SETUP after RECORD** (the iPhone's order). Look for `radio stream SETUP reply` for 110 and for 100/101.
   - If the radio refuses them after RECORD, repeat step 1 with `P3_FAKE=--streams-before-record`.
   - If that works, the translator must hold the iPhone's RECORD back until its streams are set up. It does
     not do that today.
5. **Timing.** In `/tmp/fp.json`, `timing_answered` must be above 0. Also check that carplayd's console shows no
   `Time sync receive error`.
6. **The re-key, checked by the radio itself.** aptrace's `AES_CTR_Init` (printed every session) must show the
   radio's screen key for the fake's stream id 1234567890123: key `141f117f97b12b31b2f45731abd4b4ab`, IV
   `e674659bfb5c95431546ad5e471a0c81` (SHA-512 of the label + id + 16 zero bytes, computed here).
   Then compare aptrace's `AES_CTR_Update #n … output starts <24 bytes hex>`
   with the fake's `screen frame #k plaintext … starts <24 bytes hex>` (`p3 flog`). Both are the first 24
   plaintext bytes.
   - Match the lines by content, not by number. aptrace counts every AES-CTR call in carplayd, including the
     `/auth-setup` signature, and prints only its first 30 for the whole life of carplayd. So this comparison
     works for the first session after boot (step 1) only.
7. **Screen plug-in.** screenshim's `picture n` lines appear, and the test band shows on page 29 (VNC or
   screenshot).
   - Opcode 5 keep-alives come every 10 frames: watch aptrace's `ScreenStreamProcessData` status for
     errors.
8. **Event channel.**
   - The fake logs `event from the car: … type requestUI / changeModes`, and the translator logs
     `events: radio -> iPhone …`.
   - With `--answer-modes`, the fake logs `modesChanged: screen -> …`, and carplayd logs the owner change
     (as in §11 N4 of the phase 3 notes).
9. **HMI.** Page 29 stays for the whole session: `ShowPage 29`, no `InsertPage 9`, and no 129:2 in `p3 vmf 60`.
   App-Connect appears after the session, as in M4 with apclient.
10. **Touch.** Touch page 29 on VNC.
    - Every event type reaching the fake is logged, so a `hidSendReport` shows up as `type hidSendReport`.
    - Note its uuid and report layout for the `hidDevices` we synthesise (§5).
11. **Ending and guard:** steps 0, 4, 5 and 6 of the run.
12. **Audio the radio has never seen.** Each of these is a separate open question:
    - 100 and 101 come in one SETUP (apclient sent one SETUP each);
    - RTP payload types are 100/101 (apclient used 96);
    - payloads are 480 bytes whatever format is chosen (silence with `--silence`).
    - Step 1 has no audio, so a screen failure can be told apart from an audio failure.
13. **mDNS.** `wcpd` announces its own `_airplay._tcp` on `lo` beside carplayd's registration (through `mdnsd`).
    `mDNS unavailable` in the translator log is probably harmless **[I]**. Watch for carplayd complaining
    about a name or port conflict.

### With the VMF radio side (`WCP_RADIO_HOOK=vmf`, §7a): run V2 in the emulator (13 Dec 2026)

**Result (run V2, `build/phase3-runs/runV2*`; emulator only, fake iPhone, not a real iPhone or radio):** new phone →
page 115 → Connect → 113 → 29 with the test band, 200 pictures at the screen plug-in, clean end (App-Connect, flag
gone); same phone again → 113 → 29 without the question; cable stand-in mid-session → the translator stops and sends
no VMF after it; dongle gone → TEARDOWN + end messages; no Connect → one timeout, end messages, page 115 closes. The
dual-mode plug-in ran over the stock plug-in, installed by **copy** (the emulator's root is ramfs and refuses bind
mounts from it, so `wcpbind` could not be tested here). The commands below are now in `emu3.sh`/`phase3.sh`/`p3`
(names differ slightly: `wireless-vmf`, `-again`, `-cable`, `-dongle`, `-other`, `-noconnect`; no digits to type).


Same boot and fake iPhone as above, but the translator does the radio side itself: no `p3 plug/auth/connected/start`.

**Build** (rcd330-build container):
- `radio/vmf/build.sh` → `build/out/wcp-vmf` (links the emulator cache's own `libvmf_client.so`, so it fits the
  emulated radio exactly);
- ARM `wcpd` from the working tree (it has `vmf.rs`): `scripts/build/build-all.sh wcpd`, or `test/sim/fake-iphone-rs/build.sh`
  once that builds the working tree.

**Layer** (pass M, proposal for `emu3.sh`, not edited): install `build/out/wcp-vmf` as `/opt/phase3/wcp-vmf` and the
new ARM `wcpd` as `/opt/phase3/wcpd`. Device plug-in: first with `devshim` (it reports "network ready" anyway, so
this tests only the VMF part), then with the dual-mode plug-in from `plugin/` (this also tests the flag file: its
`/tmp/wcp/devplugin.log` must say it added network-ready because of the flag).

**`p3` proposal** (not edited):

```sh
wireless-vmf) S=${2:-40}; P=${3:-AA:BB:CC:DD:EE:01}   # translator with the VMF radio side (§7a); P = the "iPhone's" BT address
    G=/tmp/wcpt-g
    if ! $B pidof wcpd >/dev/null; then
        mkdir -p $G/sys/class/net/lo $G/proc/net /tmp/wcp-state /tmp/fp-state
        ln -sf /proc/net/tcp $G/proc/net/tcp; ln -sf /proc/net/tcp6 $G/proc/net/tcp6
        WCP_GUARD_ROOT=$G WCP_STATE_DIR=/tmp/wcp-state WCP_RADIO=127.0.0.1:5000 WCP_TRANSLATE_PORT=7000 \
        WCP_RADIO_HOOK=vmf WCP_VMF_HELPER=/opt/phase3/wcp-vmf WCP_PHONE_BT=$P WCP_VMF_LOG=/tmp/wcp-vmf.txt \
            /opt/phase3/wcpd --translate lo /tmp/wcpt.log > /tmp/wcpt.out 2>&1 &
        i=0; while [ $i -lt 20 ] && ! $B grep -q "listening on port" /tmp/wcpt.out; do sleep 1; i=$((i+1)); done
    fi
    /opt/phase3/fake-iphone 127.0.0.1 7000 /tmp/fp.json --state /tmp/fp-state --h264 /opt/phase3/frame.h264 \
        --modes 1,1 --answer-modes --seconds "$S" --fps ${P3_FPS:-5} $P3_FAKE > /tmp/fp.out 2>&1
    echo "fake iPhone exit $?"; $B grep "vmf" /tmp/wcpt.out | $B tail -25 ;;
vlog) $B tail -n "${2:-40}" /tmp/wcp-vmf.txt ;;
```

`WCP_PHONE_BT` changes the translator's phone only when `wcpd` starts (`pkill wcpd` to use another address).
The emulator forgets the HMI's phone list at reboot (§15 of the phase-3 notes), so the first run of each boot is a
new phone.

**The run (one boot):**

| # | Type | Expect |
|---|---|---|
| V1 | `p3 wireless-vmf 40` | New phone: page 115 "New device detected"; press Connect on VNC within 45 s → page 113 → page 29 with the test band → App-Connect after the session. VMF log: `200:1 [0,0,1,24,0]`, connect_mgr's `201:4 ""` **before** ours `"WCP-AABBCCDDEE01"`, `[2,1]`, `[5,1]`, the HMI's 129:14 and 129:20, port 5000, then `[3,0]` and `200:1 [1,1,0,24,0]`. No 129 sent by us. |
| V2 | `p3 wireless-vmf 40` | Known phone: no question; page 113, then page 29. HMI log `connectManagePlistCompare 1`, `m_isInPlist= 1`. |
| V3 | `pkill wcpd`, then `p3 wireless-vmf 60 AA:BB:CC:DD:EE:02`, press **Cancel** (or nothing) on page 115 | After 45 s: `CarPlay did not start`, step 3 + remove sent once, the fake gets 503. Then at once `P3_FAKE=--expect-refusal p3 wireless-vmf 10 AA:BB:CC:DD:EE:02`: refused with `not trying again`, no VMF message. What page 115 does after our remove: note it. |
| V4 | `(sleep 15; p3 dongle-out) &; P3_FAKE=--expect-drop p3 wireless-vmf 60` (known phone), then `p3 dongle-in` | Within 0.5 s TEARDOWN, then `[3,0]` and the iOS-typed remove; App-Connect; no page 119/201. |
| V5 | known phone; 15 s in: `/opt/phase3/vmftool send 200 1 0 1 1 24 0` (pretend connect_mgr: iOS cable added) | `connect_mgr reports a USB iOS device`, TEARDOWN, and **no VMF message from the translator after it** (`p3 vmf 30`). Then `/opt/phase3/vmftool send 200 1 1 1 0 24 0`. Emulator only: this iOS-typed add makes `media` try an iPod mount ("Loading iPod...", maybe page 119). |
| V6 | `p3 wireless-vmf 60`; 15 s in: `pkill wcp-vmf` | The session goes on; at its end `helper is not running` (no end messages); the next `p3 wireless-vmf` restarts the helper and works. |
| V6b | two known-phone sessions back to back: `p3 wireless-vmf 30; p3 wireless-vmf 30` | The second starts normally: the VMF log shows `carplay_App closed (195:2)` before step 3 of the first, and the HMI's 129:14 of the second is not ignored by carplay_App (`p3 applog`). |
| V7 | V1–V2 again with the dual-mode plug-in instead of devshim | `/tmp/wcp/devplugin.log`: network-ready added because of the flag; the flag file is gone after each session (`ls /tmp/wcp`). |

**What to look for** (open questions): `ready … register=0` from the helper (a negative value = the spy did not
register); whether VMF hands our own messages back (`note: VMF hands our own messages back`); whether
`nw_vmf_receive` returns every 100 ms (sends appear in the HMI log at once) or only at the next message (up to
1 s late); how long the iPhone's `/auth-setup` waits for the start (known phone: about 3–5 s expected; the fake's
timeout must allow it); and that the HMI log shows no 129:2 during the session (page 29 kept).

### What is still missing for a full in-emulator run

- **The `wcpd` built here sends no VMF itself.** With `WCP_RADIO_HOOK` unset it is passive, so in this run
  `p3` types the radio-side messages: 200:1 type 0, 201:8 step 2, 129:14 and 129:20 before the session, and
  step 3 and the remove after it.
  - The working tree now has `WCP_RADIO_HOOK=vmf` (`wcpd/src/translate/vmf.rs`, uncommitted, written by
    another helper). It sends these messages through a C helper `wcp-vmf` (`radio/vmf/`) and writes the flag
    file of the dual-mode device plug-in (`plugin/`, `docs/design/dual-mode-plugin.md`).
  - None of that is in the binary built here, which comes from commit 03fcb9d.
  - Once it is committed:
    - rebuild with `build.sh`;
    - add `wcp-vmf` and the plug-in to the layer;
    - start the translator with `WCP_RADIO_HOOK=vmf`;
    - run `p3 wireless` alone, without plug/auth/connected/start.
- **The device plug-in** in this plan is still `devshim`, which pass M copies over the stock plug-in.
- **No Apple chip** (mfishim) and **no VPU** (screenshim) in the emulator.
- **The fake iPhone is ours** (§9). A clean emulator run shows that the radio accepts the translator's radio
  side. It does not show that a real iPhone accepts the translator's iPhone side.
- **CPU.** The translator's packet log (`probe::advertise` → `sniff`) reads every packet on its interface. On
  `lo` that includes all screen data, which costs CPU in the emulator. That cost would not exist on the car's
  `wlan0` the same way.
- The `emu3.sh` and `p3` lines above are proposals.

## 11. Open questions only the car (a real iPhone) can answer

1. Does iOS start **wireless** CarPlay against this `/info`? (PCM-only audio formats; synthesised
   displays/HID; the 210.81 radio behind it.)
2. Does the iPhone connect after the Bluetooth 0x4301 message, or does it wait for the connect-out
   `GET /ctrl-int/1/connect` the CCPA sends? (The listen test's log shows whether it announces
   `_carplay-ctrl._tcp`.)
3. pair-verify straight away (keys from Bluetooth, as with the CCPA), or pair-setup with 3939 first?
4. Does the real Apple chip's signature through the radio's `/auth-setup` satisfy the iPhone? Which chip
   generation (certificate size)?
5. Does the iPhone answer the radio's NTP requests over the relay, and is the screen stream accepted
   without HEVC and view areas?
6. Which audio streams and formats the iPhone sets up, and whether `disableBluetooth` arrives.
7. Re-key CPU load on the real Cortex-A9 at real bitrates.
8. `streamConnectionID` above 2^63: iOS may send it as a negative 64-bit integer. The translator writes the
   decimal of the unsigned value into both key derivations; whether 210.81 prints it signed is unknown
   (only a positive id was seen in the emulator). A mismatch would show as a black screen with no error.
9. Wired coexistence:
   - a cable session after a wireless one (dongle out, cable in) works exactly as stock;
   - an iPhone on the port never binds our modules.

## 12. Biggest risks

1. **The audio formats** (§5). If iOS insists on AAC over Wi-Fi, an AAC decoder becomes a new project.
2. **iOS may refuse** a session whose `/info` and SETUP replies come from 210.81 (the old `sourceVersion`,
   no `enabledFeatures`, no view areas).
3. **Cable-less carplayd start** without touching the stock plug-ins (§7 conflict).
4. **HID mapping** (touch) is a placeholder until §10 run step 7.
5. **Timing** if the iPhone does not answer through the relay: the fallback gives the radio the local
   clock, and audio/video sync may drift.
