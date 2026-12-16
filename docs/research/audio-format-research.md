# Audio formats: will the translator need an AAC decoder?

Research note, 13 Dec 2026. Nothing here has run on the car. No code was changed for this note.
**Update 14 Dec 2026:** the decoder path is now built (§9): SD-card audio presets, AAC-LC and Opus decode,
microphone Opus encode, and the byte order read from the radio's code. Strong new evidence that PCM-only fails over
Wi-Fi comes from mofman's Desay mod docs (public), §9.1. Still nothing has run on the car.

## 0. Short answer

**Yes. Confidence now about 95 % (judgment; was 80 % before the Desay evidence in §9.1).** The decoders are built
(§9); they need a test package and the car.

- **The radio plays PCM only.** This part is certain **[V]**. Every layer of its 210.81 CarPlay stack
  rejects compressed audio:
  - the `/info` lists;
  - the stream SETUP parser;
  - the stub audio converter;
  - the audio plug-in.
- **What the 80 % rests on:**
  1. Apple's own WWDC talk: "Wireless CarPlay requires compressed audio".
  2. The reference's live wired result: the codec follows the transport (PCM over USB, even when AAC was
     listed).
  3. The CCPA firmware keeps separate Wi-Fi and wired format tables.
- **What the captures cannot tell us:** whether the iPhone would take PCM over Wi-Fi if PCM were offered
  for the audio types it reads. The CCPA offered PCM only under `compatibility`, which the iPhone does not
  read, so over Wi-Fi the iPhone has never had a real PCM choice. Nobody has tried a PCM-only list over
  Wi-Fi. It costs nothing to try first (§6), and the car answers it on the first run.
- **If a codec is needed, the translator must do two jobs:**
  - turn the iPhone's compressed audio into PCM for the radio;
  - turn the radio's PCM microphone into a compressed format for the iPhone.

How claims are marked:

| Mark | Meaning |
|---|---|
| **[V]** | Read in the radio's code (5614 firmware; working files in `build/re/audio/`, not tracked) |
| **[E]** | Seen in our emulator logs (`build/phase3-runs/run11.log`, `manual.log`) |
| **[S: …]** | From the named source (link or file) |
| **[I]** | Inferred, or an estimate; nobody has seen it |

