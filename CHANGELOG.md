# Changelog

All notable changes to **环带斗牌求解器 (Huandai Card Solver)** are documented in this file.

## [v6.4.3] - 2026-12-26
### Added
- **1-Click Anonymized Diagnostic Report Export (`日志` Button)**: Click `日志` on the bottom bar to generate a privacy-safe `.txt` diagnostic report directly on the Desktop (and auto-highlight it in Explorer), including OS version, monitor DPI, Endfield window resolution & 16:9 aspect-ratio check, `DouZero` status, sanitized `session-*.log` + `crash.log`, and drag-and-drop GitHub Issue submission instructions—strictly scrubbing Windows usernames and local user paths with zero screenshots/UIDs.
- **WPF Global UI Exception Logging**: Hooked `Dispatcher.UnhandledException` into `crash.log` so any unexpected UI error is recorded for remote diagnosis.

### Changed
- **Beautified Dark Glassmorphic Log ScrollBar**: Replaced the bright default Windows Classic scrollbar and arrows with a custom obsidian-and-cyan vector-chevron scrollbar (`#121C2E` track, `#64748B → #38BDF8` hover chevrons, `#2B3B55 → #38BDF8/#818CF8` gradient thumb) and removed dotted keyboard focus rectangles on bottom/top toolbar buttons.

## [v6.4.2] - 2026-12-26
### Fixed
- **Occluded 4-Card Bomb Repair & Illegal Non-Beating Play Quarantine**: Upgraded dual-constraint opponent repair (`Case 3`) and cross-turn `PrePlayHud` baseline syncing so partially occluded bombs (e.g., `A A A A` seen as single `A` over `2` with `HudDelta >= 4` when expanded overlay overlaps the left play zone with `防录屏` off) automatically repair to `A A A A` instead of recommending an illegal single; un-repaired plays that cannot legally beat the table move are quarantined from `CurrentTableMove` and `ActionHistory`.
- **`GAME_OVER` Infinite Wake-Up Loop on Victory Banner**: Blocked `GAME_OVER` wake-up whenever ANY player HUD count is `0` (`HudL == 0 || HudR == 0 || HudM == 0`) or when the same finished match's lingering bottom-3 cards / hand signature remain on screen, eliminating repeated `本局已结束 ↔ 检测到新一局开始` thrashing.
- **Mid-Game Cut-In Animation False `GAME_OVER`**: Raised `EmptyBoardTicks` settlement threshold from `4` frames (~0.34s) to `18` frames (~1.6s) so brief ~0.7s landlord-reveal / turn-start banners never reset an active match.
- **Lobby & Dealing Animation False Triggers**: Required real card-table context (`H >= 15` for `BIDDING`, table context for Landlord locking, exact `17`/`20` deal completion before locking initial hand, and `HandLocked && PLAYING` before recording `MyPlayed` / opponent plays), eliminating lobby false `识别军阀身份` and dealing-animation false `我方出牌` / premature `16张` lock.
- **Expanded-Log Play-Zone Self-Occlusion Warning**: Extended self-occlusion detection (when `防录屏` is OFF) to warn immediately whenever the overlay or expanded log panel overlaps the opponent play zone.

