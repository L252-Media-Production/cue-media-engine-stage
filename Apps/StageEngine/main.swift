import Dispatch
import Foundation
import Engine
import Metal

// StageEngine: the output process.
//
// Usage:
//   StageEngine [--seconds N]                      time a bare 60 Hz clock (no video, no GPU)
//   StageEngine --list-decklink                    list the DeckLink devices the driver sees
//   StageEngine --ndi-list [--wait N]              list NDI sources on the network
//
//   Input (pick one):   --video FILE               a looping video file
//                       --ndi-in TEXT [--ndi-raw]  the NDI source whose name contains TEXT
//                                                  (frame-synced to our output; --ndi-raw skips that)
//                       --sdi-in INDEX             capture SDI on a DeckLink connector set to Input
//                                                  (1080p, 4:2:2); --sdi-buffer N frames of jitter queue (default 2)
//   Output rate:        --frame-rate 5994|2997|30  (default 5994) one rate for every output of the run (1080p59.94,
//                       1080p29.97, 1080p30). Canvas and spike paths; --bare-outputs has --bare-rate.
//   Output (any mix):   --decklink INDEX[,INDEX..] SDI outputs, 1080p (rate: --frame-rate); the first sets the pace
//                       --ndi-send NAME            send an NDI stream called NAME
//                       --fake-outputs N           N software outputs paced like SDI cards (no hardware;
//                                                  use in place of --decklink, here or with --canvas)
//                       --fake-slow-factor F       with --fake-slow-outputs: those fakes show a frame every
//                                                  F frame times (1.2 = 20% slower than real time; default 1.0)
//                       --fake-slow-outputs I,J    which fakes are slow, 0-based (0 = the first output)
//   With no output the frames are discarded (a pure render-loop test).
//   --realtime                                     real-time scheduling for the render thread (fewer late ticks)
//
//   Canvas test:  --canvas WxH (--decklink A,B,C | --fake-outputs N) [--screens "x,y,w,h;x,y,w,h;..."] [--video FILE] [--no-pattern]
//                 [--screen-text] [--no-master 2,3]
//     Renders one big canvas (for example 5760x1080 or 6000x1920) and sends a 1920x1080 screen cut from it
//     to every SDI output (the first output sets the pace). Without --screens the screens sit side by side
//     from the left edge. A test pattern (grid, numbered borders, frame counters, a bar sweeping across the
//     whole canvas) is drawn over the optional --video, which is scaled to cover the canvas (the master).
//     --screen-text gives every screen its own text layer (on top of the master); --no-master 2 switches
//     the master off on screen 2, so it shows only its own layers.
//
//   Options: --seconds N  --warmup N  --depth N (SDI queue, default 4)  --report-every N
//            --overload-handling on|off   on (default): an output that falls behind is recovered (queue
//                                         flushed, playback restarted) and stops pacing the render loop;
//                                         off: the first output paces the loop and nothing is recovered,
//                                         as before. Either way the report prints a "health:" line.
//
//   DeckLink experiments (four outputs on one card; defaults are today's behaviour):
//     --decklink-frames wrap|create|alloc   how frames reach the card: wrap the compositor's buffer (default),
//                                           copy into frames from CreateVideoFrame, or the same with our own
//                                           never-freed IDeckLinkMemoryAllocator buffers
//     --decklink-start independent|together each output starts playback on its own once its queue is full
//                                           (default), or all are pre-rolled and started back to back
//
//   Bare output test (no compositor, video or render loop; NOT engine numbers):
//     --bare-outputs INDEX[,INDEX..]  [--bare-format 2vuy|v210] [--bare-rate 5994|2997|30]
//                    [--bare-drive callbacks|leader] [--depth N (default 6)] [--seconds S] [--warmup W] [--report-every R]
//     Each output plays 24 pre-made CreateVideoFrame frames (a stepping bar). callbacks: every output schedules
//     from its own completion callback (SDK sample pattern). leader: one thread paced by the first output feeds
//     all of them (the engine's shape). Ends with "bare: PASS" or "bare: FAIL"; prints "SKIP: ..." if the
//     card does not support the mode/format.
//
// In Xcode, set arguments under Product > Scheme > Edit Scheme > Run > Arguments.

