import SwiftUI
import StageKit

/// The operator (run) view (Main.dc.html): service on the left and the slide grid beside it, the bottom panel under
/// both, the right column (one monitor, Previous / Next, Clear, Audio / Message / Timer) and the status bar.
/// Reads `StageState` only; every control sends a `Command` through the store.
struct OperatorView: View {
    let store: StageStore
    /// Shared with the menu bar (Service > Go Live acts on the selected item).
    @Bindable var ui: OperatorUIState
    let studios: StudioController
    @Environment(\.theme) private var theme
    @Environment(\.openWindow) private var openWindow
    /// Panel sizes, on this machine (`PanelSizes`). View > Reset Panel Sizes writes the same keys.
    @AppStorage private var serviceWidth: Double
    @AppStorage private var rightWidth: Double
    @AppStorage private var bottomHeight: Double
    /// Where every `@AppStorage` under this view reads and writes (`defaultAppStorage`): the app's defaults, or a test's.
    private let layoutDefaults: UserDefaults

    /// `layoutDefaults` is where the panel sizes are kept: the app's defaults, or a scratch suite in tests.
    init(store: StageStore, ui: OperatorUIState, studios: StudioController, layoutDefaults: UserDefaults = .standard) {
        self.store = store
        self.ui = ui
        self.studios = studios
        self.layoutDefaults = layoutDefaults
        let d = PanelSizes.defaults
        _serviceWidth = AppStorage(wrappedValue: Double(d.service), StorageKeys.servicePanelWidth, store: layoutDefaults)
        _rightWidth = AppStorage(wrappedValue: Double(d.right), StorageKeys.rightColumnWidth, store: layoutDefaults)
        _bottomHeight = AppStorage(wrappedValue: Double(d.bottom), StorageKeys.bottomPanelHeight, store: layoutDefaults)
    }

    private var storedSizes: PanelSizes {
        PanelSizes(service: serviceWidth, right: rightWidth, bottom: bottomHeight)
    }

    private func keep(_ sizes: PanelSizes) {
        serviceWidth = sizes.service
        rightWidth = sizes.right
        bottomHeight = sizes.bottom
    }

    /// Which service item the slide grid shows; not engine state.
    private var selection: Item.ID? {
        get { ui.selection }
        nonmutating set { ui.selection = newValue }
    }

