import Foundation
import Observation
import SwiftUI
import StageKit

/// UI state shared by the operator view and the menu bar (not engine state): which service item is selected and
/// which sheet is open.
@MainActor
@Observable
final class OperatorUIState {
    var selection: Item.ID?
    var showOutputSetup = false
    var showRelink = false
    /// The New collection dialog (a sheet).
    var showNewCollection = false
    /// The Section popover under "+ Add ▾".
    var showAddSection = false
    /// The Media or Audio bin's dialog (New folder, Add files, Adding files, Link a folder).
    var binDialog: BinDialog?
    /// The message editor (a sheet), from the Message tab.
    var messageEditor: ItemEditorTarget?
    /// The timer editor (a sheet), from the Timer tab.
    var timerEditor: ItemEditorTarget?

    /// True while any sheet, dialog or popover of the app is open. While it is, Go Live, Next and Previous are off in
    /// the menu and `ShortcutGuard` keeps Return and the arrows away from the menu. A new sheet's flag must be added
    /// here. (Dialogs shown from inside a sheet, such as Output Setup's "Apply your changes?", are covered by the
    /// sheet.) Editor windows are not modal: they are separate windows, and `ShortcutGuard` keeps show keys out of them.
    var isModalOpen: Bool {
        showOutputSetup || showRelink || showNewCollection || showAddSection || binDialog != nil || messageEditor != nil || timerEditor != nil
    }
}

/// The bins' dialogs (MediaDialog.dc.html), one at a time, as a sheet on the operator window.
enum BinDialog: Identifiable, Equatable {
    case newFolder(StudioBinFolder.Bin)
    /// The files chosen in Finder (or dropped), and the folder that was selected (ADD TO starts there).
    case addFiles(StudioBinFolder.Bin, [URL], folder: StudioBinFolder.ID?)
    /// The add in progress (`MediaLibrary.job`).
    case progress
    case linkFolder(URL?)

    var id: String {
        switch self {
        case let .newFolder(bin): "folder-\(bin.rawValue)"
        case let .addFiles(bin, urls, _): "files-\(bin.rawValue)-\(urls.count)"
        case .progress: "progress"
        case .linkFolder: "link"
        }
    }
}

/// UserDefaults keys used through @AppStorage.
enum StorageKeys {
    /// `AppTheme.rawValue`.
    static let theme = "cueme.theme"
    /// `BottomTab.rawValue` of the selected bottom-panel tab.
    static let bottomTab = "cueme.operator.bottomTab"
    /// `OutputSetupTab.rawValue` of the Output Setup sheet.
    static let outputSetupTab = "cueme.outputSetup.tab"
    /// `Screen.ID.uuidString` of the screen selected in Output Setup.
    static let outputSetupScreen = "cueme.outputSetup.screen"
    /// Path of the last opened Studio package; reopened at launch.
    static let lastStudio = "cueme.studio.last"
    /// `MonitorChoice.raw`: the output screen the right-column monitor shows, per Studio, on this machine.
    static let monitorScreens = "cueme.operator.monitorScreens"
    /// `SideTab.rawValue` of the right column's Audio / Message / Timer tabs.
    static let sideTab = "cueme.operator.sideTab"
    /// Panel sizes in points (`PanelSizes`), on this machine only.
    static let servicePanelWidth = "cueme.layout.servicePanelWidth"
    static let rightColumnWidth = "cueme.layout.rightColumnWidth"
    static let bottomPanelHeight = "cueme.layout.bottomPanelHeight"
    /// Height of the service panel's COLLECTIONS list once dragged (`CollectionsHeight`); missing = fits its rows.
    static let collectionsHeight = "cueme.layout.collectionsHeight"
    /// Side columns of the bins (`BinColumnSizes`).
    static let audioLibraryWidth = "cueme.layout.audioLibraryWidth"
    static let audioInspectorWidth = "cueme.layout.audioInspectorWidth"
    static let mediaFolderWidth = "cueme.layout.mediaFolderWidth"
    static let mediaInspectorWidth = "cueme.layout.mediaInspectorWidth"
}

