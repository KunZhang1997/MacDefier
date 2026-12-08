// ProtectedMediaRoots — media library roots: readable for inventory, never deletable.
// TrashExecutor and UninstallExecutor share this list; do not maintain separate copies.

import Foundation

/// 媒体库禁清根：扫描可读，但任何删除路径（清理/卸载）一律拒绝。
public enum ProtectedMediaRoots {
    public static let list: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            home + "/Music/Music",
            home + "/Music/Music Library.musiclibrary",
            home + "/Movies/TV",
            home + "/Movies/Videos",
            home + "/Pictures/Photos Library.photoslibrary",
            home + "/Pictures/照片图库.photoslibrary",
        ]
    }()

    public static func contains(_ path: String) -> Bool {
        containsNormalized(PathGate.normalize(path))
    }

    /// Always resolves media library roots live (no cross-call cache) so post-launch
    /// relocated/symlinked libraries remain protected.
    static func containsNormalized(_ resolvedPath: String) -> Bool {
        for r in list {
            let nr = PathGate.normalize(r)
            if PathGate.hasComponentPrefix(resolvedPath, prefix: nr) { return true }
        }
        return false
    }
}