    private var state: StageState { store.state }
    /// The operator view's height (the bottom panel may take 60 % of it).
    @State private var windowHeight: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            if let notice = studios.visibleNotice {
                NoticeBar(text: notice) {
                    if studios.studios.notice == notice { studios.studios.notice = nil } else { studios.notice = nil }
                }
                Divider()
            }
            GeometryReader { area in
                let w = area.size.width, h = area.size.height, window = windowHeight
                let sizes = storedSizes.fitted(width: w, height: h, windowHeight: window)
                HStack(spacing: 0) {
                    // Main.dc.html L44: service and slide grid, the bottom panel under both; the right column beside them.
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            ServicePanel(state: state, studio: studios.studios.studio, relink: studios.relinkReport, ui: ui) { id in
                                store.send(.go(itemID: id, slideIndex: 0))
                            } addSection: { name, item in
                                studios.addSection(named: name, above: item)
                            } addMedia: { id in
                                studios.addMediaToService(id)
                            }
                            .frame(width: sizes.service)
                            PanelDivider(axis: .vertical, value: sizes.service, direction: 1, label: "Service panel width") {
                                keep(sizes.setting(.service, to: $0, width: w, height: h, windowHeight: window))
                            } reset: { keep(sizes.resetting(.service)) }
                            SlideGrid(state: state, studio: studios.studios.studio, item: state.item(selection)) { item, index in
                                store.send(.go(itemID: item.id, slideIndex: index))
                            }
                        }
                        PanelDivider(axis: .horizontal, value: sizes.bottom, direction: -1, label: "Bottom panel height") {
                            keep(sizes.setting(.bottom, to: $0, width: w, height: h, windowHeight: window))
                        } reset: { keep(sizes.resetting(.bottom)) }
                        BottomPanel(state: state, send: store.send, studios: studios, ui: ui)
                            .frame(height: sizes.bottom, alignment: .top)
                    }
                    PanelDivider(axis: .vertical, value: sizes.right, direction: -1, label: "Right column width") {
                        keep(sizes.setting(.right, to: $0, width: w, height: h, windowHeight: window))
                    } reset: { keep(sizes.resetting(.right)) }
                    RightColumn(state: state, ui: ui, studios: studios, send: store.send)
                        .frame(width: sizes.right)
                }
            }
            Divider()
            StatusBar(state: state, lastEvent: store.lastEvent, send: store.send)
        }
        .background(theme.background)
        .foregroundStyle(theme.textPrimary)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { windowHeight = $0 }
        // When a different item goes live (Next across items, Go from elsewhere), the grid follows it; also when the
        // view appears with something already live.
        .onChange(of: state.primaryLive?.itemID, initial: true) { _, itemID in
            if let itemID { selection = itemID }
        }
        // Nothing picked yet (first snapshot of a service): show the item Next would start with.
        .onChange(of: state.service?.id, initial: true) { _, _ in
            if selection == nil { selection = state.primaryLive?.itemID ?? state.nextSlide?.itemID }
        }
        .sheet(isPresented: $ui.showOutputSetup) {
            OutputSetupSheet(store: store).modifier(Themed())
        }
        .sheet(isPresented: $ui.showRelink) {
            RelinkSheet(studios: studios).modifier(Themed())
        }
        .sheet(isPresented: $ui.showNewCollection) {
            NewCollectionSheet { name in studios.addCollection(named: name) }.modifier(Themed())
        }
        .sheet(item: $ui.binDialog) { dialog in
            BinDialogSheet(dialog: dialog, studios: studios, ui: ui).modifier(Themed())
        }
        .sheet(item: $ui.messageEditor) { target in
            MessageEditorSheet(state: store.state, save: studios.saveMessage, send: store.send,
                               model: MessageEditorModel(target: target, messages: studios.studios.studio?.messages ?? []))
                .modifier(Themed())
        }
        .sheet(item: $ui.timerEditor) { target in
            TimerEditorSheet(save: studios.saveTimer,
                             model: TimerEditorModel(target: target, timers: studios.studios.studio?.timers ?? []))
                .modifier(Themed())
        }
        .background(ShortcutGuardWindowMarker(role: .operator))
        .environment(\.editSong, { id, slide in SongEditorScene.open(id, slide: slide, studios: studios, with: openWindow) })
        .navigationTitle(studios.title)
        .onChange(of: ui.isModalOpen, initial: true) { _, open in ShortcutGuard.isModalOpen = open }
        .defaultAppStorage(layoutDefaults)
    }
}

// MARK: Monitor parts

/// The empty state of a monitor: a grey, dashed panel, deliberately unlike the black of a blackout or a live slide.
struct NothingLive: View {
    let text: String
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            theme.surfaceRaised
            RoundedRectangle(cornerRadius: ThemeTokens.radius)
                .strokeBorder(theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .padding(ThemeTokens.spacingXS)
            Text(text)
                .font(ThemeTokens.mono(11, weight: .medium))
                .foregroundStyle(theme.textSecondary)
        }
    }
}

struct SlideText: View {
    let lines: [String]
    let size: CGFloat

    var body: some View {
        VStack(spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
            }
        }
        .font(.system(size: size, weight: .semibold))
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.6)
        .padding(ThemeTokens.spacingS)
    }
}

// MARK: Slide grid

/// The slide grid (Main.dc.html L94–L125): header, then the item's slides in titled groups, four columns.
private struct SlideGrid: View {
    let state: StageState
    let studio: Studio?
    let item: Item?
    let go: (Item, Int) -> Void
    @Environment(\.theme) private var theme
    @Environment(\.editSong) private var editSong
    /// The card with keyboard focus is the selected one (accent border); a click takes a slide live.
    @FocusState private var focusedSlide: Slide.ID?

