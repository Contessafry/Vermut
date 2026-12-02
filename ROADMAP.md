# Vermut roadmap to the beta release

Working plan approved on 2026-12-02. This file lives on the head branch of PR #21
(`cursor/compat-engines-overlay-fex-gog-8c8f`), the **integration branch and final release PR**.
Everything below is closed step by step; update the status here in the same commit that closes an item.

**Status values:** `todo` · `in progress` · `done` · `blocked`.
**"done" means verified**: for anything that touches the app, that means a Mac run by QA, not only Linux tests.

## Ground rules

- Nothing is pushed to `main`. PR #21 is the only PR that goes to `main`, once, at release time.
- Feature PRs (#22, #25, …) are merged **into the #21 branch** only after the QA acceptance below passes.
- `CaskLauncherCore` is tested on Linux (`swift test`). SwiftUI app code, Wine, Steam, GOG and
  Epic behavior can only be verified on a Mac. Linux results never close a Mac item.
- MetalSharp is AGPL-3.0: take **ideas only**, never copy or translate its code.
- No telemetry before the beta. Private, opt-in telemetry is planned for after the beta (section 8).

## 1. Integration of open PRs into #21

| Status | Item | Acceptance criteria |
| --- | --- | --- |
| todo | **#25** Rosetta on every launch, Gcenx engine updates, compat log tails — test on Mac, then merge into #21 | QA on Mac passes the #25 checklist (Rosetta probe + banner, engine update flow, compat-report log tail). Merge into the #21 branch only, no force-push. |
| in progress | **#22** Find configuration — realign on #21 (7 commits `a3ec34b…e02a8db` missing), QA on Mac, merge into #21 | Branch contains `e02a8db` via merge commit (no history rewrite). `swift test` for the new suites passes. QA on Mac passes the Find configuration checklist (Steam `-applaunch` extras reach the game, game-PID vs Steam-client classification, window heuristic, Wine dialog dismiss, overlay/engine restart does not kill other bottles, Epic `--` extras). Only then merged into #21. So far only Linux 84/84 new tests, no Mac run. |

## 2. Bugs

| Status | Item | Acceptance criteria |
| --- | --- | --- |
| in progress | **Gcenx resolver**: `isGcenxWineArchive` only accepts `*-osx64.tar.xz`, Gcenx now publishes `*-macos-x64.tar.xz`; fallback `…-11.18-osx64.tar.xz` is 404 | Both suffixes accepted; fallback URL returns 200 and keeps its SHA-256; unit tests for both naming schemes. Mac check: Settings › Wine Engines › Update / auto-detect lists 11.20 and 11.21. |
| in progress | **Issue #35** DXMT is never loaded as the engine built-in (Unity 2021 D3D11 device creation fails; workaround is copying DXMT into the engine) | Root cause is the same as #23 and is addressed by `8b4c701…1cd3149` already on #21. Needs a Mac run on a Unity 2021.3 D3D11 title (e.g. *Lake*) with Graphics = DXMT on Vermut Wine and Wine Staging 11.18: no `failed to create device and context (80004005)`. Switching back to WineD3D/DXVK/D3DMetal restores the engine builtins. |
| todo | **steamwebhelper wrapper**: Vermut currently does the opposite (restores the exe and deletes the wrapper on every `launchStore`). Must apply and re-apply the wrapper on every Steam launch, like Soju / Bourbon | `SteamHelper.restoreOriginalSteamWebHelper` is no longer called on launch (`WineManager.swift` store-install and launchStore paths; on `main` it was lines 234-236 and 373-374, `SteamHelper.swift` 10-26). Wrapper is (re)installed before each Steam start, survives Steam self-updates, and is idempotent. Unit tests for apply/re-apply/idempotence. Mac: Steam UI renders and a game launches on two consecutive starts. |
| todo | **Epic Games Updater**: register it manually during Epic setup (close launcher, separate installer) | Setup registers the Updater service/component without leaving the launcher running. Mac: fresh Epic bottle completes setup and Legendary launch still works. |
| todo | **Compat reports** (causes found on v1.2.0 `main` 3ad9649) | See the sub-list below. |

### Compat report improvements

Causes found, with current line numbers on the #21 branch (on `main` they were `AppState.swift` 1049-1057 / 1348-1351 / 869-891,
`CompatFeedbackBanner.swift` 122-127):

