// PathGate — single source for scan / trash / uninstall path policy.
// Three gates share hardBlock + normalize; trash must NOT early-true AppDataLocations
// (inventory roots ≠ deletable). Uninstall .app only when path == allowAppBundle.

import Darwin
import Foundation

/// Unified path safety for CleanupKit. Prefer these over private copies in executors.
public enum PathGate {
    private static var fm: FileManager { .default }
    private static let defaultHome: String = FileManager.default.homeDirectoryForCurrentUser.path
    private static var home: String { defaultHome }

    // MARK: - Normalize

    /// 尽可能解析中间符号链接（含 leaf 不存在或目标目录不可读的 dangling/EPERM symlink）。
    /// 使用 POSIX realpath + 反向父目录回退 + 尾段 POSIX readlink，保持与 Foundation URL.resolvingSymlinksInPath()
    /// 对 `/private/tmp`、`/private/etc` 的一致规范化，同时无跨调用缓存、实时感知 symlink 变更。
    public static func normalize(_ path: String) -> String {
        let standardized = standardizeOnly(path)
        if let resolved = posixRealpathCanonical(standardized) {
            return resolved
        }
        return normalizeFallback(standardized)
    }

    @inline(__always)
    private static func canonicalizePrivatePrefix(_ resolved: String) -> String {
        var path = resolved
        // Strip APFS Data volume firmlink prefix (/System/Volumes/Data/...) so it matches
        // Foundation URL.resolvingSymlinksInPath() and canonical hard-block tables.
        if path == "/System/Volumes/Data" {
            path = "/"
        } else if path.hasPrefix("/System/Volumes/Data/") {
            let stripped = String(path.dropFirst("/System/Volumes/Data".count))
            var origSt = stat()
            var strippedSt = stat()
            if lstat(path, &origSt) == 0, lstat(stripped, &strippedSt) == 0,
               origSt.st_dev == strippedSt.st_dev, origSt.st_ino == strippedSt.st_ino {
                path = stripped
            } else {
                // Non-existing or EPERM leaf under a known macOS APFS firmlinked root:
                // verify the top-level directory itself is firmlinked to /System/Volumes/Data/<top>.
                let firstComp = stripped.split(separator: "/").first.map(String.init) ?? ""
                if !firstComp.isEmpty {
                    let topData = "/System/Volumes/Data/" + firstComp
                    let topRoot = "/" + firstComp
                    var dSt = stat()
                    var rSt = stat()
                    if lstat(topData, &dSt) == 0, lstat(topRoot, &rSt) == 0,
                       dSt.st_dev == rSt.st_dev, dSt.st_ino == rSt.st_ino {
                        path = stripped
                    }
                }
            }
        }
        // Match Foundation URL.resolvingSymlinksInPath() on macOS: strip /private for /tmp, /etc, and /var/folders
        // (keep /private/var/tmp and /private/var/log).
        if path == "/private/tmp" { return "/tmp" }
        if path.hasPrefix("/private/tmp/") {
            return "/tmp" + path.dropFirst("/private/tmp".count)
        }
        if path == "/private/etc" { return "/etc" }
        if path.hasPrefix("/private/etc/") {
            return "/etc" + path.dropFirst("/private/etc".count)
        }
        if path == "/private/var/folders" { return "/var/folders" }
        if path.hasPrefix("/private/var/folders/") {
            return "/var/folders" + path.dropFirst("/private/var/folders".count)
        }
        if path == "/private/var/db" { return "/var/db" }
        if path.hasPrefix("/private/var/db/") {
            return "/var/db" + path.dropFirst("/private/var/db".count)
        }
        return path
    }

    @inline(__always)
    private static func posixRealpathCanonical(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return path.withCString { cPath in
            guard Darwin.realpath(cPath, &buffer) != nil else { return nil }
            return canonicalizePrivatePrefix(String(cString: buffer))
        }
    }

    @inline(__always)
    private static func posixReadlink(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = path.withCString { cPath in
            Darwin.readlink(cPath, &buffer, buffer.count - 1)
        }
        guard len > 0 else { return nil }
        buffer[len] = 0
        return String(cString: buffer)
    }

    /// Resolves deepest realpath-able ancestor + tail components of `standardized`.
    private static func splitDeepestResolvedAncestor(
        _ standardized: String,
        lookupCache: (String) -> String? = { _ in nil },
        storeCache: (String, String) -> Void = { _, _ in }
    ) -> (base: String, remaining: [String]) {
        var cursor = standardized
        var tailReversed: [String] = []
        var base: String?
        while cursor.count > 1 {
            guard let slash = cursor.lastIndex(of: "/") else { break }
            let comp = cursor[cursor.index(after: slash)..<cursor.endIndex]
            if !comp.isEmpty {
                tailReversed.append(String(comp))
            }
            let parent = slash == cursor.startIndex ? "/" : String(cursor[..<slash])
            if let cached = lookupCache(parent) {
                base = cached
                break
            } else if let resolvedParent = posixRealpathCanonical(parent) {
                storeCache(parent, resolvedParent)
                base = resolvedParent
                break
            }
            cursor = parent
        }
        return (base ?? "/", tailReversed.reversed())
    }

