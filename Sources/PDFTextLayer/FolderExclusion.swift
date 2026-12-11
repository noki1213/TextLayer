import Foundation

/// Folders whose PDFs are left alone. An entry with "/" or starting with "~" is a folder path; it
/// and everything below it are skipped. Any other entry is a folder name: every folder with exactly
/// that name below the searched folder is skipped, with everything below it.
public struct FolderExclusion: Equatable {
    public private(set) var paths: [String] = []
    public private(set) var names: Set<String> = []

    public init(_ entries: [String]) {
        for entry in entries {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.contains("/") || trimmed.hasPrefix("~") {
                var path = Self.normalized(URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path)
                while path.count > 1, path.hasSuffix("/") { path.removeLast() }
                paths.append(path)
            } else {
                names.insert(Self.normalized(trimmed))
            }
        }
    }

    public var isEmpty: Bool { paths.isEmpty && names.isEmpty }

    /// Whether the file or folder at `url`, found by searching `root`, lies in an excluded folder.
    /// Names are matched only on the folders between `root` and the item, and on the item itself
    /// when it is a folder.
    public func excludes(_ url: URL, under root: URL, isFolder: Bool = false) -> Bool {
        guard !isEmpty else { return false }
        let path = Self.normalized(url.standardizedFileURL.path)
        if paths.contains(where: { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { return true }
        guard !names.isEmpty else { return false }
        let base = Self.normalized(root.standardizedFileURL.path)
        guard path.hasPrefix(base + "/") else { return false }
        var parts = path.dropFirst(base.count + 1).split(separator: "/")
        if !isFolder { parts = parts.dropLast() }
        return parts.contains { names.contains(String($0)) }
    }

    /// File names from iCloud and Finder may arrive decomposed
    private static func normalized(_ string: String) -> String { string.precomposedStringWithCanonicalMapping }
}
