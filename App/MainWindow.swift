import AppKit
import SwiftUI

extension Color {
    /// FM brand green, and the deep green it is paired with.
    static let fmGreen = Color(red: 0x2D / 255, green: 0xD4 / 255, blue: 0x64 / 255)
    static let fmDeep = Color(red: 0x00 / 255, green: 0x4D / 255, blue: 0x19 / 255)
    /// A switched-on control: the green of the app icon, between its light top (FM green) and deep bottom, so a white
    /// symbol on it stays readable.
    static let controlOn = Color(red: 0.11, green: 0.72, blue: 0.33)
}

/// A round icon that is the switch: green with a white symbol when on, grey when off (the Control Center look).
struct RoundToggle: View {
    let symbol: String
    let label: String
    @Binding var isOn: Bool
    var size: CGFloat = 32
    /// A check box: an empty ring when off, instead of a greyed-out tick that could be read as "ticked".
    var emptyWhenOff = false

    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack {
                Circle().fill(isOn ? Color.controlOn : Color.primary.opacity(emptyWhenOff ? 0.04 : 0.12))
                if emptyWhenOff && !isOn { Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1.5) }
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(isOn ? Color.white : Color.secondary)
                    .opacity(emptyWhenOff && !isOn ? 0 : 1)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "On" : "Off")
        .help(isOn ? "On. Click to turn off." : "Off. Click to turn on.")
    }
}

