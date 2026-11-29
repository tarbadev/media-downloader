import Foundation

/// Everything needed to build the yt-dlp command for one download.
public struct DownloadRequest: Equatable, Sendable {
    public var url: String
    public var mode: Mode
    public var folder: URL
    public var ffmpeg: URL
    public var deno: URL?
    /// yt-dlp `-I` selection (e.g. "1:3"); used by tests to keep playlist downloads short.
    public var playlistItems: String?

    public init(url: String, mode: Mode, folder: URL, ffmpeg: URL, deno: URL? = nil, playlistItems: String? = nil) {
        self.url = url
        self.mode = mode
        self.folder = folder
        self.ffmpeg = ffmpeg
        self.deno = deno
        self.playlistItems = playlistItems
    }

    /// Playlists/albums go into their own folder with numbered items; single items go straight into `folder`.
    public static let outputTemplate = "%(playlist_title|.)s/%(playlist_index&{:02d} - |)s%(title)s.%(ext)s"
    /// Highest resolution & frame rate first; at equal resolution prefer SDR and Mac-native H.264 + AAC
    /// (no conversion needed). Anything else gets converted to HEVC afterwards.
    public static let videoSort = "res,fps,+hdr,vcodec:h264,acodec:aac"

    public var arguments: [String] {
        var args = [
            "--ignore-config", "--no-update", "--no-warnings",
            "--newline", "--progress", "--no-simulate",
            "--embed-metadata", "--embed-thumbnail", "--convert-thumbnails", "jpg",
            "--parse-metadata", "%(playlist_index|)s:%(track_number)s",
            // A song/video link that also mentions a playlist downloads just that item.
            "--no-playlist",
            "--ignore-errors", "--no-mtime",
            "--ffmpeg-location", ffmpeg.path,
            "-P", folder.path,
            "-o", Self.outputTemplate,
            "--print", "before_dl:ITEM\t%(playlist_index|)s\t%(n_entries|)s\t%(playlist_title|)s\t%(title)s",
            "--print", "after_move:SAVED\t%(vcodec|)s\t%(acodec|)s\t%(vbr,tbr|)s\t%(height|)s\t%(duration|)s\t%(filepath)s",
            "--progress-template", "download:PROGRESS\t%(info.vcodec)s\t%(progress._percent_str)s",
        ]
        switch mode {
        case .audio:
            // Best audio, converted to the highest-quality MP3 setting (VBR V0).
            args += ["-f", "bestaudio/best", "-x", "--audio-format", "mp3", "--audio-quality", "0"]
        case .video:
            args += ["-f", "bv*+ba/b", "-S", Self.videoSort, "--merge-output-format", "mp4", "--embed-chapters"]
        }
        if let playlistItems { args += ["-I", playlistItems] }
        if let deno { args += ["--js-runtimes", "deno:\(deno.path)"] }
        args += ["--", url]
        return args
    }
}

/// One line of yt-dlp's stdout, as printed by the templates in `DownloadRequest.arguments`.
public enum DownloaderEvent: Equatable, Sendable {
    case item(index: Int?, total: Int?, playlist: String?, title: String)
    case progress(isAudioStream: Bool, fraction: Double)
    case saved(SavedFile)

    public static func parse(_ line: String) -> DownloaderEvent? {
        let parts = line.components(separatedBy: "\t")
        switch parts[0] {
        case "ITEM" where parts.count >= 5:
            return .item(index: Int(parts[1]), total: Int(parts[2]), playlist: parts[3].isEmpty ? nil : parts[3],
                         title: parts[4...].joined(separator: "\t"))
        case "PROGRESS" where parts.count >= 3:
            let text = parts[2].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")
            let fraction = min(max((Double(text) ?? 0) / 100, 0), 1)
            return .progress(isAudioStream: parts[1] == "none", fraction: fraction)
        case "SAVED" where parts.count >= 7:
            return .saved(SavedFile(url: URL(fileURLWithPath: parts[6...].joined(separator: "\t")),
                                    vcodec: parts[1], acodec: parts[2], kbps: Double(parts[3]),
                                    height: Int(parts[4]), duration: Double(parts[5])))
        default:
            return nil
        }
    }

    /// The message of an `ERROR:` line on yt-dlp's stderr, nil for anything else.
    public static func errorMessage(fromStderr line: String) -> String? {
        guard line.hasPrefix("ERROR:") else { return nil }
        return String(line.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces)
    }
}

public enum ProgressMath {
    /// Progress within one item. Videos come down as two streams: picture (~90% of the bytes), then sound.
    public static func item(mode: Mode, isAudioStream: Bool, fraction: Double) -> Double {
        guard mode == .video else { return fraction }
        return isAudioStream ? 0.9 + 0.1 * fraction : 0.9 * fraction
    }

    /// Overall progress across a playlist (item `index` of `total`, 1-based).
    public static func overall(index: Int?, total: Int?, item: Double) -> Double {
        guard let index, let total, total > 1 else { return item }
        return (Double(index - 1) + item) / Double(total)
    }

    /// What a queue row shows under the title: which item of a playlist, or just that it's downloading.
    public static func status(mode: Mode, index: Int?, total: Int?, title: String) -> String {
        guard let index, let total, total > 1 else { return "Downloading…" }
        return "\(mode.noun.capitalized) \(index) of \(total) · \(title)"
    }
}
