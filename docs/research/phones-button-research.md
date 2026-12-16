# Research: a "Phones" button on the App-Connect screen (Noname 187B, firmware 5614)

Status: research only (14 Dec 2026). Nothing here ships. Emulator: native Mac emulator, 5 boots:
- boot 1: stock;
- boot 2: `apply.sh phones`;
- boots 3–5: the same library plus a 5614-only redraw experiment, built by hand from the gitignored `build/re/phones/`.
Proof of concept (emulator only): `test/full-emulator/phones-poc/wcpui_poc.c`, layer `test/full-emulator/hmi-screen/apply.sh phones --native`.

## Short answer

- **Yes, it can be done.** The most promising way is a small library loaded into the radio's screen program (`hmi`).
  It adds a button and a phone list on top of the App-Connect screen.
- In the emulator the library loaded into `hmi` and drew a box in the empty slot next to "Info". A tap on that box
  went to our code, not to the radio: "Info" did not open. A list pop-up was drawn on the next frame `hmi` made.
- Asking `hmi` to show a new frame when *we* want one was open after the proof of concept. **Solved in the
  emulator on 14 Dec 2026: see §8.**
- Estimate for a real, safe button and list: **about 2–4 weeks of work**. Odds that it works on the car without
  surprises are moderate, because the car's graphics driver can't be tested in the emulator.
- A cheaper first step (2–4 days, no code inside `hmi`) is listed under option (d).

## 1. The App-Connect screen in 5614

What it is:
- The App key shows App-Connect. In the radio's logs, "page 9" is the display group App-Connect belongs to. The
  screen actually drawn, when no phone is connected, is **screen 4** (class `vAppNoConnection`).
- Screenshot: `build/phones-research/b1-app.png` (gitignored; all screenshots named here are in that folder).
- Screen 4 shows:
  - the status line;
  - the welcome text, "Welcome to App-Connect. Please connect a device using the USB.";
  - the logos of the coded apps (Android Auto, Apple CarPlay, MirrorLink);
  - a bottom control bar with **one button, "Info"**, on the left.
- "Info" opens screen 3, "App-Connect information" (`b1-tap600.png`).
- Other App-Connect screens: 113 "Connecting through Apple CarPlay", 115 "New device detected… Connect", 29 CarPlay.

How it is built:
- The layout is **data compiled into the `hmi` program itself**: screens, layers, positions, pictures, text slots and
  touch areas all sit in tables inside the binary.
- `/opt/gresfiles` holds only the pictures (compressed pixel files). The texts are in a packed five-language table,
  also inside `hmi`.
- The page's code only does three things:
  - switches prepared variants (which logos, one or two text lines);
  - fills the text slots;
  - connects the Info button's "clicked" signal to its handler.
- No layout file exists that could be edited to add a button.

How touches reach buttons:
- `hmi` reads touches through the radio's tslib library (`ts_read`), in a touch thread.
- The graphics engine checks the touch against the touch areas of the screens shown, and the button sends its Qt
  signal.
- The page's handler then acts (Info → show screen 3).

Is there room for another button?
- **On screen: yes.** The bottom bar has the same slots as the radio screen (Band | Station list | Tune | … | Setup),
  but only "Info" is used.
- **For touches: no.** Info's touch area spans the whole 800-pixel bar. A tap at the far right opened Info
  (`b1-tap600.png`). So a new button has to take its touches away from `hmi` before `hmi` sees them. The proof of
  concept does exactly that.

## 2. Options

| Option | What it needs | Effort | Risk |
|---|---|---|---|
| (a) Library inside `hmi` that draws our own button and list | a way to load it into `hmi` only; hooks on functions `hmi` takes from shared libraries (touch, frame swap, logging); a few reads and writes inside `hmi`, allowed only after a check that `hmi` is the known 5614 file; our own drawing (rectangles + FreeType text) | 2–4 weeks | medium: a bug can freeze the screen (see §3), so it needs the fail-safes below |
| (a2) Same, but reusing `hmi`'s own button/list code for a stock look | the above, plus reverse engineering of `hmi`'s internal page/list code for 5614 | 4–8 weeks | high: calls into the internals of an undocumented program |
| (b) Change the layout data | patching tables inside the VW `hmi` binary (layout, touch areas, texts); not data files | 1–2 weeks | high: changes a VW program file outside `/opt/wcp`; no way to switch it off at start; a mistake = no screen |
| (c) Reuse stock screens through radio messages | the translator already sends App-Connect messages; screen 115 ("New device detected… Connect / Cancel") could be shown once per phone | 2–4 days | low, but poor: 115 shows **no phone name**; no stock screen lists App-Connect phones; the Bluetooth device lists belong to the radio's own Bluetooth program and would clash |
| (d) No new screen: control from outside `hmi` | a trigger `wcpd` can see without `hmi`, e.g. a long press of the App key, so it can cycle phones or open "pair new phone"; feedback through stock 113/115 and the result files. **Open:** whether another program can see the App key at all. dmaniaa's notes say `hmi` reads the keys itself from the key input device. A second reader may or may not get the events on the car (untested). Otherwise the trigger has to be something `wcpd` owns: an SD-card file, the phone's own CarPlay menu, or automatic choice | 2–4 days once a trigger is found | low: nothing inside `hmi` |
| (e) Our own picture on the second (overlay) framebuffer, touch taken with an input grab | a separate program; the overlay is also used by the CarPlay video and the reversing camera | 1–2 weeks | medium–high: clashes with camera/CarPlay; the emulator can't show it |

How (a) gets into `hmi`:
- `hmi` is started by `pwr_agent` about 5 s after power-on, before the lines we append to `launch.sh` run.
- `hmi` inherits `pwr_agent`'s environment, which is set by `launch.sh`.
- Choices:
  1. **Recommended: preload only for `pwr_agent` and its children**, on the `pwr_agent` line of `launch.sh`, and
     only when our files check out (see §3).
     - Every daemon then loads the library, so it must do nothing anywhere except in the 5614 `hmi`.
     - In `hmi` it changes only `hmi`'s own links to the few library functions; it exports no hooks, so other
       programs are untouched.
     - `sysupdate` (the WCPREMOVE path) is started on a different line and in update mode without `launch.sh`, so
       it is not affected.
  2. A wrapper bound over `/opt/hmi`. This needs the bind tool before 5 s, and a bind whose source is on the root
     file system has never worked (it is refused in the emulator).
  3. A library file in `/opt`, which is first in `hmi`'s library path. This is permanent and can't be switched off
     at start, so it is rejected.
  4. `/etc/ld.so.preload`: the root file system is read-only and the file would hit every program. Rejected.

## 3. Safety

Tested in the emulator (boot 1, stock radio, no add-ons), by crashing `hmi` on purpose:
- **Nothing restarted `hmi`** in about 2 minutes. `pwr_agent` starts it with a plain shell command. It has health-state texts and may watch its clients over radio messages, so a later restart or reset on the car can't be ruled out.
- **The radio did not reboot** in that time, with the emulated VIP. The watchdog is fed by `pwr_agent`, not `hmi`. Switching off with a dead `hmi` was not tested.
- **The screen freezes** on its last picture, and hard keys do nothing (`b1-kill-20s.png`, `b1-kill-75s.png`).
  The rest of the radio keeps running.
- So a crash in our code means: no menus and no WCPREMOVE until the radio restarts.
  - Inferred, not tested on the car: holding the power button about 10 s restarts the radio (the emulated VIP has
    this 10 s reset).
  - After that restart the library **must not load again**, or the radio is stuck in a crash loop with only UART
    left.

Fail-safe design for (a):
- **Attempt marker on `/pss2`:**
  - Load the library only when an "enabled" file exists and no "attempt" marker is left from an earlier start.
  - Write the marker (holding the boot id) just before `pwr_agent` starts.
  - The library removes the marker only after `hmi` has run healthily for a while (for example 60 s with frames
    drawn).
  - A marker left over at the next power-on means that start went wrong: write "disabled" and start stock.
  - This must also cope with `launch.sh` running again at shutdown (seen earlier), as the WCPTEST8 scripts already do.
  - **Open design point:** as described, switching the ignition off within the healthy-time window leaves the marker and disables the feature. The check needs a better "healthy" signal, or a few retries before disabling.
- **Version check:**
  - The library compares `hmi` (size plus a hash or fixed code bytes) with the known 5614 file.
  - On any mismatch it does nothing at all, and never patches anything.
  - All internal positions it uses are valid only for that one file.
