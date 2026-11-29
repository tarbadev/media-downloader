import Foundation

/// Remembered choices: the last mode, and one save folder per mode.
public struct Preferences {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var mode: Mode {
        get { Mode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .audio }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "mode") }
    }

    /// The saved folder for `mode`, or ~/Downloads if none was chosen or it no longer exists.
    public func folder(for mode: Mode) -> URL {
        if let path = defaults.string(forKey: "folder.\(mode.rawValue)"),
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    public func setFolder(_ folder: URL, for mode: Mode) {
        defaults.set(folder.path, forKey: "folder.\(mode.rawValue)")
    }
}
