# kbtest

Acceptance-test a used Bluetooth keyboard before you pay for it. macOS.

Reads raw HID reports from **one chosen keyboard**, so your laptop's built-in
keyboard can't mark a key as working. Swallows the test keystrokes too, so
Cmd-Q mid-test closes nothing.

```sh
./build.sh
./kbtest --layout air75 --mode bt1
```

`hold Esc` next phase · `Esc Esc Esc` finish and print the report

## What it checks

| Phase | Catches |
| --- | --- |
| Key coverage | dead switches — the board turns green key by key |
| N-key rollover | how many keys report at once (NKRO vs 6KRO vs 2KRO) |
| Typing accuracy | dropped and doubled keypresses, diffed against a target line |
| Hold stability | a 5 s hold must give exactly one press and one release |

Every event is timed. A release→press gap under 25 ms is switch chatter; a press
under 18 ms is a bounce. Both land in the report, per key.

## Why not a browser key tester

Browser testers see DOM key events. This sees HID. So it can tell your keyboards
apart, catch keys the OS eats (Cmd-Q, Cmd-Tab, media, brightness), and time
presses before the OS debounces them.

## Connection paths

Each run writes `reports/kbtest-<mode>-<timestamp>.json`. Run once per path and
diff them — passing wired but dropping keys over Bluetooth is a radio or battery
fault, not a switch fault.

```sh
./kbtest --layout air75 --mode wired
./kbtest --layout air75 --mode 2.4g
./kbtest --layout air75 --mode bt1
```

## btwatch

```sh
./btwatch.sh "Air75"
```

Polls the link every 5 s and logs disconnects, RSSI and battery. Leave it running
overnight — idle drain is the best read on a worn cell. `Ctrl-C` prints a summary.

## Setup

Grant your terminal **Input Monitoring** (required; first run triggers the
prompt), then restart it. **Accessibility** is optional and only enables
keystroke swallowing — `--no-tap` skips it.

`--layout air75 | 75 | 65 | 60 | tkl | full` picks which keys count as required.
The 75% board drawing is a template; keys that differ still register and show up
in the "extra keys" strip.

`--preview` draws a frame with fake state, `--preview --report` a sample report.
Neither touches hardware.

## License

MIT
