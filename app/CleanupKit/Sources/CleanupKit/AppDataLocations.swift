// AppDataLocations — roots for large app-data inventory (not junk-cache tables).

import Foundation

public enum AppDataLocations {
    private static let defaultHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    private static var home: String { defaultHome }

    /// Roots allowed for **inventory scan only** (exact path or under prefix).
    /// 删除闸见 `ProtectedMediaRoots`：媒体库根可盘点，但清理/卸载一律拒绝。
    public static let allowedRoots: [String] = [
        "\(defaultHome)/Library/Application Support/com.apple.wallpaper/aerials",
        "\(defaultHome)/Library/Application Support/com.netease.mumu.nemux",
        "\(defaultHome)/Library/Application Support/SpeakSend",
        "\(defaultHome)/.colima",
        "\(defaultHome)/.ollama",
        "\(defaultHome)/.lmstudio",
        "\(defaultHome)/.cache/llama.cpp",
        "\(defaultHome)/.cache/whisper",
        "\(defaultHome)/Music/Music Library.musiclibrary",
        "\(defaultHome)/Music/Music",
        "\(defaultHome)/Movies/TV",
        "\(defaultHome)/Movies/Videos",
        "\(defaultHome)/Pictures/Photos Library.photoslibrary"
    ]

    public static func isUnderAllowedRoot(_ path: String) -> Bool {
        isUnderAllowedRootNormalized(PathGate.normalize(path))
    }

    /// Always resolves allowed inventory roots live (no cross-call cache) so post-launch
    /// symlink relocations cannot bypass protection.
    static func isUnderAllowedRootNormalized(_ resolved: String) -> Bool {
        for r in allowedRoots {
            let nr = PathGate.normalize(r)
            if PathGate.hasComponentPrefix(resolved, prefix: nr) { return true }
        }
        return false
    }

    public static func normalize(_ path: String) -> String {
        PathGate.normalize(path)
    }
}