- [ ] Session is tied to the **store**, not the game, so Stop / Quit never show the banner. → Session bound to the game process.
- [ ] `checkSessionEnd(store:)` is dead code (`AppState.swift` ~1355); `stopStore` (~1079) never reaches it. → Wire it.
- [ ] A quick exit preselects **broken** (`CompatFeedbackBanner.swift`). → Nothing preselected.
- [ ] No prompt between 1 and 4 minutes (`playMinutes >= 5 || playMinutes < 1`). → Define the window explicitly and test it.
- [ ] `playMinutes` is computed at **submit**, not at session end. → Fix it at session end.
- [ ] Submission needs a GitHub login and a second Submit on the site. → Simpler submission flow (decide with owner; prefilled issue stays as fallback).
- [ ] On GOG, Play opens Galaxy (`AppState.swift` ~869-891). → Handled by the GOG item below.

Acceptance: unit tests for session lifecycle (start, Stop, Quit, crash, 30 s / 2 min / 10 min), then QA on Mac: play a Steam game and Stop it → banner appears,
no option preselected, play time equals the real session length; Quit Vermut mid-game → banner on next start or no stale session.
Status: `todo`.

## 3. GOG

| Status | Item | Acceptance criteria |
| --- | --- | --- |
| todo | **GOG without Galaxy**, in the style of MetalSharp: launcher based on `gogdl` (Heroic's GOG downloader) + OAuth login in an embedded window, then launch the game executable directly | Login via embedded web view, library list, install and update through `gogdl`, game launched without `GalaxyClient.exe`. Play never opens Galaxy. **License gate first:** `Heroic-Games-Launcher/heroic-gogdl` is **GPL-3.0** (Vermut is MIT). Do not vendor its source; follow the Legendary precedent in `THIRD_PARTY.md` (download the official release binary at runtime, run it as a separate process, document it). Re-check the license text before shipping. Mac: login, install a small free game, launch it. |

## 4. Engines and emulation

| Status | Item | Acceptance criteria |
| --- | --- | --- |
| todo | **Wine 11.23 ARM64 (macOS 27)**: prepare the engine selector for an arm64 variant | Engine model can describe an `arm64` variant next to `macos-x64`; selector hides it until an asset exists; matcher never picks an arm64 archive for the Rosetta path. No Mac build exists yet (Gcenx stops at 11.21 `macos-x64`). Status becomes `blocked` for the download part until a build is published. |
| blocked | **FEX installable and working** | Blocked on an ARM64 Wine build. When available: install, detect (`docs/FEX.md`), run a DX11 game under FEX on a Mac. |
| todo | **DXVK 3.2**: test only | Run a couple of DX11 games with DXVK 3.2 and record results. **Default does not change.** |

## 5. Ideas taken from MetalSharp (ideas only, zero code)

| Status | Item | Acceptance criteria |
| --- | --- | --- |
| todo | **Create report** button with a zip of logs | One click produces a zip (store log, last launch logs, engine/graphics/OS info, home paths redacted) revealed in Finder. |
| todo | **Per-launch logs** | One bounded log per launch under the bottle's `logs/`, with the existing rotation / size cap; nothing unbounded. |
| todo | **Steam covers from the local cache** (`appcache/librarycache`) | Library tiles use local cover files when present, no network needed; falls back to the current source. |
| todo | **Shared shader cache** | One cache location reused across bottles for the same backend; documented invalidation. |
| todo | **Dual runtime Rosetta / ARM64-FEX** | Per-game choice between runtimes, only offered when both are usable. Depends on the Wine ARM64 and FEX items. |

## 6. Not planned (ignore for now)

- **User accounts with login**: not planned, no work.
- **Community features**: not planned, no work.
- **Paid early access**: not planned, no work.

## 7. Beta release gate

Beta is cut **only when all of these are true**, each verified on a Mac:

- [ ] GOG works without Galaxy (item 3).
- [ ] Wine ARM64 selectable and working.
- [ ] FEX installable and working.
- [ ] Every item above is `done` (not `in progress`).
- [ ] #25 and #22 are merged into #21 after QA, and #21 is green on a clean Mac run.

No release, tag or merge to `main` before that.

## 8. After the beta: private telemetry

Starts only after the beta ships. Nothing is sent without the user's clear choice.

| Status | Item | Acceptance criteria |
| --- | --- | --- |
| todo | **Consent on first launch** | Clear opt-in / opt-out prompt on first launch; a toggle in Settings changes it at any time; the README explains what is sent and how to turn it off. |
| todo | **Daily anonymous ping** (active users) | At most one ping per day with a random install ID, app version, macOS version and chip. No account, no personal data, no IP-based identity stored. |
| todo | **Optional games-played event** | Separate opt-in from the ping. Sends store, game ID, engine and session duration. |
| todo | **Privacy-first provider** (e.g. TelemetryDeck or Aptabase) | Provider chosen and documented; no third-party tracking SDKs beyond it. |
