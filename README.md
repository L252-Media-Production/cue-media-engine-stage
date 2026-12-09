# CueME Stage

A native macOS presentation and visuals app for live AV work, from L252 Media Production. It combines
the content model of ProPresenter and FreeShow (songs, lyrics, scripture, timers, stage displays) with a
Resolume-style layered compositor and canvas, so one Mac can drive every display and cut out the latency of
chaining several computers together.

It sits alongside [CueME](https://github.com/L252-Media-Production/cue-media-engine), the audio cue player.

**Status:** v0 in progress. The operator UI (`CueMEStage`) is built: the three-column operator view with
collections, playlists and a slide grid, the song editor (its own window per song), media and audio bins,
messages and timers, the Clear block, output setup and the `.stg` studio file. It is not wired to the engine
yet. The output engine (`StageEngine`) drives SDI from Metal: 1080p59.94 output paced by the card clock (29.97
and 30 too), a canvas cut into screens with up to four outputs per card, overload handling that recovers outputs
that fall behind, SDI input (IMAG) and NDI send and receive. Measured results, including a 4-hour two-card soak,
are in [docs/engine-spike-results.md](docs/engine-spike-results.md). Not built yet: the app/engine IPC, audio in
the app, portrait output and the remaining editors. See [docs/design-v0.md](docs/design-v0.md); the UI mockups
are indexed in [docs/mockups/README.md](docs/mockups/README.md).

## Layout

| Path | What it is |
|---|---|
| `Apps/StageEngine` | The output process (command-line tool). Runs the compositor and outputs. |
| `Apps/StageEngine/DeckLink` | Objective-C++ bridge to the DeckLink API: SDI output and input. |
| `Apps/StageEngine/NDI` | Objective-C++ bridge to the NDI SDK: send and receive. |
| `Apps/CueMEStage` | The operator UI app (SwiftUI): operator view, song editor, bins, messages and timers, studio file. |
| `Apps/CueMEStageTests` | The app's hosted tests. |
| `Packages/Engine` | Compositor, canvas, video loop and text layers, frame timing, output health and supervisor, the `OutputSink` protocol; `OutputDiagnostics` (C counters and pools for the DeckLink bridge). Testable on its own. |
| `Packages/StageKit` | The contract between the operator UI and the engine: models, commands, state snapshot. Foundation only. |
| `docs/` | Design notes, mockups, studio file format, SDK setup and spike results. |
| `scripts/` | Hardware test matrices and the overload check. |
| `vendor/` | Local SDKs. Not committed. |
| `project.yml` | XcodeGen spec that generates the Xcode project. |

## Build

1. `brew install xcodegen`
2. Copy the SDKs into `vendor/` as described in [docs/sdk-setup.md](docs/sdk-setup.md).
3. `xcodegen generate` (creates `CueMEStage.xcodeproj`)
4. Open `CueMEStage.xcodeproj`. Choose the `CueMEStage` scheme for the operator app, or `StageEngine` for the output engine.

With no arguments, StageEngine times a bare clock for a few seconds. Set arguments under
*Product > Scheme > Edit Scheme > Run > Arguments*, or pass them to the built tool in Terminal.
The common ones:

```
--list-decklink                              list DeckLink devices (index, output/input support)
--video /path/to/loop.mp4 --seconds 60       looping video with a text layer in Metal
--decklink 4 --depth 6                       send to a DeckLink output (one index per output)
--canvas 6000x1920 --screens "x,y,w,h;..."   canvas cut into screens, one per --decklink index
--sdi-in 0 --sdi-buffer 2                    use an SDI input as the video source
--ndi-list, --ndi-in NAME, --ndi-send NAME   NDI discovery, receive and send
--frame-rate 5994|2997|30                    output rate of every output (1080p59.94 default, 29.97, 30); canvas and spike paths
--realtime                                   real-time scheduling for the render thread
--overload-handling on|off                   recover outputs that fall behind (default on)
```

Each run ends with a report of frame timing, GPU and CPU-encode time, skipped ticks and video underruns, plus
the card's own late and dropped counters when SDI is used, and a `health:` line (healthy, degraded or
overloaded per output; see "Overload handling" in [docs/engine-spike-results.md](docs/engine-spike-results.md)).

Tests:

```
swift test --package-path Packages/Engine        # engine, including a Metal shader smoke test and OutputDiagnostics
swift test --package-path Packages/StageKit      # UI/engine contract
xcodebuild -project CueMEStage.xcodeproj -scheme CueMEStage test   # app hosted tests (bundled fonts)
```

SDK and driver notes (including why the bridge uses the v14.2.1 DeckLink interfaces) are in
[docs/sdk-setup.md](docs/sdk-setup.md).

## Requirements
macOS 14 or later, Apple Silicon, Xcode current. For SDI: Blackmagic Desktop Video.

## Licence
Not set yet.
