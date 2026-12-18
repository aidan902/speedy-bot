import Foundation
import os

/// State shared between the (unsandboxed) app and the (sandboxed) Control Center extension.
enum SpeedyShared {
    /// macOS-style app group: <TeamID>.<anything>. Needs no provisioning profile.
    /// Comes from Info.plist (SBAppGroup = $(SB_GROUP_ID)) so app, extension and entitlements can never disagree.
    static let groupID = Bundle.main.object(forInfoDictionaryKey: "SBAppGroup") as? String ?? "SRPFLCC723.net.fm.speedybot"

    /// Master switch. This is the one the Control Center control flips.
    static let enabledKey = "enabled"
    static let screenshotPasteKey = "screenshotPaste"
    static let remoteTypingKey = "remoteTyping"
    static let fastTypingKey = "fastTyping"
    static let saveScreenshotsKey = "saveScreenshots"
    static let incidentKey = "incident"
    /// The last three incident labels used, newest first (the keypad's ticket page offers them).
    static let recentIncidentsKey = "recentIncidents"
    /// When the current incident was set (seconds since 1970): it is forgotten at the next 7 pm.
    static let incidentSetAtKey = "incidentSetAt"
    static let docsFolderKey = "docsFolder"
    /// Leave the system's screenshot behaviour alone (saved file, corner preview) and pick the saved file up instead.
    static let keepNormalScreenshotsKey = "keepNormalScreenshots"
    /// What makes an armed screenshot paste into ChatGPT: "hover", "doubleClick", "tripleClick" or "shortcut".
    static let pasteTriggerKey = "pasteTrigger"
    /// Which chat apps a screenshot may be pasted into ("chatGPT", "claude", "grok").
    static let pasteTargetsKey = "pasteTargets"
    /// A screenshot taken while in a ScreenConnect session is pasted into the chat and sent, with no trigger.
    static let autoSendFromSessionKey = "autoSendFromSession"
    /// Auto LLM: a screenshot goes to whichever of the ticked chat apps the pointer was last over.
    static let autoMCPKey = "autoMCP"
    /// The order chat apps are chosen in when several are open and none was just used ("chatGPT", "claude", "grok").
    static let chatPriorityKey = "chatPriority"
    /// The order Grok is chosen in: its own app ("app") or grok.com in a browser (the browser's bundle id).
    static let browserPriorityKey = "browserPriority"
    /// Window captures go into the LLM's message box without being sent, so several can be gathered.
    static let multiCaptureKey = "multiCapture"
    /// The first-run setup window has been dismissed.
    static let setupDoneKey = "setupDone"
    /// 1Password has listed its logins for Speedy Bot on this Mac (false again when it can no longer be reached).
    static let onePasswordWorkedKey = "onePasswordWorked"
    /// Which 1Password account to use when this Mac has several (its id; unset: the tool's own choice).
    static let onePasswordAccountKey = "onePasswordAccount"
    /// The 1Password setup steps have opened by themselves once (the Password key on a Mac without its tool).
    static let onePasswordSetupShownKey = "onePasswordSetupShown"
    /// The Multi Ping page: the last remote address, network size, targets, command and options.
    static let mpRemoteIPKey = "mpRemoteIP"
    static let mpPrefixKey = "mpPrefix"
    static let mpTargetsKey = "mpTargets"
    static let mpCommandKey = "mpCommand"
    static let mpPortKey = "mpPort"
    static let mpCustomKey = "mpCustom"
    static let mpOpenViaKey = "mpOpenVia"
    static let mpSlowKey = "mpSlowRemote"
    /// One command for every device, or a command per device (kept by address), and devices left out.
    static let mpApplyToAllKey = "mpApplyToAll"
    static let mpRowCommandsKey = "mpRowCommands"
    static let mpExcludedKey = "mpExcluded"
    /// How the opened windows are arranged on the remote desktop: "off", "sideBySide" or "stacked".
    static let mpTileKey = "mpTile"
    /// The UniFi controller (the API key itself is in the keychain).
    static let unifiURLKey = "unifiURL"
    static let unifiTrustKey = "unifiTrustCertificate"
    /// "on", "off" or "auto" (only while a ScreenConnect session is open). `enabled` mirrors "not off" for the control.
    static let modeKey = "mode"
    /// The mode Speedy Bot goes back to when it is switched on again from outside (On or Auto).
    static let lastOnModeKey = "lastOnMode"
    /// speedybot://toggle, on, off, auto, start, show, multiping (a Logitech keypad key, Shortcuts, a script).
    static let urlScheme = "speedybot"
    /// In the pointer-rest mode: a screenshot older than this many seconds needs a double-click in ChatGPT instead.
    static let staleDoubleClickKey = "staleDoubleClick"
    static let staleAfterKey = "staleAfterSeconds"
    /// One shortcut captures the whole ScreenConnect session window.
    static let captureWindowKey = "captureWindow"
    /// ⌘Space and ⌘Tab go to the remote machine while the pointer is over the ScreenConnect session, and which of the two.
    static let sessionShortcutsKey = "sessionShortcuts"
    static let sessionSpotlightKey = "sessionSpotlight"
    static let sessionAppSwitcherKey = "sessionAppSwitcher"
    /// ⌘V over a session types this Mac's clipboard there; over a Windows session ⌘C is Ctrl+C, ⌘Tab Alt+Tab, and so on.
    static let sessionCommandVKey = "sessionCommandV"   // read once, to carry an earlier choice over to Computer paste
    /// Computer paste: ⌘V in a ScreenConnect session window types this Mac's clipboard there.
    static let computerPasteKey = "computerPaste"
    static let sessionWindowsKeysKey = "sessionWindowsKeys"
    /// How those shortcuts are handed to the session app: unset or "process" (posted to its process), or "front"
    /// (put back for the app that has the keyboard). No control in the window; `--check-session-keys` tries both.
    static let sessionKeyDeliveryKey = "sessionKeyDelivery"
    /// Install new versions by themselves; and whether beta versions count.
    static let autoUpdateKey = "autoUpdate"
    static let betaUpdatesKey = "betaUpdates"
    /// Set just before an update relaunches the app, so the new copy can say it was updated.
    static let updatedToKey = "updatedTo"
    /// True while the app process is alive (set at launch, cleared on quit), so the control can show the truth.
    static let appRunningKey = "appRunning"
    static let appBundleID = "net.fm.speedybot"
    /// Time stamp the control writes just before it starts the app, so that launch stays in the background.
    static let quietLaunchKey = "quietLaunchAt"

