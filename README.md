# SafeShare Spike

A test app answering one question: **how long does a secret stay visible before the blur covers it?**

How it works: ScreenCaptureKit (only frames that changed) → Apple Vision OCR → regex/Luhn/entropy detector → one transparent, click-through, always-on-top window that draws patches. Screen sharing in Zoom, Meet and Teams captures that window, so viewers see the patches.

## Run

```bash
./build.sh
open build/SafeShareSpike.app
```

On first launch, macOS asks for Screen Recording permission. Allow it in **System Settings → Privacy & Security → Screen & System Audio Recording**, then click **Relaunch**. See *Signing* below for keeping the permission across rebuilds.

Detector self-test (needs no permissions). Run it from the project folder: the key-like test cases are read from `selftest-cases.tsv`, which is kept out of git because its contents look like real secrets. Without that file those cases are skipped and the rest still run.

```bash
build/SafeShareSpike.app/Contents/MacOS/SafeShareSpike --selftest
```

## Using it

- **Run 20 trials**: shows a random fake AWS key, GitHub token or card number, then times how long until the overlay covers it. You get min, median, p95 and max. Both timestamps are taken when each app commits to the window server, so the compositor's ~1-frame delay applies to both and cancels out.
- The stats line shows the live OCR time, the time from a frame appearing on the display to its result, frames processed per second, and dropped frames.
- Toggles: Accurate OCR, Retina-resolution capture, capture FPS. Compare the trade-offs.
- Real-world check: put secret-looking text anywhere, e.g. one of the fake keys from your local `LIVE_TEST.md`, echoed in Terminal. Then share your screen in Zoom or Meet and look at it from another device.

## Results so far (Apple Silicon, 2026-12-05)

Size sweep: 11, 12, 14, 18, 22 pt × dark and light, 10 trials each, fast OCR, 15 fps.

| Setup | Covered | Median | p95 |
|---|---|---|---|
| Strict patterns, 1× | 72/100 | 86 ms | 126 ms |
| Misread-tolerant patterns, 1× | 88/100 | 87 ms | 128 ms |
| Tolerant + Retina capture, before split-token fix | 96/100 | 94 ms | 132 ms |
| **Tolerant + Retina + split-token fix (default)** | **100/100** | **90 ms** | **124 ms** |

Accurate OCR was more than twice as slow (median 169 ms) and caught nothing extra.
Every real misread from these runs is now a test in `Detector.selfTest()`.

## Signing

`build.sh` signs with a local self-signed certificate called "SafeShare Local Signing" if it's in your Keychain, so the Screen Recording permission survives rebuilds. Without it, the app is signed ad-hoc and the permission has to be granted again after every rebuild.

## What's in here

| File | Purpose |
|---|---|
| `CapturePipeline.swift` | SCStream capture that skips unchanged frames and keeps only the newest frame while OCR is busy; Vision OCR; coordinate mapping |
| `Detector.swift` | Rules for API keys (AWS, GitHub, OpenAI, Anthropic, Slack, Stripe, Google), JWTs, private keys, passwords, cards (Luhn), emails, high-entropy tokens |
| `Overlay.swift` | Overlay window and patches. A patch is removed after 2 OCR passes in a row miss it, so OCR flakiness doesn't make it flicker |
| `LatencyTest.swift` | Latency test window |

## Known limitations

- Capture restarts itself after sleep, screen lock, a capture error, or 10 s without frames (logged in `live.log`).
- Main display only. No detection of whether screen sharing is active (always on). No Accessibility API path yet.
- Patches are solid, not real blur. You see them too, as expected with the overlay approach.
- Fast OCR sometimes misreads characters in keys (`0`/`O`, `l`/`1`), which can break a regex match. Accurate mode is better but slower.
- Scrolling: the new position gets a patch, and the old one lingers for about 2 OCR passes.