/// View > Theme. A fresh install is dark (the `@AppStorage` default); Auto follows the system appearance.
enum AppTheme: String, CaseIterable {
    case auto, dark, light

    /// A fresh install (the `@AppStorage` default) and an unknown saved value both get this.
    static let fallback = AppTheme.dark

    static func resolve(_ raw: String) -> AppTheme { AppTheme(rawValue: raw) ?? fallback }

    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// Bottom-panel tabs, in menu order (View > Cmd-1 ... Cmd-5).
enum BottomTab: String, CaseIterable, Identifiable {
    case scripture = "Scripture"
    case media = "Media"
    case looks = "Looks"
    case audio = "Audio"
    case activities = "Activities"

    var id: Self { self }
    /// Media (the Media bin) and Audio (the Audio bin). Scripture, Looks and Activities are placeholders that cannot
    /// be opened yet (their tabs and View > Cmd-1/3/5 are disabled).
    var isEnabled: Bool { self == .media || self == .audio }

    /// The tab for a saved value: an unknown or disabled value falls back to Audio.
    static func resolve(_ raw: String) -> BottomTab {
        guard let tab = BottomTab(rawValue: raw), tab.isEnabled else { return .audio }
        return tab
    }
}

/// The right column's tabs under the Clear row (Main.dc.html L993: Audio, Message, Timer).
enum SideTab: String, CaseIterable, Identifiable {
    case audio = "Audio"
    case message = "Message"
    case timer = "Timer"

    var id: Self { self }

    /// View menu title (Main.dc.html L1229): "Audio (right column)", "Message", "Timer".
    var menuTitle: String { self == .audio ? "Audio (right column)" : rawValue }

    /// The tab for a saved value: an unknown value falls back to Audio.
    static func resolve(_ raw: String) -> SideTab { SideTab(rawValue: raw) ?? .audio }
}

/// Which output screen the right column's single monitor shows. Kept per Studio on this machine: one JSON map
/// `[Studio id: screen id]` in UserDefaults (`StorageKeys.monitorScreens`), so every window shows the same choice and
/// each Studio keeps its own. A choice whose screen is gone falls back to the Studio's first output screen.
struct MonitorChoice: Equatable {
    /// The stored JSON; "" when nothing was chosen yet.
    var raw: String

    init(raw: String = "") { self.raw = raw }

    /// The map key for a Studio; one shared key while no Studio is open (the mock).
    static func key(_ studio: StudioInfo?) -> String { studio?.id.uuidString ?? "none" }

    private var map: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))) ?? [:]
    }

    /// The screen the monitor shows for this state: the stored one when it is still an output screen, else the first.
    func screenID(in state: StageState) -> Screen.ID? {
        let screens = state.outputScreens
        if let stored = map[Self.key(state.studio)].flatMap(UUID.init(uuidString:)),
           screens.contains(where: { $0.screenID == stored }) {
            return stored
        }
        return screens.first?.screenID
    }

    func screen(in state: StageState) -> ScreenState? {
        let id = screenID(in: state)
        return state.outputScreens.first { $0.screenID == id }
    }

    /// This choice with `screenID` picked for the state's Studio; the other Studios' choices are kept.
    func choosing(_ screenID: Screen.ID, for studio: StudioInfo?) -> MonitorChoice {
        var map = map
        map[Self.key(studio)] = screenID.uuidString
        let data = (try? JSONEncoder().encode(map)) ?? Data()
        return MonitorChoice(raw: String(decoding: data, as: UTF8.self))
    }
}

/// The status chip and border of a monitor (Main.dc.html L963 `stat`): LIVE red, BLACK amber, CLEAR and TEST grey/amber.
enum MonitorStatus: String {
    case live = "LIVE"
    case black = "BLACK"
    case clear = "CLEAR"
    case test = "TEST"

