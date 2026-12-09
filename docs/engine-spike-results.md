# Engine spike results (SDI output)

Machine: Mac Studio (M1 Max), Desktop Video 15.1 driver, two DeckLink Duo 2 cards in Sonnet Echo Express SE-III
chassis, monitored on a rack SmartView. Release build, 1080p59.94, 8-bit YUV out (BT.709), card-clocked
pacing, `StageEngine` at commit `ed3de08` (2026-11-20). "late" and "dropped" are the card's own counters.

**DeckLink names changed on 2026-11-30.** Sections written before then use the old Desktop Video names
("Decklink 101-104" there is the card now called DL 201-204). Engine indexes did not change. See the
rename table in [Studio output limits and Thunderbolt layout](#studio-output-limits-and-thunderbolt-layout-2026-11-30).

| Test | Result |
|---|---|
| 1 output, 1080p H.264 loop, 60 s | late=0 dropped=0 |
| 1 output, 4K H.264 25 fps, 60 s, depth 4 | late=0 dropped=0, lowest buffer 2/4, GPU 0.57 ms mean / 1.08 ms max, no decode underruns |
| 2 outputs, same card (101 + 102), 300 s, depth 6 | both late=0 dropped=0, lowest buffer 4/6, 0 follower skips/repeats |
| 2 outputs, two cards (101 + 205), 300 s, depth 6 | both late=0 dropped=0, lowest buffer 4/6, 0 follower skips/repeats |
| 2 outputs, two cards (101 + 205), **4 hours**, depth 6, 1080p H.264 loop | both 863,137 frames, late=0 dropped=0 flushed=0, lowest buffer 3/6, 0 follower skips/repeats, 0 video underruns, 0 render errors |
| SDI input (IMAG path), 300 s: source on card 205 (index 0) -> hub -> capture 207 (index 1) -> output 101 (index 4), depth 6, `--sdi-buffer 2` | capture 18,087 frames, 15 no-signal at start, 0 repeated / 0 skipped input frames, mean queue depth 2.00, output late=0 dropped=0 flushed=0, lowest buffer 3/6, GPU unpack 0.4 ms mean / 0.9 ms max |
| Canvas 3840x1080 (pattern only), 2 screens -> cards 101 + 205, 300 s, depth 6 | both late=0 dropped=0, lowest buffer 4/6, 0 follower skips/repeats, GPU 0.61 ms mean / 10.2 ms max, render loop 14 late (max 36 ms) |
| Canvas 6000x1920 (11.5 MP) with the 1080p "Art Alive Bits" video covering it + pattern, screens cut from opposite corners (0,0 and 4080,840) -> cards 101 + 205, 300 s, depth 6 | both late=0 dropped=0, lowest buffer 4/6, 0 follower skips/repeats, GPU 1.16 ms mean / 7.7 ms max, CPU encode 0.48 ms, render loop 7 late (max 37.5 ms) |

Earlier run at depth 4 (same card, before text drawing moved off the render thread): 1 dropped frame per
output, caused by a render-thread stall from redrawing text once a second.

## Findings

- SDI output is solid at these loads. Depth 6 (about 100 ms) gives plenty of margin; depth 4 was fine for one output.
- The Duo 2 takes YUV only at 1080p59.94 (no BGRA), so the compositor converts on the GPU in the same command buffer.
- Desktop Video 15.1 drivers reject the SDK 16.0 interfaces. The bridge uses the `*_v14_2_1` interfaces, which
  work with 14.x to 16.x drivers (see `sdk-setup.md`).
- Two cards without genlock showed no drift events in 5 minutes. Drift builds slowly, so a long soak test is still needed.
  Without genlock the two outputs also have a random phase offset (up to one frame), which would show as a
  seam between side-by-side displays showing one continuous canvas.
- 4-hour soak (2026-11-20): the frame count matches 4 h at 59.94 fps exactly (863,136 expected), so the card clock
  and the pacing agree. Neither card pulled more than one frame away from the other in 4 hours (no follower
  skips or repeats), so the two un-genlocked cards drift slowly enough for a typical service. The render loop
  logged 499 late frames (0.06%, max 61 ms, p99 19.8 ms) at random times; the queue absorbed all of them
  (lowest buffer 3/6) and no card counter moved.
- SDI input: taking the newest captured frame at render time gave 488 repeated + 488 skipped frames in 300 s
  (capture/render timing jitter, not clock drift). Passing captured frames through a short in-order queue
  (default 2 frames, about 33 ms) reduced that to 0 / 0. The source and output were on different cards, and no
  clock-drift event showed in 300 s; a longer run is needed to measure the real drift interval.
- Starting a second StageEngine process while another runs can stall the first for 50-75 ms (lowest buffer 2/6,
  no card counter moved).
- SmartView Duo (two 8 in, 800x480 panels): a canvas gap of 130 px between the two 1920x1080 screens (`--canvas 3970x1080
  --screens "0,0,1920,1080;1990,0,1920,1080"`) made the sweeping bar look continuous across the bezel. The photo-based
  estimate (340 px) was too large. 120 s run: both cards late=0 dropped=0, lowest buffer 5/6, GPU 0.62 ms mean.
- The render-loop "late" counter reflects scheduling jitter that the card's buffer absorbs. Judge health by the
  card counters and `lowestBuffered`.

## IMAG (SDI capture) latency, 2026-11-21

Setup: source `--canvas 1920x1080 --decklink 7 --depth 6` (stamps host uptime in ms into the picture), hub, capture
`--sdi-in 1 --decklink 4`, 120 s runs on the Mac Studio. Latency is computed inside the capture process from the stamp.

| Capture settings | Card | Capture queue wait | Cadence (repeat / skip / trim) | Engine-side IMAG estimate |
|---|---|---|---|---|
| depth 6, buffer 2 | late=0 dropped=0, lowest 4/6 | 21 ms | 0 / 0 / - | ~140 ms (8 frames) |
| depth 4, buffer 1 | late=0 dropped=0, lowest 2/4 | 21 ms | 3 / 2 / - | ~105 ms |
| depth 3, buffer 1 | late=0 dropped=0, lowest 2/3 | 21 ms | 1 / 0 / - | ~90 ms |
| depth 2, buffer 1 | late=5 dropped=13, lowest 0/2 | 21 ms | 2 / 1 / - | fails |
| depth 3, buffer 1, `--realtime` | late=0 dropped=0, lowest 1/3 | 14 ms | 26 / 0 / 25 | ~80 ms, judder |
| depth 2, buffer 1, `--realtime` | late=5015 (card falls behind) | 13 ms | 21 / 1 / 23 | fails |
| **depth 3, buffer 2, `--realtime`** | late=0 dropped=0, lowest 1/3 | 22 ms | **0 / 0 / 0** | **~88 ms (5 frames)** |

- Source render to capture arrival is about 101 ms, which is the source's own 6-frame output queue; the hub and the
  two card hops add under a frame. Panels read on an iPhone NDI feed showed about 6 frames between the source and
  the capture panel at depth 6 (within the phone's +/-2 frame accuracy).
- Engine-side IMAG estimate = capture queue wait + output depth x 16.7 ms + about one frame in the card.
- The capture queue never shrinks by itself (one pop per arrival), so one late render tick left `--sdi-buffer 1`
  stuck at 2 frames. The source now drops one frame after 2 s above target (`trimmed`).
- `--realtime` (time-constraint scheduling plus no App Nap) cut late render ticks from 11 to 4-6 per 120 s.
- Output depth 3 is the minimum that holds; depth 2 fails even with `--realtime`.
- Recommended IMAG setting for now: `--depth 3 --sdi-buffer 2 --realtime`.
- Open: occasional CPU encode spikes (13-18 ms) and late ticks up to 36 ms; needed before depth 2 / 3 frames is possible.

## Render-loop autorelease leak, 2026-11-30

**Symptom.** An 8-hour six-screen canvas soak on the Mac Studio (`--canvas 6000x1920 --decklink 4,5,6,0,1,2
--depth 6 --realtime`) grew RSS in a straight line from 74 MB to 3.97 GB: about 8 MB/min, about 2.3 KB per frame,
never levelling off. Card timing was otherwise clean.

**Heap evidence (Studio, 5-minute run).** Physical footprint 317.9 MB at 60 s, 366.0 MB at 301 s. `Malloc Small`
grew 13.1 to 52.6 MB (71K to 315K malloc nodes); IOSurface flat. `heap` at 301 s: 281,294 live
`AGXG13XFamilyRenderContext` (one per render command encoder, about 15 per frame; `CanvasCompositor.render` makes
13), 5,605 `MTLTextureDescriptorInternal` and 601 pages of `@autoreleasepool content`.

**Root cause.** The paced render loops (`CanvasRunner`, `SpikeRunner`) and the video decode loop run on raw
`Thread`s with `while !stopRequested() { ... }`. A raw thread drains its autorelease pool only when the thread
exits, and there was no `autoreleasepool` anywhere in the repo, so every autoreleased Metal object (encoders and
the render contexts behind them, descriptors) lived until the loop ended. GCD timer paths drain per event and were
not affected.

**Fix.** Every loop iteration now runs in its own `autoreleasepool` (sleeps run after it drains); the decode loop
gets a pool per pass and per sample, and the NDI receive thread one per frame. Pacing, queue depth, real-time
promotion and QoS are unchanged. Also: the frame-timing logger no longer keeps one Double per frame (fixed
histogram, p99 within 0.25%), and reports print `memory     : footprint=...`.

**Reproduction on the MacBook (M1 Pro, macOS 26.6).** The canvas path ran without cards via `--fake-outputs 6`
(software paced outputs, not a model of the card). The same command as the soak, `--seconds 360 --warmup 5`:

| Release build | Footprint 60 s / 300 s | Live `AGX*RenderContext` | `@autoreleasepool` pages | Malloc nodes | `MTLTextureDescriptorInternal` |
|---|---|---|---|---|---|
| Before (3b75305) | 295.8 / 309.2 MB (+13.4) | 0 | 26 | 21,909 | 3,694 |
| After (feee6d0) | 303.6 / 307.7 MB (+4.1) | 0 | 12 | 14,432 | 7 |

The plain build on this MacBook did **not** reproduce the encoder pile-up (a Debug build did not either); only the
slow descriptor build-up showed. With Metal API Validation on (`MTL_DEBUG_LAYER=1`, Xcode's default when running
a scheme) the full pattern appears, much faster because each debug encoder is 96 KB (150 s runs, samples at 40 s and 140 s):

| `MTL_DEBUG_LAYER=1` | Footprint 40 s / 140 s | Live `AGX*RenderContext` | Live `MTLDebugRenderCommandEncoder` | `@autoreleasepool` pages |
|---|---|---|---|---|
| Before | 3.2 / 10.3 GB | 30,784 / 106,141 | 106,139 (13.0 per command buffer) | 266 / 896 |
| After | 294 / 310 MB | 0 / 0 | 0 | 12 / 12 |

Timing of the fake-outputs canvas run before / after: render loop p99 21.49 / 21.54 ms, mean 16.88 / 16.80 ms,
gpu mean 6.84 / 6.80 ms, cpu encode mean 0.55 / 0.63 ms; 0 skipped ticks and 0 render errors in both. The max
(1.47 s / 0.96 s) and most late frames are the pauses `vmmap` and `heap` cause while sampling.

Open: why the Studio's build leaked render contexts without the debug encoders (a different driver, or a run with
other Xcode diagnostics on) is not known. Confirm on the Studio with the 10-minute `vmmap`/`heap` check (pass: under
10 MB growth from 60 s to 300 s, under 1,000 render contexts, under 100 pool pages), then a new long soak.

**Update (2026-11-30).** The fix (PR #20, `fix/render-autorelease-leak`) is merged into `scaffold/engine-spike`.
On the Studio the footprint stayed flat at about 314-317 MB over a 10-minute run. So the leak reproduced on the
Studio with a plain build, and on the MacBook only with Metal API Validation on (`MTL_DEBUG_LAYER=1`); why the
two machines differ is still open. A new long soak is running on the cabled six-output layout (see
[Studio output limits and Thunderbolt layout](#studio-output-limits-and-thunderbolt-layout-2026-11-30)).

## Per-card output limit (four outputs on one Duo 2), 2026-11-30

Mac Studio, macOS 27.2.1, Desktop Video 15.1, two Duo 2 cards in Sonnet Echo Express SE-III (Thunderbolt 3),
1080p59.94 8-bit YUV, same video, `--depth 6 --realtime`. Each Duo 2 connector is its own sub-device with its
own `IDeckLinkOutput`, its own `ScheduleVideoFrame` stream and its own `StartScheduledPlayback`.

| Outputs | Result |
|---|---|
| 2 on two cards | clean |
| 2 on one card | clean |
| 3 on one card | clean (1 video underrun in 120 s) |
| 2 + 2 across two cards | clean |
| 3 + 3 across two cards (6 outputs) | clean; **8-hour soak** passed (one short hiccup, about 1 late/dropped frame on 2 outputs) |
| **4 on one card** (either card) | **fails**: every frame reported late, completed=0 early on, dropped 4-11, flushed 0, buffers stay full, render loop slows to about 54.6 fps |

- The limit is 3 outputs per card **in our output path**. It is not total bandwidth (6 outputs pass), not the
  GPU or CPU (GPU mean 3.7 ms), not a connector (fails the same on either card) and not the stitched canvas (the
  same canvas split across two cards works). ProPresenter and FreeShow drive 4 independent outputs from one
  Duo 2 on this kind of hardware, so the card can do it.

  > **Superseded (2026-11-30).** These runs were made with the CalDigit dock in front of the chassis in the
  > Thunderbolt chain. After reordering the chain, four outputs on one card pass, and the limit seen now
  > depends on which card carries four outputs while the other card runs. "3 outputs per card" and "fails on
  > either card" no longer describe the rig. (2026-12-01: the "while the other card runs" part is also wrong; see the bare test results.) See
  > [Studio output limits and Thunderbolt layout](#studio-output-limits-and-thunderbolt-layout-2026-11-30).
- **PCIe link:** both cards (PCI vendor 0xbdbd, device a140) report Link Width x4, Link Speed 5.0 GT/s at idle,
  which is Gen2 x4, the Duo 2's maximum. The link is not downtrained. Four outputs need about 1 GB/s
  (4 x 1920 x 1080 x 2 bytes x 59.94).
- Not tried yet: a deeper queue (`--depth` above 6) with four outputs.

Hypotheses, most suspected first:
1. **Frame memory path.** We hand the driver a different CVPixelBuffer-backed frame every time
   (`PixelBufferFrame`, no copy). The driver may have to map or bounce-copy every frame through the Thunderbolt
   IOMMU, a per-card cost. Other players usually schedule frames the SDK creates (`CreateVideoFrame`) or use
   a custom `IDeckLinkMemoryAllocator`, so the driver sees long-lived memory.
2. **Start and clock.** Each sub-device starts playback on its own at a different moment; starting or running
   several on one card may disturb the others ("every frame late by a constant offset, nothing flushed").
3. **Serialized driver calls.** `ScheduleVideoFrame` on sub-devices of one card may block each other, and all
   are called from one thread.

### Instrumentation and experiment flags

Defaults are unchanged; nothing differs unless a flag is passed.

- Every DeckLink output prints a `driver:` line under its status line (final report and `--report-every`):
  time inside `ScheduleVideoFrame` and `waitForRoom` (mean, p99, max), the card's queue level at each submit
  (mean, min), and the **lateness** of displayed frames (`GetFrameCompletionReferenceTimestamp` minus the
  hardware clock at playback start plus the end of the frame's display slot). Since 2026-12-01 it is printed
  relative to the first displayed frame after the latest playback start (`lateness rel mean= min= max=`,
  near 0 on a healthy output), with the absolute mean after it as `abs mean=` for clock diagnostics only:
  on the Studio the absolute figure is a constant of about 1.25e8 ms per sub-device (see "Overload
  handling: Studio false positive").
- At start each output logs the `EnableVideoOutput` and `StartScheduledPlayback` results, the hardware clock
  right after start, the mode / flags / last pixel format the driver reports, the PCIe link width and speed
  as the driver sees them (`IDeckLinkStatus`, raw values), and its card (topological ID) and sub-device index.
  Once all outputs play, every hardware clock is read back to back and printed side by side (do sub-devices
  of one card share a clock?).
- `--decklink-frames wrap|create|alloc` (hypothesis 1): `wrap` is today's path; `create` copies each frame
  into a ring of `depth + 2` frames from `CreateVideoFrame`; `alloc` is `create` with our own
  `IDeckLinkMemoryAllocator` serving `depth + 2` page-aligned, never-freed buffers per output. The driver
  line adds the copy time, `ringEmpty` and the allocator pool state.
- `--decklink-start independent|together` (hypothesis 2): `together` pre-rolls every output to `depth`
  and then calls `StartScheduledPlayback(0, ...)` on all of them back to back on one thread, logging the
  clock reading at each start.

### Next experiments

Run `scripts/card-matrix.sh` on the Studio (one card, four indexes, about 16 minutes):

    scripts/card-matrix.sh ~/path/to/StageEngine ~/Projects/L252/stage-test-media/<video> 4,5,6,7

Cases (120 s each, 2x2 canvas, `--depth 6 --realtime --warmup 5`): 3 outputs wrap (control); 4 outputs wrap,
create, alloc (independent start); wrap and alloc with `--decklink-start together`; wrap at `--depth 12`.
It keeps every log and prints PASS/FAIL with late, dropped, flushed, render-loop fps and p99, and the
`ScheduleVideoFrame` mean and max. What to read in the logs:
- `create` or `alloc` passing points at the frame memory path (hypothesis 1); `together` alone passing points
  at start-up (hypothesis 2).
- `driver: schedule` max or p99 growing with the fourth output, on all outputs of the card, points at
  serialized driver calls (hypothesis 3; next step would be one submit thread per output).
- The side-by-side clock table: equal readings (after the read gap) mean the sub-devices share a clock.
- The PCIe width and speed the driver reports while four outputs run, against the idle x4 / 5.0 GT/s.

### Card matrix results, and the bare output test

`scripts/card-matrix.sh` on the Studio (macOS 27.2.1, Desktop Video 15.1, Duo 2 at PCIe Gen2 x4 per
`system_profiler`), full StageEngine pipeline, 1080p59.94 8-bit 2vuy, 120 s per case:

| Case | Result | Late frames (of about 28,800) | Loop fps |
|---|---|---|---|
| 3 outputs, wrap, independent start | PASS | 0 | 59.94 |
| 4 outputs, wrap, independent | FAIL | 26,441 | 55.07 |
| 4 outputs, create (SDK-created frames + copy) | FAIL | 26,450 | 55.10 |
| 4 outputs, alloc (custom allocator, never-freed buffers) | FAIL | 26,623 | 55.45 |
| 4 outputs, wrap, start together | FAIL | 27,253 | 56.76 |
| 4 outputs, alloc, start together | FAIL | 28,089 | 58.53 |
| 4 outputs, wrap, `--depth 12` | FAIL | 28,037 | 58.40 |

In every four-output case 92-98% of frames on all four outputs report late, few or none are dropped, none
flushed, and the time inside `ScheduleVideoFrame` stays small (mean 0.5-0.7 ms, max 6-13 ms).

**Ruled out:** the frame memory path (driver-created and custom-allocated frames fail the same way), start
timing (starting all outputs together fails), queue depth (depth 12 fails), and blocking inside the driver
call. Still open: **our pacing model** (one render thread; output 1's `waitForRoom` sets the pace and the
others submit alongside it) versus **the card/driver itself** at this format and rate.

> **Superseded in part (2026-11-30).** The card matrix ran on indexes 4-7 with the dock in front of the chassis.
> The Thunderbolt chain order turned out to matter; the bare output test is still the planned way to separate
> engine from card for the remaining limit. See
> [Studio output limits and Thunderbolt layout](#studio-output-limits-and-thunderbolt-layout-2026-11-30).

`StageEngine --bare-outputs` separates the two. It has no compositor, video or render loop: each output plays
24 pre-made `CreateVideoFrame` frames (a stepping bar) and is driven either the Blackmagic SDK sample way
(`--bare-drive callbacks`: each output schedules its next frame from its own completion callback) or our
engine's way (`--bare-drive leader`: one thread paced by output 1 feeds all of them). Run
`scripts/bare-matrix.sh <StageEngine> 4,5,6,7` (seven 90 s cases, about 12 minutes). How to read it:

- **4 outputs pass in `callbacks` but fail in `leader`:** our pacing model is the cause. The fix is to move
  the engine to per-output, callback-driven scheduling.
- **4 outputs fail in both:** it is the card, driver or bus at this format.
- **v210 passes where 2vuy fails:** the card handles 10-bit natively and 8-bit costs it (a conversion path).
- **29.97 or 30 passes with 4 outputs:** it is a throughput ceiling at 59.94.
- The 3-output `callbacks` case is the control and should pass. A SKIP means the card does not support that
  mode or format (`DoesSupportVideoMode`).

## Studio output limits and Thunderbolt layout, 2026-11-30

### Rig and naming

Mac Studio, macOS 27.2.1, Desktop Video 15.1. Two DeckLink Duo 2 cards in one Sonnet Echo Express SE-III
(Thunderbolt 3). Each Duo 2 connector is its own sub-device with its own clock; the hardware reference clocks
differ widely and are not locked to each other.

The DeckLinks were renamed in Desktop Video Setup on 2026-11-30. Engine indexes did not change; names did.

| Index | Old name | New name | Card |
|---|---|---|---|
| 0, 1, 2, 3 | Decklink 205, 207, 206, 208 | DL 101, 103, 102, 104 | carries 4 outputs at 1080p59.94 8-bit (ceiling about 1.0-1.05 GB/s) |
| 4, 5, 6, 7 | Decklink 101, 103, 102, 104 | DL 201, 203, 202, 204 | limit 3 outputs at 1080p59.94 8-bit (about 825 MB/s ceiling) |

> **Superseded (2026-12-01).** The earlier qualifier "limit 3 outputs when the other card is also running" was wrong:
> the bare test fails at four outputs with the other card idle. See
> [Bare card output test results](#bare-card-output-test-results-and-per-card-ceilings-2026-12-01).

- **Logs and result sections written before the rename use the old names.** "Decklink 101-104" (or "card 101")
  in older results means the card now called **DL 201-204** (indexes 4-7); old "205-208" is now DL 101-104.
- Within a card the index order is 101, 103, 102, 104, so the software order does not match the connector
  numbering. **Open:** the connector-to-name mapping has not been verified with a monitor yet.
- Cabled today: indexes 0, 1, 2, 3, 6 and 7 go to the Videohub; indexes 4 and 5 are not cabled.

In this section, "DL 1xx" is the card at indexes 0-3 and "DL 2xx" the card at indexes 4-7.

### Thunderbolt topology

- Four outputs on one card failed while the CalDigit TS3 Plus dock sat in front of the chassis
  (Studio -> dock -> Sonnet chassis). The earlier four-output failures in this file were on that chain.
- After reordering to Studio -> Sonnet chassis -> CalDigit dock, four outputs at 1080p59.94 on one card passed
  a 120 s run (render loop mean 16.683 ms, late=0 on all outputs).
- Both cards share the chassis and so one Thunderbolt 3 connection. The Studio's four Thunderbolt ports are
  separate buses.
- **Deployment rule:** the video chassis goes first in the Thunderbolt chain, on its own host port; docks and
  other devices go after it.

### Output-count results on the new chain

120 s each, 1080p59.94 8-bit, `--depth 6 --realtime`.

| Layout (cards: DL 1xx + DL 2xx) | Result |
|---|---|
| 4 outputs on one card | PASS |
| 3 + 3, six outputs | PASS (8-hour soak passed earlier on the previous chain; a new soak is running on the cabled layout) |
| 4 on DL 1xx + 3 on DL 2xx, seven outputs | PASS, render loop mean 16.683 ms, late=2 of 7194 |
| 4 on DL 1xx (indexes 0-3) + 2 on DL 2xx (indexes 6, 7), the cabled layout | PASS, late=0, dropped=0, loop mean 16.683 ms, 3 late loop frames of 7194 |
| 4 on DL 2xx + 2 on DL 1xx | **FAIL** (DL 2xx outputs all late from the start, loop about 49.5 fps, DL 1xx drops frames) |
| 4 on DL 2xx + 3 on DL 1xx | **FAIL** (same signature) |
| 4 + 4, eight outputs | **FAIL** (same signature) |

**Interpretation.** Every failing run has four 8-bit outputs on the DL 2xx card; every passing run has at most
three outputs on DL 2xx. A plain total-bandwidth ceiling across the chassis does not fit (seven outputs pass
while six outputs in the 4 + 2 layout fail), but a per-card ceiling does.

> **Superseded (2026-12-01).** This paragraph said the failure needed the DL 2xx card "while the DL 1xx card is
> also running", and listed three hypotheses (chassis slot or lane arrangement, the PCIe path of DL 2xx, a driver
> limit). The bare test fails DL 2xx at four outputs with the other card idle, and shows a per-card throughput
> ceiling (about 0.83 GB/s on DL 201-204, 1.0-1.05 GB/s on DL 101-104). **Open question:** why the two cards
> differ (card, slot or chassis). See
> [Bare card output test results](#bare-card-output-test-results-and-per-card-ceilings-2026-12-01).

**Failure signature.** Every frame reports "displayed late" from the start (completed=0, late about equal to
scheduled); lateness grows without bound (about 9.7 s over 120 s); buffers stay full; and the render loop slows
to about 49.5 fps, because the engine falls behind instead of dropping frames.

### Practical rules for now

- **Supported at 1080p59.94:** six outputs (3 + 3, or 4 + 2 with the four on DL 101-104) and seven outputs
  (four on DL 101-104 plus three on DL 201-204).
- **Not supported:** four 8-bit outputs on DL 201-204 (fails even with the other card idle; superseded wording
  "while the other card runs", 2026-12-01).
- **Capacity is per card.** A budget in output units (1 unit = a 1080p59.94 8-bit output, about 250 MB/s) is a
  better model than an output count: DL 101-104 holds about 4 units, DL 201-204 about 3, and 1080p29.97/30 is half
  a unit. (Estimates; see the bare test results.)
- 1080p29.97/30 per screen is not available in the engine yet (it is hard-coded to 59.94). ProPresenter and
  FreeShow are run at 1080p30 and 1080p60 by the operator.
- **Deployment note:** sub-device clocks are independent, so outputs are not frame-locked to each other unless
  genlocked to a house reference.

### Roadmap items

1. 29.97/30 output modes (half a unit per output; four outputs on DL 201-204, eight on the rig). Engine side done
   with `--frame-rate` (2026-12-01); the Studio runs are still to do.
2. Engine overload handling: drop frames and resync instead of sliding behind (prompt 05).
3. The Output Setup capacity warning (weighted units per card; a feature branch in the UI repo), when a card has
   more load than its measured ceiling.
4. Genlock support or guidance.
5. Per-chassis bandwidth budget shown in Output Setup.
6. Mac mini deployment test (one Sonnet chassis, no dock).
7. Verify the connector-to-name mapping on the Videohub and rename for slot and connector.
## Bare card output test results and per-card ceilings, 2026-12-01

### The test

`StageEngine --bare-outputs` (no compositor, no render loop; each output schedules its next frame from its own
completion callback; `--bare-drive leader` mirrors our one-thread leader pacing). Mac Studio, Desktop Video 15.1,
two Duo 2 cards in one Sonnet Echo Express SE-III, chain Studio -> chassis -> dock, binary built from
`feature/overload-handling`. `scripts/bare-matrix.sh`, 90 s per case plus 5 s warm-up, one card at a time (the
other card idle). Frame sizes: 1080p 8-bit 2vuy 4,147,200 bytes; 10-bit v210 5,529,600 bytes.

DL 201-204 (indexes 4, 5, 6, 7):

| Case | Result | Late frames | Slowest output |
|---|---|---|---|
| 3 outputs, callbacks, 2vuy, 59.94 | PASS | 0 | 59.939 fps |
| 4 outputs, callbacks, 2vuy, 59.94 | FAIL | 17911 | 49.748 fps |
| 4 outputs, callbacks, v210, 59.94 | FAIL | 13433 | 37.311 fps |
| 4 outputs, leader, 2vuy, 59.94 | FAIL | 17922 | 49.772 fps |
| 4 outputs, leader, v210, 59.94 | FAIL | 13426 | 37.282 fps |
| 4 outputs, callbacks, 2vuy, 29.97 | PASS | 0 | 29.970 fps |
| 4 outputs, callbacks, 2vuy, 30 | PASS | 0 | 30.000 fps |

DL 101-104 (indexes 0, 1, 2, 3):

| Case | Result | Late frames | Slowest output |
|---|---|---|---|
| 3 outputs, callbacks, 2vuy, 59.94 | PASS | 0 | 59.939 fps |
| 4 outputs, callbacks, 2vuy, 59.94 | PASS | 0 | 59.940 fps |
| 4 outputs, callbacks, v210, 59.94 | FAIL | 17207 | 47.785 fps |
| 4 outputs, leader, 2vuy, 59.94 | PASS | 0 | 59.939 fps |
| 4 outputs, leader, v210, 59.94 | FAIL | 16998 | 47.213 fps |
| 4 outputs, callbacks, 2vuy, 29.97 | PASS | 0 | 29.970 fps |
| 4 outputs, callbacks, 2vuy, 30 | PASS | 0 | 30.000 fps |

Both cards together, bare, 120 s:

- 8 outputs (all four on each card), callbacks, 2vuy, 29.97: PASS. Every output: late=0 dropped=0 flushed=0,
  completed equals scheduled, lowestBuffered 6/6, rate 29.970 fps.
- 3 + 3 outputs (indexes 4, 5, 6 and 0, 1, 2), 59.94, 2vuy: PASS, same counters, 59.94 fps.

### What it shows

1. **Not our pacing.** `callbacks` and `leader` fail the same way, within 0.03 fps, on both cards. The compositor
   and render loop are not the cause of the four-outputs-per-card limit.
2. **Per-card throughput ceiling.** Sustained throughput when the card falls behind is the slowest output's rate
   times the output count times the frame size. DL 201-204: 49.748 x 4 x 4.1472 MB = about 825 MB/s (8-bit) and
   37.311 x 4 x 5.5296 MB = about 825 MB/s (10-bit): the same figure from two frame sizes. DL 101-104:
   47.785 x 4 x 5.5296 MB = about 1,057 MB/s (10-bit); its 8-bit load of about 995 MB/s passes. So the ceilings
   are roughly **0.83 GB/s (DL 201-204)** and **1.0-1.05 GB/s (DL 101-104)**. These are estimates from the
   slowest output of each run (a mean over all four outputs would be a little higher).
3. **The two cards differ although both report PCIe Gen2 x4**, and the other card was idle in each test. The
   cause of the difference (card, slot, or the chassis's slot arrangement) is not known. A slot swap with the
   chassis powered off would separate card from slot; not done.
4. **This explains every engine result.** Seven outputs (4 on DL 101-104, 3 on DL 201-204) pass because about
   995 MB/s and about 750 MB/s are each under their card's ceiling. Any layout with four 8-bit outputs on
   DL 201-204 fails, and 4 + 4 fails for the same reason. Both cards together moved about 1.74 GB/s in the
   7-output engine run, so the Thunderbolt link is not the limiting part at that load.
5. **Rate matters.** Four outputs at 29.97 or 30 pass on both cards, and eight outputs at 29.97 pass across both
   cards with full buffers. The engine is hard-coded to 59.94; a 29.97/30 output mode is the way to get four
   outputs on DL 201-204 and eight on the rig. (This matches the operator's experience that 1080p30 behaves
   better than 1080p60 in ProPresenter and FreeShow.)
6. **10-bit output costs capacity:** about 3 outputs on DL 101-104 and about 2 on DL 201-204 at 59.94. The
   engine sends 8-bit only today.
7. **The `lateness` figures in the `driver:` lines of engine runs are absolute offsets against independent
   sub-device clocks (values like +1e8 ms) and are meaningless as lateness.** In the bare test the `spread`
   column (max - min) is the useful number. The overload monitor false positive caused by this is described in
   [Overload handling](#overload-handling-2026-11-30).

## Output frame rate switch (`--frame-rate`), 2026-12-01

One canvas-wide output rate per run: `--frame-rate 5994|2997|30` (default `5994`, so a run without the flag
behaves as before). It applies to every output of the run (DeckLink, NDI and fake) in the canvas and spike
paths; `--bare-outputs` keeps its own `--bare-rate`. Why: the bare card test found that four outputs per card and
eight outputs across both cards run clean at 29.97 and 30, while at 59.94 one card carries three (see
[Bare card output test results](#bare-card-output-test-results-and-per-card-ceilings-2026-12-01)). Mixed rates per
screen are not supported.

**What it changes**
- `OutputFrameRate` (Engine package) is the one source of the rate: exact time scale and frame duration
  (60000/1001, 30000/1001, 30/1), CLI token, display name.
- DeckLink: the bridge enables the matching 1080p mode, checks `DoesSupportVideoMode` for that rate in 8-bit YUV
  before anything is started (the error names the rate and the card), and takes the schedule duration and time
  scale from the display mode. `--list-decklink` adds `1080p29.97 YUV=` and `1080p30 YUV=` after the existing
  `1080p59.94 YUV=` field.
- Fake outputs model 29.97 and 30 (clock, `frameRate`); NDI senders announce 30000/1001 or 30/1 and the clocked
  sender limits to that rate.
- The render loops, the pacer deadline (one frame plus 8 ms), the software clock, the loop's `target=` and the
  real-time thread period all come from the lead output's frame rate. The 8 ms pacer margin is a fixed time,
  not a frame count, and is unchanged.
- `scripts/overload-check.sh` reads the target from the `render loop: ... target=` field (±0.5%) and takes
  `OVERLOAD_FRAME_RATE` to pass `--frame-rate`.

**Fake results (Mac, no hardware), `--canvas 7680x2160 --fake-outputs 8`, 60 s, depth 6, `--realtime`:**

| Rate | Render loop mean | Target | Skipped ticks | Late loop frames | Health |
|---|---|---|---|---|---|
| 29.97 | 33.367 ms | 33.367 ms | 0 | 0 | all healthy |
| 30 | 33.333 ms | 33.333 ms | 0 | 0 | all healthy |
| 59.94 | 16.683 ms | 16.683 ms | 0 | 11 of 3597 | all healthy |

**10-minute memory run** (`--canvas 11520x1080 --fake-outputs 6 --frame-rate 2997 --depth 6 --realtime`, report
every 60 s): footprint 291 MB at the first report, 311 MB, then 315.1 MB from minute 4 to the end (flat). Render
loop mean 33.361 ms against target 33.367 ms over 17,988 frames, 0 late loop frames, 0 skipped ticks, 0 video
underruns, all six outputs healthy.

**Not covered**
- Hardware: no DeckLink or NDI run was possible on the laptop. The Studio checks are in the PR description.
- **IMAG (SDI input) caveat.** The DeckLink input bridge is still fixed at 59.94. At a 29.97 or 30 canvas the
  output takes one captured frame per output frame and skips the rest, about half of the input frames (shown as
  `skipped input frames` in the sdi line). The picture is smooth but has half the motion resolution, latency
  stays bounded by the queue target, and a repeat appears when a slow input arrives late. The engine prints a note
  when `--sdi-in` is used at a rate other than 59.94. Not changed; decide later whether the input should follow the
  rate.
- Video files: `VideoLoopSource` picks the frame by time, so a 59.94 file on a 29.97 canvas shows every other
  frame and a 29.97 file on a 59.94 canvas repeats each frame. Checked with 6 s test clips at both rates on a 1-output fake canvas (20 s): the loop held its rate in all four
  combinations with no pile-up (the decoder queue is bounded and drained by time). The 1 to 2 video underruns per
  20 s are the loop restart seam (the clip is 6 s long), not the rate. Nothing needed changing.
- Per-screen rates, 25/50 fps, 720p/4K, 10-bit output, the UI and genlock.

## Overload handling, 2026-11-30

**Problem.** When a card cannot keep up, the engine did not drop frames. On the Studio (four outputs on one
Duo 2, 1080p59.94, 120 s) every frame on that card reported "displayed late" from the start (completed=0, late
about equal to scheduled), the lateness grew without bound (about 9.7 s after 120 s), the card's queue stayed
full, and the render loop slowed to about 49.5 fps. The loop is paced by the first output's `waitForRoom`, so
every other output on every other card fell behind with it. An operator would see video seconds behind the
music and the other screens, with no warning.

**Behaviour now** (`--overload-handling on`, the default; `off` restores the old pacing and never recovers):

- **Health per output.** `OutputHealthMonitor` (Engine package) samples each paced output every 100 ms on the
  render thread and classifies it over a rolling 2 s window from the card's own counters (late, dropped,
  completed), and secondarily from how much the lateness of the newest displayed frame grew over the window
  (never from its absolute value; see "Studio false positive" below):

  | State | Meaning | Enter | Leave |
  |---|---|---|---|
  | `healthy` | keeping up | - | - |
  | `degraded` | some frames late or dropped, still keeping up | late+dropped >= 5% of frames finished in the window | below 2.5% |
  | `overloaded` | cannot keep up | late+dropped >= 50%, or relative lateness grew > 100 ms over the window AND the window has late or dropped frames | a full 2 s window below 2.5% without that growth signal (then `healthy`) |

  A fraction needs at least 10 finished frames in the window. A large but steady lateness (a constant offset)
  is not overload, and growth alone never is: an output with late=0 and dropped=0 over the window never
  becomes `overloaded`, so it is never recovered. An output that finishes no frames at all stays `overloaded`.
- **Recovery.** An `overloaded` output is brought back to real time: the queue is flushed and playback starts
  again from a fresh pre-roll, exactly as at the first start. On DeckLink: `StopScheduledPlayback(0, ...)`,
  frames the driver flushes are counted as `recovered` (not `flushed`), submits are refused (also `recovered`)
  until `ScheduledPlaybackHasStopped` arrives (at most 500 ms), then the next `depth` frames are scheduled
  from stream time 0 and `StartScheduledPlayback` runs again, with a new start clock for the lateness figure.
  One log line per recovery (`overload: [output] recovered (n): lateness ..., flushed N queued frames`).
- **Rate limit.** At most one recovery per output per 5 s. After 3 recoveries within a minute, recovery pauses
  (`recovery-paused`, logged once) and the output stays `overloaded` until it is healthy for a full window.
- **Pacing.** The loop is paced by the first output that is not `overloaded` (only outputs that report health
  can pace; NDI cannot). Each wait for room is bounded to one frame time + 8 ms after the previous render; on a
  miss the frame is rendered anyway and the pacing output takes it under the follower rules. An output that
  misses twice in a row without finishing a frame in between is passed over for 1 s. With no output fit to
  pace, the loop runs from the monotonic clock at 59.94. A slow or stuck output therefore holds the others
  back by at most one frame + 8 ms, once, and an overloaded one not at all.
- **Reports.** The final report and every `--report-every` block print one `health:` line, one entry per
  output (`[n] state late= dropped= recovered= recoveries= relLateness=`, plus `recovery-paused` and `pacer`;
  `relLateness` is relative to the output's own baseline, so a healthy output reads near 0),
  then `pacerTimeouts` and `softwarePacedFrames`. Existing status lines are unchanged. `OutputHealthStatus`
  (Codable, Sendable, Engine package) is the per-output struct the UI will read
  (`CanvasRunner.healthStatuses()`).

**Fake overload test (MacBook, no hardware).** `--fake-outputs 4 --fake-slow-factor 1.2 --fake-slow-outputs 0`
makes the first (pacing) fake show a frame every 1.2 frame times; it reproduces the Studio signature
(completed=0, late for every frame, lateness growing, queue full). Canvas 7680x1080, `--depth 6 --realtime
--warmup 5`, 30 s, release build (`scripts/overload-check.sh <StageEngine>` runs both):

| | Handling off (before) | Handling on (after) |
|---|---|---|
| Render loop mean | 20.020 ms (49.95 fps) | 16.683 ms (59.94 fps) |
| Outputs 2-4 | late=0 but `followerRepeated=300` each (one frame in six shown twice) | late=0 dropped=0, 0 repeats, 0 skips |
| Slow output 1 | late=1501 of 1501, lateness 5.83 s at the end and growing | `overloaded` within the first 0.3 s; recovered 3 times 5 s apart (the first during warm-up; 13 frames flushed after warm-up), then `recovery-paused`; lateness 4.10 s at the end |
| Pacer | output 1 throughout | output 2 from the first overload check (during warm-up); 4 pacer timeouts in 30 s |

Lateness bound: while recoveries run, the slow output's lateness stays under about 0.85 s (5 s between
recoveries x 0.167 s gained per second at factor 1.2; measured 0.83-0.84 s at each recovery). Once recovery
pauses, that output's lateness grows again without bound (4.1 s after 30 s); the other outputs are not affected.
The pause after 3 recoveries in a minute is the policy asked for (an output that cannot keep up should not
spend its life restarting); it is a parameter (`OverloadOptions.maximumRecoveriesPerMinute`).

A healthy 30 s four-fake run (run alone, same settings, no slow output) gives the same counters with handling
off and on: every output late=0 dropped=0, 0 follower repeats or skips, render loop mean 16.684 ms in both.
With handling on there were 3 pacer timeouts (3 frames paced by the software clock, fed to output 1 under the
follower rules): the fake's GCD clock occasionally ticks more than 8 ms late. Watch `pacerTimeouts` on the
Studio; a healthy card run should show few or none.

Memory: a 10-minute run, `--canvas 6000x1920 --fake-outputs 6` (2x3 screens), `--depth 6 --realtime`, handling
on, under `/usr/bin/time -l`: footprint 310.9 MB at 60 s, then 281.0-283.0 MB at every report from 120 s to
600 s (281.0 MB at the end); peak footprint 328 MB. Flat: the render loops still run each pass in its own
`autoreleasepool`. All six outputs late=0 dropped=0, render loop mean 16.682 ms over 35,971 frames, 60 pacer
timeouts (58 software-paced frames; output 1 was passed over 3 times for 1 s, each time with no counter moving).

**Not verified without hardware:** that `StopScheduledPlayback(0)` flushes every queued frame with
`bmdOutputFrameFlushed` and then calls `ScheduledPlaybackHasStopped`; that scheduled playback restarts on the
same output without `DisableVideoOutput`/`EnableVideoOutput`; how long the stop takes on the render thread;
and whether a Duo 2 sub-device that is overloaded (rather than a slow fake) recovers at all or overloads again at
once. The 500 ms guard and the rate limit keep each of those from hanging or looping the engine.

### Studio false positive, 2026-12-01

**Finding.** On the Mac Studio, the healthy cabled layout (`--decklink 0,1,2,3,6,7`, six outputs, 1080p59.94,
120 s) had every output at late=0 dropped=0 flushed=0 and the render loop at 16.683 ms, yet the monitor
marked all six outputs `overloaded`, with handling off as well:

    health: [1] overloaded late=0 dropped=0 recovered=0 recoveries=0 lateness=+125121455.0ms | [2] overloaded ... lateness=+125121329.5ms | ...

With handling on, the healthy outputs were "recovered" 10 times in 120 s (each flushing 4-7 queued frames and
restarting playback, so lowestBuffered fell to 0 or 1 of 6 and followers repeated frames), the pacer fell back to
the software clock (`no output fit to pace`), and `recovery-paused` showed at the end. A healthy rig was
restarted on air repeatedly. `overload-check.sh` still printed PASS, because its rule only checked outputs that
were not overloaded, which says nothing when all six are.

**Cause.** The monitor's lateness input was the card lateness figure: `frameCompleted` in
`DeckLinkOutputBridge.mm` computes `GetFrameCompletionReferenceTimestamp - (hardware clock at playback start +
end of the frame's slot)`, `DeckLinkOutputSink.healthSample()` passed it on as `latenessMs`, and
`OutputHealthMonitor` compared it directly with 100 ms ("lateness > 100 ms and still growing"). The two
timestamps do not share a reference on these sub-devices: the figure is a large constant per output (about
1.25e8 ms, about 3.5 hours, in this run; values around 1.07e8 ms with means from -3.5e6 to +1.4e5 ms in the
8-hour soak), so "over 100 ms" was always true and ordinary jitter made it "still growing". The SDK's own
completion results (`late`, `dropped`, `flushed`) were right throughout: zero on every output in this run and
in the 8-hour soak, and about 100% late in the known failure (four outputs on DL 201-204).

**Fix.**
- `OutputHealthMonitor` classifies from the late + dropped share of the window first (this alone catches the
  known failure). Lateness is only used relatively: the monitor keeps a baseline per output and per playback
  start (`OutputHealthSample.playbackStarts`; a restart after a recovery takes a new start clock, so the
  baseline is taken again) and looks only at how much the lateness grew over the window within that start.
  That growth (over 100 ms) counts only when the same window has late or dropped frames. Thresholds,
  hysteresis and recovery limits are unchanged.
- Reports: the `health:` line prints `relLateness=` and the `driver:` line `lateness rel ...` (relative to the
  first frame after the latest start); the absolute mean stays on the driver line as `abs mean=`.
- `overload-check.sh` takes `OVERLOAD_EXPECT=healthy|overload`. Expect healthy (the default for real DeckLink
  runs): the off run fails on any output marked overloaded; the on run also fails on any recovery or if the
  pacer ever went to the software clock. Expect overload (the default for fakes with a slow output): the on
  run needs at least one output overloaded and the loop at rate. `scripts/test-overload-check.sh` checks the
  verdicts against stand-in logs, including one reconstructed from this Studio report (FAIL now; PASS before).

**Rule from now on:** the lateness figure is only ever used relatively (its change within one playback start).
Never compare an absolute lateness with a threshold; the absolute value carries an unknown clock offset.

**Checks on the MacBook after the fix** (release build, fake outputs, `--depth 6 --realtime --warmup 5`):

| | Before the fix | After the fix |
|---|---|---|
| Fake overload, 4 fakes, slow x1.2 on output 1, 30 s, handling off | output 1 overloaded, late=1500 of 1501, lateness +5832.6 ms; outputs 2-4 healthy, followerRepeated=301; loop 20.020 ms | output 1 overloaded, late=1500 of 1500, relLateness +5819.5 ms; outputs 2-4 healthy, followerRepeated=299; loop 20.020 ms |
| Same, handling on | output 1 overloaded, recovered 3 times (2 after warm-up, 12 frames), then `recovery-paused`; outputs 2-4 late=0 dropped=0, 0 repeats; loop 16.683 ms; 4 pacer timeouts; old verdict PASS | output 1 overloaded, recovered 3 times (2 after warm-up, 13 frames), then `recovery-paused`; outputs 2-4 late=0 dropped=0, 0 repeats; loop 16.683 ms; 1 pacer timeout; verdict (expect overload) PASS |
| Healthy, 6 fakes, none slow, 120 s, handling off / on | not run before the fix (the fakes measure lateness against their own start, so they never showed the Studio offset) | off: all six healthy late=0 dropped=0, relLateness -0.4 to -0.2 ms, loop 16.683 ms, PASS. on: all six healthy, recovered=0 recoveries=0, relLateness -0.3 to +2.3 ms, no health/overload/pacer events, pacer stayed on output 1 (8 pacer timeouts, 8 software-paced frames), loop 16.684 ms, PASS (expect healthy) |

### Pacer on the software clock on a healthy rig, 2026-12-01

**Finding.** After the false-positive fix, the healthy cabled layout (`--decklink 0,1,2,3,6,7`, six outputs,
1080p59.94, 120 s, handling ON) showed every output `healthy`, `recovered=0`, relative lateness about +1 ms,
late=0 dropped=0, and a render loop at 16.683 ms, but the pacer never followed a card:

    health: ... pacerTimeouts=7282 softwarePacedFrames=7197      (7197 frames rendered)
    lead output: wait mean=15.582ms p99=17.067ms max=17.067ms   (handling off: mean=0.833ms p99=12.0ms max=18.9ms)
    pacer: [screen 1] finished no frame across two missed deadlines ...; passed over for 1.0 s     (about 20 hand-overs)

Every wait on the lead output timed out, so every frame was paced by the monotonic software clock. That holds
16.683 ms, so the loop looked fine, but it is not tied to any card clock: against a card clock that differs by
tens of ppm the queues drift to underrun or overrun within minutes to hours. `overload-check.sh` said "pacer
stayed on the cards" and PASS because it only looked for a `-> the software clock` event, and the fallback to
the software clock here was never an event: it is what a missed wait does.

**Cause.** A missed wait is followed by a frame that is rendered "as a follower" for the lead output, and the
follower rule lets a follower queue up to depth + 1 (`CanvasRunner.swift:226`, `SpikeRunner.swift:307`/`318`
before this change), while the pacer asks for room with "fewer than depth queued" (`DeckLinkOutputBridge.mm:995`,
`buffered < _depth`). One timeout is enough to start it: the lead sits at depth waiting for the start group to
start playback (all six outputs must pre-roll; the bridge waits up to 2 s), its wait times out after one frame
plus 8 ms (`OutputSupervisor.swift:122-124`), the frame is rendered with `pacer: nil`, and the lead, now a
follower, is topped up from depth to depth + 1. Once playback runs, the lead needs TWO completions to get below
depth, which does not fit in one frame plus 8 ms; every wait times out, the frame is rendered on the software
clock, and the follower rule tops the lead up to depth + 1 again. Self-sustaining: pacerTimeouts equals frames,
and the "stalled" rule (two misses without a finished frame) hands the pace to the next output, which gets into
the same state. It was invisible in the earlier 8-hour soak because handling off never treats the lead as a
follower. The start-group timeout is the trigger the simulation reproduces; any single missed wait with the lead at depth
starts the same state, and the Studio run has not been repeated with this fix yet (see the run commands below).
(Checked against the candidates in the brief: the deadline origin is fine, the bound is longer than a
frame, the counter comparison is fine, a true wait is not counted as a timeout.)

**Reproduction (simulation, `PacerTests`).** A discrete-event world with a simulated clock: six card-like outputs
(depth 6; one frame per 16.683 ms phased independently of the render thread, queue held at depth, `waitForRoom`
released by completions, a start group), driven by the same loop as `CanvasRunner` (encode 3 ms, GPU 4 ms, then
submit with the follower rules). With a start group that takes 60 ms:

| | frames in 30 s | pacerTimeouts | softwarePacedFrames |
|---|---|---|---|
| before (old follower rule) | 1798 | 1798 | 1798 |
| after | 3597 (60 s) | 0 | 0 |

(The fake outputs in the app start independently of the render thread and have no start group, so
`--fake-outputs` does not reproduce it.)

**Fix.**
- The output that currently sets the pace is never topped above its target depth (`OutputSupervisor.queueCeiling`,
  used by both runners). A timeout is then a one-frame event: that frame is rendered on the software clock and the
  next wait finds room again. Other outputs still may run one frame ahead.
- Waits of an output that has not started playback yet (`playbackStarts == 0`) are not missed deadlines for the
  first 3 s (`startupGrace`): the card has nothing to complete before the start group starts it.
- Software clock servo. While frames are paced by the software clock, the period is trimmed from the first healthy
  output's own progress: error = frames rendered minus frames that output finished since the episode began (it
  grows by one frame every 167 s at 100 ppm and does not hide behind the queue ceiling), PI controller
  (`OutputSupervisor.servoLocked`: kp 100 ppm per frame, ki 0.5 ppm per frame per second), at most 300 ppm, and it holds
  when the output finishes nothing for 1 s. The health line prints `softwareClockTrim=`. In the simulation, with
  the cards 100 / -100 / 50 / -50 ppm off and every frame on the software clock for one hour: trim settles at
  minus the card's skew, late=0, skipped frames 0; without the servo the same hour underruns (+100 ppm) or skips
  frames (-100 ppm).
- `overload-check.sh`, expect healthy, handling on: FAIL if `softwarePacedFrames` or `pacerTimeouts` is more than
  1% of the frames, or any pacer hand-over / "passed over" event appears. The summary prints frames,
  softwarePacedFrames, pacerTimeouts and hand-overs. `test-overload-check.sh` has the 2026-12-01 Studio numbers as
  a stand-in log (FAIL), the clean log (PASS) and the overload case (PASS in overload mode).

**Checks on the MacBook after this fix** (release build, fake outputs): healthy 6 fakes, 60 s, handling on:
all six healthy, recovered=0, no events, loop 16.683 ms, 2 pacer timeouts / 2 software frames in 3601 frames,
PASS. Fake overload (4 fakes, slow x1.2 on output 1, 30 s): output 1 overloaded and recovered twice, outputs 2-4
late=0 dropped=0, loop 16.683 ms, PASS (expect overload). 10-minute run, 6 fakes in a 2x3 layout, handling on:
footprint 314.5 MB at every report, peak 333 MB, all six healthy, 35,969 frames at 16.683 ms. Package tests:
243 (233 before plus 10 pacer tests).

### Studio run commands (overload handling)

Run the healthy cabled layout FIRST and require `recovered=0`, `softwarePacedFrames` near 0 (a handful from
startup at most; the script fails above 1% of the frames) and `pacerTimeouts` near 0 (under 0.1%) before
trusting the overload case (verdict PASS with expect healthy):

    scripts/overload-check.sh ~/path/to/StageEngine 0,1,2,3,6,7                 # healthy: expect healthy (default), 30 s
    OVERLOAD_SECONDS=120 scripts/overload-check.sh ~/path/to/StageEngine 0,1,2,3,6,7        # the 120 s run
    OVERLOAD_SECONDS=1200 scripts/overload-check.sh ~/path/to/StageEngine 0,1,2,3,6,7       # 20 min: lowestBuffered must not creep down
    OVERLOAD_EXPECT=overload scripts/overload-check.sh ~/path/to/StageEngine 4,5,6,7,0,1   # 4 on DL 201-204 + 2 on DL 101-104

For the healthy run, every output must show `healthy ... recovered=0 recoveries=0` with `relLateness` near 0,
and no `overload:` or `pacer: ... -> the software clock` line. For the overload case, the outputs on DL 201-204
should be marked `overloaded` from the late counter (about 100% late), the two DL 101-104 outputs should stay
clean, and the loop should stay at 16.683 ms. (Four outputs on DL 201-204 fail even with the other card idle; the two extra
outputs are there to exercise the healthy-card check.)
> Superseded (2026-12-01): the earlier wording said they fail only while the other card also runs.

## Not yet tested

- 30 fps 4K clip, SmartView judder with 25 fps content, and the loop restart seam.
- Soak with real service load (ProPresenter/CueME running alongside), and one longer than 4 hours.
- SDI input over 30+ minutes (drift interval), and a real camera or ProPresenter feed instead of a loopback.
- Phase offset between cards: film both counters in slow motion (the 12-bit frame counter at the bottom left of each screen).
- Genlock / reference input.
- The 720p59.94 bare case. `scripts/bare-matrix.sh` runs seven cases, not the eight in the plan
  (`prompts/03-bare-card-output-test.md`, which lists `--bare-rate 720p5994`). The flag exists only in that
  prompt, not in the source: `Apps/StageEngine/main.swift` accepts `5994`, `2997`, `30`, and the built binary
  printed `--bare-rate needs one of: 5994, 2997, 30`. No 720p result exists.
- A slot swap with the chassis powered off, to tell whether the DL 201-204 / DL 101-104 difference follows the
  card or the slot.