- **Crash note:** a crash handler writes "crashed" to `/pss2` and lets `hmi` die as usual. The next start stays stock.
- **Never block:**
  - The touch and drawing hooks only read shared variables. They never wait on `wcpd`'s `ui.sock`.
  - A separate thread in the library talks to `ui.sock`, with short timeouts.
- **Do less when unsure:**
  - Draw and take touches only while screen 4 is really on top.
  - On anything unexpected (unknown screen, no frames, a socket error), hide the button and pass every touch to
    `hmi`.
- **`launch.sh` rule:**
  - The only new line is a few file tests and an environment variable on the existing `pwr_agent` line. Nothing in
    it can hang.
  - Changing a stock line (rather than appending one) is new for this project. WCPREMOVE must put it back
    byte-identical.

## 4. What carries over from dmaniaa's 5624 work

**Carries over:**
- The architecture: Qt only for threads and timers; the Visteon graphics engine draws from tables inside `hmi`.
- Page and proxy class names, source file names, the screen numbers checked here (3, 4, 113, 115).
- The touch path and the button and state identifiers of this screen.
- The 5614 `hmi` is only 4 KB smaller than 5624's.

**Does not carry over:**
- Every code address (shifted by a few KB in this area).
- The text numbers (shifted).
- A few scene identifiers (off by one).
- dmaniaa's table extractor and recreated `hmi` point at 5624 positions. They would need re-targeting before use on
  5614.

## 5. Proof of concept (emulator only)

Hooks: the library hooks three functions `hmi` takes from shared libraries:
- the logging call, to see which screen was shown;
- `ts_read`, to see and hide touches;
- `eglSwapBuffers`, to draw on the finished frame.

Results:
- How it was loaded (emulator only): through `/etc/ld.so.preload`, so it was in every program. Outside `hmi` its hooks only passed calls on.
  - The recommended route (only on the `pwr_agent` line, no exported hooks, links changed only inside `hmi`) was **not exercised**.
  - The only evidence for that route is that `hmi` inherits the `launch.sh` environment (checked in boot 1).
- Saw "screen 4" when App was pressed.
- Drew a button box in the bottom bar's second slot (`b2-app.png`).
- A tap on the box (screen 193,438) was hidden from `hmi`: Info did not open (`b2-tap-phones.png`). Touch
  coordinates arrive in screen pixels.
- **The list pop-up is drawn, but only when `hmi` itself makes a new frame.**
  - Tapping the button sets "pop-up open", but `hmi` drew no frame after that tap (`b3-popup.png`, `b4-popup.png`).
  - With the pop-up still open, a RADIO key press made `hmi` draw one more frame, and that frame carried our pop-up
    with four list rows (`b5-radio-1.png`).
- **Asking `hmi` for a frame was not solved here (solved later in the emulator, see §8).**
  - Setting `hmi`'s internal "redraw" flags (5614-only, kept out of this repository) made its drawing routine run
    (the flag was consumed within 0.2 s), but nothing new reached the screen in 3 s.
  - `hmi` seems to put out a frame only when its own scene really changed. The request has to be made at that level
    (for example, toggle a harmless element of the screen). Open work: 1–3 days.
- **The logging trick is not enough to know the top screen.** Examples:
  - returning from Info to App-Connect logs nothing;
  - the mute indicator logs "screen 199" and nothing when it closes;
  - in boot 5 the switch to the radio screen logged nothing, so our pop-up stayed on the radio screen
    (`b5-radio-later.png`).
  - The real version must read `hmi`'s own page stack (5614-specific, version-checked), and must clear its drawing
    whenever it isn't sure.

## 6. Estimate and unknowns

Estimate for (a), part-time sessions like the rest of this project:

| Part | Days |
|---|---|
| Loading with the fail-safes | 2–3 |
| Top-screen tracking and the frame request | 2–4 |
| Drawing the button and list (shapes, FreeType text with the radio's font, Select / Pair new / Forget) | 4–6 |
| `ui.sock` client | 1–2 |
| Emulator tests | 2 |
| Fixes after the first car run | 2–5 |

Total **about 2–4 weeks**.

Main unknowns:
1. The car's graphics driver (Vivante GPU). The emulator replaces it with a software stand-in.
2. Whether drawing on `hmi`'s frame clashes with how it shows CarPlay video and the camera (both use the overlay
   layer).
3. The frame request.
4. That loading through the `pwr_agent` line behaves on the car as in the emulator.

Suggested order:
1. Do (d) first if a trigger `wcpd` can see is found (or use automatic choice plus an SD-card file), so wireless CarPlay with several phones is usable without touching `hmi`.
2. Build (a) after wireless CarPlay has worked once in the car.

## 7. Static research (14 Dec 2026)

No emulator was used for this part. The sources were the 5614 `hmi` code, the radio's own files from the owner's
update, and dmaniaa's 5624 notes as a map. Each claim is marked:
- **(code)**: read in the 5614 program;
- **(file)**: read in a radio file;
- **(inferred)**: worked out, not seen;
- **(dmaniaa)**: from the 5624 documentation.

Exact positions are in the gitignored `build/re/phones/static-2.md`.

### 7.1 Why the pop-up waited for `hmi`, and how to ask for a frame

How `hmi` makes a frame:
- A 32 ms timer runs `hmi`'s render step. Each tick, the step checks a "something changed" flag. **(code)**
- When the flag is set, `hmi` walks the screens and works out which rectangles of the picture really changed.
  It compares every element's place with the last frame, and it checks a per-element "changed" bit that each
  setter (text, alpha, colour, position, branch, state…) sets. **(code)**
- **If no rectangle changed, it stops there: nothing is drawn and nothing goes to the screen.** **(code)**
- Otherwise it redraws only those rectangles into an off-screen picture (a GL "framebuffer object"). Then it copies
  that whole picture to the screen and calls `eglSwapBuffers`. This is the only place it calls it. **(code)**

What this means for the proof of concept:
- The proof of concept set the "something changed" flag but changed no element. So the render step ran and found
  nothing to draw. That is exactly what boot 5 showed.
- The setters ignore a value that is already set: setting the same text or alpha again marks nothing. **(code)**
- Each screen change makes `hmi` draw on its own, which is why the pop-up appeared after RADIO.

Our drawing never ends up in `hmi`'s own picture:
- Each frame copies the whole off-screen picture to the screen, and our drawing goes on top of that copy. **(code)**
- So our button is gone at the next `hmi` frame unless we draw it again. We never have to "erase" it.
- Exception: if `hmi` could not create its off-screen picture, it would draw straight to the screen in pieces. Then
  our drawing would stay.
  - `hmi` keeps a "not created" marker in that case. **(code)**
  - Our library must check that marker (read only) and draw nothing if it is set.

The safe trigger, ranked:

| Rank | Trigger | Confidence it gives a frame | Notes |
|---|---|---|---|
| 1 | Under `hmi`'s own graphics lock: change the alpha of one element of the App-Connect screen (the Info bar) by 1 with `hmi`'s own setter, then straight back | about 70 % | `hmi`'s own setter function, the locked kind the screens call. The lock is the one every screen takes, and it allows nesting (code). The value ends unchanged, so the screen does not change. The "changed" bits stay set, so the next tick redraws the Info bar and puts a whole frame on screen. Page code cannot slip in between, because the lock is held for both calls. Only works while App-Connect is shown (otherwise no frame, which is harmless) |
| 2 | Same lock, but set that element's "changed" bit directly | about 65 % | One fewer call, but a direct write into `hmi`'s memory |
| 3 | Call `hmi`'s own "put frame on screen" step ourselves on the render thread | about 50 % | Needs a hook that runs on the render thread at idle ticks. None was found that is clean, so not recommended |
| – | A timer, radio messages (clock, outside temperature), Qt events, the internal flags alone, a fake touch on Info | none or unsafe | The timer already runs. Messages only redraw when a value really changes, and they have side effects. Events end at the same "nothing changed" check. The flags alone are proven not to work. A fake touch makes Info glow and risks half gestures |

**(inferred)** The missing link: the step where a "changed" bit becomes a rectangle was not read to the end. The
emulator test settles it.

**Emulator test for the next session (native, one boot):**
1. Read-only counters first: count the render-step runs and the `eglSwapBuffers` calls. Log the 29-entry layer list
   (see 7.2) on every frame and on every touch.
2. Negative control: on App-Connect, set the Info bar's alpha to its current value under the lock.
   Expect **no** frame.
3. Trigger 1 on App-Connect. Expect **exactly one** frame within about 100 ms, the pop-up drawn on it, and the Info
   bar's alpha back at its old value afterwards.