    /// Blackout is global in v0.1 (`Command.blackout`), so it blacks every screen and the monitor says so.
    static func of(_ screen: ScreenState, in state: StageState) -> MonitorStatus {
        if TestPatternMenuModel(state: state).pattern(on: screen.screenID) != nil { return .test }
        if state.blackout { return .black }
        return screen.live == nil ? .clear : .live
    }
}

/// The output picker's menu (Main.dc.html L951 `menuRows`): the Studio's output screens under their type, then
/// Output Setup….
struct OutputPickerModel {
    let state: StageState

    /// Non-empty groups in the board's order. A screen without a setup is listed as Audience.
    var sections: [(title: String, screens: [ScreenState])] {
        let order: [(ScreenType, String)] = [(.audience, "AUDIENCE"), (.stage, "STAGE"), (.announcements, "ANNOUNCEMENTS"), (.speaker, "SPEAKER")]
        return order.compactMap { type, title in
            let screens = state.outputScreens.filter { (state.screenSetups[$0.screenID]?.type ?? .audience) == type }
            return screens.isEmpty ? nil : (title, screens)
        }
    }
}

/// What the Clear row picks: every screen, or one. Only every screen can be picked in v0.1.
enum ClearScope: Hashable {
    case allScreens
    case screen(Screen.ID)
}

/// The six Clear buttons (Main.dc.html L975).
enum ClearButton: String, CaseIterable, Identifiable {
    case all = "All"
    case slide = "Slide"
    case media = "Media"
    case audio = "Audio"
    case message = "Message"
    case black = "Black"

    var id: Self { self }
}

/// The Clear block between the monitor and Previous / Next: a header row (CLEAR and the scope) and six icon buttons.
/// Pure, so it is tested without the UI.
///
/// The buttons are resets with a lit state (as in ProPresenter and FreeShow): a layer that is on air is lit in the
/// live red; clicking it clears it, and the light goes out when the engine's state says so. An unlit button does
/// nothing. Black is the one toggle, in amber. Uses the existing Commands only. `Command.clear` and `Command.blackout`
/// act on every screen, so the scope is always All; the per-screen entries are listed but cannot be picked. There is
/// no media layer, so Media is off and never lit.
struct ClearRowModel {
    let state: StageState

    static let perScreenHelp = "Per-screen clear is not available in v0.1"
    static let mediaHelp = "Media clear is not available in v0.1"
    /// The scope chip's title for every screen (the menu entry says "All screens").
    static let allTitle = "All"

    /// "All screens" first, then each output screen (Main.dc.html L980 `scopeNames`): the menu's entries.
    var scopes: [(scope: ClearScope, title: String)] {
        [(.allScreens, "All screens")] + state.outputScreens.map { (.screen($0.screenID), $0.name) }
    }

    var scope: ClearScope { .allScreens }
    func canPick(_ scope: ClearScope) -> Bool { scope == .allScreens }

    /// The chip: "All", or a screen's name (the view truncates a long one).
    func chipTitle(_ scope: ClearScope) -> String {
        switch scope {
        case .allScreens: Self.allTitle
        case let .screen(id): state.outputScreens.first { $0.screenID == id }?.name ?? Self.allTitle
        }
    }

    /// Spoken after "Clear scope": "All screens" or the screen's name.
    func scopeAccessibilityValue(_ scope: ClearScope) -> String {
        scopes.first { $0.scope == scope }?.title ?? "All screens"
    }

    // MARK: Lit state (derived from StageState only)

    var slideActive: Bool { state.outputScreens.contains { $0.live != nil } }
    /// A track playing, paused or fading; not stopped.
    var audioActive: Bool { state.audio.liveTrack != nil && state.audio.transport != .stopped }
    var messageActive: Bool { !state.visibleMessages.isEmpty || state.outputScreens.contains { !$0.messages.isEmpty } }

