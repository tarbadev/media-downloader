import Foundation

/// Re-encodes videos Apple devices can't play (VP9/AV1 video, Opus audio) into HEVC/AAC .mp4 files.
public struct Converter: Sendable {
    public let ffmpeg: URL

    public init(ffmpeg: URL) {
        self.ffmpeg = ffmpeg
    }

    /// Where the converted file is written before it replaces the original.
    public static func temporaryURL(for file: URL) -> URL {
        file.deletingPathExtension().appendingPathExtension("converting.mp4")
    }

    public static func arguments(for file: SavedFile, output: URL) -> [String] {
        var args = ["-hide_banner", "-loglevel", "error", "-nostats", "-y", "-i", file.url.path,
                    "-map", "0", "-map_metadata", "0", "-map_chapters", "0", "-c", "copy"]
        if file.needsVideoConversion {
            // Only the main picture is re-encoded; the embedded cover image is copied as-is. The Mac's hardware
            // encoder is used when available, Apple's software encoder otherwise (e.g. in virtual machines).
            args += ["-c:v:0", "hevc_videotoolbox", "-allow_sw", "1", "-b:v:0", "\(file.targetVideoBitrate)k",
                     "-tag:v:0", "hvc1", "-pix_fmt:v:0", "yuv420p"]
        }
        if file.needsAudioConversion {
            args += ["-c:a", "aac_at", "-b:a", "256k"]
        }
        args += ["-movflags", "+faststart", "-progress", "pipe:1", output.path]
        return args
    }

    /// Converts `file` in place. Returns false (leaving the original untouched) if ffmpeg fails or is
    /// interrupted through `runner`.
    public func convert(_ file: SavedFile, runner: ProcessRunner, queue: DispatchQueue = .main,
                        onProgress: @escaping (Double) -> Void = { _ in }) async -> Bool {
        let tmp = Self.temporaryURL(for: file.url)
        let duration = file.duration ?? 0
        let code = await runner.run(ffmpeg, Self.arguments(for: file, output: tmp), queue: queue, onStdout: { line in
            guard duration > 0, line.hasPrefix("out_time_us="),
                  let us = Double(line.dropFirst("out_time_us=".count)) else { return }
            onProgress(min(max(us / 1_000_000 / duration, 0), 1))
        })
        let fm = FileManager.default
        guard code == 0, fm.fileExists(atPath: tmp.path) else {
            try? fm.removeItem(at: tmp)
            return false
        }
        do {
            _ = try fm.replaceItemAt(file.url, withItemAt: tmp)
            return true
        } catch {
            try? fm.removeItem(at: tmp)
            return false
        }
    }
}

/// Removes the leftovers of a cancelled run: partial downloads, unmerged streams, thumbnails waiting to be
/// embedded, half-converted files, and playlist folders that ended up empty.
public enum PartialFiles {
    static func isLeftover(_ name: String) -> Bool {
        let n = name.lowercased()
        if n.hasSuffix(".part") || n.contains(".part-frag") || n.hasSuffix(".ytdl") || n.contains(".temp.")
            || n.hasSuffix(".converting.mp4") {
            return true
        }
        // Unmerged streams are named like "Title.f313.webm".
        if n.range(of: #"\.f\d+(-\d+)?\.[a-z0-9]+$"#, options: .regularExpression) != nil { return true }
        return ["jpg", "jpeg", "webp", "png"].contains((n as NSString).pathExtension)
    }

    /// Deletes leftovers created at or after `since` in `folder` and its direct subfolders, except `keep`.
    public static func clean(folder: URL, since: Date, keep: [URL]) {
        let fm = FileManager.default
        let keepPaths = Set(keep.map { $0.standardizedFileURL.path })
        func created(_ url: URL) -> Date? {
            try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
        }
        func cleanFiles(in dir: URL) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey]) else { return }
            for item in items where !keepPaths.contains(item.standardizedFileURL.path) {
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if !isDir, isLeftover(item.lastPathComponent), let date = created(item), date >= since {
                    try? fm.removeItem(at: item)
                }
            }
        }
        cleanFiles(in: folder)
        let subdirs = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for dir in subdirs where (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            cleanFiles(in: dir)
            if let date = created(dir), date >= since,
               (try? fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }.isEmpty) == true {
                try? fm.removeItem(at: dir)
            }
        }
    }
}
