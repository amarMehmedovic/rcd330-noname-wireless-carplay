# Pairing test with a real iPhone (Windows, Mac or Linux PC)

`test/airplay-pair-test` is a small program that pretends to be an AirPlay receiver called **WCP Test**.
It runs on a computer on the same Wi-Fi as the iPhone. When the iPhone connects, the program uses
wcpd's own pairing code (`wcpd/src/hap.rs`) and logs every step. This is the first test of that code
with a real iPhone.

**What to expect:** no picture and no sound. The program has no FairPlay (Apple's copy protection), so
the iPhone gives up after pairing. That is expected. What matters is **how far it gets**.

It does not need the rest of the project: no Bluetooth, no `carplayd` folder, no build container.

## Windows 10/11 (step by step)

1. **Install Rust.** Download `rustup-init.exe` from https://rustup.rs (rust-lang.org) and run it.
   - It will say the "Visual Studio C++ Build Tools" are missing. Choose option 1 (install them through
     Visual Studio). In the Visual Studio Installer, keep "Desktop development with C++" ticked and
     install it. This takes a while.
   - Then go back to the rustup window and accept the default installation (press Enter).
   - Fallback if the Build Tools are a problem: in rustup-init choose "Customize installation" and set
     the host to `x86_64-pc-windows-gnu`. It works without Visual Studio.
   - Close and reopen the terminal afterwards, so the `cargo` command is found.
2. **Get the project.** Either run
   `git clone https://github.com/amarMehmedovic/rcd330-noname-wireless-carplay`,
   or open that page, click **Code → Download ZIP** and unpack it (the folder is then called
   `rcd330-noname-wireless-carplay-main`). Only `test\airplay-pair-test` and
   `wcpd\src\hap.rs` are used. `scripts/build/fetch-deps.sh` and the `carplayd` folder are **not** needed.
3. **Make the Wi-Fi network "Private".** Go to Settings → Network & Internet → Wi-Fi → (your network)
   → Network profile type → **Private**. On a "Public" network Windows blocks the iPhone.
4. **Run it.** Open PowerShell or Command Prompt:
   ```
   cd <where you put it>\rcd330-noname-wireless-carplay\test\airplay-pair-test
   cargo run --release
   ```
   The first build downloads a few libraries and takes a minute or two.
5. **Firewall prompt.** Windows asks whether `airplay_pair_test.exe` may communicate. Tick
   **Private networks** only (leave Public unticked), then click **Allow access**.
   - If you clicked Cancel by mistake, go to Windows Security → Firewall & network protection →
     "Allow an app through firewall" and tick Private for `airplay_pair_test`.
6. **Check the address.** The program prints `mDNS: using this computer's address 192.168.x.y`.
   - That must be the PC's Wi-Fi address. Check it with `ipconfig` under "Wireless LAN adapter Wi-Fi".
   - If it shows something else (a VPN, Hyper-V, WSL or VirtualBox adapter), stop the program and
     start it again with the right address:
     `cargo run --release -- --ip 192.168.x.y`
7. **On the iPhone** (same Wi-Fi): open Control Center → **Screen Mirroring** → choose **WCP Test**.
   - Also try AirPlay audio: in Control Center, open the music player and tap the AirPlay icon
     (the triangle with rings) → **WCP Test**.
   - If the iPhone asks for a code, enter **3939**. The program also prints the code.
8. **Stop it** with **Ctrl-C** (or type `q` and press Enter).
   - It prints a summary of the steps that happened. The whole log is in
     `build\airplay-pair-test\<date>-<time>Z.log` in the project folder.
   - That log file is what to send back. Times in it are UTC.

## Second test: full pairing with a PIN (`--profile hk-pin`)

The first test proved **transient** pairing (a quick, throw-away pairing, PIN 3939 entered by iOS itself).
This test asks the iPhone for the **full** pairing that the car will need: the iPhone and the receiver
swap long-term keys and store them, and every later connection only does a short check (pair-verify).

How: the receiver stops advertising "transient pairing" (feature bit 48) and says "PIN required"
(status flag 0x8). Nobody has published a test of exactly this with a recent iPhone, so it is a try.

1. Get the updated code (step 2 above again: `git pull`, or download the ZIP again).
2. Start it:
   ```
   cd <where you put it>\rcd330-noname-wireless-carplay\test\airplay-pair-test
   cargo run --release -- --profile hk-pin
   ```
   (add `--ip 192.168.x.y` as before if needed). It prints `PIN 3939` and `full pairing mode`.
3. On the iPhone: Control Center → Screen Mirroring → **WCP Test**.
   - If the iPhone shows a box for an **AirPlay code**: enter **3939** (the PC also prints a large
     `ENTER THIS PIN ON THE IPHONE: 3939`).
   - It may also pair without asking. That is fine too: what counts is the log.
4. Then choose **WCP Test** a second time (or once more after a minute). This second connection should
   use the stored pairing: no code, straight to pair-verify.
5. Ctrl-C and send the log (`build\airplay-pair-test\<date>-<time>Z.log`).

**Success** is these lines in the log (first connection; the second connection should show the
`pair-verify OK: ... matches the key stored` line again, without the pair-setup lines):
```
>>> pair-setup M1 received: method 0 (normal), flags 0x0
>>> full (non-transient) pair-setup started: the PIN is 3939
>>> pair-setup M1 ... M4 OK (SRP proof correct, PIN 3939 accepted)
>>> pair-setup M5/M6 OK (normal pairing finished: Ed25519 long-term keys exchanged)
>>> iPhone pairing identifier ... stored in ...\paired-phones
>>> pair-verify OK: the iPhone's signature matches the key stored at pair-setup (M3 checked, M4 sent)
>>> encrypted channel up after pair-verify (connection #N)
```
The two lines that matter are `pair-setup M5/M6 OK` and `pair-verify OK: ... matches the key stored`.
What comes after is a bonus: the iPhone may send one encrypted request (`first encrypted request
decrypted OK`) and stop at `fp-setup` (FairPlay) as in the first test, or it may close the connection
right after pair-verify. Both endings are fine.

**If it does not work, try the next line, one at a time** (each is a separate run; Ctrl-C between them):

| Try | Command (after `cargo run --release --`) | Move on to the next try when |
|---|---|---|
| 1 | `--profile hk-pin` | the log shows `chose TRANSIENT pairing`, or the iPhone does not list WCP Test, or it fails before any `pair-setup M1` line |
| 2 | `--profile hk-pin --flags 0x204` | same as above ("one-time pairing required" instead of "PIN required") |
| 3 | `--profile hk-full` | (last try: no PIN flag; the iPhone should pair silently with 3939) |

- `pair-setup body is not HomeKit TLV8` or `pair-setup-pin: the iPhone chose the OLD AirPlay 1 PIN
  pairing`: the iPhone chose the old AirPlay 1 pairing, which this code does not do. Go to the next try.
- `pair-setup M3 FAILED ... another PIN than 3939`: the iPhone used a different code. Send the log.
- `pair-setup M5 FAILED`: the PIN was right but the key exchange failed. Interesting result: send the log.
- If the iPhone keeps doing transient pairing on every try, switch its Wi-Fi off and on once (it may
  remember the old announcement) and repeat try 1.

**Undo / start again**
- Make the PC forget the iPhone: `cargo run --release -- --forget-phones` (deletes
  `build\airplay-pair-test\paired-phones`). The iPhone still remembers the receiver, so its next
  connection goes straight to pair-verify, and the log says `the iPhone is NOT in this computer's store`.
- To see the PIN step again: delete the whole `build\airplay-pair-test` folder. The receiver then gets a
  new identity (new key and device id), so the iPhone treats it as a new device and must pair from scratch.
- On the iPhone there is no menu we know of that deletes an AirPlay pairing with a receiver that is not
  in the Home app. The stored entry is harmless: it does nothing while this program is not running, and a
  new identity (previous point) makes it unused.

## What the lines mean

Lines starting with `>>>` are the steps.

| You see | Meaning |
|---|---|
| `Bonjour: ... advertised` / `Bonjour (own responder): announcing` | The receiver is being announced on the Wi-Fi |
| `mDNS: query from 192.168.x.y ...` | The iPhone is looking for receivers and this program answered |
| `iPhone connected from ...` | The iPhone found the receiver and connected |
| `GET /info answered` | The iPhone asked what this receiver can do |
| `pair-setup M1 received: ... (transient)` | The iPhone started HomeKit pairing without a stored pairing (`X-Apple-HKP: 4`) |
| `pair-setup M1 ... M4 OK` | **Our pairing math is accepted by a real iPhone** (SRP-6a with code 3939) |
| `transient pairing: switching to the encrypted channel` | Normal for transient pairing: no pair-verify follows |
| `pair-setup M5/M6 OK` | Full pairing: long-term keys swapped; the iPhone is stored in `paired-phones` |
| `pair-verify OK: the iPhone's signature matches the key stored at pair-setup` | Full pairing works: the iPhone came back with the stored pairing |
| `pair-verify OK, but the iPhone is NOT in this computer's store` | The iPhone has a pairing this PC forgot (`--forget-phones`); its signature was not checked |
| `pair-pin-start` + `ENTER THIS PIN ON THE IPHONE` | The iPhone asked the receiver to show a code |
| `encrypted channel up after pair-verify` / `after transient pair-setup` | Which pairing the encryption keys came from |
| `encrypted channel up` + `first encrypted request decrypted OK` | **The encryption keys match the iPhone's**. This is the main goal |
| `SETUP received: keys [...]` | The iPhone asked for a session. The full plist is in the log |
| `fp-setup requested (FairPlay)` | The iPhone wants FairPlay. Expected end of the test |
| `stopped at: ...` | The last request before the iPhone closed that connection |

Failures:

| You see | Meaning / what to try |
|---|---|
| The iPhone does not list WCP Test, but the log has `mDNS: query from <iPhone's address>` lines | The answers go out but the iPhone ignores them: send the log |
| The iPhone does not list WCP Test, and no `mDNS: query from` line comes from the iPhone's address | Multicast does not arrive: wrong address (use `--ip`), firewall, or the router isolates Wi-Fi clients (guest networks often do). Other causes in the next line |
| Nothing; the iPhone does not list WCP Test | Wrong address (use `--ip`), network not Private, firewall prompt refused, iPhone on another network or VPN, or Windows' own mDNS refused to share UDP port 5353 (an error line says `cannot use UDP 5353`) |
| Listed, but `iPhone connected` never appears | The firewall blocks TCP 7100. Recheck step 5 |
| `pair-setup body is not HomeKit TLV8` | The iPhone chose old-style pairing. Try `--profile hk-audio` |
| `pair-setup M3 FAILED ... PIN mismatch?` | The proof or code differs. Interesting result: send the log |
| `encrypted data does NOT decrypt` | The pairing passed but the channel keys or framing differ. Interesting result: send the log |

## Options

`cargo run --release -- --help` lists them all. The useful ones:

- `--ip A.B.C.D`: the Wi-Fi address (see step 6).
- `--profile hk-mirror|hk-audio|legacy-mirror`: which features are advertised. This decides which pairing
  the iPhone attempts.
  - `hk-mirror` (default): shairport-sync's AirPlay 2 value, which real iPhones answer with transient
    HomeKit pairing, plus the screen-mirroring bit.
  - `hk-audio`: shairport-sync's value exactly. Look for it in the AirPlay audio list.
  - `legacy-mirror`: UxPlay's value. This is old-style pairing, so hap.rs is not used. It is only for
    comparison.
  - `hk-pin`: `hk-mirror` without bit 48 (transient pairing) and status flags `0xC` (bit 3, "PIN
    required"). For the full-pairing test above.
  - `hk-full`: the same features, status flags `0x4` (no PIN bit).
  - Why: openairplay's airplay2-receiver notes (`ap2/bitflags.py`) record iOS doing transient pairing when
    bit 48 is set, and full pair-setup plus pair-verify when the HomeKit bits are set without bit 48.
    Status flag names: bit 3 (0x8) PINRequired (openairplay spec, pyatv), bit 9 (0x200)
    OneTimePairingRequired (pyatv treats 0x8 and 0x200 as "pairing mandatory"), bit 7 (0x80) password.
    The sources do not agree on more than that.
  - `--features 0xLOW,0xHIGH` sets any other value.
- `--flags N`: status flags (default 0x4, `hk-pin` 0xC).
- `--forget-phones`: delete the stored iPhone pairings and exit.
- `--name NAME`, `--port N` (default 7100), `--pin CODE` (default 3939), `--pair-id deviceid|pi`.

Its identity (key, device id) is created once in `build/airplay-pair-test/` and reused, so the iPhone
sees the same receiver every time. iPhones that finished full pairing are listed in
`build/airplay-pair-test/paired-phones` (pairing identifier and public key). Delete that folder to start
fresh.

## Mac or Linux

The same command works: `cd test/airplay-pair-test && cargo run --release`.
- **Mac:** it announces itself through macOS's own Bonjour (`dns-sd`). Port 7100 avoids the Mac's own
  AirPlay Receiver (7000/5000).
- **Linux:** it uses `avahi-publish-service` if installed, otherwise its own responder (`--mdns builtin`).
- A company-managed computer whose firewall blocks all incoming connections cannot be used: the iPhone
  must be able to connect in.

## Checking it without an iPhone (developers)

`test/sim/fake_iphone_pairing.py` (needs Python's `cryptography` package; the `rcd330-build` image has
it) is the independent stand-in for the iPhone.
- Copy it with `srp_n.hex` into `build/` first: it writes a `.phone-key` file next to itself.
- Run it against the program, with the key from `build/airplay-pair-test/pk.hex`:
  ```
  python3 fake_iphone_pairing.py 127.0.0.1 7100 <pk hex> full        # pair-setup M1-M6, pair-verify, encrypted GET /info
  python3 fake_iphone_pairing.py 127.0.0.1 7100 <pk hex> transient   # what iPhones normally do
  ```
- For the full-pairing mode, start the program with `--profile hk-pin --mdns none --state-dir <scratch>`
  and run `full`, then `verify-only` (the "next connection"). The stand-in does not send
  `/pair-pin-start`; send that as a plain `POST /pair-pin-start RTSP/1.0` with `Content-Length: 0`.