4. Trigger 1 on the radio screen. Expect no frame and no change.
5. Soak test: 300 triggers about every 200 ms while tapping, opening Info, going back, pressing RADIO, MUTE and the
   volume key.
   - `hmi` must keep running and keep its frame rate.
   - No touch may stay half-handled.
   - After each screen change the button shows only on App-Connect.
6. If 3 fails, try trigger 2, then read the missing link again.

### 7.2 Knowing which screen is on top

- `hmi`'s graphics engine keeps a list of 29 layers, each holding the number of the screen shown on it (or
  "empty"). It draws them from layer 0 upwards. **(code)**
- A fixed table in `hmi` says which layer each screen uses. **(code)** In 5614:

| Screen | Layer |
|---|---|
| radio (249), CarPlay (29) | 0 (CarPlay's screen has no elements: the video shows instead) |
| App-Connect, no phone (4) | 1 |
| App-Connect information (3) | 2 |
| volume (254) | 5 |
| connecting (113), new device (115), mute (199), most pop-ups | 18 |
| reversing camera (223) | 25 |

- Rule: draw the button and take its touches only when **layer 1 holds screen 4, every layer above it is empty,
  and layer 0 is not CarPlay** (the last part was dropped later on the owner's decision, §11 and §12). This also covers the mute, volume and camera overlays and all pop-ups, because each
  of them sits on a higher layer.
- When to read it: in the `eglSwapBuffers` hook. At that moment `hmi` holds its graphics lock, so the list matches
  the frame being shown. **(code)**
  - The hook publishes one flag, "button on screen in the last frame".
  - The touch hook uses only that flag and never reads `hmi`'s memory itself.
- **(inferred)** That no hidden screen sits on a high layer while App-Connect shows. Test step 1 logs the list to
  check this.
- **(inferred)** That reverse gear really puts the camera screen into this list. The camera screen's layer was read in
  the table, but the camera code also handles the display itself, and that path was not read. Open item: if the camera
  state is unknown, hide the button. Test reverse gear in the emulator if it can be simulated.
- The earlier log-line tracking is dropped.

### 7.3 The car's graphics

**(file)**
- `hmi` uses the radio's Vivante GPU libraries for the plain framebuffer (EGL and GLES 2 on `/dev/fb0`, double
  buffered).
- It also uses tslib and the radio's FreeType.
- `hmi` links its libraries lazily and does not protect its link table. A library inside `hmi` can therefore
  redirect `hmi`'s own calls to `ts_read` and `eglSwapBuffers` without touching any other program.

**(code)** `hmi`'s set-up:
- It opens framebuffer 0 at 800 × 480, creates one EGL window surface and one GLES 2 context, and makes it current
  on the render thread.
- It draws into its off-screen picture, then copies that to the window with one textured rectangle and swaps.

Drawing our button with GLES on `hmi`'s context, inside `eglSwapBuffers` and before the real swap:
- It is sound in principle. It runs on the right thread, with the right context, and after `hmi`'s last draw.
  `hmi` resets most of its state at the start of each frame. **(code)**
- We must save and restore everything we touch that `hmi` does not set again each frame:
  - the bound program;
  - **the bound vertex buffer** (`hmi` uploads its rectangles into whatever buffer is bound, so a wrong binding
    could crash it);
  - the vertex attributes we enable, and their pointers;
  - the active texture unit and its texture;
  - blending (on/off and function);
  - scissor (on/off and box);
  - viewport;
  - clear colour;
  - pixel unpack alignment (used by `hmi`'s text uploads);
  - colour mask.
- Our drawing must be quick, because `hmi` holds its graphics lock while we draw. Prepare the text off the render
  thread and upload only when it changes.
- Overlay planes:
  - **(file)** The reversing camera writes to a video output that is a second display plane. The CarPlay video goes
    through the VPU and the image unit, not through GL.
  - **(code / dmaniaa)** In those modes `hmi` switches framebuffer 0 to per-pixel alpha, so the planes blend.
  - Our pixels go only to framebuffer 0, and only while App-Connect alone is on top (never in camera or CarPlay
    mode). Draw them fully opaque anyway.
- **Risk that stays:** the car's Vivante driver behaves differently from the emulator's software stand-in, for example
  in buffer handling, error states or timing. The emulator cannot show this. The first car run must start with the
  button only and a way to switch it off (see 7.5).

### 7.4 Text

- **(file)** The radio has three fonts, used by `hmi` from `/opt/gresfiles`:
  - "VWThesis MQB Regular";
  - "VWThesis MQB Light";
  - a large Chinese font (FZHT GB18030).
- Their name tables say "Cogneus Interface Design, Christoph Luchs, all rights reserved". **They must never be copied
  into the repository or a package.**
- **(file)** FreeType is on the radio as `libfreetype.so.6`, version 2.4.8 per dmaniaa. It is already loaded in `hmi`.
  FreeType's licence is FTL or GPLv2, and we do not ship it.

Recommendation:
- Our library opens the radio's own "VWThesis MQB Regular" file at run time, with its own FreeType instance (separate
  instances are thread-safe).
- It renders phone names off the render thread, at the sizes `hmi` uses for list rows, with the same hinting. Long
  names end with "…".
- Characters the VW font lacks come from the Chinese font, as `hmi` itself does. Emoji become "?".
- Nothing font-related is shipped.

### 7.5 Loading and fail-safe spec (`…_WCPPHONES.tar`, folder `/opt/wcpui`)

Package:
- `config.txt` has every flag 0 except middleware.
- The only `[file]` entry is `opt/wcpui`. No stock scripts.
- No version mark of its own: the wireless package owns the `CUSTM_` lines, and two packages editing them would clash.

**(file)** The stock 5614 `launch.sh`:
- has Unix line endings;
- has exactly one line `./pwr_agent -o -v &`;
- starts `sysupdate` on its own line, so `sysupdate` is never affected;
- runs after `/pss1` and `/pss2` are mounted with synchronous writes.

**The `launch.sh` change.** Two lines in all, each carrying the text `/opt/wcpui/` as a tag:

1. The stock `pwr_agent` line is replaced by **one** line (shell built-ins only, nothing that can wait):
   - If all of these hold:
     - the library file exists;
     - `/pss2/wcpui/enabled` exists;
     - `/pss2/wcpui/disabled` and `/pss2/wcpui/attempt` are both absent;
     - fewer than 60 s have passed since power-on (this skips the run of `launch.sh` at shutdown);
     - writing `start` and the boot id into `/pss2/wcpui/attempt` succeeds;
   - then start `pwr_agent` exactly as stock, with `LD_PRELOAD=/opt/wcpui/libwcpui.so`.
   - Otherwise start it exactly as stock.
2. One background line is appended, like the wireless package's lines: `check.sh`, only if it exists.

What the library does:
- In every program except `/opt/hmi` it does nothing. It exports no functions, so nothing else changes.
- In `hmi` its constructor only starts one background thread. That thread:
  1. checks that `hmi` is exactly the known file:
     - the size;
     - the SHA-256 of the whole file, computed at low priority (once per boot, well under a second);
     - the exact code bytes at every place it uses;
  2. checks the "off-screen picture exists" marker;
  3. only then redirects `hmi`'s `ts_read` and `eglSwapBuffers`. It finds the real functions in their own libraries,
     not by name in `hmi`, which would loop back into the hook.

On any mismatch it does nothing and writes the reason to `/pss2/wcpui/why`.

Markers on `/pss2/wcpui/`:
- `attempt` holds a phase word and the boot's id (`/proc/sys/kernel/random/boot_id`, read with the shell built-in
  `read`), so `check.sh` can tell an earlier boot's marker from this boot's.
  - Phase `start`: written by the `launch.sh` line. The library removes it once `hmi` is healthy: hooks installed, at
    least 20 frames, at least 30 s.
  - Phase `draw`: the library writes it (from its background thread, never the render thread) before the first time
    it draws or takes a touch in a boot. It removes it after 50 frames with our drawing.
- `crashed` / `disabled`
  - A crash handler in the library (segfault, bus error, illegal instruction, abort) writes `disabled` with the
    signal number. It uses only crash-safe calls on the synchronous `/pss2`.
  - Then it lets `hmi` die as before. The next start is stock.