// Xcode's console is a pipe, so stdout would otherwise be block-buffered and show nothing until exit.
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())

func value(after flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

let seconds = value(after: "--seconds").flatMap(Double.init) ?? 10.0
let warmup = value(after: "--warmup").flatMap(Double.init) ?? 2.0
let reportEvery = value(after: "--report-every").flatMap(Double.init) ?? 0
RealtimeThread.enabled = arguments.contains("--realtime")   // real-time scheduling for the render thread

/// `--frame-rate 5994|2997|30` (default 5994): the output rate of every output in the run (DeckLink, NDI and
/// fake). One rate per run; mixed rates are not supported. Not used by `--bare-outputs` (that has `--bare-rate`).
func outputFrameRate() -> OutputFrameRate {
    guard arguments.contains("--frame-rate") else { return .default }
    guard let text = value(after: "--frame-rate"), let rate = OutputFrameRate(token: text) else {
        print("--frame-rate needs one of: \(OutputFrameRate.allCases.map(\.token).joined(separator: ", ")) (59.94, 29.97, 30)")
        exit(1)
    }
    return rate
}

/// `--fake-outputs N`: N software paced outputs instead of DeckLink cards (nil when not given).
func fakeOutputCount() -> Int? {
    guard arguments.contains("--fake-outputs") else { return nil }
    guard let n = value(after: "--fake-outputs").flatMap(Int.init), (1...16).contains(n) else {
        print("--fake-outputs needs a number of outputs from 1 to 16, for example --fake-outputs 6")
        exit(1)
    }
    return n
}

/// `--fake-outputs N` with `--fake-slow-factor F --fake-slow-outputs I,J`: N fakes, the listed ones
/// (0-based) slowed down by F. Exits with a message on bad values.
func makeFakeOutputs(count: Int, depth: Int, rate: OutputFrameRate) -> [FakePacedOutputSink] {
    var factor = 1.0
    if arguments.contains("--fake-slow-factor") {
        guard let f = value(after: "--fake-slow-factor").flatMap(Double.init), f >= 0.5, f <= 4 else {
            print("--fake-slow-factor needs a number from 0.5 to 4, for example 1.2")
            exit(1)
        }
        factor = f
    }
    var slow = Set<Int>()
    if arguments.contains("--fake-slow-outputs") {
        let text = value(after: "--fake-slow-outputs") ?? ""
        let list = text.split(separator: ",").compactMap { Int($0) }
        guard !list.isEmpty, list.count == text.split(separator: ",").count, list.allSatisfy({ (0..<count).contains($0) }) else {
            print("--fake-slow-outputs needs output numbers from 0 to \(count - 1), for example 0 or 0,2")
            exit(1)
        }
        slow = Set(list)
    }
    return (0..<count).map { i in
        FakePacedOutputSink(index: i + 1, depth: depth, slowFactor: slow.contains(i) ? factor : 1.0, rate: rate)
    }
}

/// The slow-fake flags only apply to --fake-outputs.
func rejectFakeSlowFlagsWithoutFakes() {
    for flag in ["--fake-slow-factor", "--fake-slow-outputs"] where arguments.contains(flag) {
        print("\(flag) applies to --fake-outputs only.")
        exit(1)
    }
}

/// `--overload-handling on|off` (default on). See `OverloadOptions`.
func overloadOptions() -> OverloadOptions {
    var options = OverloadOptions()
    guard arguments.contains("--overload-handling") else { return options }
    switch value(after: "--overload-handling") {
    case "on": options.enabled = true
    case "off": options.enabled = false
    default:
        print("--overload-handling needs on or off")
        exit(1)
    }
    return options
}

/// `--decklink-frames wrap|create|alloc` (default wrap). See `DLFrameMode` in DeckLinkOutputBridge.h.
func decklinkFrameMode() -> DLFrameMode {
    guard arguments.contains("--decklink-frames") else { return .wrap }
    switch value(after: "--decklink-frames") {
    case "wrap": return .wrap
    case "create": return .create
    case "alloc": return .alloc
    default:
        print("--decklink-frames needs wrap, create or alloc")
        exit(1)
    }
}

/// The experiment flags only apply to real DeckLink outputs.
func rejectDeckLinkFlagsWithFakes() {
    for flag in ["--decklink-frames", "--decklink-start"] where arguments.contains(flag) {
        print("\(flag) applies to --decklink outputs only, not --fake-outputs.")
        exit(1)
    }
}

/// `--decklink-start independent|together` (default independent): a shared start group, or nil.
func decklinkStartGroup() -> DLStartGroup? {
    guard arguments.contains("--decklink-start") else { return nil }
    switch value(after: "--decklink-start") {
    case "independent": return nil
    case "together": return DLStartGroup()
    default:
        print("--decklink-start needs independent or together")
        exit(1)
    }
}

func frameModeName(_ mode: DLFrameMode) -> String {
    switch mode {
    case .wrap: return "wrap"
    case .create: return "create"
    case .alloc: return "alloc"
    @unknown default: return "?"
    }
}

if arguments.contains("--bare-outputs") {
    guard let indexText = value(after: "--bare-outputs") else {
        print("--bare-outputs needs device numbers, for example 4,5,6,7 (see --list-decklink)")
        exit(1)
    }
    let indexes = indexText.split(separator: ",").compactMap { Int($0) }
    guard !indexes.isEmpty, indexes.count == indexText.split(separator: ",").count, Set(indexes).count == indexes.count else {
        print("--bare-outputs needs distinct device numbers, for example 4,5,6,7 (see --list-decklink)")
        exit(1)
    }
    func choice(_ flag: String, _ allowed: [String], _ fallback: String) -> String {
        guard arguments.contains(flag) else { return fallback }
        guard let v = value(after: flag), allowed.contains(v) else {
            print("\(flag) needs one of: \(allowed.joined(separator: ", "))")
            exit(1)
        }
        return v
    }
    if arguments.contains("--frame-rate") {
        print("--frame-rate does not apply to --bare-outputs; use --bare-rate 5994|2997|30.")
        exit(1)
    }
    let options = BareOutputOptions()
    options.indexes = indexes.map { NSNumber(value: $0) }
    options.format = choice("--bare-format", ["2vuy", "v210"], "2vuy")
    options.rate = choice("--bare-rate", ["5994", "2997", "30"], "5994")
    options.leaderDrive = choice("--bare-drive", ["callbacks", "leader"], "callbacks") == "leader"
    options.depth = value(after: "--depth").flatMap(Int.init) ?? 6
    options.seconds = seconds
    options.warmup = warmup
    options.reportEvery = reportEvery
    exit(BareOutputTest.run(with: options))
}

if arguments.contains("--list-decklink") {
    let devices = DeckLinkOutputBridge.listDevices()
    if devices.isEmpty {
        print("No DeckLink devices found. Is Blackmagic Desktop Video installed, the chassis connected,")
        print("and the SDK present in vendor/DeckLinkSDK/include when this was built?")
    }
    for d in devices {
        print("[\(d.index)] \(d.displayName)  (\(d.modelName))  output=\(d.canOutput ? "yes" : "no")  input=\(d.canInput ? "yes" : "no")  1080p59.94 YUV=\(d.supports1080p5994 ? "yes" : "no")  1080p29.97 YUV=\(d.supports1080p2997 ? "yes" : "no")  1080p30 YUV=\(d.supports1080p30 ? "yes" : "no")  formats[\(d.ioSupport)]  queryResult=\(d.outputQueryResult)")
    }
    exit(0)
}

if arguments.contains("--ndi-list") {
    do {
        try NDIRuntime.prepare()
    } catch {
        print("NDI unavailable: \(error.localizedDescription)")
        exit(1)
    }
    let wait = value(after: "--wait").flatMap(Double.init) ?? 5.0
    print("Looking for NDI sources for up to \(Int(wait)) s ...")
    let sources = NDIRuntime.findSourcesWaiting(wait)
    if sources.isEmpty { print("No NDI sources found. Is the sender running and on the same network?") }
    for source in sources { print("  \(source.name)   [\(source.address)]") }
    exit(0)
}

if let canvasText = value(after: "--canvas") {
    do {
        let parts = canvasText.lowercased().split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2, parts[0] >= 64, parts[1] >= 64, parts[0] <= 16384, parts[1] <= 16384 else {
            print("--canvas needs a size such as 5760x1080 or 6000x1920")
            exit(1)
        }
        let canvasW = parts[0], canvasH = parts[1]
        // Outputs: real DeckLink connectors, or software fakes that run the same paced loop with no card.
        var indexes: [Int] = []
        let fakeCount = fakeOutputCount()
        if let fakeCount {
            guard value(after: "--decklink") == nil else {
                print("Pass --decklink or --fake-outputs, not both.")
                exit(1)
            }
            indexes = Array(0..<fakeCount)
        } else {
            guard let indexText = value(after: "--decklink") else {
                print("--canvas needs --decklink with one index per screen (for example --decklink 4,0),")
                print("or --fake-outputs N to run without DeckLink hardware.")
                exit(1)
            }
            indexes = indexText.split(separator: ",").compactMap { Int($0) }
            guard !indexes.isEmpty, indexes.count == indexText.split(separator: ",").count else {
                print("--decklink needs device numbers, for example 4,0 (see --list-decklink)")
                exit(1)
            }
        }

        var screens: [ScreenRegion] = []
        if let text = value(after: "--screens") {
            for entry in text.split(separator: ";") {
                let n = entry.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                guard n.count == 4, n[2] > 0, n[3] > 0, n[0] >= 0, n[1] >= 0,
                      n[0] + n[2] <= canvasW, n[1] + n[3] <= canvasH else {
                    print("Bad screen \"\(entry)\": use x,y,w,h inside the \(canvasW)x\(canvasH) canvas")
                    exit(1)
                }
                screens.append(ScreenRegion(x: n[0], y: n[1], width: n[2], height: n[3]))
            }
        } else {
            for i in 0..<indexes.count {
                guard (i + 1) * 1920 <= canvasW, 1080 <= canvasH else {
                    print("The \(canvasW)x\(canvasH) canvas has no room for \(indexes.count) screens of 1920x1080 side by side. Pass --screens.")
                    exit(1)
                }
                screens.append(ScreenRegion(x: i * 1920, y: 0, width: 1920, height: 1080))
            }
        }
        guard screens.count == indexes.count else {
            print("\(screens.count) screens but \(indexes.count) outputs: they must match.")
            exit(1)
        }

        // Master composition: an optional video covering the whole canvas, and the test pattern.
        var master: [CompositionLayer] = []
        if let videoPath = value(after: "--video") {
            guard FileManager.default.isReadableFile(atPath: videoPath) else {
                print("Cannot open \(videoPath) (see the note about protected folders in the usage text).")
                exit(1)
            }
            let video = try await VideoLoopSource.open(url: URL(fileURLWithPath: videoPath))
            master.append(CompositionLayer(name: "Background", content: .video(video), fit: .cover))
        }
        if !arguments.contains("--no-pattern") {
            master.append(CompositionLayer(name: "Test pattern", content: .pattern))
        }

        // One composition per screen. --no-master 2,3 turns the master off on those screens (1-based);
        // --screen-text adds a text layer to every screen that shows the screen number and time.
        let noMaster = Set((value(after: "--no-master") ?? "").split(separator: ",").compactMap { Int($0) })
        let wantText = arguments.contains("--screen-text")
        let device = MTLCreateSystemDefaultDevice()
        var screenTexts: [TextLayer] = []
        var screenComps: [ScreenComposition] = []
        for (i, region) in screens.enumerated() {
            var layers: [CompositionLayer] = []
            if wantText, let device {
                let text = try TextLayer(device: device, width: region.width, height: region.height)
                screenTexts.append(text)
                layers.append(CompositionLayer(name: "Slides", content: .text(text)))
            }
            screenComps.append(ScreenComposition(name: "Screen \(i + 1)", region: region,
                                                 showMaster: !noMaster.contains(i + 1), layers: layers))
        }

        let depth = value(after: "--depth").flatMap(Int.init) ?? 6
        let frameRate = outputFrameRate()
        var sinks: [PacedOutputSink] = []
        if fakeCount != nil {
            rejectDeckLinkFlagsWithFakes()
            sinks = makeFakeOutputs(count: indexes.count, depth: depth, rate: frameRate)
        } else {
            rejectFakeSlowFlagsWithoutFakes()
            let frameMode = decklinkFrameMode()
            let startGroup = decklinkStartGroup()
            print("decklink experiment: frames=\(frameModeName(frameMode)) start=\(startGroup == nil ? "independent" : "together")")
            for index in indexes {
                // Checks the card supports the rate (8-bit YUV) before anything is started; the error names it.
                sinks.append(try DeckLinkOutputSink(deviceIndex: index, depth: depth, frameMode: frameMode,
                                                    startGroup: startGroup, rate: frameRate))
            }
        }

        let runner = try CanvasRunner(canvasWidth: canvasW, canvasHeight: canvasH, master: master,
                                      screens: screenComps, sinks: sinks, overload: overloadOptions())
        if !screenTexts.isEmpty {
            let texts = screenTexts
            runner.willRender = { _, t in
                for (i, text) in texts.enumerated() {
                    text.update([TextLine(text: "SCREEN \(i + 1)", fontSize: 140, centerYFromTop: 480),
                                 TextLine(text: "t = \(Int(t)) s", fontSize: 64, centerYFromTop: 620)])
                }
            }
        }
        print("StageEngine canvas: \(canvasW)x\(canvasH) (\(String(format: "%.1f", Double(canvasW * canvasH) / 1_000_000)) MP), background: \(value(after: "--video") ?? "none")")
        if fakeCount != nil { print("  fake outputs (no hardware): output numbers are NOT card results") }
        for (i, screen) in screenComps.enumerated() {
            print("  screen \(i + 1): \(screen.region) -> \(sinks[i].name)" + (screen.showMaster ? "" : "  (master off)"))
        }
        print("  output frame rate: \(frameRate.displayName) (--frame-rate \(frameRate.token)), \(String(format: "%.3f", frameRate.frameMs)) ms per frame")
        print("  \(seconds) s (after \(warmup) s warm-up)")
        let report = try runner.run(seconds: seconds, warmup: warmup, reportEvery: reportEvery)
        print(report)
    } catch {
        print("StageEngine canvas failed: \(error.localizedDescription)")
        print("  (\(error))")
        exit(1)
    }
    exit(0)
}

let hasInput = arguments.contains("--video") || arguments.contains("--ndi-in") || arguments.contains("--sdi-in")

if hasInput {
    do {
        // Input
        let source: FrameSource
        var ndiInput: NDIFrameSource?
        var sdiInput: SDIFrameSource?
        var inputLabel: String
        if let indexText = value(after: "--sdi-in") {
            guard let index = Int(indexText) else {
                print("--sdi-in needs a device number (see --list-decklink, input=yes)")
                exit(1)
            }
            let sdi = try SDIFrameSource(deviceIndex: index, buffer: value(after: "--sdi-buffer").flatMap(Int.init) ?? 2)
            sdiInput = sdi
            source = sdi
            inputLabel = "SDI in: \(sdi.deviceName) (index \(index))"
        } else if let text = value(after: "--ndi-in") {
            let ndi = try NDIFrameSource(sourceContaining: text, waitSeconds: 10,
                                         frameSync: !arguments.contains("--ndi-raw"))
            ndiInput = ndi
            source = ndi
            inputLabel = "NDI in: \(ndi.sourceName)" + (ndi.frameSync ? " (frame-synced)" : " (raw)")
        } else {
            let videoPath = value(after: "--video") ?? ""
            guard FileManager.default.isReadableFile(atPath: videoPath),
                  let probe = FileHandle(forReadingAtPath: videoPath) else {
                print("""
                Cannot open \(videoPath).
                If the file exists, macOS is probably blocking access to this folder (Downloads, Desktop and
                Documents are protected). Copy the video to a folder such as ~/Projects/L252/stage-test-media
                and pass that path.
                """)
                exit(1)
            }
            try? probe.close()
            source = try await VideoLoopSource.open(url: URL(fileURLWithPath: videoPath))
            inputLabel = videoPath
        }

        // Outputs: SDI first (it sets the pace), then NDI as a follower. NDI alone is clocked by NDI.
        let frameRate = outputFrameRate()
        if sdiInput != nil && frameRate != .fps5994 {
            print("note: SDI input is captured at 1080p59.94 and is not re-timed: at \(frameRate.displayName) the output takes one input frame per output frame and the rest are skipped (about half; see \"skipped input frames\" in the sdi line).")
        }
        var hardware: [PacedOutputSink] = []
        if let fakeCount = fakeOutputCount() {
            guard value(after: "--decklink") == nil else {
                print("Pass --decklink or --fake-outputs, not both.")
                exit(1)
            }
            rejectDeckLinkFlagsWithFakes()
            let depth = value(after: "--depth").flatMap(Int.init) ?? 4
            hardware = makeFakeOutputs(count: fakeCount, depth: depth, rate: frameRate)
        } else if let indexText = value(after: "--decklink") {
            rejectFakeSlowFlagsWithoutFakes()
            let indexes = indexText.split(separator: ",").compactMap { Int($0) }
            guard !indexes.isEmpty, indexes.count == indexText.split(separator: ",").count else {
                print("--decklink needs device numbers, for example 4 or 4,6 (see --list-decklink)")
                exit(1)
            }
            let depth = value(after: "--depth").flatMap(Int.init) ?? 4
            let frameMode = decklinkFrameMode()
            let startGroup = decklinkStartGroup()
            print("decklink experiment: frames=\(frameModeName(frameMode)) start=\(startGroup == nil ? "independent" : "together")")
            for index in indexes {
                hardware.append(try DeckLinkOutputSink(deviceIndex: index, depth: depth, frameMode: frameMode,
                                                       startGroup: startGroup, rate: frameRate))
            }
        }
        if let ndiName = value(after: "--ndi-send") {
            hardware.append(try NDIOutputSink(name: ndiName, clocked: hardware.isEmpty, rate: frameRate))
        }

        let primary: OutputSink = hardware.first ?? NullOutputSink(name: "null", targetFPS: 60)
        if hardware.isEmpty && arguments.contains("--frame-rate") {
            print("--frame-rate needs outputs (--decklink, --fake-outputs or --ndi-send); with none, the run uses a 60 Hz software timer.")
            exit(1)
        }
        let followers = Array(hardware.dropFirst())
        let runner = try SpikeRunner(source: source, output: primary, followers: followers, targetFPS: frameRate.framesPerSecond,
                                     overload: overloadOptions())

        print("StageEngine spike: \(inputLabel)")
        if hardware.contains(where: { $0 is FakePacedOutputSink }) {
            print("  fake outputs (no hardware): output numbers are NOT card results")
        }
        print("  output: \(primary.name)" + followers.map { ", \($0.name)" }.joined())
        print("  output frame rate: \(frameRate.displayName) (--frame-rate \(frameRate.token)), \(String(format: "%.3f", frameRate.frameMs)) ms per frame")
        print("  \(seconds) s (after \(warmup) s warm-up), 1920x1080")
        let report = try runner.run(seconds: seconds, warmup: warmup, reportEvery: reportEvery)
        print(report)
        if let sdi = sdiInput {
            print("sdi input  : \(sdi.captureSummary)")
            print("sdi cadence: \(sdi.cadenceSummary)")
            print("sdi        : \(sdi.conversionSummary)")
            print("sdi latency: \(sdi.stampSummary)")
        }
        if let ndi = ndiInput {
            print("ndi input  : \(ndi.sourceName) \(ndi.resolution), frames received=\(ndi.framesReceived)")
            print("ndi cadence: \(ndi.cadenceSummary)")
        }
    } catch {
        print("StageEngine spike failed: \(error.localizedDescription)")
        print("  (\(error))")
        exit(1)
    }
} else {
    if arguments.contains("--frame-rate") {
        print("--frame-rate needs outputs (--decklink, --fake-outputs or --ndi-send) with --canvas or an input.")
        exit(1)
    }
    let logger = FrameTimingLogger(targetFPS: 60)
    let queue = DispatchQueue(label: "stage.engine.clock", qos: .userInteractive)
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .nanoseconds(0))
    timer.setEventHandler { logger.recordFrame() }
    timer.resume()

    print("StageEngine: timing a bare 60 Hz clock for \(seconds) s ...")
    try? await Task.sleep(for: .seconds(seconds))
    timer.cancel()
    print(logger.summary())
}
