# Documentation

## car/: for the car (owner sheets)

| Page | What |
|---|---|
| [CAR-STEPS.md](car/CAR-STEPS.md) | **Start here.** One page: flash, card test, two-knob restart, what to bring back |
| [DONGLE-TRIP.md](car/DONGLE-TRIP.md) | The first wireless try with the Wi-Fi/Bluetooth dongle |
| [WCPFULL-STEPS.md](car/WCPFULL-STEPS.md) | Full reference for the install package: risks, logs, SSH, standby, undo |
| [WCPPHONES-STEPS.md](car/WCPPHONES-STEPS.md) | The optional "Phones" button on the App-Connect screen |
| [alps-phase0-steps.md](car/alps-phase0-steps.md) | Alps route, Phase 0: listening to the radio's own Bluetooth at the car |
| [airplay-pair-test.md](car/airplay-pair-test.md) | Pairing test with a real iPhone from a PC |

## dev/: building and testing

| Page | What |
|---|---|
| [DEVELOPING.md](dev/DEVELOPING.md) | Developer guide: layout, flash budget, conventions |
| [REPO-LAYOUT.md](dev/REPO-LAYOUT.md) | Every folder and file in the repository, and what it is |
| [BUILDING.md](dev/BUILDING.md) | Building everything |
| [SETUP-MAC.md](dev/SETUP-MAC.md) | Setting up a Mac (Apple silicon) |
| [NATIVE-EMULATOR.md](dev/NATIVE-EMULATOR.md) | The whole-radio emulator on the Mac, with USB passthrough |

## design/: how it works

| Page | What |
|---|---|
| [translator-design.md](design/translator-design.md) | The translator: wireless iPhone ↔ the radio's wired-style CarPlay |
| [dual-mode-plugin.md](design/dual-mode-plugin.md) | The device plug-in: wired CarPlay as stock, wireless on request |
| [phase3-airplay-server.md](design/phase3-airplay-server.md) | The radio's AirPlay server, in detail |
| [phase3-device-plugin.md](design/phase3-device-plugin.md) | The radio's device plug-in, in detail |
| [clean-restart.md](design/clean-restart.md) | Restarting the whole radio through the VIP (like the knob), not a plain `reboot` |

## research/: findings, plans and studies

| Page | What |
|---|---|
| [FINDINGS.md](research/FINDINGS.md) | What the 5614 software has and lacks |
| [audio-format-research.md](research/audio-format-research.md) | Audio formats: PCM on the radio, AAC/Opus from the iPhone |
| [auto-reconnect-plan.md](research/auto-reconnect-plan.md) | CarPlay coming back by itself after a start |
| [desay-mod-comparison.md](research/desay-mod-comparison.md) | mofman's Desay mod compared with ours, row by row; USB role switch and power cut on 5614 |
| [gap-analysis-w008.md](research/gap-analysis-w008.md) | What is still missing after W008: before the dongle trip, after it, later |
| [alps-route-plan.md](research/alps-route-plan.md) | The Alps route: the radio's own Bluetooth instead of the dongle's |
| [alps-bluetooth-research.md](research/alps-bluetooth-research.md) | Background research for the Alps route |
| [phones-button-research.md](research/phones-button-research.md) | Research behind the "Phones" button |

`WCPTEST8-STEPS.md` stays here only as a pointer: comments in the install scripts still name it. A few comments in
the codec and "Phones" button sources still use the old paths (`docs/<name>.md`); the files are in the folders above.