    /// Any of Slide, Audio, Message on air: All can be pressed.
    var anyActive: Bool { slideActive || audioActive || messageActive }

    /// Lit: the layer is on air. All, Media and Black are never lit (All is a plain button, usable while anything is
    /// on air; Black has its own amber on-state, `isBlack`).
    func isLit(_ button: ClearButton) -> Bool {
        switch button {
        case .all: false
        case .slide: slideActive
        case .audio: audioActive
        case .message: messageActive
        case .media, .black: false
        }
    }

    /// What a press sends, in order: nothing for an unlit button (or All with nothing on air). All clears audio too
    /// (the board's All), and `.all` leaves audio alone, so it is `.all` then the audio fade when a track is on. Clear
    /// Audio fades the track out over `ClearAudio.fadeSeconds`, then it stops. Black toggles the global blackout, as
    /// Service > Black Out and Cmd-. do.
    func commands(_ button: ClearButton) -> [Command] {
        switch button {
        case .black: return [.blackout(!state.blackout)]
        case .media: return []
        case .all: return anyActive ? [.clear(.all)] + ClearAudio.commands(state) : []
        default: break
        }
        guard isLit(button) else { return [] }
        switch button {
        case .slide: return [.clear(.slide)]
        case .audio: return ClearAudio.commands(state)
        case .message: return [.clear(.messages)]
        case .media, .black, .all: return []
        }
    }

    func isEnabled(_ button: ClearButton) -> Bool {
        switch button {
        case .media: false
        case .all: anyActive
        default: true
        }
    }

    /// Black is the one toggle: filled amber while on.
    var isBlack: Bool { state.blackout }

    func help(_ button: ClearButton) -> String {
        switch button {
        case .all: "Clear all: slide, messages and audio"
        case .slide: "Clear slide on all screens"
        case .media: Self.mediaHelp
        case .audio: "Clear audio (fade out over 2 s)"
        case .message: "Clear message: hide all messages"
        case .black: state.blackout ? "Blackout is on. Click to end it (Cmd-.)" : "Black out all screens (Cmd-.)"
        }
    }

    func accessibilityLabel(_ button: ClearButton) -> String {
        switch button {
        case .all: "Clear all"
        case .slide: "Clear slide"
        case .media: "Clear media"
        case .audio: "Clear audio"
        case .message: "Clear message"
        case .black: "Black out all screens"
        }
    }

    func accessibilityValue(_ button: ClearButton) -> String {
        switch button {
        case .black: isBlack ? "on" : "off"
        case .all: anyActive ? "active" : "empty"
        default: isLit(button) ? "active" : "empty"
        }
    }

    /// How a button is drawn, as theme roles (so both themes follow and the tests can check it).
    func look(_ button: ClearButton) -> ClearButtonLook {
        if button == .black {
            return isBlack ? ClearButtonLook(fill: .warning, border: .warning, icon: .onWarning)
                : ClearButtonLook(fill: .surfaceRaised, border: .border, icon: .warning)
        }
        return isLit(button) ? ClearButtonLook(fill: .liveTint, border: .border, icon: .live)
            : ClearButtonLook(fill: .surfaceRaised, border: .border, icon: .textSecondary)
    }
}

/// Clear Audio (the Audio button, the audio part of All, Service > Clear > Audio): the existing fade command over 2 s,
/// after which the engine stops the track. Stop Playback stays an instant stop; Fade Out keeps its own 3 s.
enum ClearAudio {
    static let fadeSeconds: Double = 2

    /// Nothing when no track is on (a fade would be refused).
    static func commands(_ state: StageState) -> [Command] {
        state.audio.liveTrack != nil && state.audio.transport != .stopped ? [.fadeAudio(seconds: fadeSeconds)] : []
    }
}