    private let columns = Array(repeating: GridItem(.flexible(minimum: 40), spacing: SlideGridLayout.spacing), count: SlideGridLayout.columns)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SlideGridHeader(model: SlideGridHeaderModel(item: item, studio: studio))
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.background)
    }

    @ViewBuilder private var content: some View {
        if let item {
            let slides = state.slides[item.id] ?? []
            if slides.isEmpty {
                EmptyMessage(text: emptyText(for: item))
            } else {
                grid(item: item, slides: slides)
            }
        } else {
            EmptyMessage(text: "Select an item in the service to see its slides")
        }
    }

    private func grid(item: Item, slides: [Slide]) -> some View {
        let live = state.primaryLive?.itemID == item.id ? state.primaryLive?.slideIndex : nil
        let song = SlideGridHeaderModel(item: item, studio: studio).song
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: SlideGridLayout.groupSpacing) {
                    ForEach(SlideGrouping.groups(slides)) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                SectionLabel(text: group.title)
                                Text("· \(group.count)").font(ThemeTokens.mono(11)).foregroundStyle(theme.textSecondary)
                                    .accessibilityLabel(group.count == 1 ? "1 slide" : "\(group.count) slides")
                            }
                            .accessibilityElement(children: .combine)
                            LazyVGrid(columns: columns, spacing: SlideGridLayout.spacing) {
                                ForEach(Array(group.slides.enumerated()), id: \.element.id) { offset, slide in
                                    let index = group.firstIndex + offset
                                    SlideCard(number: index + 1, slide: slide, isLive: index == live,
                                              isSelected: focusedSlide == slide.id,
                                              groupColor: song.flatMap { SongLyrics.group(of: slide.id, in: $0)?.color },
                                              edit: editAction(item: item, slide: slide)) {
                                        go(item, index)
                                    }
                                    .focused($focusedSlide, equals: slide.id)
                                    .id(slide.id)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, SlideGridLayout.verticalPadding)
                .padding(.horizontal, SlideGridLayout.horizontalPadding)
            }
            .onAppear { reveal(live, in: slides, proxy, animated: false) }
            .onChange(of: state.primaryLive?.slideID) { _, _ in reveal(live, in: slides, proxy, animated: true) }
        }
        // A new grid per item, so `onAppear` scrolls to the live slide when the item changes.
        .id(item.id)
    }

    /// A song's slide card opens the Song editor on that slide.
    private func editAction(item: Item, slide: Slide) -> (() -> Void)? {
        guard case let .song(song) = item.content, let editSong else { return nil }
        return { editSong(song, slide.id) }
    }

    private func reveal(_ index: Int?, in slides: [Slide], _ proxy: ScrollViewProxy, animated: Bool) {
        guard let index, slides.indices.contains(index) else { return }
        let id = slides[index].id
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id) }
        } else {
            proxy.scrollTo(id)
        }
    }

    private func emptyText(for item: Item) -> String {
        switch item.content {
        case .song: "This song has no slides"
        case .media: "Media item: no slides. Double-click it in the service to play it"
        case .blank: "Blank item: no slides"
        }
    }
}