- Two counters, `start-fails` and `draw-fails`, kept up to date by `check.sh`:
  - `check.sh` runs in the background, does nothing at shutdown, and waits 40 s.
  - It then looks for an `attempt` whose boot id is not this boot's. That means: early ignition off, a hang, or a
    crash before the handler.
  - It adds 1 to the counter of that marker's phase and removes the `attempt`, so the next boot tries again.
  - It writes `disabled` at 3 `start` failures or 2 `draw` failures.
  - A healthy start resets only `start-fails`. Only 50 frames with our drawing reset `draw-fails`.
  - With one counter, a hang that comes only when we draw would never add up: every healthy start would reset the
    count, and the radio would freeze on every visit to App-Connect.
- What this means for the open point "ignition off soon after start":
  - it costs one stock start and one `start` count;
  - it never disables at once;
  - a real crash disables at once;
  - a hang while drawing shows as at most 2 frozen screens, each ended by a power cycle.
- Crash handler:
  - **(code)** `hmi` installs no signal handlers of its own, but a library it uses might.
  - So the handler is installed after the checks and read back now and then.

Install script:
- It replaces only the line that equals `./pwr_agent -o -v &` exactly, and only if there is exactly one such line.
- It saves `launch.sh` byte for byte as `/opt/wcpui/launch.sh.orig`.
- It writes `enabled`, and clears `disabled`, `fails` and `attempt` (reinstalling is the way to switch the feature
  back on).
- It checks the result: one line more than before, two tagged lines, and every other line unchanged. Otherwise it
  leaves `launch.sh` untouched.