/// When a Clear button's hover label shows: 300 ms after the pointer arrives; gone when it leaves or the button is
/// pressed (until the pointer comes back). Pure, with the time passed in, so it is tested on a fake clock.
struct HoverLabelTimer: Equatable {
    static let delay: TimeInterval = 0.3

    private(set) var enteredAt: Date?
    private(set) var pressed = false

    mutating func enter(at time: Date) {
        enteredAt = time
        pressed = false
    }

    mutating func leave() {
        enteredAt = nil
        pressed = false
    }

    mutating func press() { pressed = true }

    func isVisible(at time: Date) -> Bool {
        guard let enteredAt, !pressed else { return false }
        return time.timeIntervalSince(enteredAt) >= Self.delay - 0.000_001 // a microsecond of slack for floating-point rounding
    }
}

/// Where a hover label goes: centred on its button, slid sideways to stay inside the column, above the button, or
/// below it when there is no room above inside the window.
enum HoverLabelPlacement {
    static let gap: CGFloat = 4

    /// The label's centre, in the coordinates of `button` and `column`. `roomAbove` is the distance from the button's
    /// top to the top of the window.
    static func center(button: CGRect, label: CGSize, column: CGRect, roomAbove: CGFloat) -> CGPoint {
        let half = label.width / 2
        let x = min(max(button.midX, column.minX + half), column.maxX - half)
        let above = roomAbove >= label.height + gap
        let y = above ? button.minY - gap - label.height / 2 : button.maxY + gap + label.height / 2
        return CGPoint(x: x, y: y)
    }
}

/// A Clear button's colours as theme roles.
struct ClearButtonLook: Equatable {
    enum Role: Equatable { case surfaceRaised, border, textSecondary, live, liveTint, warning, onWarning }
    var fill: Role
    var border: Role
    var icon: Role
}

extension ClearButton {
    /// SF Symbols, none slashed, none repeated; all exist on macOS 14 (tested).
    var symbol: String {
        switch self {
        case .all: "square.stack.3d.up"
        case .slide: "text.rectangle"
        case .media: "photo"
        case .audio: "music.note"
        case .message: "bubble.left"
        case .black: "rectangle.fill"
        }
    }
}

/// Sizes of the Clear block.
enum ClearBlockLayout {
    static let buttonHeight: CGFloat = 32
    static let buttonSpacing: CGFloat = 4
    static let minButtonWidth: CGFloat = 28
    /// Between the header row and the buttons; small so the block is no taller than the old Clear row (53 pt).
    static let rowSpacing: CGFloat = 2
    /// The scope chip never grows past this; a long screen name is cut with an ellipsis.
    static let scopeMaxWidth: CGFloat = 150
}

/// The status bar's "Outputs n / m" and "Dropped n" (Main.dc.html L682, L685). Machine data only: the output screens
/// this Mac drives (this machine's assignments), the connectors the engine reports, and their output health.
struct OutputsStatusModel {
    let state: StageState

    /// Output screens of this Studio assigned to a connector on this machine.
    private var assigned: [(screen: ScreenState, connector: Connector.ID)] {
        state.outputScreens.compactMap { screen in state.connectorID(for: screen.screenID).map { (screen, $0) } }
    }

    private func health(_ connector: Connector.ID) -> OutputStatus.Health {
        guard let found = state.connector(connector), found.available else { return .offline }
        return state.outputs.first { $0.connectorID == connector }?.health ?? .ok
    }

    var expected: Int { assigned.count }
    /// Assigned screens whose connector is present, available and not offline.
    var connected: Int { assigned.filter { health($0.connector) != .offline }.count }
    var text: String { "Outputs \(connected) / \(expected)" }

    /// nil (neutral) when nothing is assigned; offline when none is connected; degraded when some are missing or any
    /// reports degraded; ok otherwise.
    var level: OutputStatus.Health? {
        guard expected > 0 else { return nil }
        if connected == 0 { return .offline }
        if connected < expected || assigned.contains(where: { health($0.connector) == .degraded }) { return .degraded }
        return .ok
    }

