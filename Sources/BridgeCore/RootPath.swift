import Foundation

/// Файл, который запускает root, и все папки над ним должны принадлежать root и не меняться другими.
/// То же правило, что check_root_path в vpn-guard.sh.
public enum RootPath {
    public struct Facts: Equatable, Sendable {
        public var isLink: Bool
        public var owner: uid_t
        public var mode: mode_t
        public init(isLink: Bool = false, owner: uid_t = 0, mode: mode_t = 0o755) {
            self.isLink = isLink
            self.owner = owner
            self.mode = mode
        }
    }

    public enum Verdict: Equatable, Sendable { case trusted, missing, unsafe(String) }

    public static func check(_ path: String, facts: (String) -> Facts? = RootPath.facts) -> Verdict {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return .unsafe(path) }
        guard facts(path) != nil else { return .missing }
        var current = path
        while true {
            guard let item = facts(current), !item.isLink, item.owner == 0, item.mode & 0o022 == 0
            else { return .unsafe(current) }
            if current == "/" { return .trusted }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    public static func facts(_ path: String) -> Facts? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Facts(isLink: info.st_mode & S_IFMT == S_IFLNK, owner: info.st_uid, mode: info.st_mode & 0o7777)
    }
}