    /// Multi-hop component-wise symlink resolver for dangling / TCC-EPERM targets (up to 32 hops).
    private static func resolveMultiHopFallback(
        _ standardized: String,
        lookupCache: (String) -> String? = { _ in nil },
        storeCache: (String, String) -> Void = { _, _ in }
    ) -> String {
        var (accumulated, remaining) = splitDeepestResolvedAncestor(
            standardized,
            lookupCache: lookupCache,
            storeCache: storeCache
        )
        var symlinkHops = 0
        var idx = 0
        while idx < remaining.count {
            let part = remaining[idx]
            idx += 1
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                if accumulated != "/" {
                    if let slash = accumulated.lastIndex(of: "/") {
                        accumulated = slash == accumulated.startIndex ? "/" : String(accumulated[..<slash])
                    } else {
                        accumulated = "/"
                    }
                }
                continue
            }
            let next = accumulated == "/" ? "/\(part)" : "\(accumulated)/\(part)"
            if symlinkHops < 32, let dest = posixReadlink(next) {
                symlinkHops += 1
                let joined: String
                if dest.hasPrefix("/") {
                    joined = standardizeOnly(dest)
                } else {
                    joined = standardizeOnly(accumulated == "/" ? "/\(dest)" : "\(accumulated)/\(dest)")
                }
                let rest = Array(remaining[idx...])
                if let resolvedTarget = posixRealpathCanonical(joined) {
                    accumulated = resolvedTarget
                    remaining = rest
                    idx = 0
                } else {
                    let split = splitDeepestResolvedAncestor(
                        canonicalizePrivatePrefix(joined),
                        lookupCache: lookupCache,
                        storeCache: storeCache
                    )
                    accumulated = split.base
                    remaining = split.remaining + rest
                    idx = 0
                }
            } else {
                accumulated = next
            }
        }
        let canonical = canonicalizePrivatePrefix(accumulated)
        return canonical.isEmpty ? "/" : standardizeOnly(canonical)
    }

    private static func normalizeFallback(_ standardized: String) -> String {
        resolveMultiHopFallback(standardized)
    }

    /// 仅单次判定作用域内的前缀解析缓存（严禁跨调用缓存，确保实时拦截 symlink 切换）
    private struct CallScope {
        let home: String
        let stdHome: String
        let resolvedHome: String
        let stdPath: String
        let resolvedPath: String
        let stdLower: String
        let resolvedLower: String
        var prefixCache: [String: String]

        init(path: String, home: String) {
            self.home = home
            let sh = PathGate.standardizeOnly(home)
            self.stdHome = sh
            let rh = PathGate.normalize(sh)
            self.resolvedHome = rh
            let sp = PathGate.standardizeOnly(path)
            self.stdPath = sp
            let rp = PathGate.normalize(sp)
            self.resolvedPath = rp
            self.stdLower = sp.lowercased()
            self.resolvedLower = rp.lowercased()
            self.prefixCache = [sh: rh]
        }

        mutating func resolvePrefix(_ rawPrefix: String) -> (std: String, resolved: String) {
            let trimmed = rawPrefix.count > 1 && rawPrefix.hasSuffix("/") ? String(rawPrefix.dropLast()) : rawPrefix
            let p = PathGate.standardizeOnly(trimmed)
            if let cached = prefixCache[p] {
                return (p, cached)
            }
            if let real = PathGate.posixRealpathCanonical(p) {
                prefixCache[p] = real
                return (p, real)
            }
            // 不存在或受限前缀：使用多跳解析并复用单次调用内祖先缓存
            var localCache = prefixCache
            let final = PathGate.resolveMultiHopFallback(
                p,
                lookupCache: { localCache[$0] },
                storeCache: { localCache[$0] = $1 }
            )
            prefixCache = localCache
            prefixCache[p] = final
            return (p, final)
        }
    }

    // MARK: - Shared hard blocks (sensitive user / system)

    /// 密钥/凭证/系统树：任何 allow 之前必须硬拒（含 symlink 落入）。
    /// 不含 Documents/Downloads 等个人目录（大文件清理需要例外）。
    public static func secretHardBlockPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return [
            h + "/Library/Keychains",
            h + "/Library/Mail",
            h + "/Library/Messages",
            h + "/Library/Mobile Documents",
            h + "/.ssh",
            h + "/.aws",
            h + "/.gnupg",
            "/System",
            "/usr/bin",
            "/usr/sbin",
            "/bin",
            "/sbin"
        ]
    }

    /// 个人数据根 + Preferences：扫描默认不进；清理除大文件闸外不整树删除。
    public static func personalDataHardBlockPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return [
            h + "/Documents",
            h + "/Desktop",
            h + "/Downloads",
            h + "/Pictures",
            h + "/Library/Preferences"
        ]
    }

    /// Paths that must never appear in junk scan / cleanup trash (resolved).
    /// Uninstall uses `uninstallHardBlockPrefixes` (Preferences 可卸单文件 plist，不在此整树拦).
    public static func sensitiveHardBlockPrefixes(home homePath: String? = nil) -> [String] {
        secretHardBlockPrefixes(home: homePath) + personalDataHardBlockPrefixes(home: homePath)
    }

    /// Uninstall residual hard blocks (no whole Preferences tree — plists gated separately).
    public static func uninstallHardBlockPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return secretHardBlockPrefixes(home: h) + [
            h + "/Documents",
            h + "/Desktop",
            h + "/Downloads",
            h + "/Pictures"
        ]
    }

    /// 密钥硬闸：原始标准化路径与解析后路径任一命中即拒。
    public static func isSecretHardBlocked(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        let prefixes = secretHardBlockPrefixes(home: h)
        if isUnderComponentPrefixes(standardizeOnly(path), prefixes) { return true }
        if isUnderComponentPrefixes(normalize(path), prefixes) { return true }
        return false
    }

    public static func isSensitiveHardBlocked(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        let prefixes = sensitiveHardBlockPrefixes(home: h)
        if isUnderComponentPrefixes(standardizeOnly(path), prefixes) { return true }
        if isUnderComponentPrefixes(normalize(path), prefixes) { return true }
        return false
    }

    public static func isUninstallHardBlocked(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        let prefixes = uninstallHardBlockPrefixes(home: h)
        if isUnderComponentPrefixes(standardizeOnly(path), prefixes) { return true }
        if isUnderComponentPrefixes(normalize(path), prefixes) { return true }
        return false
    }

    /// 不解析符号链接，仅 standardize（用于 hard-block 原始路径）
    public static func standardizeOnly(_ path: String) -> String {
        if path == "/" { return "/" }
        let utf8 = path.utf8
        if utf8.first == 0x2F, utf8.last != 0x2F, !path.hasPrefix("/private/") {
            var clean = true
            var prevSlash = false
            var i = utf8.startIndex
            while i < utf8.endIndex {
                let b = utf8[i]
                if b == 0x2F {
                    if prevSlash { clean = false; break }
                    prevSlash = true
                } else {
                    if prevSlash && b == 0x2E {
                        let next = utf8.index(after: i)
                        if next == utf8.endIndex || utf8[next] == 0x2F {
                            clean = false; break
                        }
                        if utf8[next] == 0x2E {
                            let next2 = utf8.index(after: next)
                            if next2 == utf8.endIndex || utf8[next2] == 0x2F {
                                clean = false; break
                            }
                        }
                    }
                    prevSlash = false
                }
                i = utf8.index(after: i)
            }
            if clean { return path }
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    @inline(__always)
    static func hasComponentPrefix(_ path: String, prefix: String) -> Bool {
        if path == prefix { return true }
        if prefix == "/" { return path.hasPrefix("/") }
        let pUTF8 = path.utf8
        let preUTF8 = prefix.utf8
        if pUTF8.count > preUTF8.count, pUTF8.starts(with: preUTF8) {
            return pUTF8[pUTF8.index(pUTF8.startIndex, offsetBy: preUTF8.count)] == 0x2F
        }
        // Fallback for Unicode canonical equivalence (e.g. NFC vs NFD on APFS/HFS+)
        if !pUTF8.allSatisfy({ $0 < 0x80 }) || !preUTF8.allSatisfy({ $0 < 0x80 }) {
            return path.hasPrefix(prefix + "/")
        }
        return false
    }

    /// 组件边界前缀匹配（`/foo` 不匹配 `/foobar`）
    /// 注意：不得无条件兜底整棵 `/usr`——否则会毒化 `junkAllowPrefixes` 中的
    /// `/usr/local/Homebrew/Library/Caches`；`/usr/bin`、`/usr/sbin` 已在 secret 表中硬拒。
    public static func isUnderComponentPrefixes(_ path: String, _ prefixes: [String]) -> Bool {
        let lower = path.lowercased()
        return isLowerUnderComponentPrefixes(lower, prefixes)
    }

    @inline(__always)
    private static func isLowerUnderComponentPrefixes(_ lower: String, _ prefixes: [String]) -> Bool {
        for b in prefixes {
            let bl = standardizeOnly(b).lowercased()
            if hasComponentPrefix(lower, prefix: bl) { return true }
        }
        return false
    }

    private static func isSecretHardBlocked(scope: CallScope) -> Bool {
        let prefixes = secretHardBlockPrefixes(home: scope.home)
        if isLowerUnderComponentPrefixes(scope.stdLower, prefixes) { return true }
        if scope.resolvedLower != scope.stdLower, isLowerUnderComponentPrefixes(scope.resolvedLower, prefixes) { return true }
        if scope.resolvedHome != scope.stdHome {
            let rPrefixes = secretHardBlockPrefixes(home: scope.resolvedHome)
            if isLowerUnderComponentPrefixes(scope.resolvedLower, rPrefixes) { return true }
        }
        return false
    }

    private static func isSensitiveHardBlocked(scope: CallScope) -> Bool {
        let prefixes = sensitiveHardBlockPrefixes(home: scope.home)
        if isLowerUnderComponentPrefixes(scope.stdLower, prefixes) { return true }
        if scope.resolvedLower != scope.stdLower, isLowerUnderComponentPrefixes(scope.resolvedLower, prefixes) { return true }
        if scope.resolvedHome != scope.stdHome {
            let rPrefixes = sensitiveHardBlockPrefixes(home: scope.resolvedHome)
            if isLowerUnderComponentPrefixes(scope.resolvedLower, rPrefixes) { return true }
        }
        return false
    }

    private static func isSensitiveHardBlockedResolved(
        _ std: String,
        _ resolved: String,
        home: String,
        resolvedHome: String
    ) -> Bool {
        let prefixes = sensitiveHardBlockPrefixes(home: home)
        let stdL = std.lowercased()
        if isLowerUnderComponentPrefixes(stdL, prefixes) { return true }
        let resL = resolved.lowercased()
        if resL != stdL, isLowerUnderComponentPrefixes(resL, prefixes) { return true }
        if resolvedHome != standardizeOnly(home) {
            let rPrefixes = sensitiveHardBlockPrefixes(home: resolvedHome)
            if isLowerUnderComponentPrefixes(resL, rPrefixes) { return true }
        }
        return false
    }

    // MARK: - Scan gate

    /// Can this path appear in junk scan results?
    public static func isPathAllowedForScan(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        var scope = CallScope(path: path, home: h)

        // 密钥/敏感：解析前后任一命中 → 永不进扫描（含 symlink 绕过）
        if isSensitiveHardBlocked(scope: scope) { return false }
        if isBrowserCredentialLeaf(scope.resolvedPath) { return false }

        // Docker / AI / browser carve-outs（仅在 hard-block 之后；allow 根不得落入密钥）
        if underAllowedPrefix(scope: &scope, prefixes: dockerAllowPrefixes(home: h), alreadyCheckedSensitive: true) { return true }
        if underAllowedPrefix(scope: &scope, prefixes: aiAllowPrefixes(home: h), alreadyCheckedSensitive: true) { return true }
        if underAllowedPrefix(scope: &scope, prefixes: BrowserCleanupCatalog.allowedPathPrefixes(home: h), alreadyCheckedSensitive: true) {
            return true
        }

        // Hard blocks including Containers / Group Containers / Applications
        let scanExtraHard = [
            h + "/Library/Containers",
            h + "/Library/Group Containers",
            h + "/Library/Application Scripts",
            "/Applications"
        ]
        if isLowerUnderComponentPrefixes(scope.resolvedLower, scanExtraHard) { return false }
        if isLowerUnderComponentPrefixes(scope.stdLower, scanExtraHard) { return false }

        return underAllowedPrefix(scope: &scope, prefixes: junkAllowPrefixes(home: h), alreadyCheckedSensitive: true)
    }

    // MARK: - Trash gate

    /// Can Cleanup trashItem / removeItem this path?
    /// - Parameter home: 可注入测试 home，避免改真实用户目录
    public static func isSafeToTrash(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        var scope = CallScope(path: path, home: h)
        let resolved = scope.resolvedPath
        let stdPath = scope.stdPath
        let lower = scope.resolvedLower
        let stdLower = scope.stdLower

        if ProtectedMediaRoots.containsNormalized(resolved) { return false }
        if stdPath != resolved, ProtectedMediaRoots.containsNormalized(stdPath) { return false }

        // Exact never-delete roots (folder roots themselves)
        let hLower = scope.stdHome.lowercased()
        let never = [
            "/", "/system", "/users", hLower,
            hLower + "/library",
            hLower + "/documents",
            hLower + "/desktop",
            hLower + "/downloads",
            hLower + "/pictures",
            hLower + "/movies",
            hLower + "/music",
            "/library",
            "/applications"
        ]
        for n in never {
            if lower == n || stdLower == n { return false }
        }

        // 密钥硬闸优先于任何 allow（M03-1）— 不含 Downloads 等个人根（大文件闸需要）
        if isSecretHardBlocked(scope: scope) { return false }
        if isBrowserCredentialLeaf(resolved) || isBrowserCredentialLeaf(stdPath) { return false }

        // macOS Aerials: only the dedicated policy may open this otherwise
        // inventory-only root, and it re-reads the active wallpaper state.
        if WallpaperCleanupPolicy.isManagedResourcePath(stdPath, home: h) {
            return WallpaperCleanupPolicy.isSafeToTrash(path, home: h)
        }

        let sensitiveBlocked = isSensitiveHardBlocked(scope: scope)

        // 高频通用 junk allow 优先判定（95%+ 扫描项命中此路径，避开 5 万文件大文件遍历与无关前缀）
        if !sensitiveBlocked {
            if underAllowedPrefix(scope: &scope, prefixes: trashAllowPrefixes(home: h), alreadyCheckedSensitive: true) {
                return true
            }
            if underAllowedPrefix(scope: &scope, prefixes: dockerAllowPrefixes(home: h), alreadyCheckedSensitive: true) {
                return true
            }
            if underAllowedPrefix(scope: &scope, prefixes: aiAllowPrefixes(home: h), alreadyCheckedSensitive: true) {
                return true
            }
            if underAllowedPrefix(scope: &scope, prefixes: cliDataAllowPrefixes(home: h), alreadyCheckedSensitive: true) {
                return true
            }
            if underAllowedPrefix(scope: &scope, prefixes: BrowserCleanupCatalog.allowedPathPrefixes(home: h), alreadyCheckedSensitive: true) {
                return true
            }
        }

        // User LaunchAgents: single plist only
        let laRoot = scope.stdHome + "/Library/LaunchAgents"
        if (hasComponentPrefix(resolved, prefix: laRoot) || hasComponentPrefix(stdPath, prefix: laRoot)),
           (resolved.hasSuffix(".plist") || stdPath.hasSuffix(".plist")) {
            return true // secret hard block already passed above
        }

        for shimRoot in [scope.stdHome + "/.local/bin", scope.stdHome + "/bin"] {
            for candidate in [resolved, stdPath] where hasComponentPrefix(candidate, prefix: shimRoot) && candidate.count > shimRoot.count {
                let rest = candidate.dropFirst(shimRoot.count + 1)
                if !rest.isEmpty, !rest.contains("/") {
                    return true // secret hard block already passed above
                }
            }
        }

        // Dedicated installer category: exact DMG/PKG/MPKG items under user-facing roots.
        if InstallerPackageScanner.isInstallerPackagePath(resolved),
           isSafeInstallerPackageTrashPathFast(scope: scope) {
            return true
        }

        // C09 large-file（个人目录大文件例外；内部仍拒密钥与 inventory-only）
        return isAllowedLargeFileTrashPathFast(scope: scope)
    }

    /// A container is not generic junk. Only the orphan workflow may grant an
    /// exact, direct-child container after re-reading ownership evidence.
    public static func isSafeOrphanToTrash(
        _ path: String,
        installedApps: [InstalledApp]?,
        home homePath: String? = nil
    ) -> Bool {
        let h = homePath ?? home
        let raw = standardizeOnly(path)
        let resolved = normalize(path)
        let containerRoot = standardizeOnly(h + "/Library/Containers")
        let groupRoot = standardizeOnly(h + "/Library/Group Containers")
        let isContainer = [containerRoot, groupRoot].contains { root in
            [raw, resolved].contains { $0 == root || $0.hasPrefix(root + "/") }
        }
        guard isContainer else { return isSafeToTrash(path, home: h) }
        guard raw == resolved,
              URL(fileURLWithPath: raw).deletingLastPathComponent().path == containerRoot,
              !isSensitiveHardBlocked(path, home: h),
              !ProtectedMediaRoots.contains(resolved),
              let installedApps, !installedApps.isEmpty else { return false }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: raw, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        return ContainerOwnershipScanner.inspect(
            path: raw, isGroupContainer: false, installed: installedApps
        ).confidence == .verifiedOrphan
    }

    /// Narrow gate for the installer-package category.
    /// Only exact `.dmg`, `.pkg`, `.mpkg` items under user-facing roots are granted.
    public static func isSafeInstallerPackageTrashPath(
        _ path: String,
        home homePath: String? = nil,
        sharedRoot: String? = "/Users/Shared"
    ) -> Bool {
        let std = standardizeOnly(path)
        guard InstallerPackageScanner.isInstallerPackagePath(std) else { return false }
        let h = homePath ?? home
        let scope = CallScope(path: path, home: h)
        return isSafeInstallerPackageTrashPathFast(scope: scope, sharedRoot: sharedRoot)
    }

    private static func isSafeInstallerPackageTrashPathFast(
        scope: CallScope,
        sharedRoot: String? = "/Users/Shared"
    ) -> Bool {
        let std = scope.stdPath
        let resolved = scope.resolvedPath
        guard std == resolved else { return false }
        guard InstallerPackageScanner.isInstallerPackagePath(resolved) else { return false }
        guard !isSecretHardBlocked(scope: scope) else { return false }
        guard !ProtectedMediaRoots.containsNormalized(resolved) else { return false }
        var st = stat()
        guard lstat(resolved, &st) == 0 else { return false }
        if (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) { return false }

        var roots = [
            scope.stdHome + "/Downloads",
            scope.stdHome + "/Desktop",
            scope.stdHome + "/Documents"
        ]
        if let sharedRoot { roots.append(standardizeOnly(sharedRoot)) }
        return roots.contains { root in
            hasComponentPrefix(resolved, prefix: root) && resolved.count > root.count
        }
    }

    /// C09: trash only large (≥ minBytes) children under personal / shallow AS / cache homes.
    /// - Never folder roots themselves
    /// - Never AppData inventory roots (SpeakSend / MuMu / colima / photos…)
    /// - Never Containers tree (docker carve-out already handled above)
    /// - AS: only **direct** children (depth-1), not arbitrary nested paths
    /// - Never secrets (even if huge under a personal path via symlink)
    public static func isAllowedLargeFileTrashPath(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        let scope = CallScope(path: path, home: h)
        if ProtectedMediaRoots.containsNormalized(scope.resolvedPath)
            || (scope.stdPath != scope.resolvedPath && ProtectedMediaRoots.containsNormalized(scope.stdPath)) {
            return false
        }
        if isSecretHardBlocked(scope: scope) { return false }
        return isAllowedLargeFileTrashPathFast(scope: scope)
    }

    private static func isAllowedLargeFileTrashPathFast(scope: CallScope) -> Bool {
        let resolved = scope.resolvedPath
        let std = scope.stdPath
        let h = scope.stdHome

        // 先做纯字符串前置过滤：不在 personal 或 Application Support 直接子项内的路径直接返回 false（零额外 I/O）
        let personal = [
            h + "/Downloads",
            h + "/Desktop",
            h + "/Documents",
            h + "/Pictures",
            h + "/Movies",
            h + "/Music",
            h + "/.cache",
            h + "/.local/share",
        ]
        let asRoot = h + "/Library/Application Support"

        var candidatePathForSize: String?
        for parent in personal {
            if resolved == parent || std == parent { return false }
            if hasComponentPrefix(resolved, prefix: parent) {
                candidatePathForSize = resolved
                break
            }
            if hasComponentPrefix(std, prefix: parent) {
                var st = stat()
                candidatePathForSize = lstat(resolved, &st) == 0 ? resolved : std
                break
            }
        }
        if candidatePathForSize == nil {
            if resolved == asRoot || std == asRoot { return false }
            if hasComponentPrefix(resolved, prefix: asRoot) {
                let rest = resolved.dropFirst(asRoot.count + 1)
                guard !rest.isEmpty, !rest.contains("/") else { return false }
                candidatePathForSize = resolved
            } else if hasComponentPrefix(std, prefix: asRoot) {
                let rest = std.dropFirst(asRoot.count + 1)
                guard !rest.isEmpty, !rest.contains("/") else { return false }
                candidatePathForSize = std
            } else {
                return false
            }
        }

        // Containers: not via large-file gate
        let containers = h + "/Library/Containers"
        let groupC = h + "/Library/Group Containers"
        for candidate in [resolved, std] {
            if hasComponentPrefix(candidate, prefix: containers) { return false }
            if hasComponentPrefix(candidate, prefix: groupC) { return false }
        }

        // Inventory-only trees stay non-deletable via cleanup (even if huge)
        if AppDataLocations.isUnderAllowedRootNormalized(resolved)
            || (std != resolved && AppDataLocations.isUnderAllowedRootNormalized(std)) {
            return false
        }

        guard let target = candidatePathForSize else { return false }
        return byteSize(at: target).map { $0 >= LargeFileScanner.minBytes } ?? false
    }

    private static func byteSize(at path: String) -> UInt64? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        if (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
            return directoryByteSizeCapped(path, cap: LargeFileScanner.minBytes)
        }
        return UInt64(max(0, st.st_size))
    }

    /// Stop once we know path is ≥ minBytes (enough for allow decision).
    /// 使用 getattrlistbulk 快速累加逻辑字节（带边界校验与非 APFS readdir 回退），达到阈值立即早停。
    private static func directoryByteSizeCapped(_ path: String, cap: UInt64) -> UInt64? {
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }

        var attrList = attrlist()
        attrList.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrList.commonattr =
            attrgroup_t(bitPattern: Int32(bitPattern: ATTR_CMN_RETURNED_ATTRS)) |
            attrgroup_t(ATTR_CMN_ERROR) |
            attrgroup_t(ATTR_CMN_NAME) |
            attrgroup_t(ATTR_CMN_OBJTYPE)
        attrList.fileattr = attrgroup_t(ATTR_FILE_TOTALSIZE)

        var stack = [path]
        var total: UInt64 = 0
        var steps = 0

        while let dirPath = stack.popLast() {
            if steps > 50_000 || total >= cap { break }
            let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }

            var useFallback = false
            while steps <= 50_000 && total < cap {
                errno = 0
                let count = getattrlistbulk(fd, &attrList, buffer, bufferSize, UInt64(FSOPT_NOFOLLOW))
                if count == 0 { break }
                if count < 0 {
                    if errno == ENOTSUP || errno == EINVAL {
                        useFallback = true
                    }
                    break
                }
                var off = 0
                for _ in 0..<count {
                    steps += 1
                    if steps > 50_000 || total >= cap { break }
                    guard off + 24 <= bufferSize else { break }
                    let entryPtr = buffer.advanced(by: off)
                    let length = Int(entryPtr.load(as: UInt32.self))
                    guard length >= 24, off + length <= bufferSize else { break }
                    var cur = 4
                    let ret = entryPtr.load(fromByteOffset: cur, as: attribute_set_t.self)
                    cur += MemoryLayout<attribute_set_t>.size

                    var entryErr: UInt32 = 0
                    if ret.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0, cur + 4 <= length {
                        entryErr = entryPtr.load(fromByteOffset: cur, as: UInt32.self)
                        cur += 4
                    }

                    var nameOffset = -1
                    if ret.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0,
                       cur + MemoryLayout<attrreference_t>.size <= length {
                        let ref = entryPtr.load(fromByteOffset: cur, as: attrreference_t.self)
                        let candidate = cur + Int(ref.attr_dataoffset)
                        if candidate >= 0 && candidate < length {
                            nameOffset = candidate
                        }
                        cur += MemoryLayout<attrreference_t>.size
                    }
                    if entryErr != 0 {
                        off += length
                        continue
                    }

                    var objType: UInt32 = 0
                    if ret.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0, cur + 4 <= length {
                        objType = entryPtr.load(fromByteOffset: cur, as: UInt32.self)
                        cur += 4
                    }
                    var fileSize: Int64 = 0
                    if ret.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0, cur + 8 <= length {
                        fileSize = entryPtr.loadUnaligned(fromByteOffset: cur, as: Int64.self)
                    }

                    // 跳过隐藏文件/目录（与原 .skipsHiddenFiles 语义一致）
                    if nameOffset >= 0 {
                        let cName = entryPtr.advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
                        if cName[0] == 0x2E {
                            off += length
                            continue
                        }
                        if objType == VDIR.rawValue {
                            let child = dirPath == "/" ? "/\(String(cString: cName))" : "\(dirPath)/\(String(cString: cName))"
                            stack.append(child)
                        } else if objType == VREG.rawValue, fileSize > 0 {
                            total &+= UInt64(fileSize)
                            if total >= cap { return total }
                        }
                    }
                    off += length
                }
            }

            if useFallback {
                let dupFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
                if dupFD >= 0, let dir = fdopendir(dupFD) {
                    defer { closedir(dir) }
                    let dirFD = dirfd(dir)
                    lseek(dirFD, 0, SEEK_SET)
                    while steps <= 50_000 && total < cap, let ent = readdir(dir) {
                        steps += 1
                        let namlen = Int(ent.pointee.d_namlen)
                        let name = withUnsafePointer(to: &ent.pointee.d_name) {
                            $0.withMemoryRebound(to: CChar.self, capacity: namlen + 1) { String(cString: $0) }
                        }
                        if name.hasPrefix(".") { continue }
                        var st = stat()
                        guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                        let mode = st.st_mode & mode_t(S_IFMT)
                        if mode == mode_t(S_IFDIR) {
                            let child = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                            stack.append(child)
                        } else if mode == mode_t(S_IFREG), st.st_size > 0 {
                            total &+= UInt64(st.st_size)
                            if total >= cap { return total }
                        }
                    }
                } else if dupFD >= 0 {
                    close(dupFD)
                }
            }
        }
        return total
    }

    // MARK: - Uninstall gate

    /// Can UninstallExecutor recycle this path for the given target app bundle?
    public static func isSafeForUninstall(_ path: String, allowAppBundle: String) -> Bool {
        let appURL = URL(fileURLWithPath: allowAppBundle)
        let bundle = Bundle(url: appURL)
        let identity = UninstallTargetIdentity(
            bundleID: (bundle?.bundleIdentifier ?? "unknown.\(appURL.deletingPathExtension().lastPathComponent)"),
            displayName: (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? appURL.deletingPathExtension().lastPathComponent,
            originalAppPath: allowAppBundle
        )
        return isSafeForUninstall(path, target: identity)
    }

    /// Uses the immutable preflight identity, never re-reading an app that may already
    /// have been moved to Trash.  Container targets additionally require an exact
    /// preflight path and a fresh metadata/live-app check to close the TOCTOU window.
    public static func isSafeForUninstall(_ path: String, target: UninstallTargetIdentity) -> Bool {
        let pathN = normalize(path)
        let allowApp = normalize(target.originalAppPath)
        let lower = pathN.lowercased()

        // Target .app exactly (or files inside that bundle only)
        if !allowApp.isEmpty {
            if pathN == allowApp {
                return pathN.lowercased().hasSuffix(".app")
            }
            if pathN.hasPrefix(allowApp + "/") {
                return allowApp.lowercased().hasSuffix(".app")
            }
        }

        // Any other .app under Applications / user Applications → blocked
        if isAppBundlePath(pathN) {
            return false
        }
        // Paths under /Applications that aren't the target bundle
        if underApplicationsTree(pathN) {
            return false
        }

        if ProtectedMediaRoots.contains(pathN) { return false }
        if isUninstallHardBlocked(pathN) { return false }

        let residualRoots = [
            home + "/Library/Caches",
            home + "/Library/Logs",
            home + "/Library/Saved Application State",
            home + "/Library/HTTPStorages",
            home + "/Library/WebKit",
            home + "/Library/Application Support",
            home + "/Library/Preferences",
            home + "/Library/Containers",
            home + "/Library/Group Containers",
            home + "/Library/Application Scripts",
            home + "/Library/LaunchAgents",
            "/Users/Shared"
        ]
        let underAllowed = residualRoots.contains { root in
            let r = normalize(root)
            return pathN == r || pathN.hasPrefix(r + "/")
        }
        guard underAllowed else { return false }

        let forbiddenExact = Set([
            home + "/Library/Caches",
            home + "/Library/Logs",
            home + "/Library/Saved Application State",
            home + "/Library/HTTPStorages",
            home + "/Library/WebKit",
            home + "/Library/Application Support",
            home + "/Library/Preferences",
            home + "/Library/Containers",
            home + "/Library/Group Containers",
            home + "/Library/Application Scripts",
            // 禁止整删 LaunchAgents 根；单 plist 子路径由下方 hasSuffix(".plist") 放行
            home + "/Library/LaunchAgents",
            home + "/Library",
            home + "/Music",
            home + "/Movies",
            home + "/Pictures",
            "/",
            "/Applications",
            home + "/Applications",
            "/Users/Shared"
        ].map { normalize($0) })
        if forbiddenExact.contains(pathN) { return false }

        // Preferences / LaunchAgents: only single plist files
        if pathN.hasPrefix(normalize(home + "/Library/Preferences") + "/") {
            return pathN.hasSuffix(".plist")
        }
        if pathN.hasPrefix(normalize(home + "/Library/LaunchAgents") + "/") {
            return pathN.hasSuffix(".plist")
        }

        // Extra blocked under residual trees
        let blocked = [
            home + "/Library/Keychains",
            home + "/Library/Mail",
            home + "/Library/Messages",
            home + "/Library/Mobile Documents"
        ]
        for b in blocked {
            let bl = normalize(b).lowercased()
            if lower == bl || lower.hasPrefix(bl + "/") { return false }
        }

        // Containers / Group Containers / Application Support / Application Scripts：
        // 直接子项必须与目标 App 有可解释归属（bid 组件边界或唯一规范名），禁止「整树可卸」。
        if isContainerPath(pathN) {
            guard uninstallContainerRetentionReason(pathN, target: target) == nil else { return false }
        } else if !residualLeafBelongsToApp(pathN: pathN, target: target) {
            return false
        }

        return true
    }

    /// 对高敏 residual 根（容器 / AS）：路径相对根的第一段须归属目标 App（或经 preflight 验证且非顶层聚合根）。
    /// Caches/Logs 等仍靠上游 ResidualMatcher 归属 + 禁止整根 forbiddenExact。
    private static func residualLeafBelongsToApp(pathN: String, target: UninstallTargetIdentity) -> Bool {
        let ownershipRoots = [
            home + "/Library/Containers",
            home + "/Library/Group Containers",
            home + "/Library/Application Support",
            home + "/Library/Application Scripts"
        ].map { normalize($0) }

        guard let root = ownershipRoots.first(where: { pathN == $0 || pathN.hasPrefix($0 + "/") }) else {
            // 不在上述根下（如 /Users/Shared 子路径）：不额外拦
            return true
        }
        // 根本身已在 forbiddenExact
        guard pathN.hasPrefix(root + "/") else { return true }

        let rest = String(pathN.dropFirst(root.count + 1))
        let leaf = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
            .first.map(String.init) ?? rest
        guard !leaf.isEmpty else { return false }

        // 绝不允许把顶层厂商聚合目录整棵认领（如 ~/Library/Application Support/Google）
        if rest == leaf, AppOwnership.isVendorMegaFolder(leaf) {
            return false
        }

        // Construct from preflight data, not the on-disk .app (it may be gone).
        let app = InstalledApp(
            name: target.displayName,
            bundleIdentifier: target.bundleID,
            path: target.originalAppPath,
            version: "—",
            bytes: 0,
            relatedBytes: 0,
            isSystemLocation: false,
            canTrashAppBundle: true
        )
        if AppOwnership.folderBelongs(to: app, folderName: leaf, path: pathN) {
            return true
        }
        // 渠道专用子路径（如 Google/Chrome、Google/DriveFS）
        let channelPaths = Set(
            AppOwnership.channelRelatedPaths(
                bundleID: app.bundleIdentifier,
                appPath: app.path,
                home: home
            ).map { normalize($0) }
        )
        if channelPaths.contains(pathN) {
            return true
        }

        // 短名精确匹配（如 VS Code 的 `Code`、`Arc`、`Zed`、`OBS`、`VLC`、`IINA`）及变体匹配
        let disallowedSystemLeaves: Set<String> = [
            "apple", "caches", "preferences", "keychains", "mail", "messages",
            "clouddocs", "default", "shared", "support", "application", "applications",
            "library", "system", "users", "crashreporter", "knowledge"
        ]
        let normLeaf = leaf.mdNormalizedForMatching()
        let baseBid = app.bundleIdentifier.mdBaseBundleIdentifier ?? app.bundleIdentifier
        guard normLeaf.count >= 2, !disallowedSystemLeaves.contains(normLeaf),
              !AppOwnership.looksLikeReverseDNS(leaf) || AppOwnership.bundleIDMatches(folderName: leaf, bundleID: baseBid) else {
            return false
        }

        if AppOwnership.looksLikeReverseDNS(leaf) {
            if baseBid != app.bundleIdentifier,
               AppOwnership.bundleIDMatches(folderName: leaf, bundleID: baseBid) {
                return true
            }
            return false
        }

        let baseFile = URL(fileURLWithPath: app.path).deletingPathExtension().lastPathComponent
        let exactNormCandidates = Set([
            app.name.mdNormalizedForMatching(),
            baseFile.mdNormalizedForMatching(),
            app.name.mdStrippingTrailingVersion().mdNormalizedForMatching(),
            baseFile.mdStrippingTrailingVersion().mdNormalizedForMatching()
        ].filter { $0.count >= 2 && !disallowedSystemLeaves.contains($0) })

        if rest == leaf, exactNormCandidates.contains(normLeaf) {
            return true
        }
        if target.verifiedResidualPaths.contains(pathN), !AppOwnership.isVendorMegaFolder(leaf) {
            return true
        }
        return false
    }

    private static func isContainerPath(_ path: String) -> Bool {
        let containers = normalize(home + "/Library/Containers")
        let groups = normalize(home + "/Library/Group Containers")
        return path.hasPrefix(containers + "/") || path.hasPrefix(groups + "/")
    }

    static func uninstallContainerRetentionReason(_ path: String, target: UninstallTargetIdentity) -> String? {
        let normalized = normalize(path)
        guard isContainerPath(normalized) else { return nil }
        guard let ownership = freshContainerOwnership(normalized) else { return "container_unverified" }
        return target.containerRetentionReason(ownership)
    }

    private static func freshContainerOwnership(_ path: String) -> ContainerOwnership? {
        let containers = normalize(home + "/Library/Containers")
        let groups = normalize(home + "/Library/Group Containers")
        let isGroup = path.hasPrefix(groups + "/")
        guard path.hasPrefix(containers + "/") || isGroup else { return nil }
        let apps = AppInventory.fetchInstalledApps(includeSystemApps: true, computeSize: false)
        return ContainerOwnershipScanner.inspect(path: path, isGroupContainer: isGroup, installed: apps)
    }

    // MARK: - Trash permanent delete helper

    public static func isUnderUserTrash(_ path: String, home homePath: String? = nil) -> Bool {
        let h = homePath ?? home
        let trash = (h as NSString).appendingPathComponent(".Trash")
        let lower = normalize(path).lowercased()
        let t = normalize(trash).lowercased()
        return lower == t || lower.hasPrefix(t + "/")
    }

    // MARK: - Prefix tables

    private static func dockerAllowPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return [
            "\(h)/Library/Containers/com.docker.docker/Data/cache",
            "\(h)/Library/Containers/com.docker.docker/Data/log",
            "\(h)/Library/Containers/com.docker.docker/Data/tmp",
            "\(h)/Library/Group Containers/group.com.docker/Caches",
            "\(h)/.docker/cli-plugins/.cache",
            "\(h)/.docker/buildx/cache"
        ]
    }

    private static func aiAllowPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return [
            "\(h)/.ollama",
            "\(h)/.lmstudio",
            "\(h)/Library/WebKit/com.electron.ollama",
            "\(h)/Library/Saved Application State/com.electron.ollama.savedState"
        ]
    }

    /// CLI tool user data dirs (MacDefier §7.3.1 L2). Exact product folders only — not whole `~`.
    public static func cliDataAllowPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return [
            "\(h)/.openclaw",
            "\(h)/.codex",
            "\(h)/.claude",
            "\(h)/.kimi",
            "\(h)/.kimi-code",
            "\(h)/.local/share/opencode",
            "\(h)/.config/opencode",
            "\(h)/.gemini",
            "\(h)/.aider",
            "\(h)/.grok",
            "\(h)/.hermes",
        ]
    }

    private static func junkAllowPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return [
            h + "/Library/Caches",
            h + "/Library/Logs",
            h + "/Library/Developer",
            h + "/.Trash",
            h + "/.npm",
            h + "/.cache",
            h + "/Library/pnpm",
            h + "/Library/Application Support/CrashReporter",
            "/Library/Caches",
            "/Library/Logs",
            "/private/var/log",
            "/var/log",
            "/private/var/tmp",
            "/var/tmp",
            "/private/tmp",
            "/tmp",
            "/opt/homebrew/Library/Caches",
            "/usr/local/Homebrew/Library/Caches",
            NSTemporaryDirectory()
        ]
    }

    private static func trashAllowPrefixes(home homePath: String? = nil) -> [String] {
        let h = homePath ?? home
        return junkAllowPrefixes(home: h) + [
            h + "/Library/Saved Application State",
            h + "/Library/HTTPStorages",
            h + "/Library/WebKit",
            h + "/.docker/cli-plugins/.cache",
            h + "/.docker/buildx/cache",
            h + "/Library/WebKit/com.electron.ollama",
            h + "/Library/Saved Application State/com.electron.ollama.savedState",
            h + "/Library/Containers/com.docker.docker/Data/cache",
            h + "/Library/Containers/com.docker.docker/Data/log",
            h + "/Library/Containers/com.docker.docker/Data/tmp",
            h + "/Library/Group Containers/group.com.docker/Caches"
        ]
    }

    /// 浏览器密码/登录库：不得仅靠 risk.skip，PathGate 硬拒（审查 F03-3）
    public static func isBrowserCredentialPath(_ path: String) -> Bool {
        isBrowserCredentialLeaf(normalize(path))
    }

    private static let blockedBrowserCredentialNames: Set<String> = [
        "login data", "login data-journal",
        "web data", "web data-journal",
        "logins.json", "key4.db", "key3.db", "logins-backup.json",
        "cookies", "cookies-journal",
        "account.values",
    ]

    @inline(__always)
    private static func isBrowserCredentialLeaf(_ path: String) -> Bool {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let leaf: Substring
        if let idx = trimmed.lastIndex(of: "/") {
            leaf = trimmed[trimmed.index(after: idx)...]
        } else {
            leaf = trimmed[...]
        }
        let name = leaf.lowercased()
        if blockedBrowserCredentialNames.contains(name) { return true }
        if name.hasPrefix("login data") || name.hasPrefix("web data") { return true }
        return false
    }

    /// Allow 前缀：组件边界；allow 根/中途 symlink 落入敏感区则拒绝；解析后必须仍在 allow 根内（fail-closed）。
    /// M03-1：不得 early-true 绕过密钥/个人数据硬闸。
    private static func underAllowedPrefix(
        scope: inout CallScope,
        prefixes: [String],
        alreadyCheckedSensitive: Bool
    ) -> Bool {
        if !alreadyCheckedSensitive, isSensitiveHardBlocked(scope: scope) { return false }
        let std = scope.stdPath
        let resolved = scope.resolvedPath

        for prefix in prefixes {
            let (p, allowResolved) = scope.resolvePrefix(prefix)

            let matchesStd = hasComponentPrefix(std, prefix: p)
            let underAllowResolved = hasComponentPrefix(resolved, prefix: allowResolved)

            guard matchesStd || (allowResolved != p && underAllowResolved) else { continue }
            if isSensitiveHardBlockedResolved(p, allowResolved, home: scope.home, resolvedHome: scope.resolvedHome) {
                continue
            }

            if matchesStd {
                // 写面在 allow 下：解析后必须仍在 allow 根内（拒中途 symlink 逃逸）
                if underAllowResolved { return true }
                // leaf 不存在时 resolved 常与 std 相同
                if resolved == std { return true }
                continue
            }

            // 路径以「解析后的 allow 根」形式给出（allow 根是安全 symlink）
            if allowResolved != p, underAllowResolved {
                return true
            }
        }
        return false
    }

    private static func isAppBundlePath(_ path: String) -> Bool {
        // 仅当某一路径组件以「.app」为扩展名（如 Foo.app），或路径穿过 Foo.app/
        // 避免把 Caches/com.vendor.app 这种 bid 目录误判成应用包（pathExtension 也会是 app）
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for (idx, part) in parts.enumerated() {
            let lower = part.lowercased()
            guard lower.hasSuffix(".app"), lower.count > 4 else { continue }
            // reverse-DNS 目录极少整段叫 x.app；真 .app 包通常 Title Case 或无多段点号
            // 保守：含 ".app/" 子路径，或组件恰好是 Name.app 且前面是 Applications 树 / 用户目录
            if idx + 1 < parts.count { return true } // .../Something.app/Contents/...
            // leaf Something.app
            if lower.filter({ $0 == "." }).count == 1 { return true } // "Foo.app"
            // "com.foo.app" as leaf: 不当作应用包（常见 cache/container 命名）
            return false
        }
        return false
    }

    private static func underApplicationsTree(_ path: String) -> Bool {
        let apps = normalize("/Applications")
        let userApps = normalize(home + "/Applications")
        return path == apps || path.hasPrefix(apps + "/")
            || path == userApps || path.hasPrefix(userApps + "/")
    }
}