/// Title 15/700, file chips, "Send to ▾" and "Edit ✎" (Main.dc.html L95–L104).
private struct SlideGridHeader: View {
    let model: SlideGridHeaderModel
    @Environment(\.editSong) private var editSong
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            Text(model.title)
                .font(.system(size: ThemeTokens.textTitle, weight: .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            ForEach(model.chips, id: \.self) { chip in
                Text(chip)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(theme.surfaceRaised, in: Capsule())
                    .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                    .accessibilityLabel("File: \(chip)")
            }
            Spacer(minLength: 8)
            Button {} label: {
                HStack(spacing: 6) {
                    Text("Send to").foregroundStyle(theme.textSecondary)
                    Text(SlideGridHeaderModel.sendToTitle).fontWeight(.semibold).foregroundStyle(theme.textPrimary)
                    Text("▾").foregroundStyle(theme.textSecondary)
                }
                .font(.system(size: ThemeTokens.textBody))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(theme.surfaceRaised, in: RoundedRectangle(cornerRadius: ThemeTokens.radius))
                .overlay(RoundedRectangle(cornerRadius: ThemeTokens.radius).stroke(theme.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(true)
            .opacity(0.5)
            .help(SlideGridHeaderModel.sendToHelp)
            .accessibilityLabel("Send to \(SlideGridHeaderModel.sendToTitle)")
            if model.showsEdit {
                Button("Edit ✎") { if let id = model.songID { editSong?(id, nil) } }
                    .buttonStyle(.plain)
                    .font(.system(size: ThemeTokens.textBody, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                    .disabled(editSong == nil || model.songID == nil)
                    .help("Open the Song editor (⌘E)")
                    .accessibilityLabel("Edit")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
        .overlay(alignment: .bottom) { theme.border.frame(height: 1) }
    }
}

/// One slide (Main.dc.html L121–L124): the picture first, then a footer with the label and the number in mono.
/// LIVE: solid red border and a filled chip. Selected (keyboard focus): a border in the text colour (green is kept
/// for Next). A song slide's footer is filled with its group colour. No "next" marking.
private struct SlideCard: View {
    let number: Int
    let slide: Slide
    let isLive: Bool
    let isSelected: Bool
    /// The song group's colour ("#RRGGBB"): the caption strip is filled with it. Nil: the neutral strip.
    var groupColor: String? = nil
    /// Right-click > Edit…: the Song editor on this slide; nil when the item has no editor.
    var edit: (() -> Void)? = nil
    let action: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                VStack(spacing: 2) {
                    ForEach(Array(slide.lines.enumerated()), id: \.offset) { _, line in Text(line) }
                }
                .font(.system(size: ThemeTokens.textBody))
                .lineSpacing(2)
                .foregroundStyle(theme.slideText)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.6)
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(LinearGradient(colors: theme.slideGradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                .clipped()

                HStack(spacing: ThemeTokens.spacingXS) {
                    Text(slide.label).lineLimit(1)
                    Spacer(minLength: 2)
                    if isLive { LiveChip() }
                    Text("\(number)").font(ThemeTokens.mono(ThemeTokens.textSmall))
                }
                .font(.system(size: ThemeTokens.textSmall))
                .foregroundStyle(footerText)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(groupColor.map { Color(groupHex: $0) } ?? .clear)
            }
            .background(theme.surfaceRaised)
            .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.radius))
            .overlay(
                RoundedRectangle(cornerRadius: ThemeTokens.radius)
                    .stroke(borderColor, lineWidth: 2)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help("Take \(slide.label) live")
        .contextMenu {
            Button("Go Live", action: action)
            if let edit { Button("Edit…", action: edit) }
        }
        .accessibilityLabel("Slide \(number), \(slide.label)")
        .accessibilityValue(isLive ? "Live" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var footerText: Color {
        guard let groupColor else { return theme.textSecondary }
        return GroupStrip.usesDarkText(groupColor) ? Color(hex: 0x111111) : theme.onGroup
    }

    private var borderColor: Color {
        if isLive { return theme.live }
        if isSelected { return theme.textPrimary }
        return hovering ? theme.textSecondary : theme.border
    }
}

// MARK: Bottom panel

/// The bottom panel (Main.dc.html L167): 330 pt, title-case tabs on a 32 pt bar with a 2 pt accent underline. Media
/// and Audio are the bins; the engine's audio diagnostics are behind the status bar's Engine chip.
///
/// Its height is the stored one only (`PanelSizes`); no tab or content changes it. The tab bar is pinned to the top
/// and the tab's content fills exactly the rest, top-aligned and clipped, so the two always move together. (Content
/// taller than the panel used to make the stack taller than its frame, which then centred it: the tabs went up, the
/// content down, and the bins' shorter columns were centred against the taller inspector.)
struct BottomPanel: View {
    let state: StageState
    let send: (Command) -> Void
    let studios: StudioController
    @Bindable var ui: OperatorUIState
    /// Tests: open a bin with this item selected (the inspector is the tallest part).
    var mediaSelection: MediaItem.ID?
    var audioSelection: MediaItem.ID?
    @Environment(\.theme) private var theme
    /// Remembered across launches; View > Cmd-1 ... Cmd-5 write the same key.
    @AppStorage(StorageKeys.bottomTab) private var tabRaw = BottomTab.audio.rawValue
    private var tab: BottomTab { BottomTab.resolve(tabRaw) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: ThemeTokens.spacingXS) {
                ForEach(BottomTab.allCases) { item in
                    TabButton(title: item.rawValue, isSelected: tab == item, isEnabled: item.isEnabled,
                              help: item.isEnabled ? "" : "\(item.rawValue) is not available in v0.1") { tabRaw = item.rawValue }
                }
                Spacer()
            }
            .padding(.horizontal, ThemeTokens.spacingM)
            .frame(height: OperatorLayout.tabBarHeight, alignment: .bottom)
            .overlay(alignment: .bottom) { theme.border.frame(height: 1) }
            .layoutProbe("bottom.header")

            Group {
                switch tab {
                case .media:
                    MediaBinView(studios: studios, ui: ui, initialSelection: mediaSelection)
                case .audio:
                    AudioBinView(studios: studios, state: state, send: send, ui: ui, initialSelection: audioSelection)
                case .activities, .scripture, .looks:
                    PlaceholderPanel(title: tab.rawValue)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            .layoutProbe("bottom.content")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(theme.surface) // --chrome (Main.dc.html L1327)
        .clipped()
        .layoutProbe("bottom.panel")
    }
}

/// A tab of the bottom panel or the right column: weight 600, the selected one in the text colour over a 2 pt accent
/// line, the others dim. `fill` stretches it to share the bar (the right column's tabs, Main.dc.html L996).
struct TabButton: View {
    let title: String
    let isSelected: Bool
    let isEnabled: Bool
    var help: String = ""
    var fill = false
    let action: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: ThemeTokens.textBody, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? theme.textPrimary : theme.textSecondary)
                .padding(.horizontal, fill ? 0 : 14)
                .padding(.vertical, fill ? 9 : 7)
                .frame(maxWidth: fill ? .infinity : nil)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(isSelected ? theme.accent : .clear).frame(height: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .help(help)
        .accessibilityLabel("\(title) tab")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PlaceholderPanel: View {
    let title: String
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: ThemeTokens.spacingS) {
            Text(title).font(.headline)
            Text("After v0.1").font(ThemeTokens.mono(12)).foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(true)
    }
}

/// The engine's audio diagnostics: transport, voice-over, ducking, next trigger and the counters that must stay at 0.
/// Opened from the status bar's Engine chip.
struct AudioDiagnosticsPanel: View {
    let state: StageState
    let send: (Command) -> Void
    @Environment(\.theme) private var theme

    private var audio: AudioState { state.audio }

    var body: some View {
        HStack(alignment: .top, spacing: ThemeTokens.spacingL) {
            VStack(alignment: .leading, spacing: ThemeTokens.spacingS) {
                Text(state.mediaTitle(audio.liveTrack) ?? "No track")
                    .font(.title3.weight(.semibold))
                HStack(spacing: ThemeTokens.spacingM) {
                    Text(timecode(audio.position)).font(ThemeTokens.mono(22, weight: .medium))
                    Text(audio.transport.rawValue.uppercased())
                        .font(ThemeTokens.mono(11, weight: .bold))
                        .foregroundStyle(audio.transport == .playing ? theme.live : theme.textSecondary)
                }
                HStack(spacing: ThemeTokens.spacingS) {
                    Button(audio.transport == .paused ? "Resume" : "Pause") {
                        send(audio.transport == .paused ? .resumeAudio : .pauseAudio)
                    }
                    .disabled(audio.transport != .playing && audio.transport != .paused)
                    Button("Fade Out") { send(.fadeAudio(seconds: 3)) }.disabled(audio.liveTrack == nil)
                    Button("Stop") { send(.stopAudio) }.disabled(audio.liveTrack == nil)
                    Button("Skip Trigger") { send(.skipNextTrigger) }.disabled(audio.nextTrigger == nil)
                }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: ThemeTokens.spacingM, verticalSpacing: ThemeTokens.spacingXS) {
                row("Voice", audio.voicePlaying ? "ON TOP" : "—", color: audio.voicePlaying ? theme.warning : nil)
                row("Ducking", audio.duckingText)
                row("Next trigger", audio.nextTrigger.map { timecode($0.at) } ?? "—")
                Divider().gridCellColumns(2)
                row("Dropped ends", "\(audio.counters.droppedEnds)", color: counterColor(audio.counters.droppedEnds))
                row("Dropped fires", "\(audio.counters.droppedFires)", color: counterColor(audio.counters.droppedFires))
                row("Pool exhausted", "\(audio.counters.poolExhausted)", color: counterColor(audio.counters.poolExhausted))
            }
            .frame(width: 240) // the spanning Divider would otherwise stretch the grid to the full width
            Spacer()
        }
        .padding(ThemeTokens.spacingM)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ label: String, _ value: String, color: Color? = nil) -> some View {
        GridRow {
            Text(label).foregroundStyle(theme.textSecondary)
            Text(value).font(ThemeTokens.mono(12)).foregroundStyle(color ?? theme.textPrimary)
        }
    }

    private func counterColor(_ n: Int) -> Color? { n > 0 ? theme.danger : nil }
}

// MARK: Status

/// The status bar (Main.dc.html L680): 28 pt, 11 pt dim text, 8 pt dots; Dropped and fps in mono on the right. While
/// everything is healthy the left side is one green dot with no text; otherwise it lists only the parts with a problem
/// (`StatusSummaryModel`, decided 2026-12-09).
private struct StatusBar: View {
    let state: StageState
    let lastEvent: StageEvent?
    let send: (Command) -> Void
    @Environment(\.theme) private var theme
    @State private var showDiagnostics = false

    var body: some View {
        let outputs = OutputsStatusModel(state: state)
        HStack(spacing: ThemeTokens.spacingL) {
            if let description = TestPatternMenuModel(state: state).description {
                // First in the bar and amber, so a running pattern is never missed. Clicking turns it off.
                Button { send(.hideTestPattern) } label: {
                    StatusChip(text: "TEST PATTERN", color: theme.warning).fontWeight(.bold)
                }
                .buttonStyle(.plain)
                .help("\(description). Click to turn it off")
                .accessibilityLabel("Test pattern running: \(description)")
            }
            let summary = StatusSummaryModel(state: state)
            // One green item while healthy; otherwise only what has a problem (2026-12-09). Each opens the
            // engine's audio diagnostics.
            Button { showDiagnostics.toggle() } label: {
                HStack(spacing: ThemeTokens.spacingL) {
                    if summary.isHealthy {
                        // Only the green dot: no label (JC, 2026-12-09). The tooltip lists every part; VoiceOver reads
                        // the label.
                        Circle().fill(theme.ok).frame(width: 8, height: 8)
                            .padding(4)
                            .contentShape(Rectangle())
                            .help(summary.okHelp)
                            .accessibilityLabel(StatusSummaryModel.okLabel)
                    } else {
                        ForEach(summary.problems, id: \.text) { problem in
                            StatusItem(text: problem.text, dot: problem.severity == .fault ? theme.danger : theme.warning)
                                .foregroundStyle(theme.textPrimary)
                                .help(problem.help)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the audio diagnostics")
            .popover(isPresented: $showDiagnostics, arrowEdge: .top) {
                AudioDiagnosticsPanel(state: state, send: send)
                    .frame(width: 640, height: 200)
                    .modifier(Themed())
            }
            Spacer(minLength: 0)
            if case let .commandRejected(_, reason) = lastEvent {
                Text("Refused: \(reason)").foregroundStyle(theme.warning).lineLimit(1)
            }
            Text("Dropped \(outputs.dropped)")
                .font(ThemeTokens.mono(ThemeTokens.textSmall))
                .foregroundStyle(outputs.dropped > 0 ? theme.danger : theme.textSecondary)
                .help("Dropped frames, all outputs")
                .accessibilityLabel("Dropped frames: \(outputs.dropped)")
            // No frame rate in StageState yet.
            Text("— fps")
                .font(ThemeTokens.mono(ThemeTokens.textSmall))
                .help("Output frame rate: not reported by the engine in v0.1")
                .accessibilityLabel("Frame rate: not reported")
        }
        .font(.system(size: ThemeTokens.textSmall))
        .foregroundStyle(theme.textSecondary)
        .padding(.horizontal, 14)
        .frame(height: OperatorLayout.statusBarHeight)
        .background(theme.surface) // --chrome (Main.dc.html L680)
    }
}

/// A status-bar entry: an 8 pt dot and its text.
private struct StatusItem: View {
    let text: String
    let dot: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(dot).frame(width: 8, height: 8)
            Text(text).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Shared

/// A non-blocking notice under the toolbar (a save that failed and is being retried, a missing Studio, ...).
private struct NoticeBar: View {
    let text: String
    let dismiss: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: ThemeTokens.spacingS) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.warning)
            Text(text).font(.callout).lineLimit(2)
            Spacer()
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
        .padding(.horizontal, ThemeTokens.spacingM)
        .padding(.vertical, ThemeTokens.spacingS)
        .background(theme.warning.opacity(0.12))
    }
}

struct PanelHeader: View {
    let title: String
    @Environment(\.theme) private var theme

    var body: some View {
        Text(title.uppercased())
            .font(ThemeTokens.mono(11, weight: .semibold))
            .foregroundStyle(theme.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, ThemeTokens.spacingM)
            .padding(.vertical, ThemeTokens.spacingS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.surfaceRaised)
    }
}

/// A status-bar chip: neutral (`color` nil) or tinted.
private struct StatusChip: View {
    let text: String
    let color: Color?
    @Environment(\.theme) private var theme

    var body: some View {
        Text(text)
            .foregroundStyle(color ?? theme.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background((color ?? theme.border).opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(color ?? theme.border, lineWidth: 1))
    }
}

struct EmptyMessage: View {
    let text: String
    @Environment(\.theme) private var theme

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(theme.textSecondary)
            .multilineTextAlignment(.center)
            .padding(ThemeTokens.spacingL)
    }
}

func timecode(_ seconds: Double) -> String {
    let total = max(0, seconds)
    let minutes = Int(total) / 60
    let rest = total - Double(minutes * 60)
    return String(format: "%02d:%04.1f", minutes, rest)
}

#Preview {
    let store = StageStore.mock()
    let studios = StudioController(
        studios: StudioStore(environment: .init(machine: MachinePaths(root: FileManager.default.temporaryDirectory), identity: .init(id: UUID(), name: "Preview"), appVersion: "preview")),
        stage: store, catalog: StudioCatalog(), defaults: .standard, documentsFolder: FileManager.default.temporaryDirectory, dialogs: AppKitStudioDialogs()
    )
    return OperatorView(store: store, ui: OperatorUIState(), studios: studios)
        .modifier(Themed())
        .frame(width: 1200, height: 780)
}
