import Foundation

public enum LinkDetector {
    static let mediaHosts = ["youtube.com", "youtu.be", "vimeo.com", "soundcloud.com", "bandcamp.com"]

    /// The trimmed text if it's an http(s) link, from a known media site unless `anyHost` is set.
    /// Used to pre-fill the link field from the clipboard.
    public static func link(in text: String?, anyHost: Bool = false) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.contains(" "),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return nil }
        if anyHost { return text }
        return mediaHosts.contains { host == $0 || host.hasSuffix(".\($0)") } ? text : nil
    }
}

/// Decides when to pre-fill the empty link field from the clipboard: once per copy, and never with a link that
/// was already queued (the clipboard usually still holds it long after it was added).
public struct ClipboardSuggester {
    private var handledChange: Int?
    private var queuedLinks: Set<String> = []

    public init() {}

    /// Remembers a link that was added to the queue, so it isn't suggested again.
    public mutating func didQueue(_ link: String) {
        queuedLinks.insert(link.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The media link to put in the field, if the clipboard holds one worth suggesting. `changeCount` is the
    /// pasteboard's, which changes with every copy; `isQueued` covers links queued in earlier sessions.
    public mutating func suggestion(clipboard: String?, changeCount: Int, isQueued: (String) -> Bool = { _ in false }) -> String? {
        guard changeCount != handledChange else { return nil }
        handledChange = changeCount
        guard let link = LinkDetector.link(in: clipboard), !queuedLinks.contains(link), !isQueued(link) else { return nil }
        return link
    }
}

public enum FriendlyError {
    /// Turns a yt-dlp error into something a non-technical person can act on.
    public static func message(for error: String) -> String {
        let e = error.lowercased()
        if e.contains("is not a valid url") || e.contains("unsupported url") {
            return "That link isn't supported. Copy the link of a video, song, album or playlist and try again."
        }
        if e.contains("sign in to confirm") {
            return "YouTube is blocking downloads right now. Try again later."
        }
        if e.contains("private video") || e.contains("unavailable") || e.contains("not available") {
            return "This video isn't available (it may be private or removed)."
        }
        if e.contains("unable to download") || e.contains("nodename nor servname") || e.contains("timed out")
            || e.contains("network") {
            return "Couldn't connect. Check the internet connection and try again."
        }
        // Drop yt-dlp's "[youtube] abc123: " prefix from anything else.
        return error.replacingOccurrences(of: #"^\[[^\]]+\] [^:]+: "#, with: "", options: .regularExpression)
    }
}