/// The settings page, laid out like System Settings: one rounded card per feature with its switch on the right, and
/// the feature's options as rows inside the card.
struct MainView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card { header.padding(14) }
            if !state.accessibilityGranted { permissionCard }

            VStack(alignment: .leading, spacing: 14) {
                Card {
                    FeatureHeader(symbol: "photo.on.rectangle.angled", colour: .blue, title: "Paste screenshots into \(state.pasteTargetNames)",
                                  detail: pasteDetail, isOn: $state.screenshotPaste)
                    if state.screenshotPaste { pasteOptions }
                    if state.screenshotPaste || state.saveScreenshots { normalActionOption }
                }
                Card {
                    FeatureHeader(symbol: "keyboard", colour: .purple, title: "\(state.typingShortcutLabel) types into ScreenConnect",
                                  detail: "In a remote session, \(state.typingShortcutLabel) types your copied text key by key. Works on login screens where paste does not. Esc stops it.",
                                  isOn: $state.remoteTyping)
                    if state.remoteTyping { typingOptions }
                }
                if state.remoteTyping {
                    Card { passwordOptions }
                }
                Card {
                    FeatureHeader(symbol: "command", colour: .indigo, title: "Mac shortcuts in ScreenConnect sessions",
                                  detail: "With the pointer over a remote session, Mac shortcuts work there the way you expect. Anywhere else they work on this Mac as always.",
                                  isOn: $state.sessionShortcuts)
                    if state.sessionShortcuts { sessionShortcutOptions }
                }
                Card {
                    FeatureHeader(symbol: "macwindow.badge.plus", colour: .teal, title: "\(state.captureShortcutLabel) captures the ScreenConnect window",
                                  detail: "One press takes a screenshot of the whole session window, no dragging. It is then handled like any other screenshot.",
                                  isOn: $state.captureWindow)
                    if state.captureWindow { captureOptions }
                }
                Card {
                    FeatureHeader(symbol: "folder.badge.plus", colour: .orange, title: "Save screenshots for documentation",
                                  detail: "Every screenshot is also filed under SpeedyBot Documentation, in a folder named for the incident.",
                                  isOn: $state.saveScreenshots)
                    if state.saveScreenshots { DocumentationRow(state: state, inset: 0) }
                }
            }
            .disabled(!state.masterEnabled)
            .opacity(state.masterEnabled ? 1 : 0.55)

            Text("General").font(.headline).padding(.leading, 4).padding(.top, 4)
            Card {
                ToggleRow(title: "Open Speedy Bot at login", caption: state.loginItemNote,
                          isOn: Binding(get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) }))
                RowDivider()
                UpdateRow(state: state, updater: state.updater)
            }

            HStack {
                Spacer()
                Button("Quit Speedy Bot") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: 760, alignment: .leading)
        .tint(.fmGreen)
    }

    // MARK: pieces

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(LinearGradient(colors: [.fmGreen, Color(red: 0.07, green: 0.62, blue: 0.27)], startPoint: .top, endPoint: .bottom))
                Image(systemName: "hare.fill").font(.system(size: 21, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 44, height: 44)
            .saturation(state.mode == .off ? 0 : 1)   // green unless Speedy Bot is Off
            VStack(alignment: .leading, spacing: 1) {
                Text("Speedy Bot").font(.title2.weight(.semibold))
                Text(statusText).font(.callout).foregroundStyle(state.active ? Color.fmGreen : Color.secondary)
            }
            Spacer()
            Picker("Speedy Bot", selection: $state.mode) {
                ForEach(MasterMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Auto: Speedy Bot only works while a ScreenConnect session is open.")
        }
    }

    private var statusText: String {
        switch state.mode {
        case .off: return "Off"
        case .on: return "On"
        case .auto: return state.screenConnectOpen ? "On: a ScreenConnect session is open" : "Waiting for a ScreenConnect session"
        }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Accessibility permission needed", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            Text("Speedy Bot presses ⌘V and types for you, and macOS only allows that for apps you approve. Turn on Speedy Bot under Privacy & Security > Accessibility.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Open Accessibility Settings") { state.requestAccessibility() }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var pasteDetail: String {
        let how: String
        switch state.pasteTrigger {
        case .hover: how = "move the pointer onto \(state.pasteTargetNames)"
        case .doubleClick: how = "double-click in \(state.pasteTargetNames)"
        case .tripleClick: how = "triple-click in \(state.pasteTargetNames)"
        case .shortcut: how = "press your shortcut"
        }
        return "Take a screenshot, then \(how). It goes into the message box."
    }

    /// Grok's own app and the browsers that are installed, in priority order.
    private var installedPlaces: [String] {
        state.placePriority.filter { place in
            place == PasteTarget.appPlace || NSWorkspace.shared.urlForApplication(withBundleIdentifier: place) != nil
        }
    }

    @ViewBuilder private var pasteOptions: some View {
        RowDivider()
        OptionRow(title: "Paste into",
                  caption: state.pasteTargets.contains(.grok) ? "Grok counts as the Grok app, or grok.com open in Safari, Chrome, Arc, Brave or Edge." : nil) {
            HStack(spacing: 14) {
                ForEach(PasteTarget.allCases) { target in
                    Toggle(target.title, isOn: Binding(
                        get: { state.pasteTargets.contains(target) },
                        set: { on in if on { state.pasteTargets.insert(target) } else { state.pasteTargets.remove(target) } }
                    )).toggleStyle(.checkbox)
                }
            }
        }
        if state.pasteTargets.count > 1 {
            RowDivider()
            OptionRow(title: "Chat priority", caption: "With more than one open and no chat just used, screenshots go to the first. ← moves one up.") {
                PriorityRow(title: "", items: state.chatPriority.filter(state.pasteTargets.contains), name: \.title) {
                    state.raisePriority($0, in: &state.chatPriority)
                }
            }
        }
        if state.pasteTargets.contains(.grok) {
            RowDivider()
            OptionRow(title: "Grok in") {
                PriorityRow(title: "", items: installedPlaces, name: PasteTarget.placeName) { state.raisePriority($0, in: &state.placePriority) }
            }
        }
        RowDivider()
        ToggleRow(title: "Auto LLM: paste into the chat app the pointer was last in",
                  caption: state.autoMCP ? "A screenshot goes to whichever of \(state.pasteTargetNames) the pointer was last over." : nil,
                  isOn: $state.autoMCP)
        RowDivider()
        OptionRow(title: "Paste when") {
            Picker("Paste when", selection: $state.pasteTrigger) {
                ForEach(PasteTrigger.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
        if state.pasteTrigger == .hover {
            RowDivider()
            OptionRow(title: "Older screenshots need a double-click",
                      caption: state.staleDoubleClick ? "Moving onto the chat pastes a fresh screenshot; one that has waited longer only pastes when you double-click in it." : nil) {
                HStack(spacing: 6) {
                    Text("after").foregroundStyle(.secondary)
                    SecondsField(value: $state.staleAfterSeconds)
                        .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 48)
                        .disabled(!state.staleDoubleClick)
                    Text("s").foregroundStyle(.secondary)
                    Toggle("", isOn: $state.staleDoubleClick).toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
            }
        }
        RowDivider()
        ToggleRow(title: "Auto-send screenshots",
                  caption: state.autoSendFromSession ? "From a ScreenConnect session a screenshot is pasted and sent straight away. Anywhere else it is sent as soon as it is pasted; with Auto LLM on too, it goes straight into the chat you were last in. Nothing is sent while you have something typed in the message box." : nil,
                  isOn: $state.autoSendFromSession)
        if state.pasteTrigger == .shortcut {
            RowDivider()
            OptionRow(title: "Shortcut", caption: "Only taken over while a screenshot is waiting. A mouse button set to send a keystroke works too.") {
                ShortcutRecorder(label: state.pasteShortcut?.label ?? "Click to set", resetLabel: nil) { state.setPasteShortcut($0) }
            }
        }
    }

    @ViewBuilder private var normalActionOption: some View {
        RowDivider()
        ToggleRow(title: "Also do my normal screenshot action",
                  caption: state.keepNormalScreenshots
                    ? "Screenshots still save where they always do and still pop up in the corner. The paste waits for the saved file: about 5 seconds while the corner preview is on."
                    : "Off: screenshots go straight to the clipboard instead of being saved, so the paste is instant.",
                  isOn: $state.keepNormalScreenshots)
        if let note = state.screenshotNote { NoteRow(text: note, colour: .orange) }
    }

    @ViewBuilder private var typingOptions: some View {
        RowDivider()
        OptionRow(title: "Shortcut", caption: "New lines are typed as Shift+Enter, so a message is not sent halfway through.") {
            ShortcutRecorder(label: state.typingShortcutLabel,
                             resetLabel: state.typingShortcut == nil ? nil : HotKeySpec.defaultLabel) { state.setTypingShortcut($0) }
        }
        RowDivider()
        ToggleRow(title: "Computer paste: ⌘V types this Mac's clipboard",
                  caption: "In the session window you are working in, wherever the pointer is. On Windows, ⌘ is kept from opening the Start menu. In ScreenConnect's chat, ⌘V still pastes as usual.",
                  isOn: $state.computerPaste)
    }

    @ViewBuilder private var passwordOptions: some View {
        CardTitle(symbol: "key.fill", colour: .blue, title: "1Password passwords",
                  detail: "\(state.passwordShortcutLabel) in a session (or the keypad's Password key) opens your logins beside the session, the likeliest first. Click one to type it.")
        RowDivider()
        OptionRow(title: "Setup", caption: OnePasswordSetup.summary(app: OnePasswordSetup.appURL != nil, tool: OnePassword.cliPath != nil, worked: OnePassword.hasWorked)) {
            Button(OnePassword.hasWorked ? "Check…" : "Set Up…") { state.showOnePasswordSetup?() }
        }
        RowDivider()
        OptionRow(title: "Shortcut", caption: "⌘ or ⌥ need ⇧ or ⌃ with them, or Windows opens a menu.") {
            ShortcutRecorder(label: state.passwordShortcutLabel,
                             resetLabel: state.passwordShortcut == nil ? nil : HotKeySpec.defaultPasswordLabel) { state.setPasswordShortcut($0) }
        }
        RowDivider()
        OptionRow(title: "After the password", caption: passwordEnterCaption) {
            Picker("After the password", selection: $state.passwordEnter) {
                ForEach(PasswordEnter.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden().fixedSize()
        }
        RowDivider()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Panel rows")
                Spacer()
                if state.passwordSlots != PanelSlot.defaultOrder {
                    Button("Reset") { state.resetPasswordSlots() }.buttonStyle(.link)
                        .help("Back to Password, Login info, Username, Username + Password")
                }
            }
            PriorityRow(title: "", items: state.passwordSlots, name: \.title) { state.movePasswordSlot($0, by: -1) }
            Text("Click an arrow to move the item to its right one place left. In the panel, right-click a button and choose Move Left or Move Right. Return in the panel presses the first button, now \(PanelSlot.returnKind(in: state.passwordSlots).title).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var passwordEnterCaption: String {
        let signIn = "Windows sign-in screens and admin prompts always get Enter, so they sign straight in."
        switch state.passwordEnter {
        case .never: return signIn
        case .afterReturn: return "Return in the panel types with the row's first button, then Enter (none after Username alone). A click, 1–5 or \(state.passwordShortcutLabel) again types it without. " + signIn
        case .always: return "Enter is pressed a tenth of a second after the password's last key. Username alone never gets one."
        }
    }

    @ViewBuilder private var sessionShortcutOptions: some View {
        RowDivider()
        ToggleRow(title: "⌘Space: Spotlight on a Mac session", isOn: $state.sessionSpotlight)
        RowDivider()
        ToggleRow(title: "⌘Tab: the app switcher (⇧⌘Tab goes back)", isOn: $state.sessionAppSwitcher)
        RowDivider()
        ToggleRow(title: "Windows sessions: ⌘C is Ctrl+C, ⌘Tab Alt+Tab, ⌘Q Alt+F4…",
                  caption: "⌘ works as Ctrl, ⇧⌘Z is Ctrl+Y, ⌘Space opens Windows search, ⌘← ⌘→ go to the start and end of the line, ⌥← ⌥→ jump a word; ⌘ or ⌥ alone sends nothing.",
                  isOn: $state.sessionWindowsKeys)
        NoteRow(text: "Where the pointer is when you press ⌘ decides, until you let go. Each machine is recognised from its screen the first time; until then keys go to it as they always did. If one is not recognised, choose Windows or Mac for it in the menu bar. In full screen, move the pointer to the top edge to use these on this Mac.", colour: .secondary)
        if let note = state.sessionShortcutsNote { NoteRow(text: note, colour: .orange) }
    }

    @ViewBuilder private var captureOptions: some View {
        RowDivider()
        OptionRow(title: "Shortcut", caption: "macOS asks for Screen Recording permission the first time.") {
            ShortcutRecorder(label: state.captureShortcutLabel,
                             resetLabel: state.captureShortcut == nil ? nil : WindowCaptureController.defaultShortcut.label) { state.setCaptureShortcut($0) }
        }
        RowDivider()
        ToggleRow(title: "Multi-capture: load into the LLM, don't send",
                  caption: state.multiCapture ? "Each \(state.captureShortcutLabel) capture goes straight into the message box of \(state.pasteTargetNames) and focus comes back to ScreenConnect, so you can gather several, then send them yourself." : nil,
                  isOn: $state.multiCapture)
    }
}

// MARK: System Settings-style building blocks

extension Color {
    /// A card's fill: white on the light page, a lighter grey on the dark one (as System Settings draws its groups).
    static let cardFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.055) : NSColor.white
    })
}

/// A rounded group of rows.
private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.cardFill))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// A coloured rounded square with a white symbol, as System Settings marks its rows.
private struct SettingsIcon: View {
    let symbol: String
    let colour: Color
    var body: some View {
        Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(colour.gradient))
    }
}