    /// Sum of every output's dropped frames.
    var dropped: Int { state.outputs.reduce(0) { $0 + $1.droppedFrames } }

    var tooltip: String {
        guard expected > 0 else {
            return "No screen of this Studio is assigned to a connector on this Mac (Output > Output Setup…)"
        }
        return assigned.map { entry in
            let name = state.connector(entry.connector)?.label ?? entry.connector
            let status = state.outputs.first { $0.connectorID == entry.connector }
            let dropped = status.map { $0.droppedFrames > 0 ? ", \($0.droppedFrames) dropped" : "" } ?? ""
            return "\(entry.screen.name) → \(name): \(health(entry.connector).rawValue)\(dropped)"
        }.joined(separator: "\n")
    }
}

/// Every keyboard shortcut of the menu bar, in one place. `ShortcutGuard` keeps the unmodified ones away from text
/// input, so a new unmodified shortcut must be added here to be covered.
enum Shortcuts {
    static let goLive = KeyboardShortcut(.return, modifiers: [])
    static let nextSlide = KeyboardShortcut(.rightArrow, modifiers: [])
    static let previousSlide = KeyboardShortcut(.leftArrow, modifiers: [])
    static let clearSlide = KeyboardShortcut(.delete, modifiers: .command)
    static let clearAll = KeyboardShortcut(.delete, modifiers: [.command, .shift])
    static let blackout = KeyboardShortcut(".", modifiers: .command)
    static let audioPlayPause = KeyboardShortcut("p", modifiers: [.command, .option])
    static let audioStop = KeyboardShortcut(".", modifiers: [.command, .option])
    static let audioFadeOut = KeyboardShortcut("f", modifiers: [.command, .option])
    static let skipNextTrigger = KeyboardShortcut("s", modifiers: [.command, .option])
    static let outputSetup = KeyboardShortcut("o", modifiers: [.command, .shift])
    static let visuals = KeyboardShortcut("v", modifiers: [.command, .shift])
    /// File > New Studio… and Open Studio…. The File menu's New group is replaced, so the WindowGroup's own
    /// New Window (Cmd-N) is gone and nothing else uses these.
    static let newStudio = KeyboardShortcut("n", modifiers: .command)
    static let openStudio = KeyboardShortcut("o", modifiers: .command)
    /// File > Close Window (the system's Close is removed with the Save group).
    static let closeWindow = KeyboardShortcut("w", modifiers: .command)
    /// File > New Collection… (MenuBar.dc.html `file`).
    static let newCollection = KeyboardShortcut("n", modifiers: [.command, .shift])
    /// File > New Song… (MenuBar.dc.html `file`).
    static let newSong = KeyboardShortcut("n", modifiers: [.command, .option])
    /// Edit > Edit Selected Item… (MenuBarRef.dc.html, Edit).
    static let editSelectedItem = KeyboardShortcut("e", modifiers: .command)
    /// Edit > Undo and Redo (the system's, replaced so a Song editor can take them).
    static let undo = KeyboardShortcut("z", modifiers: .command)
    static let redo = KeyboardShortcut("z", modifiers: [.command, .shift])
    /// Cmd-1 ... Cmd-5 in `BottomTab.allCases` order.
    static func tab(_ tab: BottomTab) -> KeyboardShortcut {
        let n = (BottomTab.allCases.firstIndex(of: tab) ?? 0) + 1
        return KeyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: .command)
    }
    /// View > Audio (right column) / Message / Timer: Option-Cmd-1 ... Option-Cmd-3 in `SideTab.allCases` order
    /// (Main.dc.html L1229).
    static func sideTab(_ tab: SideTab) -> KeyboardShortcut {
        let n = (SideTab.allCases.firstIndex(of: tab) ?? 0) + 1
        return KeyboardShortcut(KeyEquivalent(Character(String(n))), modifiers: [.command, .option])
    }

    static var all: [KeyboardShortcut] {
        [goLive, nextSlide, previousSlide, clearSlide, clearAll, blackout, audioPlayPause, audioStop, audioFadeOut,
         skipNextTrigger, outputSetup, visuals, newStudio, openStudio, closeWindow, newCollection, newSong, editSelectedItem, undo, redo] + BottomTab.allCases.map(tab)
            + SideTab.allCases.map(sideTab)
    }

    /// Show shortcuts that are also standard text-editing keys. Checked against Cmd-Left/Right/Up/Down, Cmd-A, Cmd-Z,
    /// Cmd-C/V/X, Cmd-Delete and Option-Delete: only Clear Slide (Cmd-Delete, "delete to start of line") and Clear All
    /// (Shift-Cmd-Delete, its shifted form) collide. Black Out (Cmd-.) and the Option-Cmd audio keys are emergency
    /// stops, not text keys. `ShortcutGuard` keeps these away from the menu while text has focus outside the operator
    /// window.
    static var textEditingCollisions: [KeyboardShortcut] { [clearSlide, clearAll] }

    /// Shortcuts without Command, Control or Option: these must never fire while text input has focus.
    static var unmodified: [KeyboardShortcut] {
        all.filter { $0.modifiers.intersection([.command, .control, .option]).isEmpty }
    }
}

