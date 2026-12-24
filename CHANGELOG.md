# Changelog

All notable changes to **环带斗牌求解器 (Huandai Card Solver)** are documented in this file.

## [v6.2.0] - 2026-12-24
### Added
- **Dedicated Background Vision Worker (`AsyncVisionWorker`)**: Decoupled 80–120ms screen capture & OCR from the WPF UI thread (`BelowNormal` priority), eliminating drag and click stutter.
- **Native `WindowChrome` Free Proportional Resizing**: Drag any edge or corner (`380px–1400px`) with native Win32 `WM_SIZING` aspect-ratio locking, Win11 native rounded corners (`DWMWA_WINDOW_CORNER_PREFERENCE`), hardware DWM uniform translucency (`LWA_ALPHA`), and persistent `WindowWidth` in `config.json`.
- **Anti-Capture Toggle (`防录屏`)**: Live toggle between `WDA_EXCLUDEFROMCAPTURE` (hidden from screenshots/OBS, zero self-occlusion) and `WDA_NONE` (visible in screenshots/OBS with automatic self-occlusion masking in `CaptureAndScan`).
- **Lightweight Rotating Runtime Diagnostic Logs**: Change-only state traces, play logs, and exception capture under `logs/session-YYYYMMDD.log` with 5-day retention and 3 MB rotation.
- **Play-Without-Bottom3 Support**: Automatically locks initial 17/20-card hand and enters `PLAYING` as soon as role badges or bottom cards appear (no longer blocked if bottom cards are occluded).
- **14 Automated Test Suites (`-TestOnly`)** covering legality fuzzing, endgame bounds, dual-constraint repair, Bayesian bidding, anti-capture toggle, and native `WindowChrome` + async worker verification.

## [v6.0.0] - 2026-12-24
### Added
- **Clockwise 2-Bid Bidding Phase Recognition & Bayesian Conditional Advisor**: Detects roulette starting-bidder yellow flag (`▼⚑/◀⚑/▶⚑`) and Left/Right `抢夺上位` / `放弃` bubbles; computes posterior-weighted Landlord vs Farmer win rates and bid-lock probability (`二次锁死必成` / `两家皆弃必成` / `拥终审权` / `约XX%抢成`).
- **Dual-Constraint Opponent Play Self-Repair**: Combines Dou Dizhu beat legality and HUD card-count delta to auto-repair 1-card pair/triple/bomb/unique-straight misses.
- **Urgent Orange-Red Countdown Timer Support** (`<= 3s`) and persistent capture `Bitmap` buffer reuse.

## [v5.0.0] - 2026-12-24
### Added
- Streamlined UI renamed to `环带斗牌求解器`, sleek `ModernSlider`, 2-line scrollable lyric play log, 3-way turn-timer ring detection, `无牌可出` hard banner guard, automatic `GAME_OVER` idle and 4-trigger auto new-game reset, and `Endfield` window client-rect auto-lock.

## [v4.0.0] - 2026-12-23
### Fixed
- Strict clockwise seat mapping (`Me[0] -> Left[2] -> Right[1] -> Me[0]`), real-time HUD remaining card-count OCR under player names, and deterministic `0.0%` / `100.0%` endgame guards.
