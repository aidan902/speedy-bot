// Temporary check, not part of the app. The app's own session-shortcut files are built into this check as they
// are. They use one test from the app's typing code (App/RemoteTyping.swift), which drags the rest of the app in;
// this is that one test, word for word.
struct FocusProbe {
    static func isChatOrStatus(_ title: String?) -> Bool {
        guard let title else { return false }
        return title.hasPrefix("Chat - ") || title.hasPrefix("Status - ")
    }
}