/// What the Service menu offers for a state and a selection. Pure, so it is tested without the UI.
///
/// While a sheet or dialog is open (`isModalOpen`), Go Live, Next and Previous are off, so nothing is taken live
/// behind the sheet. Black Out, the audio emergency entries (Pause/Resume, Stop, Fade Out) and Clear stay on.
struct ServiceMenuModel {
    let state: StageState
    let selection: Item.ID?
    var isModalOpen = false

    /// The selected service item, when it is still in the service.
    var goLiveItem: Item? { state.item(selection) }
    var goLiveCommand: Command? {
        guard !isModalOpen else { return nil }
        return goLiveItem.map { .go(itemID: $0.id, slideIndex: 0) }
    }

    var canNext: Bool { !isModalOpen && state.nextSlide != nil }
    /// StageState does not say whether there is a slide before the cursor; the engine refuses at the start.
    var canPrevious: Bool { !isModalOpen && !(state.service?.items.isEmpty ?? true) }

    /// Service > Black Out keeps its title and shows a checkmark while on (MenuBar.dc.html `service`; Main.dc.html L1231).
    var isBlackout: Bool { state.blackout }
    var blackoutCommand: Command { .blackout(!state.blackout) }

    /// Pause while playing, Resume while paused; nothing to toggle otherwise.
    var audioToggle: (title: String, command: Command?) {
        switch state.audio.transport {
        case .playing: ("Pause", .pauseAudio)
        case .paused: ("Resume", .resumeAudio)
        case .stopped, .fading: ("Play/Pause", nil)
        }
    }

    var hasTrack: Bool { state.audio.liveTrack != nil }
    var canSkipTrigger: Bool { state.audio.nextTrigger != nil }
    var hasMessages: Bool { !state.messages.isEmpty }

    func isVisible(_ message: Message) -> Bool { state.visibleMessages.contains(message.id) }

    /// Service > Messages > Hide All Messages and Stop All Timers (Main.dc.html L1233).
    var canHideAllMessages: Bool { !state.visibleMessages.isEmpty }
    var hideAllMessagesCommand: Command { .clear(.messages) }
    var canStopAllTimers: Bool { !state.runningTimers.isEmpty }
    /// One `stopTimer` per running timer (there is no stop-all Command).
    var stopAllTimersCommands: [Command] { state.runningTimers.map(Command.stopTimer) }
    /// Show on every screen, or hide.
    func toggleCommand(_ message: Message) -> Command {
        isVisible(message) ? .hideMessage(message.id) : .showMessage(message.id, screens: [])
    }
}

