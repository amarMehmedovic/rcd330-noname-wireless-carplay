# Security

## What runs on the radio, and when

- Nothing from this project runs unless a test package is installed **and** an SD card holding `wcp-test` is in
  the radio. Without the card, the radio behaves as stock.
- During a card test the radio runs a Wi-Fi access point with a **random password** (generated per test, or taken
  from the card) and Bluetooth pairing for iPhones.
- **SSH is for test rounds only.** Dropbear starts only during a card test, only after the access point is up,
  listens only on the access point's own address (not on the car's other interfaces or `127.0.0.1`), and accepts
  only **public keys** that you put on the SD card (`wcp-ssh-key.pub`; each line is checked, at most 8). Password
  login, agent and X11 forwarding are compiled out, and port forwarding is switched off. `wcp-ssh-off` on the card stops
  it, also in the middle of a test. Everything stops when the test window ends (20 minutes).
- The SSH host key and remembered phones are stored in `/pss2/wcp`; a flash of the plain VW update leaves them (unused); a WCPFULL reflash keeps them too.

## Known limitations

- This is test software for a car radio that has never run it. It has had no independent security review.
- Anyone within Wi-Fi range who knows the test password can reach the access point during a test.
- The radio's own software is old (Linux 3.0, 2017-era libraries) and is outside this project's control.

## Reporting a vulnerability

Please do not open a public issue for security problems. Use GitHub's private vulnerability reporting for this
repository (the **Security** tab → **Report a vulnerability**). Include what is affected, how to reproduce it, and
which package and version you used. You will get an answer as soon as possible; this is a hobby project, so please
allow some time.