/// A card's first row: icon, title, a line on what it does, and the feature's switch on the right.
private struct FeatureHeader: View {
    let symbol: String
    let colour: Color
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsIcon(symbol: symbol, colour: colour)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle(title, isOn: $isOn).toggleStyle(.switch).labelsHidden()
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

/// A card's first row without a switch of its own.
private struct CardTitle: View {
    let symbol: String
    let colour: Color
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SettingsIcon(symbol: symbol, colour: colour)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

/// The thin line between a card's rows.
private struct RowDivider: View {
    var body: some View { Divider().padding(.leading, 14) }
}

/// A row: its label (and a grey line under it) on the left, its control on the right.
private struct OptionRow<Trailing: View>: View {
    let title: String
    var caption: String? = nil
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let caption { Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

/// A row with a switch on the right.
private struct ToggleRow: View {
    let title: String
    var caption: String? = nil
    @Binding var isOn: Bool
    var body: some View {
        OptionRow(title: title, caption: caption) {
            Toggle(title, isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
    }
}

/// A line of small text inside a card (a note on the rows above it).
private struct NoteRow: View {
    let text: String
    var colour: Color = .secondary
    var body: some View {
        Text(text).font(.caption).foregroundStyle(colour).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.bottom, 10).padding(.top, 2)
    }
}

/// A whole-seconds field that edits a draft and commits a clamped value, so the number shown is the rule in force.
private struct SecondsField: View {
    @Binding var value: Int
    var range: ClosedRange<Int> = 1...1800
    @State private var draft: Int?
    @FocusState private var focused: Bool

    var body: some View {
        TextField("30", value: $draft, format: .number.grouping(.never))
            .focused($focused)
            .onSubmit(commit)
            .onChange(of: focused) { isFocused in if !isFocused { commit() } }
            .onChange(of: value) { draft = $0 }
            .onAppear { draft = value }
            // Clicking elsewhere or switching apps does not end editing on macOS, so commit then too.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in commit() }
            .onDisappear(perform: commit)
    }

    private func commit() {
        let clamped = min(max(draft ?? value, range.lowerBound), range.upperBound)
        if clamped != value { value = clamped }
        draft = clamped
    }
}

/// The pages of the window.
enum MainPage: String, CaseIterable, Identifiable {
    case switches, multiPing
    var id: String { rawValue }
    var title: String {
        switch self {
        case .switches: return "Speedy Bot"
        case .multiPing: return "Multi Ping"
        }
    }
    var symbol: String {
        switch self {
        case .switches: return "hare.fill"
        case .multiPing: return "dot.radiowaves.left.and.right"
        }
    }
}

/// The window: a sidebar with the pages on the left, the chosen page on the right (scrolling when it is
/// taller than the window).
struct MainWindowContent: View {
    @ObservedObject var state: AppState

    /// The size Typeless opens at; the tech's own size is remembered after that.
    static let defaultSize = NSSize(width: 1080, height: 750)
    static let minSize = NSSize(width: 840, height: 560)

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(state: state)
            Divider()
            ScrollView(.vertical) {
                Group {
                    switch state.page {
                    case .switches: MainView(state: state)
                    case .multiPing: MultiPingView(state: state.multiPing)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: Self.minSize.width, minHeight: Self.minSize.height)
    }
}

private struct Sidebar: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(colors: [.fmGreen, Color(red: 0.07, green: 0.62, blue: 0.27)], startPoint: .top, endPoint: .bottom))
                    Image(systemName: "hare.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 26, height: 26)
                .saturation(state.mode == .off ? 0 : 1)   // green unless Speedy Bot is Off
                Text("Speedy Bot").font(.headline)
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
            ForEach(MainPage.allCases) { page in
                Button { state.page = page } label: {
                    HStack(spacing: 9) {
                        Image(systemName: page.symbol).frame(width: 18)
                        Text(page.title)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 7)
                    .padding(.horizontal, 10)
                    .background(state.page == page ? Color.primary.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
            VStack(alignment: .leading, spacing: 3) {
                Text(state.mode.title).font(.caption.weight(.semibold)).foregroundStyle(state.active ? Color.fmGreen : Color.secondary)
                Text(state.mode == .auto
                     ? (state.screenConnectOpen ? "A ScreenConnect session is open" : "Waiting for a ScreenConnect session")
                     : (state.mode == .on ? "Working everywhere" : "Not doing anything"))
                    .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                Text("Version \(Updater.currentVersion)").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
        }
        .padding(12)
        .frame(width: 200)
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}

/// Automatic updates: on/off, beta versions, a manual check, and what the updater last found.
private struct UpdateRow: View {
    @ObservedObject var state: AppState
    @ObservedObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OptionRow(title: "Update automatically", caption: updater.status.isEmpty ? nil : updater.status) {
                HStack(spacing: 10) {
                    Button("Check Now") { updater.check(userAsked: true) }.controlSize(.small)
                    Toggle("Update automatically", isOn: $state.autoUpdate).toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
            }
            RowDivider()
            ToggleRow(title: "Include beta versions", isOn: $state.betaUpdates)
        }
    }
}

/// Incident number field and the folder the screenshots go to.
private struct DocumentationRow: View {
    @ObservedObject var state: AppState
    let inset: CGFloat
    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RowDivider()
            OptionRow(title: "Incident") {
                TextField(Incident.placeholder, text: $draft)
                    .textFieldStyle(.roundedBorder).frame(width: 240)
                    .focused($editing)
                    .onSubmit { commit() }
                    .onChange(of: editing) { isEditing in if !isEditing { commit() } }
                    .onChange(of: draft) { text in if text != state.incident { state.incidentDraft = text } }
            }
            RowDivider()
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(folderText).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Button("Open") { state.openDocsFolder() }.controlSize(.small)
                Button("Change…") { state.chooseDocsRoot() }.controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
        }
        .onAppear { draft = state.incident }
        .onChange(of: state.incident) { draft = $0 }
    }

    private var folderText: String {
        let home = NSHomeDirectory()
        let path = Documentation.folder(root: state.docsRoot, incident: state.incident).path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func commit() {
        state.setIncident(draft)
        draft = state.incident
    }
}

/// The one window of the app.
@MainActor
final class MainWindowController {
    private let window: NSWindow
    private var resizeObserver: NSObjectProtocol?

    init(state: AppState) {
        let host = NSHostingController(rootView: MainWindowContent(state: state))
        host.sizingOptions = [.minSize]
        window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = "Speedy Bot"
        window.isReleasedWhenClosed = false
        window.contentMinSize = MainWindowContent.minSize
        // Typeless-sized, or as big as a small screen allows; the size the tech drags it to is remembered.
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        window.setContentSize(NSSize(width: min(MainWindowContent.defaultSize.width, visible.width - 40),
                                     height: min(MainWindowContent.defaultSize.height, visible.height - 60)))
        window.center()
        window.setFrameAutosaveName("SpeedyBotMain")
        // AppKit does not pull a window back when it grows past the bottom of the screen.
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let window, let visible = window.screen?.visibleFrame else { return }
                var origin = window.frame.origin
                guard origin.y < visible.minY else { return }
                origin.y = min(visible.minY, visible.maxY - window.frame.height)   // taller than the screen: pin the top
                window.setFrameOrigin(origin)
            }
        }
    }

    /// Draws one page at the window's standard size without showing anything (for the README and checks).
    @MainActor static func snapshot(state: AppState, page: MainPage, to url: URL, height: CGFloat? = nil) -> Bool {
        state.page = page
        let host = NSHostingView(rootView: MainWindowContent(state: state).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: NSSize(width: MainWindowContent.defaultSize.width, height: height ?? MainWindowContent.defaultSize.height))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

/// A priority order as a row: "1 Grok  ← 2 ChatGPT  ← 3 Claude"; the arrow moves that entry up one place.
private struct PriorityRow<Item: Hashable>: View {
    let title: String
    let items: [Item]
    let name: (Item) -> String
    let raise: (Item) -> Void

    var body: some View {
        HStack(spacing: 6) {
            if !title.isEmpty { Text(title).fixedSize() }
            ForEach(Array(items.enumerated()), id: \.element) { index, item in
                if index > 0 {
                    Button { raise(item) } label: { Image(systemName: "arrow.left") }
                        .buttonStyle(.borderless).help("Move \(name(item)) up")
                }
                Text("\(index + 1) \(name(item))").lineLimit(1).fixedSize()
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(index == 0 ? Color.controlOn.opacity(0.18) : Color.primary.opacity(0.06), in: Capsule())
            }
            if !title.isEmpty { Spacer(minLength: 0) }
        }
    }
}