/// What the File menu's Studio entries allow. While a sheet or dialog is open nothing switches, creates, closes,
/// imports or exports a Studio (as Go Live is off then).
struct FileMenuModel {
    let hasStudio: Bool
    let isModalOpen: Bool
    /// The song of the selected service row, when it is a song.
    var selectedSong: Song.ID? = nil

    var canNew: Bool { !isModalOpen }
    var canOpen: Bool { !isModalOpen }
    var canClose: Bool { hasStudio && !isModalOpen }
    var canImportStudio: Bool { !isModalOpen }
    var canImportItems: Bool { hasStudio && !isModalOpen }
    var canExport: Bool { hasStudio && !isModalOpen }
    var canRelink: Bool { hasStudio && !isModalOpen }
    var canNewCollection: Bool { hasStudio && !isModalOpen }
    /// Not while a sheet is open: the sheet is the key window, and closing under it is not wanted.
    var canCloseWindow: Bool { !isModalOpen }
    /// Songs only for now (presentations and announcements come with their editors).
    var canExportSelectedItem: Bool { hasStudio && !isModalOpen && selectedSong != nil }
    /// File > New Song… and Edit > Edit Selected Item… open an editor window (not modal).
    var canNewSong: Bool { hasStudio && !isModalOpen }
    var canEditSelectedItem: Bool { hasStudio && !isModalOpen && selectedSong != nil }
}

/// The status-bar "Engine" chip: neutral while every audio counter is 0, amber when any is above 0.
/// The status bar's left side (decided 2026-12-09): one green dot, no text, while nothing is wrong; otherwise only
/// the parts with a problem, each saying what is wrong. Engine and Outputs are the parts that can fail in v0.1 (IMAG
/// and audio report no fault yet). Pure, so it is tested without the UI.
struct StatusSummaryModel {
    struct Problem: Equatable {
        enum Severity: Equatable { case warning, fault }
        let text: String
        let severity: Severity
        let help: String
    }

    let state: StageState

    /// Not drawn: the healthy state is the green dot alone. VoiceOver reads this.
    static let okLabel = "All systems OK"

    var problems: [Problem] {
        var list: [Problem] = []
        let engine = EngineChipModel(counters: state.audio.counters)
        if engine.isAlert {
            list.append(Problem(text: "Engine · \(engine.tooltip)", severity: .warning,
                                help: engine.tooltip + "\nClick for audio diagnostics"))
        }
        let outputs = OutputsStatusModel(state: state)
        if let level = outputs.level, level != .ok {
            list.append(Problem(text: outputs.text, severity: level == .offline ? .fault : .warning, help: outputs.tooltip))
        }
        return list
    }

    var isHealthy: Bool { problems.isEmpty }

    /// The green item's tooltip: every part and its state.
    var okHelp: String {
        let outputs = OutputsStatusModel(state: state)
        return [
            "Engine: \(EngineChipModel(counters: state.audio.counters).tooltip)",
            outputs.expected > 0 ? outputs.text : "Outputs: none assigned on this Mac",
            "IMAG: not reported by the engine in v0.1",
            "Audio: \(state.audio.transport.label)",
            "Click for audio diagnostics",
        ].joined(separator: "\n")
    }
}

struct EngineChipModel {
    let counters: AudioCounters

    var isAlert: Bool { !counters.isClean }

    var tooltip: String {
        let raised = [
            ("Dropped ends", counters.droppedEnds),
            ("Dropped fires", counters.droppedFires),
            ("Pool exhausted", counters.poolExhausted),
        ].filter { $0.1 > 0 }
        guard !raised.isEmpty else { return "Engine counters clean: no dropped ends, dropped fires or pool exhaustion" }
        return raised.map { "\($0.0): \($0.1)" }.joined(separator: ", ")
    }
}

extension AudioState.Transport {
    /// "Stopped", "Playing", "Paused" or "Fading".
    var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}