Remove script (its own remover, and **the same block added to WCPREMOVE**, run before WCPREMOVE's own lines):
- It puts `./pwr_agent -o -v &` back in place of the tagged `pwr_agent` line, deletes the `check.sh` line, and
  deletes `/opt/wcpui` and `/pss2/wcpui`.
- It checks that the result has no tagged line. If the wireless package is not installed, the result must equal the
  saved stock copy byte for byte.
- The wireless scripts match `/opt/wcp/` and do not match `/opt/wcpui/`.
- Install order matters: if WCPTEST8 is installed after the phones package, its saved copy will contain the phones
  line. Restoring by tag, not by that copy, handles every order.
- The rehearsal script must try both install orders and both remove orders, as `package/rehearse.sh` does for
  WCPTEST7/8.
- Not done here (no package files were changed).

Never block:
- The hooks take no lock and wait on nothing.
- Only our own background thread talks to `wcpd`'s `ui.sock`, with short timeouts, and asks for frames (trigger 1).
- If `ui.sock` is absent, nothing is drawn.

### 7.6 Touch

**(file)** Touch device and settings:
- `hmi` reads touch through tslib from `/dev/event1`, set in `launch.sh`.
- The raw multi-touch module is followed by linear calibration from `/etc/pointercal`, so coordinates arrive in screen
  pixels (800 × 480), as seen in the emulator.

**(code)** How `hmi` reads it:
- A touch thread opens the device in **blocking** mode and reads up to 3 samples per call.
- Each sample has x, y, pressure (0 = lifted) and a contact number.
- If a read returns 0 samples, `hmi` simply reads again. So a hook that hides every sample of a read makes `hmi` wait
  for the next touch, with no busy loop.

Swallowing a touch safely:
- Decide **only on the first pressed sample of a contact**, and only when `hmi` has no contact down. If that sample is
  on our button (or anywhere while our list is open), we own the gesture.
- While we own it, hide **every** sample of every contact until all are lifted. `hmi` then sees nothing of that
  gesture, neither its press nor its release.
- Never start owning in the middle of a gesture `hmi` has seen. The proof of concept could do that when a finger slid
  onto the button; the real version must not.
- If App-Connect stops being on top while we own a gesture, keep hiding until the lift, then stop.

### 7.7 Revised estimate

The frame request now has a concrete, testable answer, and the top screen has a reliable source. Revised estimate
for option (a):

| Part | Days |
|---|---|
| Loading, markers, `check.sh`, install/remove with rehearsal (all orders) | 3–4 |
| Frame trigger + top-screen check (emulator test above, then the real code) | 1–2 |
| Drawing: GL state save/restore, button, list, FreeType text | 4–5 |
| Touch ownership | 1 |
| `ui.sock` client | 1–2 |
| Emulator tests | 2 |
| Fixes after the first car run | 2–5 |

Total: **about 2½–3½ weeks**.
- The lower end assumes trigger 1 works on the first try.
- The main unknown is still the car's GPU driver.

## 8. Step 1: the redraw test (14 Dec 2026, native emulator)

Short answer: **trigger 1 works.** Our own thread can make `hmi` put out exactly one frame within about 20–80 ms,
only while App-Connect is drawn, and `hmi`'s layer list tells reliably when App-Connect alone is on top. Trigger 2
was not needed and not run. Nothing here ran on the car.

How it was tested:
- Test library: `test/full-emulator/phones-poc/wcpui_redraw_test.c`, layer `apply.sh redraw --native`. The numbers
  valid only for the 5614 `hmi` are in the gitignored `build/re/phones/redraw_test.h`; the build stops without it.
- It checks the `hmi` file size and 13 code words before reading anything, draws the PoC's button and list boxes
  only while the layer rule of §7.2 holds, and passes every touch on to `hmi`.
- Two boots, one lost. In the first, the library used a C function the radio's old C library does not have. The
  loader ended `hmi` at the first call of that function, about 2 s after `hmi` started ("symbol lookup error",
  no signal): black screen. **Lessons for step 2:**
  - check every function the library imports against the radio's own libraries at build time, and fail the build
    on any that is missing;
  - this kind of death sends no signal, so the crash handler of §7.5 would not write `disabled`. Only the
    left-over `attempt` marker catches it.
- Screens and logs: `build/phones-research/step1/` (gitignored).

Results, in the order of §7.1:

| # | Check | Result |
|---|---|---|
| 1 | Read-only counters and layer list | **PASS, with one gap:** frames and the layer list were counted and logged; the render-step runs were not counted (only its flags were sampled). App-Connect idle: 0 frames in 5 s (twice, before and after the soak). FM and media idle: 0 frames. The list showed App-Connect on layer 1 with the radio or media screen still under it on layer 0. `hmi`'s off-screen picture exists. Its graphics lock is the nesting kind |
| 2 | Negative control (same alpha again, under the lock) | **PASS.** 2 of 2: `hmi`'s setter was called with the value already set, and no frame came in the next second |
| 3 | Trigger 1 on App-Connect | **PASS.** 9 of 9 single shots: exactly 1 frame in the next second, 22–49 ms after the trigger. The pop-up was on that frame (`s1-04-t1-popup.png`); before the trigger the flag alone showed nothing (`s1-03`, identical to the plain screen); with the flag off, one more trigger removed it (`s1-05`, identical again). The alpha read old−1 inside the lock and the old value afterwards, every time |
| 4 | Trigger 1 on the radio screen (and media) | **PASS.** 3 of 3: no frame, nothing drawn (`s1-15`, `s1-16`) |
| 5 | Soak: 300 triggers, one every 200 ms, during taps, Info/back, RADIO, MEDIA, APP, MUTE, volume | **PASS.** App-Connect was on top at 198 triggers and a frame followed all 198 (first frame 21–82 ms, average 37 ms). Alpha restored 300 of 300. `hmi` kept running; afterwards idle was 0 frames again, a single trigger gave 1 frame, and Info opened and closed normally. 11 screenshots during the soak and 2 after: button and list only when App-Connect alone was on top |
| 6 | Trigger 2 | not needed |

What the layer list showed (all as the rule expects):
- Info puts its screen on the layer above App-Connect; App-Connect stays in the list beneath it. Rule false.
- The MUTE key in the emulator shows a banner on the pop-up layer ("Voice operation not supported.",
  `k4-mute.png`), the same screen the earlier notes called the mute sign. A volume step shows the "Audio" volume
  bar at the top (`k5-vol.png`). Each appears on a high layer and leaves it again by itself after about 2 s, each
  time with a frame of `hmi`'s own. Rule false while they show, true again on the closing frame. So the button
  comes back without any trigger from us.
- The screenshots `s1-09` to `s1-11` (named mute/unmute) were taken after the banner had closed, so they correctly
  show the button and list. `k4-mute.png` is the one taken while the banner showed: no button.
- The volume bar used a different screen and layer than the table in §7.2 names for "volume". It does not matter
  for the rule (any layer above App-Connect hides the button), but the table is not a complete list of pop-ups.
- RADIO and MEDIA empty layer 1. Rule false.

New facts for step 2:
- **Trigger 1 also gives a frame while Info or the volume bar covers App-Connect** (seen for both; the App-Connect
  screen is still drawn beneath them; not tried under the banner). The frame is harmless and carries nothing of ours, because the swap hook
  applies the layer rule. Step 2 should still only fire the trigger when the last frame had the button on it, or
  when the list changes, to avoid useless frames.
- `hmi`'s "something changed" flag is set again and again by `hmi` itself while idle, without frames. It is no
  sign of a frame.
- A screenshot taken while the pop-up flag was set but before any trigger never showed the pop-up. So nothing of
  ours reaches the screen between `hmi` frames.

Not covered:
- **Reverse gear.** The emulator's reverse-gear command was accepted, but `hmi` did not act on it: no log line,
  no frame, no change in the layer list (`s1-13-reverse.png` still shows our boxes on App-Connect). The radio is
  coded for a camera, and `hmi` stops its camera program at start in the emulator. So the camera case is
  **untested**, not passed. It stays an open item: hide the button if the camera state is unknown.
- The CarPlay page (needs the phase-3 layer; planned for the step-2 tests).
- Touch ownership (§7.6): this test passed every touch on.
- The car's GPU driver, as before.

## 9. Step 2, checkpoint A: the add-on's skeleton with the safety features (14 Dec 2026, native emulator)

Status: built and tested in the emulator only. It draws the step-1 boxes, not the real button yet (checkpoint B).
Nothing is packaged and `launch.sh` handling is not written (step 3).

What exists (`wcpui/`, built by `wcpui/build.sh` in the build container into `build/wcpui/`):

| File | What it is |
|---|---|
| `stub.c` → `libwcpui.so` | The only file `LD_PRELOAD` will name. Needs only the C library and libdl, exports nothing. In any program but `/opt/hmi` it returns at once. In `hmi` it loads the add-on with every function resolved at once; if that fails, `hmi` runs stock and the reason goes to `/pss2/wcpui/why` |
| `wcpui.c` → `libwcpui-hmi.so` | The add-on: checks, hooks, layer rule, frame request, touch rule, markers, crash handler |
| `touch.h`, `sha256.h` | The touch rule and the hash, free of anything radio-specific; `test/host_test.c` tests them at every build |
| `derive.py` | Writes the gitignored `build/wcpui/hmi_gen.h` from the owner's own update file plus a small gitignored hand file |
| `check.sh` | The counter script of §7.5 |
| `test/uisock_standin.c` | Emulator stand-in for `wcpd`'s `ui.sock` |

Changes to the §7.5 spec, each for a reason found while building:
- **Two files instead of one.** A function missing on the radio would otherwise end `hmi` with no signal (step 1).
  Now it only makes the load fail. Seen in the emulator by accident: the emulator's GL stand-in lacks two
  functions, the add-on did not load, `hmi` ran stock.
- **The add-on wants this boot's own start marker.** Without `attempt` = `start <this boot's id>` it does nothing.
  So a preload without the `launch.sh` line's checks stays inert.
- **"Healthy start" is 30 s with the hooks in place, without the 20-frame condition.** `hmi` draws no frames
  while a screen is idle, so a radio left on FM would never reach 20 frames and would count false failures.
- **The 50 draw frames are produced on purpose.** After the draw marker is written, the add-on asks for a frame
  about every 60 ms while the button shows, so the marker is gone after about 5 s on App-Connect instead of
  staying for many visits. Ignition off inside those 5 s costs one draw count.
- **The button is not drawn in the first 30 s after `hmi` starts** (the draw marker comes only after the start
  marker is cleared).
- **A clean refusal removes the start marker.** If the add-on decides to do nothing (wrong `hmi`, link table not
  as expected…), that is not a failed start: it writes `why`, removes its marker, and tries again next boot.
- **Frame request rule:** only when App-Connect alone was on top in the last frame. It is repeated (up to 6
  times) if no frame follows within 150 ms. No repeat was ever needed in the tests.
- **Touch, one more rule:** `hmi`'s touch thread is already waiting inside the real read when the hooks go in, so
  the first touch after start reaches `hmi` unseen. The add-on takes no touch until it has seen a lift with
  nothing left down. Effect: the very first tap after power-on always goes to `hmi`, even on our button.
- The crash handler writes `disabled` for any crash of `hmi`, ours or not, with the signal number and the
  program counter.

The exact-`hmi` check, in order: file size, SHA-256 of the whole file (low priority), 69 code and table words in
memory, the graphics lock's kind, the real `ts_read` / `eglSwapBuffers` found in their own libraries, and `hmi`'s
two link-table slots found at run time, equal to the build-time positions and still unused or pointing at the real
function. The off-screen-picture marker is checked on every frame.

Where the 5614 numbers live:
- **Hand file, gitignored** (`build/re/phones/wcpui-hmi-5614.txt`): the SHA-256, 6 code positions, the display
  table position, the Info element's tag, the two off-screen-picture markers and the two screen numbers.
- **Derived at build time by `derive.py`** from the owner's `hmi`: the file size, every guard word, the graphics
  lock, the "something changed" byte, the Info bar's alpha byte, the layer list and its length, the segment
  limits and the two link-table slots. Each step is cross-checked (the calls must lead where expected), and the
  build stops on any mismatch or if the hand file is missing.
- **Found at run time:** the link-table slots again, from `hmi`'s own tables.
- Since checkpoint B the tracked script (`wcpui/derive.py`) holds only the general method (read the file, follow
  a call, read a constant, find a table record). The positions and the recipe that uses them (which instruction
  shape is expected where) are in the gitignored hand file. The generated header was the same before and after
  the move (same 21 values, 69 guard words).

Build-time checks: every imported function of every built file must exist, with its version, in the radio
library it names (from the owner's update, including the radio's real GLES library); the link itself fails on an
undefined function; the stub may need only the C library and libdl; nothing is exported.

Emulator tests (7 boots; layer `apply.sh wcpui --native`, which stands in for step 3's `launch.sh` line; screens
and a log in `build/phones-research/step2a/`):

| Test | Result |
|---|---|
| Normal start | PASS. Marker written 4–5 s after power-on; checks passed; hooks in through the link table; start marker removed after 30 s |
| Button on App-Connect | PASS. Shown about 100 ms after the App key, by a frame we asked for; draw marker written first, removed after 50 frames; `/pss2/wcpui` then holds only `enabled` |
| Tap on the box | PASS. Owned whole (2 samples hidden): the list opens, Info does not |
| Tap on Info's place while the list is open | PASS. Owned: the list closes, Info does not open |
| Taps elsewhere (Info, far right of the bar, back) | PASS. Passed on whole; Info opens and closes as stock |
| First tap after power-on, on the box | PASS (by the new rule): goes to `hmi` whole, Info opens |
| List open, then RADIO, then APP | PASS. Nothing of ours on the radio screen; App-Connect comes back with the button and the list closed |
| `ui.sock` gone | PASS. Button hidden within about 1 s; a tap on its place goes to `hmi` |
| Wrong `hmi` hash (test build) | PASS. Does nothing, `why` says so, marker removed, screen and touches stock |
| Forced crash in the draw path (test build) | PASS. `disabled` holds "signal 11 pc …"; `hmi` gone, screen frozen as §3 says |
| Next boot with `disabled` | PASS. No marker written, add-on not loaded, App-Connect stock |
| Left-over `attempt` from another boot, counter at 2 | PASS. This boot stock; after 40 s `check.sh` removed the marker and wrote `disabled` ("start failed 3 times") |

Bugs the tests found and fixed: the render hook woke our thread before it had published the frame's state (the
first frame request was skipped); the first-touch case above.

Not tested: the `draw` counter path of `check.sh` (same code as `start`, limit 2); `launch.sh` running again at
shutdown; the real `launch.sh` line (step 3); `LD_PRELOAD` instead of the emulator's `/etc/ld.so.preload`; the
crash handler against a crash on another thread's alternate stack or a stack overflow; anything on the car.

`wcpd` and `ui.sock`: `run.sh` starts `wcpd` with the settings file (`WCP_TRANSLATE=1`), and that mode serves
`ui.sock` and writes `ui-state`. Only the stand-alone test mode `wcpd --translate` (used by the emulator end-to-end
tests) does not. So no `wcpd` change is needed for the car; none was made.

## 10. Step 2, checkpoint B: the look (14 Dec 2026, native emulator)

Two boots (one normal, one with a test build that pretends the font and the list picture are missing).
Screenshots: `build/phones-research/step2b/`. Nothing here has run on the car.

**What is drawn**

- **Button**, in the bar's second slot, right of Info: a 1 px grey separator on each side like the bar's own
  (x = 131 and 252, y = 407..472, grey 132), the label "Phones" where Info has its label (one slot to the right,
  same base line), and below it a white list icon where Info has its icon.
- **Label font:** the radio's own VWThesis file, opened at run time with the radio's own FreeType (found already
  loaded in `hmi`; our own FreeType instance, nothing shared with `hmi`'s text code). The radio reports
  FreeType 2.4.8. The size is chosen so a capital I is 15 px tall like on the stock Info label: 21 px; "Info" at
  that size is 34 px wide, the stock label measures 35. List text is 23 px. What VWThesis lacks comes from the
  radio's Chinese font; what neither has is shown as "?". Neither font nor FreeType is copied or shipped; the
  build uses only the headers of upstream FreeType 2.4.8 (tarball pinned by SHA-256, same file from two mirrors).
- **Icon:** the radio has a fitting picture, the tuner bar's station-list icon (58 x 39, white, same size as the
  Info icon). It is read from `/opt/gresfiles` at run time and unpacked by our own code (the radio's pictures are
  bare run-length-packed RGBA; size and packing are taken from `hmi`'s picture table at build time). If the file
  is not exactly as expected the same sign is drawn by our code (four lines with dots, like the radio's icon). The picture is never copied or shipped.
- **List:** black box with a thin light-grey border, 400 px wide at x = 20, bottom edge at y = 384 (just above
  the bar's red line), a small pointer down to the button, the rest of the screen dimmed (45 % black). Rows are
  **57 px** high (not 61: that way five phones fit under the status line), parted by thin grey lines. A phone
  row: the name in white, "• " in front of the phone in use, a cross at the right end; long names end in "…".
  Last row "+ Add phone". **Phones that do not fit: the first five (most recent) are shown, no scrolling;**
  `wcpd` keeps up to eight.
- **Texts** ("Phones", "+ Add phone", "Forget this phone?") are in one place, the top of `wcpui/ui.h`.

**How it behaves** (`wcpui/ui.h`, covered by the host test)

- Tap on the button: the list opens. Tap outside the box: it closes.
- Tap on a phone row: the list closes, then `select <addr>` is sent.
- Tap on a cross: that row turns dark red and reads "Forget this phone?" for 5 s. A second tap on that row sends
  `forget <addr>`. A tap anywhere else, or 5 s, drops the question (the list stays open). If the phone list
  changes while the question is up, it is dropped (never the wrong phone).
- Tap on "+ Add phone": the list closes, `pair` is sent.
- Every tap while the list is open is ours; `hmi` sees none of them.
- The phones come from `/tmp/run/wcp/ui-state`, read every 500 ms. The socket carries only the three actions,
  each on its own short thread with a 3 s limit, plus a once-a-second connect-and-close to see that `wcpd` is
  alive (nothing is sent; by its source `wcpd` ends such a connection without a log line, and it writes
  `ui-state` by rename, so a half-written list is never read. No real `wcpd` has met the add-on yet: C). No `ui.sock` or no `ui-state`:
  button hidden.

**How it is drawn**

- The worker paints plain memory pictures (button; list) and hands them over under `hmi`'s graphics lock. The
  render thread only uploads a changed picture as a texture and draws: one textured rectangle for the button;
  for the list a dimming rectangle and one textured rectangle. No text or file work on the render thread.
- State read first and put back after: frame buffer binding, viewport, program, array buffer, vertex arrays 0
  and 1 in full and the on/off state of the others, active texture unit and its texture, blend on/off and blend
  functions, scissor, depth, cull and stencil tests, colour mask. The blend keeps the frame buffer's own alpha
  as `hmi` left it.
- **Missing parts never crash:** no icon file → drawn sign; no font → (checkpoint B: icon-only button; since C:
  nothing at all, §11); shaders or textures refused → nothing drawn, no touches taken.
- Emulator only: the GL stand-in knows no shader language and goes by variable names, so the shaders use the
  names `hmi`'s own shaders use; and `test/full-emulator/phones-poc/gl_extras.c` supplies the state queries the
  stand-in lacks. So the real GPU has not compiled these shaders yet; they are plain GLSL ES 1.0.

**Results** (PASS unless said)

| Check | Result |
|---|---|
| Button on App-Connect | label and icon line up with Info (`b1-appconnect.png`) |
| List with 3 phones, long name cut with "…", "•" on the phone in use | `b2-list.png` |
| Cross → "Forget this phone?" | `b3-armed.png` |
| Question gone after 5 s; gone after a tap on another row (list stays, nothing sent) | `b4-timeout.png`, `b5-cancelled.png` |
| Second tap → stand-in got `forget <addr>`, row gone within 0.5 s | `b6-forgot.png` |
| Phone row → list closed, stand-in got `select <addr>`; the "•" moved | `b8-after-select.png` |
| "+ Add phone" → list closed, stand-in got `pair` | log |
| Tap outside → closed | pixel check |
| List open → RADIO: radio page identical, pixel for pixel, to checkpoint A's; back on App-Connect the list is closed and the page identical to the first shot | `b11-radio-after-list.png` |
| No phones → only "+ Add phone" | `b13-empty.png` |
| Tap on Info → Info page opens as before | pixel check |
| Back end gone → button hidden within about 1 s; page identical to the stock one. Button shot versus this one: 872 pixels differ, all inside x 131..252, y 407..472 | `b15-no-backend.png` |
| 8 phones → first 5 + "Add phone" | `b17-eight.png` |
| Chinese name, names with ü Š č ć ž, an emoji (shown as "?") | `b18-names.png` |
| Test build: font file missing at run time, picture compiled out → icon-only button with the drawn sign; a tap opens nothing and does not reach Info | `b19-noassets.png` |

**Found on the way**

- With no Phones button, a tap in the second slot opens **Info**: the stock Info touch area reaches that far.
- So the known gap from checkpoint A matters more: the **very first touch after power-on** always goes to `hmi`
  (its touch thread is already waiting inside the real read when our hook goes in). If that first touch is on
  the Phones button, Info opens instead. From the second touch on it is right. **Solved in C, §11.**
- Not tested: list open time on tap (C); shader refusal; the real GPU; the picture reader's own refusals (file
  missing, wrong size, bad packing: the test build compiled the picture out instead); the crash, wrong-`hmi` and
  leftover-marker cases of §9 were **not run again** on this code although the start order and the drawing changed
  (C); anything on the car. The first boot's console log was not kept (the second boot overwrote it); the second
  is `boot2-noassets-wcpui.log`.
- For C: the draw marker's 50 frames cover only the button; the list's first drawing happens when the user first
  opens it. A refused shader shows only as "no button" (reason on the console, not in `/pss2/wcpui/why`).
- Without the font the button is drawn but does nothing; hiding it instead is a one-line choice.
- Showing the connected phone's name on App-Connect would be cheap (the name is already in `ui-state` and the
  text and picture path exist: roughly one more small picture). Not built.

## 11. Step 2, checkpoint C: first touch, phone name, full tests (14 Dec 2026, native emulator)

Nine boots: three with the phase-3 CarPlay kit under the add-on (`WCPUI_P3=1`), six short ones for the failure
cases. Shots and logs: `build/phones-research/step2c/`. Nothing here has run on the car.

**Changes since B**

- **First touch.** The touch entry of `hmi`'s link table is now changed when the add-on is loaded, before `hmi`'s
  own code runs, after the quick checks only (enabled, not disabled, this boot's start marker, the entry is where
  the build expects it and points into `hmi` or at the real function). Until the worker has finished every check
  (about 10 s after start) the hook hands each read straight through and does not look at the samples. If a check
  fails, the entry is pointed at the real function again. If no touch arrived before the checks ended, nothing can
  be down, so the first touch can already be ours; if one did arrive, the old rule applies (wait for a moment with
  nothing down). It costs the stock radio nothing: the hook adds one call and returns what the real function
  returned. The quick checks read three small files while `hmi` starts (not measured; a few milliseconds).
- **Phone name.** In the bar right of the Phones button (x = 272, base line y = 448), VWThesis 23 px, white like
  the bar's labels: the phone connecting or connected (`name=`), else the last used (`last=`); nothing if neither
  is there. Why there: the bar is empty right of the second slot on this screen (checked on the stock page), so no
  stock content is covered, the welcome text above changes length with the language, and the name sits beside the
  button it belongs to. It is part of the same drawing, so the same layer rule holds; the dimming covers it while
  the list is open. Long names end in "…" (508 px wide at most). A tap on the name is not ours: it goes to `hmi`,
  which opens Info (its stock touch area reaches that far).
- **Draw marker covers the list.** During the 50 frames after the draw marker the list's whole path (second
  program, dimming rectangle, list texture) is drawn too, fully transparent. A frame taken in that phase was
  identical to the later one.
- **GPU refusal:** the stage and the driver's message (if it gives one; the test build and the emulator give none) go to `/pss2/wcpui/why` ("nothing drawn: GPU: …"); the draw
  marker is removed (a refusal in good order is not a failed draw); nothing is drawn and no touch is taken.
- **No font → no button** (stay stock, reason in `why`, start marker removed, crash handler taken out again).
- The log line on every change now names the screens on layer 0, layer 1 and the first layer in use above them.

**Results** (PASS unless said)

| Check | Result |
|---|---|
| First touch after power-on on Phones | the list opens; `hmi` got no sample ("passed 0"); `c3-first-touch.png` (checked on one boot; the log line "touch hook in since the start and no touch yet" came on every boot without early touches) |
| First touch after power-on on Info (stock) | Info opens |
| Touches while the checks still run | log then says "the first touch goes to hmi" (old rule). That they reach `hmi` untouched is by the code (the hook returns the real function's result unread); it was not measured, and that boot drew nothing |
| Name in the bar: in use, last used, changing every second, none | `c2-appconnect.png`; soak below |
| List opens after a tap | 61 openings: 31 to 147 ms after the finger lifts, median 50 ms |
| Radio page, media page, Info page | nothing of ours; radio page pixel-identical to checkpoint A's; `c7-fm.png`, `c8-media.png`, `c10-info.png` |
| Volume bar (screen 222, layer 24) and the MUTE key's banner (199, layer 18) over the open list | list closed, button gone while they show, back by itself after; `s1-volume-over-list.png`, `s1-mute-over-list.png` |
| "New device" pop-up 115, "Connecting" 113 | nothing of ours, taps reach `hmi`; `c20-115.png`, `c21-113.png` |
| CarPlay page (layer 0 = 29, layer 1 empty) | nothing of ours, taps reach `hmi`; `c22-29.png` |
| App key during a session | `hmi` shows another App-Connect screen (2) with its own **Disconnect** button in the second slot; nothing of ours; `c24-app-during-session.png` |
| Back end stayed "found" through all of the above | yes, no back-end line in between |
| Soak: 60 open/close rounds in 101 s with 6 page changes and 8 "+ Add phone" taps (each sent `pair`; no cross or forget in the soak), while the phone list and the name changed every second (written in place, not by rename) | 0 frame requests lost, never stopped; `hmi` before/after: memory 26492/26596 kB, 18/18 threads, 54/54 open files |
| **Real `wcpd`** (main mode, test transport in place of Bluetooth, 3 phones in its store) | its `ui-state` is read; `select`, `forget`, `pair` answered "ok" at once; the row left the list; the once-a-second probe left no line in its log; `c31-real-wcpd-list.png`. No Bluetooth or hostapd behind it, so this shows the file format, the replies and the probe, not a real switch |
| Wrong `hmi` (test build) | does nothing, `why` says so, marker removed, touch entry put back (a tap in slot 2 opens Info) |
| Forced crash while drawing | `disabled` = "signal 11 pc …"; next boot with `disabled`: stock, no hook |
| Leftover start marker + 2 failures | stock boot; `check.sh` wrote `disabled` "start failed 3 times" |
| Font missing (test build) | no button, `why` says so, marker removed; `s4-nofont.png` |
| GPU refusal (test build) | no button, `why` = "nothing drawn: GPU: picture shader refused: …", draw marker removed, taps reach `hmi` |
| List picture missing (test build) | drawn sign instead (`s1-button-drawn-sign.png`) |
| List picture replaced by zero bytes of the right size | log line says the drawn sign was chosen (that boot drew nothing); a wrong-size file was not run; the unpacker's refusals are in the host test |

**No button after a CarPlay session until another page was shown (decided: §12, the layer-0 part of the rule is gone)**

- After a session ends, `hmi` shows the App-Connect page again (layer 1 = 4) but leaves the CarPlay screen on
  layer 0 until the radio or media page replaces it. The rule "layer 0 is not CarPlay" then keeps the button and
  the name away (`c25-after-session-no-button.png`). RADIO then APP brings them back.
- That is the moment the owner would want the list (switch to another phone).
- Seen in the emulator, three sessions: while CarPlay shows, layer 1 is empty; with the App key during a session it
  holds screen 2; it holds screen 4 only before and after. So "layer 1 = 4 and nothing above" alone looks enough.
- A trial build without the layer-0 line (`-DWCPUI_AFTER_CARPLAY`, test variant `aftercp`) was run through two
  sessions: button back as soon as the session ended, gone at 115/113 and during CarPlay; our own-frame counter rose by
  exactly one from the second session's start to its end (the frame that brought the button back) (`c40-after-session-button.png`, `boot-aftercp-trial.log`). **The default build keeps the
  rule as given;** switching is one build flag and the owner's decision. Not seen: a cable session.

**Other things to know**

- While the volume bar or mute sign shows over App-Connect, a tap where Phones was goes to `hmi` and opens Info
  (stock touch area). Same for a tap on the name.
- Which build ran what: first touch, CarPlay pages, soak and real `wcpd` ran on builds from before the layer read-out
  in the log and the trial flag were added (no change to the default behaviour); the six short boots ran the final file.
- The touch entry is now changed **before** the exact-`hmi` (SHA-256) and memory checks, unlike checkpoint A's order.
  What guards it: the entry is found by name in `hmi`'s own tables, must sit at the address the build expects and hold
  a plausible value, and is restored on any refusal. The wrong-`hmi` test build shows the restore, not a truly
  different `hmi`.
- In the phase-3 boots the MUTE key and the volume knob did nothing (that kit changes the audio side); those two
  checks were made on a boot without it.
- Not tested: reversing camera (the emulator's gear command has no effect), a cable session, the real GPU (shaders
  never compiled by a real driver), real `LD_PRELOAD` from `launch.sh` (step 3), `check.sh`'s draw counter, a real
  phone switch, anything on the car.

## 12. Step 3: the packages (14 Dec 2026; rehearsal and native emulator, nothing on the radio)

**Owner's decisions after checkpoint C**

- The button comes back right after a CarPlay session: the rule is now **layer 1 holds screen 4 and every layer
  above it is empty**; layer 0 is no longer asked. The build flag and the `aftercp` test variant are gone.
- The phone name stays where it is.

Re-check on the final build (the same `libwcpui-hmi.so` as in the package, md5 compared in the guest), one
session with the fake iPhone: button showing → 115: off, a tap on its spot and the Connect tap both reach
`hmi` → between 115 and 113 App-Connect shows for a quarter second, button on → 113: off → CarPlay page: off →
APP key (screen 2, stock Disconnect): off → session ends: button back in the same frame, list opens
(`build/phones-research/step3/t1…t8`, `s-boot2-session.log`). In an earlier boot a tap on the stock Disconnect
button during the session ended the session, as stock.

**The packages**

| Package | `config.txt` item | What its script does |
|---|---|---|
| WCPPHONES | `opt/wcpui` | `package/phones_install.sh` |
| WCPPHONESREMOVE | `opt/wcpui` | `package/phones_remove.sh` |
| WCPREMOVE (new) | `opt/wcp` | `phones_remove.sh`, then the unchanged `after_remove.sh` |

All flags 0 except `middleware_update:1`; `opt/stdplus.ini` as in WCPTEST8 (only `AP_VER`); the before-script
does nothing; no stock script. WCPTEST8 is byte-identical to before (`package/build.py` was only extended).

**The `launch.sh` change**

- The one line `./pwr_agent -o -v &` (it must be there exactly once, in a file that starts with `#!/bin/sh`
  and ends with a line end) becomes one `if …; then LD_PRELOAD="/opt/wcpui/libwcpui.so $LD_PRELOAD" ./pwr_agent
  -o -v & else ./pwr_agent -o -v & fi` line. Conditions: both libraries there, `enabled` there, no `disabled`,
  no `attempt`, less than 30 s since power-on, boot id readable, `/pss2/wcp/bind-next-boot` not holding this boot's id, `start <boot id>` written to `attempt`.
  `pwr_agent` is started in the background on both branches. Only `[ ]`, `read`, `echo`, `${x%%.*}`: forms the
  wireless package's scripts use too.