"Reference" means the external project [lvalen91/carplayd](https://github.com/lvalen91/carplayd), cloned by
`scripts/build/fetch-deps.sh` into the gitignored `carplayd/`; paths like `docs/…` in "[S: reference …]" are inside it.
It is used as a protocol reference only. Its branch `legacy` docs are read with `git -C carplayd show origin/legacy:docs/<file>`.
Its reverse-engineering of iOS is someone else's work and has open contradictions (end of §3).

## 1. What the radio supports

### 1.1 What it advertises in `/info`

**[E]** The radio's `audioFormats` holds two entries with no `audioType` key:

| Stream | Input mask | Output mask | Meaning |
|---|---|---|---|
| 100 main | 0x54 | 0x8854 | in: PCM 8k, 16k, 24k mono. out: the same, plus PCM 44.1k and 48k stereo (16-bit) |
| 101 alt | — | 0x8800 | out: PCM 44.1k and 48k stereo |

- Its `audioLatencies` has 17 entries per `audioType` (default, media, telephony, speechRecognition,
  alert), all PCM 16-bit. Examples:
  - telephony 8k/16k mono: about 90 ms out, 135 ms in;
  - speechRecognition 24k mono;
  - media and alert 44.1k/48k stereo.
- The bit meanings match the openairplay table **[S: [airplay2-receiver audio.py](https://github.com/openairplay/airplay2-receiver/blob/master/ap2/connections/audio.py)]**:

| Bits | Value | Format |
|---|---|---|
| 2–17 | 0x4 … 0x20000 | PCM |
| 18–21 | | ALAC |
| 22–23 | 0x400000 | AAC-LC 44.1k stereo |
| 22–23 | 0x800000 | AAC-LC 48k stereo |
| 24–27, 31, 32 | 0x2000000 | AAC-ELD 48k stereo |
| 24–27, 31, 32 | 0x4000000 | AAC-ELD 16k mono |
| 28–30 | | Opus 16k/24k/48k, mono only |

### 1.2 Where the radio's PCM-only limit comes from

- **The audio plug-in (`libCarPlayAudio.so`)** **[V]**
  - It writes straight to ALSA (`pcm.carplay*`, `hw:1,2`, `hw:0,2`).
  - Its capability table holds PCM masks only: input 0x54, output 0x8800.
  - It asserts that every stream's format is `CARPLAY_PLATFORM_AUDIOFORMAT_PCM`.
  - It links no codec library.
- **The AirPlay core (`libAirPlay.so`)** **[V]**
  - It knows the names of every format: the strings "AAC-LC/48000/2", "AAC-ELD/…" and "ALAC/…" are
    present.
  - But its format-to-description function (`AirPlayAudioFormatToASBD`) handles only the 16 PCM bits
    (0x4 to 0x20000). Any other bit returns Apple's "unsupported" error (-6735).
  - The stream SETUP code calls it and goes to the error exit on failure. So **a SETUP asking for AAC,
    ALAC or Opus is refused by the radio.**
  - An absent `audioFormat` defaults to 0x800 (PCM 44.1k stereo).
- **The support library (`libAirPlaySupport.so`)** **[V]**
  - Its `AudioConverterNew_compat` and `AudioConverterFillComplexBuffer_compat` are stubs that always
    return "unsupported".
  - Apple's SDK decodes AAC through this converter (the SDK's codec layer is "AAC/ALAC/Opus/PCM"
    **[S: reference legacy doc 13]**). In this build it is compiled out.
- **The stream SETUP parser** **[V, E]**
  - It accepts only types 100, 101 and 110.
  - Type 102 (buffered media) is skipped silently (`docs/design/phase3-airplay-server.md` §5.2).
- **The emulator console agrees** **[E]**: `Main audio setting up PCM/8000/16/1 for default` and
  `Alt audio setting up PCM/44100/16/2`.

**Conclusion:** carplayd cannot decode any compressed format. There is no hidden decoder to switch on.

### 1.3 Other decoders on the radio (used by the `media` player)

| File | What it is | Useful for us? |
|---|---|---|
| `/usr/lib/lib_aac_dec_arm12_elinux.so` (+ GStreamer wrapper `libmfw_gst_aacdec.so`) | Freescale AAC decoder, version string "AACD_ARM_03.07.00", 2012, built for AAC-LC (with SBR parts). No ELD. Proprietary. **[V]** | **AAC-LC only.** It is a glibc shared library. `wcpd` is a static musl program and cannot `dlopen` it, so a glibc helper process would be needed. Its API is not public to us. Licence: Freescale EULA (we would not ship it, only call the copy on the radio). **Not recommended.** **[I]** |
| `/usr/lib/gstreamer-0.10/libgstffmpeg.so` | gst-ffmpeg 0.10.13 with Libav libavcodec 53.5.0 (2011), linked in statically. **[V]** | No codec symbols are exported. It is reachable only through GStreamer 0.10 pipelines. This Libav predates ELD decoding (FFmpeg added ELD in 2013 and ELD-480 in 2015, see §4). **LC only, and awkward to reach.** |

## 2. How the iPhone chooses a format

### 2.1 What Apple says

From the WWDC16 talk "Developing CarPlay Systems, Part 1": **"LPCM is used for wired CarPlay. Wireless
CarPlay requires compressed audio. AAC-LC is used for media, and you have a choice between OPUS and
AAC-ELD for other audio."** **[S: [WWDC16 session 722](https://developer.apple.com/videos/play/wwdc2016/722/?time=774)]**

The same talk:
- main audio is two-way (media, calls, Siri);
- alt audio carries notifications and must be mixed by the head unit.

### 2.2 What the iPhone does with the advertised list

These findings come from the reference's reverse-engineering of iOS `AirPlaySender`
**[S: reference legacy docs 40, 12 §7.0, 47 §3]**:

- **The iPhone reads `audioFormats` per (stream type, `audioType`) pair.**
  - Stream 100 needs telephony, speechRecognition, default and alert.
  - Stream 101 needs default.
  - Stream 102 needs media when buffered audio is on.
- **A missing pair kills the session.**
  - The iPhone logs `Error in creating formats for type 100 / telephony` (or `/ alert`), then
    "Buffered audio is not supported", `StartupFailed -17483`.
  - It tears down about 1 s after RECORD, before any audio SETUP. Seen live by the reference.
- **The base codec is fixed by a flag the reference calls "a3".**
  - With a3 clear, the main base must be `lpcm` (PCM).
  - With a3 set, it must be AAC-ELD or Opus, and 102 then carries AAC-LC media.
  - **What sets a3 was not found** (bounded search of both branches). **[S: legacy doc 40 §2e, §5]**
- **The reference's live wired results** **[S: legacy doc 53; main `docs/14_AUDIO_MEDIA_DUCKING_SWAP.md`]**:
  - Over USB, iOS sends PCM for every audio type: media 48k stereo on stream 100, calls and Siri 16k
    mono, alerts 48k stereo.
  - The PCM is big-endian.
  - "iOS will not send AAC over wired."
  - Their lesson: the codec follows the **transport**, not the list.

**Reading these together [I]:** a3 most likely means "wireless/buffered transport".
- Over Wi-Fi the iPhone then demands an AAC or Opus base, whatever PCM is offered.
- That matches Apple's statement and both captures below.

### 2.3 What real wireless receivers advertised, and what the iPhone chose

**CCPA (Carlinkit CPC200-CCPA, AirTunes 320.17, iOS 27), two captured wireless sessions** **[S: legacy docs 27 §3, 17, 36 §2, 49]**

- The CCPA firmware has **two** tables, `WiredAudioFormats` and `WifiAudioFormats`. Over Wi-Fi it sent
  8 entries.

| Stream | `audioType` | In | Out | What the iPhone set up |
|---|---|---|---|---|
| 100 | compatibility | PCM 16k mono | PCM 48k stereo + 16k mono | never |
| 101 | compatibility | — | PCM 48k stereo | never |
| 100 | alert | — | AAC-ELD 48k stereo | — |
| 100 | default, telephony, speechRecognition | AAC-ELD 16k mono | AAC-ELD 16k mono | Siri and calls: **AAC-ELD 16k mono, both ways**, 480-sample frames, 80 ms latency |
| 101 | default | — | AAC-ELD 48k stereo | **AAC-ELD 48k stereo** (alerts, navigation), 80 ms |
| 102 | media | — | AAC-LC 48k stereo | **AAC-LC 48k stereo**, 1024-sample frames, 1000 ms buffer, with RTCP |

- PCM appeared only under `compatibility`, and the iPhone's validator does not read `compatibility`
  **[S: legacy doc 40 §5]**.
- Every audio type the iPhone does read offered AAC only. So **the captures cannot settle** whether AAC
  was chosen because it is mandatory over Wi-Fi or because it was the only choice. The case for
  "mandatory" rests on Apple's statement (§2.1) and the wired transport result (§2.2).
- The `mainBuffered` feature echo does not look like the switch for buffered media: the CCPA echoed only
  `viewAreas` in its SETUP reply and still got stream 102 **[S: legacy doc 27 §2]**.

**Other receivers** **[S: reference main `docs/19_WIRELESS_CARPLAY_RESEARCH.md`; legacy doc 20; web reviews]**
- The commercial Cinemo stack carries AAC-LC, AAC-ELD and Opus decoder configurations.
- Wired-to-wireless adapters (Carlinkit and similar) are reported to receive AAC-LC media over Wi-Fi.
  Reviews disagree on who transcodes [S: [MacRumors thread](https://forums.macrumors.com/threads/carlinkit-2-0-wireless-carplay-adapter-review.2294734), [carplaylife review](https://www.carplaylife.com/review/carlinkit-2-0-wireless-carplay-adapter-deep-dive-guest-review/)].
- Reviewers report noticeably more audio delay on such adapters (for example "reliable audio at about
  500 ms and above"; calls feel delayed).
- **No PCM-only wireless CarPlay receiver was found.** That is "none found", not "impossible".

## 3. Calls, Siri and the microphone

| Direction | Over Wi-Fi (CCPA capture) | What the radio has |
|---|---|---|
| iPhone → car, call and Siri voice (stream 100) | AAC-ELD 16k mono | plays PCM 8k/16k/24k mono **[E, V]** |
| car → iPhone, microphone (stream 100 input) | AAC-ELD 16k mono (same `audioFormat` as the output) | records **PCM** 8k/16k/24k mono (input mask 0x54) **[E, V]** |
| alerts and navigation (101, or 100 `alert`) | AAC-ELD 48k stereo | plays PCM 44.1k/48k stereo |
| media (102) | AAC-LC 48k stereo | no 102. PCM 48k stereo on stream 100, as the wired iPhone does it **[S: legacy doc 53]** |

**So the fallback is two jobs, not one [I]:**
- **decode** iPhone → radio;
- **encode** the radio's microphone PCM → the iPhone's format.

The encoder is the harder half: the only open AAC-ELD encoder is fdk-aac (§4).

### Open contradictions in the reference (treat with care)

- Legacy doc 18 calls the `compatibility` PCM entries a required base; doc 40 says the validator
  ignores them.
- The reference's own wired experiment with an AAC entry reported "no audio", not the teardown doc 40
  would predict.
- The reference could not decode the iPhone's **16k mono** AAC-ELD with FFmpeg (0 frames). It did
  decode it with fdk-aac **[S: legacy doc 49; `receiver_core/docs/VOICE_AUDIO_HANDOFF.md`]**.

## 4. Decoder and encoder options

Rules: build from source, a licence that fits a GPL-3.0 project, static musl, ARMv7 (i.MX6 **Solo** =
**one** Cortex-A9 core, `docs/research/FINDINGS.md`).

| Option | Licence | Decodes | Encodes | Notes |
|---|---|---|---|---|
| **libopus** | BSD-3, royalty-free patent grant [S: [opus-codec.org/license](https://opus-codec.org/license/)] | Opus | Opus | Fits all rules. Fixed-point build available. One library covers both voice decode and mic encode. **Only if iOS accepts Opus** (allowed by Apple's WWDC statement and by the validator per legacy doc 40). Opus bits are **mono only**, so alt audio would be mono. **No capture shows iOS choosing Opus; untested.** |
| **FFmpeg native `aac` decoder** (minimal build: `--disable-everything --enable-decoder=aac`) | LGPL-2.1+ (fits GPL-3.0) | AAC-LC, HE-AAC; ELD since 2013, ELD-480 since 2015 [S: [cvslog 2013](https://ffmpeg.org/pipermail/ffmpeg-cvslog/2013-October/070045.html), [cvslog 2015](https://lists.mplayerhq.hu/pipermail/ffmpeg-cvslog/2015-February/085957.html)] | no ELD encoder | ELD only in the float decoder, and no LD-SBR. **Reference: decoded the iPhone's 48k stereo ELD, failed on 16k mono ELD.** The fixed-point `aac_fixed` decoder suits 102 media (AAC-LC). |
| **fdk-aac** | Fraunhofer licence. Debian rates it **incompatible with every GPL version** and puts it in non-free [S: [Debian copyright](https://sources.debian.org/copyright/license/fdk-aac/2.0.3-1)] | AAC-LC, HE-AAC, **ELD (proven on iOS 16k mono by the reference)** | **AAC-ELD** (the only open ELD encoder found) | Technically the safest for ELD. Licence: must **not** be linked into `wcpd`. It could only run as a separate helper program over a pipe, built from source by the owner [I]. Same rule as "never publish third-party binaries": do not put it in public releases. |
| **faad2** | GPL-2+ | AAC-LC, HE, LD | — | **No ELD**: its object-type table stops at 31; ELD is 39 [S: [faad2 mp4.c](https://github.com/knik0/faad2/blob/master/libfaad/mp4.c)]. Useless for voice. |
| **Symphonia** (pure Rust) | MPL-2.0 (GPL-compatible) | AAC-LC ("Great") | — | No HE-AAC, no ELD [S: [Symphonia](https://github.com/pdeljanov/Symphonia)]. Fits `wcpd` (Rust, no C build) for **102 media only**. It uses floats, so it is soft-float in today's build (see below). |
| Radio's Freescale decoder | proprietary | AAC-LC | — | See §1.3. Not recommended. |

### Floating point: our current build is soft-float (read this before the CPU table)

**What we build with now:**
- Our `wcpd` is built for `armv7-unknown-linux-musleabi`, which uses the soft-float ABI.
  - `rustc --print cfg` for that target lists no VFP or NEON feature.
  - The sysroot's C compiler defaults to `.fpu softvfp`: a float multiply becomes a library call.
- So **a floating-point codec built with today's flags would run every float operation in software**,
  many times slower.

**The hardware has an FPU:**
- The radio's own `libgstffmpeg.so` is tagged VFPv3 **[V]**, and the i.MX6 Cortex-A9 has VFPv3 and NEON.

**What the codec must be built as, one of [I]:**
- **fixed-point:**
  - libopus `--enable-fixed-point`;
  - fdk-aac (fixed-point by design);
  - FFmpeg `aac_fixed` (AAC-LC/HE only, no ELD);
- **or C built with `-mfloat-abi=softfp -mfpu=neon`.** That form still links against our soft-ABI musl
  and uses the FPU.

**What this rules out or makes risky:**
- FFmpeg's ELD decoder is float-only, so it needs the `softfp` build.
- Symphonia (Rust) would be soft-float unless the Rust build enables the FPU features. Untested.

### CPU cost on the radio (estimates only [I]; no Cortex-A9 benchmark was found; assumes a fixed-point or FPU build as above)

| Job | Rough cost |
|---|---|
| AAC-LC 48k stereo decode (media) | ~10–40 MHz, 1–5 % of the single core |
| AAC-ELD 48k stereo decode (alerts) | similar to AAC-LC |
| AAC-ELD 16k mono decode (voice) | well under 1 % |
| AAC-ELD 16k mono encode (mic) | a few % |
| Opus 16k mono encode, voice settings | ~1–3 % |
| Opus decode | ~1 % |

- **Worst case** (media plus a nav prompt, or a call with decode and encode): about **5–10 % of the
  core** [I].
- This comes on top of the video re-key and carplayd's own load on **one** core. It must be measured
  on the radio (`top`), like the open re-key question (design §11 item 7).

### Latency [I]

| Stream | Extra delay from the translator | Matters? |
|---|---|---|
| Media | The iPhone already buffers ~1000 ms (seen). Decoding adds ~21 ms per frame. | Not noticeable. But the translator must **pace** the PCM to the radio in real time: buffered senders may burst ahead, and the radio's stream 100 is a low-latency wired path ("Starting audio in 50 ms" **[E]**). |
| Calls, Siri | ELD frames are 480 samples (30 ms at 16k), so decode adds ~30–40 ms; mic encode adds about the same. | Wireless CarPlay already runs an 80 ms target on these streams. Added round-trip: maybe 60–80 ms. Noticeable on calls but usable [I]. |
| Nav prompts and alerts (ELD 48k) | ~10–20 ms. | Negligible. |

## 5. What the translator advertises now

- With the default preset `pcm` (and in WCPTEST8, which has no other): `wcpd/src/translate/info.rs` passes the
  radio's `/info` through: two untyped PCM entries and no 102.
- `mod.rs` drops any stream type the radio does not support.
- So by default the iPhone sees a **wired-style PCM list over Wi-Fi**. The `pcm-typed` and `opus` presets (§9)
  change that, chosen by `wcp-audio.txt` on the SD card.

Two outcomes:
- If iOS accepts it, no codec is needed.
- If it does not (expected), the session dies about 1 s after RECORD (§2.2).

## 6. Recommendation

**Superseded 14 Dec 2026:** all three steps below are built (§9). Order at the car, given the Desay evidence
(§9.1): `opus` first, then `pcm-typed`, then `pcm`.

**Step 1: try the radio's own list first (no new code).**
- Keep the current pass-through for the first car run.
- It is the only PCM shape proven on any iPhone (wired, the reference).
- If the iPhone sets up stream 100/101 with a PCM `audioFormat`, no decoder is needed.

**Step 2: make the advertisement selectable from the SD card** (like `wcp-airplay.txt`; design only):

| Preset | Content | Needs |
|---|---|---|
| `pcm` (default) | the radio's list unchanged | nothing |
| `pcm-typed` | PCM only, but split per `audioType`: 100 = compatibility, default, telephony, speechRecognition, alert; 101 = compatibility, default; still no 102 | nothing. Tests whether the untyped entries were the problem |
| `opus` | 100 (default/telephony/speechRecognition) = Opus 16k mono in and out; 100 alert and 101 default = Opus 48k mono; 102 media = AAC-LC 48k stereo; plus the `compatibility` PCM entries | libopus + an AAC-LC decoder (Symphonia or FFmpeg) |
| `aac` | the CCPA's 8 entries exactly (§2.3) | ELD decode (FFmpeg for 48k stereo, fdk-aac helper for 16k mono) + ELD encode (fdk-aac helper only) + AAC-LC decode |

**Step 3: if iOS insists on compressed audio, build the fallback in this order.**

1. **AAC-LC media decode (102).** Needed in every compressed case.
   - Use FFmpeg's fixed-point `aac_fixed` decoder (minimal static build, LGPL), or Symphonia (pure
     Rust, MPL-2.0, only once its float speed is checked).
   - Decoded PCM goes to the radio's **stream 100** (48k stereo; the radio offers 0x8000), the way a
     wired iPhone sends media.
   - The iPhone's media (102) and voice (100) take turns, because iOS pauses media for calls and Siri
     [S: legacy doc 49]. The translator re-SETUPs the radio's 100 stream when the source switches.
   - Pace output in real time; answer the 102 stream's RTCP.
   - Effort: ~3–5 days [I].
2. **Voice and alerts**, in this order:
   - **Try Opus first** (`opus` preset). One BSD library does both decode and mic encode. ~2–3 days [I].
   - **Only if iOS refuses Opus**, go to AAC-ELD with an fdk-aac helper process (ELD decode for
     16k/48k, ELD encode for the mic). ~1 week, including ELD config debugging [I].
   - Licence cost of fdk-aac: separate process, built by the owner from source, kept out of published
     packages.
3. **PCM byte order** [I]:
   - The reference found wired PCM is big-endian on the wire. The radio's own description says
     native-order 16-bit signed.
   - Our emulator never heard sound, so this is unchecked.
   - The translator's PCM must match what a wired iPhone sends (most likely big-endian). Check it in the
     emulator with a known tone before the car.
4. **Resampling: none needed.** Every format above has a PCM twin at the same rate and channel count on
   the radio (16k mono, 48k stereo, 48k mono → 48k stereo by duplicating the channel) [V, I].

## 7. What to check, and where

**Can be checked in the emulator first** (not done for this note, the emulator was in use):
- PCM byte order: send a known tone as RTP to the radio's stream 100/101 and see which order plays
  correctly, or at least which order the ALSA writes carry.
- Whether the radio accepts a type-100 SETUP with `audioFormat` 0x8000 and `audioType` "media" (the
  translator's media path).
- Whether microphone RTP comes back when type 100 is set up with `input: true`. Not seen so far: our run
  used `input no`.
- Whether a mid-session re-SETUP of stream 100 works (the media/voice swap).

**Only the car can answer:**

1. **Does iOS accept a PCM-only `audioFormats` over Wi-Fi?** (`pcm`, then `pcm-typed`.)
   - **Failure signature** visible in `wcpd`'s log alone: TEARDOWN about 1 s after RECORD, with no
     audio stream SETUP.
   - The precise reason is in the iPhone's own log: `Error in creating formats for type … / …`,
     "Buffered audio is not supported", `-17483`.
   - The owner can read it by plugging the iPhone into the Mac and opening Console.app (filter
     `APCarPlayAudioFormats` or `airplayd`).
2. If compressed: **does iOS accept Opus**, or only AAC-ELD?
3. Which `audioFormat` and `audioType` each SETUP carries (calls, Siri, nav, media). Also whether it
   asks for `supportsRTPPacketRedundancy` (the CCPA's SETUPs did).
4. Whether audio sounds right through the real speakers (the emulator has no sound).
5. CPU load on the real Cortex-A9 with decode plus re-key running.
6. Call quality with the added codec delay.

## 8. Sources

**Radio code [V]** (working copies, not tracked):
- `build/re/audio/fw/` and the disassembly in `build/re/audio/dis/`;
- files: `libAirPlay.so`, `libAirPlaySupport.so`, `libCarPlayAudio.so`, `lib_aac_dec_arm12_elinux.so`,
  `libgstffmpeg.so`, `libmfw_gst_aacdec.so`.

**Emulator [E]:** `build/phase3-runs/run11.log`, `manual.log`; `docs/design/phase3-airplay-server.md` §5.2, §10.

**Reference repo** ([lvalen91/carplayd](https://github.com/lvalen91/carplayd), external; `scripts/build/fetch-deps.sh` clones it
into the gitignored `carplayd/`):
- legacy docs 12 §7.0, 13, 17, 18, 20, 27 §3/§6, 36, 40, 47 §3, 49, 53;
- main docs 14, 16, 19;
- `vendor/ncm_carplayd/receiver_core/crates/receiver/src/{info.rs,session.rs}` and `docs/VOICE_AUDIO_HANDOFF.md`.

**Web:**
- Apple WWDC16 session 722: https://developer.apple.com/videos/play/wwdc2016/722/
- openairplay airplay2-receiver: https://github.com/openairplay/airplay2-receiver
- FFmpeg ELD commits:
  - https://ffmpeg.org/pipermail/ffmpeg-cvslog/2013-October/070045.html
  - https://lists.mplayerhq.hu/pipermail/ffmpeg-cvslog/2015-February/085957.html
- faad2: https://github.com/knik0/faad2
- fdk-aac licence (Debian): https://sources.debian.org/copyright/license/fdk-aac/2.0.3-1
- Opus licence: https://opus-codec.org/license/
- Symphonia: https://github.com/pdeljanov/Symphonia
- Adapter latency reports:
  - https://www.carplaylife.com/review/carlinkit-2-0-wireless-carplay-adapter-deep-dive-guest-review/
  - https://developer.apple.com/forums/thread/845736

## 9. What was built (14 Dec 2026)

### 9.1 New evidence: the Desay mod [S: mofman's Desay mod docs (public), github.com/mofman/vw-rcd330-desay-b-version-air]

- The Desay 187B's stock config offered PCM only. Over Wi-Fi the iPhone **refused those formats and sent no audio**.
  That mod's docs say "over Wi-Fi the iPhone needs AAC-LC and Opus".
- The mod's working setup: streams 100/101 offer **Opus only**, 102 offers **AAC-LC only**. In one real car (one
  radio, one dongle, one iPhone) it played music and used the car's microphone in calls.
- Microphone packets must be **whole 20 ms Opus frames**. 5 ms chunks made the iPhone reject every packet
  ("decode error 'bada'").
- This is strong evidence that the `pcm` default fails over Wi-Fi. That device has the newer AirPlay 280.33, but
  the iPhone's side of the choice is the same. Our `opus` preset is that same layout. `pcm` stays the code default
  (project rule); at the car, try `opus` first.

### 9.2 What it does

| Preset (`wcp-audio.txt`, first word) | `/info` | Streams | Runs a codec |
|---|---|---|---|
| none / `pcm` / unknown word | the radio's own lists, **byte-identical** | as before | no |
| `pcm-typed` | 8 typed PCM entries | as before | no |
| `opus` | 100 Opus 16k mono in+out (default, telephony, speechRecognition), 100 alert and 101 Opus 48k mono, 102 AAC-LC 48k stereo, PCM under `compatibility` | 102 → AAC decode → radio 100 PCM 48k stereo, paced; 100/101 Opus → PCM; mic PCM → Opus | yes |
| `aac` | **not built**: an AAC-ELD microphone encoder exists only in fdk-aac, whose licence is incompatible with GPL (§4). FFmpeg has no ELD encoder, and its ELD decoder failed on 16k mono in the reference | falls back to `pcm`, logged | — |

Details of the stream mapping and ownership of the radio's stream 100: design doc §4a. Optional file lines:
`pcm_order=big|little`, `prebuffer_ms=40..1000` (200), `mic_bitrate=8000..64000` (24000). At most 4 KiB is read.
Every value is checked; anything else is logged and ignored.

### 9.3 Libraries, and why

| Job | Library | Licence | Why this one |
|---|---|---|---|
| AAC-LC decode (102) | **FFmpeg 9.0.3 `aac_fixed`** (`--disable-everything --enable-decoder=aac_fixed`, no avformat/swresample, `--disable-asm --disable-pthreads`) | LGPL-2.1-or-later (no `--enable-gpl`/`--enable-nonfree`); static in GPL-3.0 `wcpd`, sources public | **Integer code.** Our ARM target is soft-float (§4), so Symphonia (f32) would run every float op as a library call. Estimate: ~6–10 Mflop/s × ~40 cycles ≈ 240–400 MHz, more than the whole core. `aac_fixed` outputs 32-bit fixed point; s16 = `>> 16`. The ARM library has **0 FPU instructions**. |
| Opus decode + encode (100/101, mic) | **libopus 1.6.1**, `--enable-fixed-point --disable-intrinsics` | BSD-3-Clause | One library for both directions. Fixed point. Its ARM EDSP/media assembly is inline; its NEON assembly is chosen at run time (RTCD, `/proc/cpuinfo`). It has 44 NEON instructions, all behind that check. |
| AAC-ELD | — | — | not built (fdk-aac, see above) |

- Sources: `scripts/build/fetch-deps.sh codecs`, from ffmpeg.org and downloads.xiph.org.
  - FFmpeg: sha256 `ca9648b3…`; its gpg signature was checked once against FFmpeg's release key.
  - Opus: sha256 `6ffcb593…`, matching xiph's SHA256SUMS.
- Build: `scripts/build/build-all.sh codecs wcpd_audio`, host and ARM (musl, armv7-a, static).
  - Output: `build/out/wcpd-audio` (`cargo --features codecs`).
  - Since 15 Dec 2026 both stages are in the default run, and the packages ship `wcpd-audio` as `/opt/wcp/wcpd`
    (§9.8). The plain `wcpd` (stage `wcpd`) is still built, for tests.
- The C shim is `wcpd/codec/wcp_codec.c`; the Rust wrapper is `translate/codec.rs`.
- FFmpeg built without pthreads has a non-thread-safe one-time table setup, so every codec open and close takes
  one global lock. Without it, two decoders opened at once gave silent output (seen in the unit tests).

### 9.4 PCM byte order: big-endian, both directions [V; emulator §9.6]

Read in the radio's `libAirPlay.so`:
- **Receive path (iPhone → radio):**
  1. `SocketRecvFrom` into a **1472-byte** buffer.
  2. The RTP header fields are byte-swapped.
  3. `Swap16Mem(payload, len − 12, payload)` swaps every 16-bit sample.
  4. Then `RTPJitterBufferPutBusyNode`.
  - So the samples on the wire are **big-endian**, as the reference found for wired iPhones.
- **Microphone path** (`AirPlayReceiverSessionWriteAudio`): chunks of at most 1440 bytes, `Swap16Mem`,
  then `sendto`. So the radio's microphone PCM is **big-endian** too.
- **What the translator does:**
  - It writes big-endian PCM.
  - It reads the microphone as big-endian.
  - It keeps every packet's payload ≤ 1460 bytes (352 frames of 48k stereo = 1408 bytes; 320 frames of 16k
    mono = 640 bytes).
  - `pcm_order=little` on the card flips both, in case the car shows the opposite.
- **TEARDOWN** [V]: the radio's `AirPlayReceiverSessionTearDown` reads the request's `streams` list and stops
  only the listed types (100 → main audio, 101 → alt, 110 → screen). The translator's partial TEARDOWN of 100
  (to lend the radio's 100 to voice) relies on this.

### 9.5 Tests and results

**Build machine** (host and the static ARM binary under user-mode QEMU):
- `cargo test --release`: default build 121 passed (107 before). With `--features codecs`: 125 (+ the clip tests).
  - Preset parsing.
  - `/info` per preset; `pcm` compares the encoded bytes.
  - Format bits.
  - AAC-LC and Opus clips against the distribution ffmpeg 6.1.1's decode: RMS error < 1 % and < 2 % of the
    signal.
  - Microphone encode round trip (440 Hz in, 440 ± 20 Hz back).
  - Garbage gives an error, not a crash.
  - Jitter queue order, holes, wrap and overflow.
  - Packet sizes.
  - Whole 20 ms microphone frames from any packet size.
  - Codec stat fields.
- `test/sim/run_translator_audio_e2e.py`: Rust fake iPhone (`--audio-plan`, `--garbage`) and the mock radio
  (`--pcm-only --record-audio --mic-tone 500`).
  - **pcm-default, pcm-file, unknown:** `/info` audio unchanged, relay unchanged, no codec fields.
  - **pcm-typed.**
  - **opus:**
    - every SETUP to the radio is PCM;
    - order media 100 → voice 100 + mic → alert 101 → media 100 again;
    - radio TEARDOWNs `[100]`, `[100, 101]`, `[100]`;
    - no 102 reaches the radio;
    - payloads ≤ 1460 bytes, continuous seq/ts;
    - media read **big-endian** is 440 Hz left and 1 kHz right; read little-endian it is noise;
    - media paced: 2.99 s of audio over 2.98 s, longest gap 20 ms;
    - media back after voice;
    - voice 300 Hz + 1.2 kHz at 16 kHz;
    - alert 880 Hz, both channels equal;
    - the mock radio's 500 Hz big-endian microphone tone came back as **100 whole 20 ms Opus packets** that ffmpeg
      decodes to 500 Hz;
    - FLUSH drops the queue and is answered 200 by the translator (the radio answers 501, §9.6);
    - one packet size per stream (alert 960-frame Opus packets are re-cut into 352-frame PCM packets);
    - stat and summary fields.
  - **opus-garbage:** broken tags counted; decoding went on; translator alive.
- Old suites unchanged and passing: `run_translator_e2e.py` 62/62, `run_translator_vmf_e2e.py` 49/49 (results per binary: the table at the end of this section).

**CPU** (ARM instructions per second of audio, counted with QEMU's `libinsn` plugin on `wcpd-audio --codec-bench`
under `qemu-arm -cpu cortex-a9`; steady state = the 20 s run minus the 10 s run):

| Job | ARM instructions per second of audio | Cortex-A9 at 800 MHz, CPI 1.0–1.5 [I] |
|---|---|---|
| AAC-LC 48k stereo decode (media) | 18.0 M (+ ~60 M once, at the first decode) | 2.2–3.4 % |
| Opus 16k mono decode (voice) | 10.6 M | 1.3–2.0 % |
| Opus 48k mono decode (alerts) | 19.5 M | 2.4–3.7 % |
| Opus 16k mono encode, 24 kbit/s, complexity 5 (mic) | 55.6 M | 7.0–10.4 % |

- **A call or Siri** = voice decode + microphone encode ≈ **66 M instructions/s ≈ 8–12 % of the core**. Media is
  not decoded while voice holds the radio's 100.
- **Worst case** (voice + mic + an alert) ≈ 86 M/s ≈ 11–16 %.
- **Assumptions:**
  - The radio's clock (i.MX6 Solo, 800 MHz–1 GHz) and its BogoMIPS are not known.
  - CPI 1.0–1.5 is a judgment for integer DSP code on the dual-issue A9.
  - Instruction counts are exact for this binary. Under user-mode QEMU, libopus took its NEON paths, as RTCD will
    on the i.MX6.
- **Settle it on the car:** `wcpd-audio --codec-bench <dir>` prints CPU per second of audio plus a `calib` line.
  The `dec_us`/`enc_us` stat fields show it live.
- If the encoder is too heavy: complexity 5 → 2 roughly halves it (not done).
- Host x86 numbers (0.1–0.4 % of a core) and the % lines printed under emulation are not the radio's.

**Size:**
- Same source tree: `wcpd` without decoders 1,170,056 bytes; `wcpd-audio` 2,775,880 (**+1.61 MB** text, mostly
  FFmpeg's libavutil transform code for all sample types and the AAC tables).
- **+1.2 MB bss** (FFmpeg's static tables; RAM, filled at first decode).
- Not size-optimised: the growth is about the sum of the three static libraries.
- The default `wcpd` itself grew about 90 KB since WCPTEST8 (1,079,944 → 1,170,056), from the new Rust modules
  (presets, transcode paths, stats), all inactive by default.

**Results per binary** (14 Dec 2026, final source; `cargo test --release` 121 default, 125 with `--features codecs`;
ARM = static musl binaries under `qemu-arm`, with the ARM build of the Rust fake iPhone):

| Binary | `run_translator_e2e.py` (Python / Rust fake) | `run_translator_vmf_e2e.py` (Python / Rust fake) | `run_translator_audio_e2e.py` |
|---|---|---|---|
| default, host | 62/62 / 62/62 | 49/49 / 49/49 | 44/44 (opus skipped: no decoders) |
| codecs, host | 62/62 / 62/62 | 49/49 / 49/49 | 75/75 |
| default, ARM | 62/62 / 62/62 | 49/49 / 49/49 | 44/44 (opus skipped) |
| codecs, ARM | 62/62 / 62/62 | 49/49 / 49/49 | 75/75 |

### 9.6 Emulator (native, 14 Dec 2026)

**Setup:**
- Native Mac emulator, one boot per run.
- Pass M with the dual-mode plug-in (`P3_PASSES=M P3_DEVPLUG=wrap emu3.sh layer lo --native`).
- The radio's own 5614 `carplayd`, with `aptrace` preloaded (new `Swap16Mem` hook).
- Logs (not tracked): `build/phase3-runs/audio-opus-native/`.
- The rootfs was restored afterwards: `cmp` equal.

**Runs:**
- **`p3 wireless-vmf`** (default `pcm`; default `wcpd` built from the final source, same binary as the e2e matrix):
  as before. Connect, CarPlay page with the screen shim's test band counting frames, 200 frames, 0 dropped, clean end,
  no audio preset line, no codec fields.
  Every incoming 100/101 payload went through `Swap16Mem` from inside `libAirPlay.so` (the return address of its
  call in the receive path above).
- **`p3 wireless-vmf-opus`** (new word: `wcpd-audio`, `WCP_AUDIO=opus`, fake iPhone `--audio-plan`). Run twice;
  the second run was with the final code.

**What the real `carplayd` accepted [E], in order:**
1. Stream 100 as `PCM/48000/16/2 for media` (it logged "Main audio setting up PCM/48000/16/2 for media", opened
   `hw:0,2`, "Starting audio in 50 ms").
2. Our partial TEARDOWN `[100]` (200, "Main audio torn down"; **the session and video went on**).
3. 100 as `PCM/16000/16/1 for speechRecognition, input yes` and 101 as `PCM/48000/16/2` (`hw:1,2`).
4. TEARDOWN `[100, 101]`.
5. The media re-SETUP on 100 (200, `hw:0,2` again).
6. TEARDOWN `[100]` for the iPhone's 102.
7. Then the translator wrote all 200 video frames to the radio (0 dropped; the screen plug-in's own counter was not
   read in these runs), and the iPhone's full TEARDOWN ended the session cleanly. The radio never tore the session
   down itself.

**What else was seen:**
- **Byte order:** `Swap16Mem`, called from that receive path in `libAirPlay.so`, received our 1408-byte media packets. The bytes before
  the swap are big-endian small values rising from silence (`ffe8 0049 ffe8 0058` = −24, 73, −24, 88). Read
  little-endian they would be −5889, 18688, … So the radio turns our big-endian PCM into the intended samples
  **[E]**. Whether it *sounds* right needs speakers (the car).
- **FLUSH:** the radio answers **501 Not Implemented**. With `opus` the translator now answers FLUSH itself
  (200) and empties its media queue. With `pcm` it is still relayed, as before.
- **Variable-size alert packets:** the first run sent 1408/1408/1024-byte alert packets (960 = 352 + 352 + 256).
  The radio took them, but the voice path now carries the remainder, so every stream has one packet size.
- **"Audio Type & Format not Supported":** carplayd's audio plug-in logs this line around the voice SETUP (100
  with `input yes`, speechRecognition), right after alt's `hw:1,2 opened`, and again at teardown. It appeared
  **equally in the default `pcm` run** (8k mono from the plain relay), so it is not caused by the decoders. Which
  stream it refers to is inferred [I]; a likely cause is the emulator's missing capture (microphone) device.
  Stock wired Siri uses this same path on the real radio, so this is seen in the emulator only, cause unknown.
- **Microphone:** the emulated radio sent no microphone packets (no capture hardware). So the radio's mic-side
  `Swap16Mem` call, our Opus encoder and the 20 ms framing never ran against the real `carplayd`; they are checked
  only statically (§9.4) and on the build machine.
- **Voice packets:** the `aptrace` sample (first 16 calls, then every 1000th) showed only media packets (1408
  bytes); the 640-byte voice packets were not in the sample. Evidence for voice is the radio's SETUP 200 and its
  log lines.
- **The translator's stat line in the emulator:** `dec_us` average 306 µs, max 8.5 ms. That is emulated time,
  not the radio's. The summary read `audio decoder 490 packets, 0 failed … RTCP 2`, `encoder 0 packets`.

### 9.7 Not done, and open

- **Car:** whether iOS takes the `opus` `/info`, how it sounds, real CPU, call quality.
- **Never seen together:**
  - the radio accepting media on 100 from us;
  - the radio's microphone (the emulator has no sound hardware).
- **Choices nobody has seen [I]:**
  - the 102 reply has no `audioBufferSize`;
  - `audioLatencyMs` 50 for media;
  - the RTCP on 102 is drained, not answered (as the reference receiver);
  - FLUSH drops the queue (the reference was silent on it).
- **SETRATEANCHORTIME / SETPEERS for 102:** if iOS sends them, they go to the radio as before (unknown there).
- **Not built:**
  - an `aac` (ELD) preset (fdk-aac);
  - a size-optimised build;
  - lower encoder complexity;
  - (done 15 Dec 2026: the install package ships `wcpd-audio`, §9.8).

### 9.8 In the package (15 Dec 2026)

- **What changed:** WCPFULL (and the intermediate WCPTEST8) ships the decoder build as `/opt/wcp/wcpd`.
  `package/build.py` takes `build/out/wcpd-audio` and refuses to build if the FFmpeg `aac_fixed` and libopus
  version strings are missing from it. The plain `wcpd` is still built and tested.
- **Default unchanged:** with no `wcp-audio.txt` the preset is `pcm`. `GET /info` was compared byte for byte
  across plain/decoder × host/ARM, with no card folder and with an empty card folder: 1756 bytes, the same sha256
  for all 8.
- **Size:** `wcpd` 1,252,000 (plain) → 2,857,824 bytes (decoder build, +1.6 MB); WCPFULL +1.66 MB; `opt/wcp` 7.56 MiB.
- **Tests:**
  - `cargo test --release`: plain 134, decoders 138 (the 4 extra are codec tests);
  - e2e (plain e2e 62, VMF e2e 92; Python and Rust fake iPhone; host and ARM; plain and decoder build): all pass;
  - audio e2e (pcm, pcm-typed, opus, garbage packets; ffmpeg from Ubuntu's package decodes the microphone): decoder
    build 75/75 on host and ARM, plain build 44/44 (opus skipped);
  - native emulator, the shipped binary (`P3_TB=wcpd-audio`): `p3 wireless-vmf` 200/200 frames, 0 dropped, clean
    end; `p3 wireless-vmf-opus` 200 frames, 0 dropped, decoder 485 packets, 0 failed. The radio again logged
    "Audio Type & Format not Supported" around the speech stream (as in §9.6: emulator only, cause unknown).
    Final binary on the updated native emulator (dmaniaa `ae7adf5`): `p3 wireless-vmf` 200/200 frames, 0 dropped.
- **Licences:** `THIRD-PARTY.md` "Audio decoders: exact sources and build settings" lists the tarballs, sha256 and
  configure flags (for the LGPL source offer). A distributed package needs the licence texts and that offer with it.
- **Car only:** real CPU with decoding (look at `stat` lines and `wcp-load.txt`), whether iOS takes the `opus`
  `/info`, sound and call quality.