## [v6.4.1] - 2026-12-26
### Added
- **Standalone Single-File Windows EXE (`环带斗牌求解器.exe`, ~16.3 MB)**: Compiled natively with Windows built-in .NET Framework 4.x `csc.exe` (`scripts/build-exe.ps1`), embedding all three C# engines, WPF script, custom multi-size icon (`src/app.ico`), PerMonitorV2 DPI manifest (`asInvoker`), and GZip-compressed DouZero ONNX weights directly into a single clickable executable—zero external dependencies, zero temp-file extraction, zero console flash.
- **In-Memory ONNX Model Loading (`DouZeroEngine.FromEmbeddedResources`)**: Decompresses and parses the three DouZero-WP models directly from assembly memory streams, eliminating runtime `Add-Type` compilation delay for instant launch.
- **Clean Desktop & Single-Instance Protection**: Stores `config.json` and `logs/` under `%LocalAppData%\HuandaiCardSolver\` in standalone EXE mode (keeping Desktop spotless, with optional `--portable` override), and prevents duplicate overlays via a named mutex that restores the existing window.

### Changed
- **Clean Repository Layout**: Reorganized source files into `src/` and build/dev scripts into `scripts/`, replacing legacy `.bat`/`.vbs` launchers with `scripts/build-exe.ps1` and `scripts/run-from-source.ps1`.

## [v6.3.0] - 2026-12-25
### Fixed
- **Pre-Selecting / Lifted Hand Card Jitter**: Fixed asymmetric Y-band filter in `HuandaiVision.cs` that previously dropped unselected base-row cards whenever `>= 50%` of cards were pre-selected/lifted, and added a **HUD-Count Integrity Guard** on `LiveMyHand` so hovering or toggling cards never causes missing cards or fluctuating win rates.
- **Table `10` Recognition Under Neighbor Card Shadow**: Enabled shadowed pink/magenta ink recovery (`r >= 92` with strong magenta chroma) and thin-vertical `1` fill tolerance (`<= 0.78` for `AR <= 0.40`), fixing dropped `10`s on played straights and pair-straights (e.g., `K Q J 10 9 8 7`, `J J 10 10 9 9`).
- **Internal-Gap Straight & Pair-Straight Auto-Repair + Illegal Move Quarantine**: Automatically repairs unambiguous internal 1-rank gaps (`K Q J 9 8 7 → K Q J 10 9 8 7`, `K Q J 9 8 → K Q J 10 9 8`, `J J 9 9 → J J 10 10 9 9`) across both opponent and own plays (including animation supersets), and strictly quarantines un-repaired illegal plays so they never pollute `ActionHistory` or neural inference.
- **Fake `100.0%` → Lower Win-Rate Drops**: Clamped raw DouZero neural estimates in `QToWinRatePct` to `[0.5%, 99.5%]`, reserving strict `100.0%` / `0.0%` exclusively for mathematically proven deterministic endgames; eliminated false 1-move wins caused by pre-select hand drops.
- **Lifecycle Polish**: Ignored Landlord bottom-3 fly-in animation (`HudM == 20`) from triggering fake `MyPlayed`, prevented `GAME_OVER` from immediately re-waking on the same lingering bottom cards, prevented deal-animation false hand locks, and deduplicated transient desktop-switch `句柄无效` worker errors.

### Docs
- Clarified PC-only + Windowed/Borderless 16:9 display requirements and the true anti-self-occlusion design purpose of the `防录屏` toggle in `README.md` and UI tooltip.

## [v6.2.0] - 2026-12-24
### Added
- **Dedicated Background Vision Worker (`AsyncVisionWorker`)**: Decoupled 80–120ms screen capture & OCR from the WPF UI thread (`BelowNormal` priority), eliminating drag and click stutter.
- **Native `WindowChrome` Free Proportional Resizing**: Drag any edge or corner (`380px–1400px`) with native Win32 `WM_SIZING` aspect-ratio locking, Win11 native rounded corners (`DWMWA_WINDOW_CORNER_PREFERENCE`), hardware DWM uniform translucency (`LWA_ALPHA`), and persistent `WindowWidth` in `config.json`.
- **Anti-Capture Toggle (`防录屏`)**: Live toggle between `WDA_EXCLUDEFROMCAPTURE` and `WDA_NONE` with automatic self-occlusion masking.
- **Lightweight Rotating Runtime Diagnostic Logs**: Change-only state traces, play logs, and exception capture under `logs/session-YYYYMMDD.log` with 5-day retention and 3 MB rotation.
- **Play-Without-Bottom3 Support**: Automatically locks initial 17/20-card hand as soon as role badges or bottom cards appear.

## [v6.0.0] - 2026-12-24
### Added
- **Clockwise 2-Bid Bidding Phase Recognition & Bayesian Conditional Advisor** and **Dual-Constraint Opponent Play Self-Repair**, plus urgent orange-red countdown timer support.

## [v5.0.0] - 2026-12-24
### Added
- Streamlined UI renamed to `环带斗牌求解器`, sleek `ModernSlider`, 2-line scrollable lyric play log, 3-way turn-timer ring detection, `无牌可出` hard banner guard, automatic `GAME_OVER` idle and 4-trigger auto new-game reset.

## [v4.0.0] - 2026-12-23
### Fixed
- Strict clockwise seat mapping (`Me[0] -> Left[2] -> Right[1] -> Me[0]`), real-time HUD remaining card-count OCR under player names, and deterministic `0.0%` / `100.0%` endgame guards.