- 30 s, not the 60 s planned in §7.5: the add-on removes the start marker about 40 s after power-on, and
  `launch.sh` runs again at shutdown; with 60 s a shutdown in between would have written a fresh marker.
- One background line at the end runs `check.sh`. Both lines carry the tag `/opt/wcpui/`.
- The installer builds the new file beside the old one and replaces it only if: undoing the change gives the
  old file back (line count, text, line end), the radio's own `/bin/sh -n` accepts both files, and a byte-exact
  copy of the old file is in `/opt/wcpui/launch.sh.before`. Only then it creates `/pss2/wcpui/enabled` and clears
  an old `disabled` note and counters (so installing again switches the add-on back on). On any failure
  `launch.sh` stays as it was and the add-on stays off.
- The removers put the stock line back, drop the check line, and delete `/opt/wcpui` and `/pss2/wcpui` only
  once `launch.sh` no longer names them. They also clean the wireless package's saved copy if it was taken while
  our lines were in.
- **Version mark: left alone.** The wireless package owns `CUSTM_PQ`/`CUSTM_MQB`; this package never touches
  `/pss1/stdplus.ini`. System information keeps showing `5614-WCP8` (or `5614`).
- Update mode never runs `launch.sh` (`rcS` starts only the updater there), so the add-on is not loaded while a
  package installs or removes it.