    /// Darwin notification posted by whichever side changes a value.
    static let changedNotification = groupID + ".changed"
    /// Posted by a second copy of the app so the running one shows its window.
    static let showWindowNotification = groupID + ".showWindow"
    /// Posted by the Logitech keypad plugin: type the clipboard into the session, capture the session window,
    /// paste the waiting screenshot without sending, or paste and send it. Darwin notifications can only be posted
    /// by programs running on this Mac, so unlike speedybot:// links no web page can trigger these.
    static let keyTypeNotification = groupID + ".key.type"
    static let keyCaptureNotification = groupID + ".key.capture"
    static let keyPasteNotification = groupID + ".key.paste"
    static let keyPasteSendNotification = groupID + ".key.pastesend"
    /// Keypad setting keys: auto-send on/off, Auto LLM on/off, and the incident (ticket) number popup.
    static let keyAutoSendNotification = groupID + ".key.autosend"
    static let keyAutoMCPNotification = groupID + ".key.automcp"
    static let keyTicketNotification = groupID + ".key.ticket"
    /// Keypad ticket page: use one of the three recent incident numbers, or enter a new one.
    static let keyTicket1Notification = groupID + ".key.ticket1"
    static let keyTicket2Notification = groupID + ".key.ticket2"
    static let keyTicket3Notification = groupID + ".key.ticket3"
    static let keyTicketNewNotification = groupID + ".key.ticketnew"
    /// Keypad Password key: search the local 1Password and type the pick into the ScreenConnect session.
    static let keyPasswordNotification = groupID + ".key.password"
    /// Kind string of the Control Center control.
    static let controlKind = "net.fm.speedybot.toggle"

    static let log = Logger(subsystem: "net.fm.speedybot", category: "app")

    static var defaults: UserDefaults {
        UserDefaults(suiteName: groupID) ?? .standard
    }

    static func bool(_ key: String, default fallback: Bool) -> Bool {
        defaults.object(forKey: key) as? Bool ?? fallback
    }

    static var isEnabled: Bool {
        get { bool(enabledKey, default: true) }
        set { defaults.set(newValue, forKey: enabledKey) }
    }

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString),
            nil, nil, true)
    }

    static func postChanged() { post(changedNotification) }
}
