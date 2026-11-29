import Foundation

/// What the user wants out of a link.
public enum Mode: String, CaseIterable, Identifiable, Sendable {
    case audio, video

    public var id: String { rawValue }
    public var label: String { self == .audio ? "Audio (MP3)" : "Video" }
    public var noun: String { self == .audio ? "song" : "video" }

    /// "1 song", "3 videos"…
    public func count(_ n: Int) -> String { n == 1 ? "1 \(noun)" : "\(n) \(noun)s" }
}

/// A file yt-dlp finished, with what's needed to decide whether it must be converted for Mac playback.
public struct SavedFile: Equatable, Sendable {
    public var url: URL
    public var vcodec: String
    public var acodec: String
    public var kbps: Double?
    public var height: Int?
    public var duration: Double?

    public init(url: URL, vcodec: String, acodec: String, kbps: Double? = nil, height: Int? = nil,
                duration: Double? = nil) {
        self.url = url
        self.vcodec = vcodec
        self.acodec = acodec
        self.kbps = kbps
        self.height = height
        self.duration = duration
    }

    private static func isAbsent(_ codec: String) -> Bool {
        let c = codec.lowercased()
        return c.isEmpty || c == "none" || c == "na"
    }

    /// QuickTime, Photos, iPhone and AirPlay play H.264 and HEVC; VP9 and AV1 (YouTube's 1440p/4K streams)
    /// need converting.
    public var needsVideoConversion: Bool {
        if Self.isAbsent(vcodec) { return false }
        let c = vcodec.lowercased()
        return !["avc", "h264", "hev", "hvc", "h265"].contains { c.hasPrefix($0) }
    }

    /// Opus (and anything other than AAC) doesn't play inside an .mp4 on Apple devices.
    public var needsAudioConversion: Bool {
        if Self.isAbsent(acodec) { return false }
        let c = acodec.lowercased()
        return !(c.hasPrefix("mp4a") || c.hasPrefix("aac"))
    }

    public var needsConversion: Bool { needsVideoConversion || needsAudioConversion }

    /// HEVC bitrate (kbps) a bit above the source's, so the conversion is visually lossless.
    public var targetVideoBitrate: Int {
        let factor = vcodec.lowercased().hasPrefix("av01") ? 1.6 : 1.25
        if let kbps, kbps > 0 { return min(Int(kbps * factor), 80_000) }
        switch height ?? 1080 {
        case 2160...: return 30_000
        case 1440...: return 16_000
        case 1080...: return 10_000
        default: return 6_000
        }
    }
}