**Rehearsal (`package/rehearse.sh`, busybox sh in the build container): 191 checks, all pass**
(`build/phones-research/step3/rehearse.log`)

- 8 then PHONES; PHONES again; 8 again over both; PHONES alone; PHONES then 8; each followed by WCPPHONESREMOVE
  and/or WCPREMOVE; WCPTEST7 first in three orders; the old WCPREMOVE with both installed, then WCPPHONESREMOVE.
  After every removal path `launch.sh` and `/pss1/stdplus.ini` are byte-identical to the radio's.
- Failures leave `launch.sh` untouched and the add-on off: `mv` fails, no `#!/bin/sh`, two `pwr_agent` lines, a
  changed `pwr_agent` line, no final line end, a missing library, no `launch.sh`, a `launch.sh` the shell refuses (`sh -n`).
- The line itself, run with a stand-in `pwr_agent`: started with the library in front when all checks hold;
  started as stock (and still in the background) with `disabled`, without `enabled`, with a leftover marker, at
  30 s and 300 s, without a library, without `/proc/uptime` or the boot id, when the marker cannot be written.

**The radio's own updater, native emulator** (`test/full-emulator/update-test/`, logs `u1…u3`)

| Run | Result |
|---|---|
| WCPPHONES on top of WCPTEST8 | accepted; item `opt/wcpui`; before → backup → `tar … opt/wcpui` → after-script. `launch.sh`: the `pwr_agent` line replaced, one line added, the two wireless lines untouched; saved copy = `launch.sh` of before; `/pss1/stdplus.ini` unchanged; `enabled` written |
| A file left in `/opt/wcpui` before the install | still there after: the updater extracts over the folder, it does not clear it |
| Normal boot of that state | add-on loaded by the real line: `LD_PRELOAD=/opt/wcpui/libwcpui.so …` in the environment of `pwr_agent` and `hmi`, stub mapped in `pwr_agent`, `hmi`, `media`, add-on only in `hmi`; `/etc/ld.so.preload` held only the emulator's GL extras. Log: "touch hook in since the start and no touch yet: the first touch can be ours"; the first touch after power-on, on Phones, opened the list and `hmi` got none of it (`n2-first-touch-list.png`) |
| Same boot: Setup held 6 s → Service mode → Software update → Update software → release → Continue → Next | all pages came up with the add-on live; "Software: 5614-WCP8"; the updater wrote `flag.ini` = `FLAG_UPDATE_HOST` (so a remover can be started) |
| New WCPREMOVE with both installed | `launch.sh` and `/pss1/stdplus.ini` byte-identical to the stock firmware's; `/opt/wcp`, `/opt/wcpui`, `/pss2/wcp`, `/pss2/wcpui` gone |

Emulator-only helpers in that normal boot, outside the package's folders: the GL stand-in's extras through
`/etc/ld.so.preload`, and the stand-in back end started from `rcS` (`UT_WCPUI=1 emu.sh layer installed --native`).
The WCPTEST8 state was the one saved on 14 Dec with `wcpd` swapped for the current package's.

**The wireless package's own restart against the start marker (fixed, owner's OK, 14 Dec 2026)**

- A WCPTEST8 card test restarts the radio by itself about 2 s after it finds the card (`run.sh` looks every
  5 s). The add-on clears its start marker only after 30 s of good running, about 40 s after power-on. Without a
  fix the marker was left over, and the next boot, the test drive and the only one where `wcpd` runs, started
  stock with one failed start counted.
- Fix, in `check.sh` only: while this boot's own `start` marker is there (at most 2 minutes) it looks once a
  second. When `/pss2/wcp/bind-next-boot` holds this boot's id (what `run.sh` writes just before its restart),
  `hmi` is running (`/proc/<pid>/comm`) and nothing is disabled, it removes the marker. Shell built-ins plus
  `sleep`, as before. The `launch.sh` line and the installer did not change.
- The restart itself runs `launch.sh` once more (`inittab`: shutdown = `rcS stop`, and `rcS` has no stop
  case), a few seconds after power-on, with no marker left. **Firmer fix (owner's OK, in the line itself):** after
  reading the boot id the line also reads `/pss2/wcp/bind-next-boot` (if it is a file) and stands down when it
  holds this boot's id: plain `./pwr_agent -o -v &`, no library, no marker. Built-ins only (`[ ]`, `read`, `{ }`).
  `pwr_agent` is still started exactly once, in the background, on both branches; the removers restore the stock
  line as before (they match the line by its tag).
- `check.sh` keeps its part as a second layer: it clears this boot's marker in boot 1, and the copy started by
  the shutdown run looks at once and would clear a marker that appeared all the same.
- Unchanged: a marker left by an earlier boot is counted (3 starts or 2 drawings → disabled); `hmi` gone when the
  wireless marker appears → marker kept and counted next boot; a `draw` marker is never cleared this way.
- Known cost: if `hmi` was frozen by the add-on but still running in that boot, the test boot loads the add-on
  once more; its marker is then left by a restart nobody planned and is counted.
- `/pss2` and `/proc` are mounted by `rcS` before `launch.sh` runs (read from the update file's `rcS`).
- Rehearsal: the whole sequence (line, `check.sh`, shutdown run of the line, second `check.sh`, next boot's line), 9 cases of the line against the wireless marker (this boot's id with and without line end → stock; another id, empty, a folder, a dangling link, absent → loads; boot id unreadable or empty → stock) and 14 `check.sh` cases (planned restart at once and a few seconds in; no `hmi`; disabled; marker of
  another boot; no wireless marker; draw phase; leftover start ×3 → disabled, also with a wireless marker there;
  leftover draw ×2; shutdown run; no marker).
- Native emulator, state = WCPTEST8 + the rebuilt WCPPHONES (made with the packages' own install scripts under
  busybox, not flashed again), logs `build/phones-research/step3/r1…r3`:

| Boot | Result |
|---|---|
| Card test, boot 1 (final package b84fe32b…): the real `run.sh`, a stand-in card (FAT image on a RAM disk named `/dev/mmcblk0p1`, holding `wcp-test`); `reboot` replaced by a reporter that also runs `launch.sh` again as shutdown does | add-on active at 9.8 s; `run.sh` armed the card and asked for the restart at 11.3 s; start marker already gone then (`check.sh`); after the shutdown run of `launch.sh`: **no marker written**, the second `hmi` it started has no add-on; no `start-fails`; `bind-next-boot` = this boot's id |
| Boot 2 (final package), started from what boot 1 left (`bind-next-boot` with boot 1's id, no start marker) | add-on loaded by the `launch.sh` line, "start is good" at 40 s, **button on App-Connect** (`r2-boot2-button.png`), no `start-fails`; the wireless `boot.sh` consumed its marker |
| Earlier build (d89d6eee…; same counting code): a start marker left by an earlier boot (as after a frozen `hmi` and a power cycle), no wireless marker | started stock (no add-on in `hmi`), `start-fails` = 1 after 40 s, marker removed |

  The emulator cannot carry files over a restart, so boot 2's starting files were put in by hand from boot 1's report.

**Not covered**

- The radio's real shell reading the new line (the emulator's `/bin/sh` is the emulator's own busybox; the
  update file carries no `/bin`). The installer's `sh -n` check runs on the radio itself at install time.
- The reboot at the end of an update (the emulated VIP never answers), WCPPHONESREMOVE through the updater
  (rehearsal only), a reinstall through the updater (rehearsal only).
- Everything of checkpoint C's list: real GPU, cable session, camera, the car.
- On the "Select release" page all our package names are cut off after "WCP": one package per stick.
