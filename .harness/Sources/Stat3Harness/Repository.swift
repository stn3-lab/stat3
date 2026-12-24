import Foundation

public struct Repository: @unchecked Sendable {
    public let root: URL
    private let paths: [String]
    private let textCache = Cache<String>()
    private let linesCache = Cache<[(number: Int, text: String)]>()
    private let scanCache = Cache<SwiftScan>()

    public init(root: URL) {
        let standardized = root.standardizedFileURL
        self.root = standardized
        self.paths = Repository.walk(root: standardized)
    }

    public static let excludedDirectories: Set<String> = [
        ".git", ".build", ".swiftpm", "build", "node_modules",
    ]
    public static let excludedPaths: Set<String> = [".harness/scratch", ".harness/capture"]

    private static let excludedFiles: Set<String> = [".DS_Store"]

    public func fileURL(_ relativePath: String) -> URL {
        root.appendingPathComponent(relativePath)
    }

    public func exists(_ relativePath: String) -> Bool {
        paths.contains(relativePath)
    }

    public func text(_ relativePath: String) -> String? {
        textCache.value(for: relativePath) {
            guard let data = try? Data(contentsOf: fileURL(relativePath)) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    func scan(_ relativePath: String) -> SwiftScan? {
        scanCache.value(for: relativePath) {
            guard let text = text(relativePath) else { return nil }
            return SwiftSource.scan(text)
        }
    }

    public func allPaths() -> [String] {
        paths
    }

    public func lineIndex(_ relativePath: String) -> [(number: Int, text: String)] {
        linesCache.value(for: relativePath) {
            guard let text = text(relativePath) else { return nil }
            return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
                (number: $0.offset + 1, text: String($0.element))
            }
        } ?? []
    }

    public func paths(withExtension ext: String, under prefix: String = "") -> [String] {
        paths.filter {
            $0.hasSuffix("." + ext) && (prefix.isEmpty || $0.isUnder(prefix))
        }
    }

    public func lines(_ relativePath: String) -> [(number: Int, text: String)] {
        lineIndex(relativePath)
    }

    private static func walk(root: URL) -> [String] {
        var result: [String] = []
        walk(root: root, relative: "", into: &result)
        return result.sorted()
    }

    private static func walk(root: URL, relative: String, into result: inout [String]) {
        let directory = relative.isEmpty ? root : root.appendingPathComponent(relative)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return }

        for entry in entries {
            let name = entry.lastPathComponent
            let child = relative.isEmpty ? name : relative + "/" + name
            if excludedDirectories.contains(name) || excludedPaths.contains(child) { continue }
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                walk(root: root, relative: child, into: &result)
            } else if !excludedFiles.contains(name) {
                result.append(child)
            }
        }
    }
}

private final class Cache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Value] = [:]
    private var missing: Set<String> = []

    func value(for key: String, _ make: () -> Value?) -> Value? {
        lock.lock()
        if let value = values[key] { lock.unlock(); return value }
        if missing.contains(key) { lock.unlock(); return nil }
        lock.unlock()

        let value = make()
        lock.lock()
        if let value { values[key] = value } else { missing.insert(key) }
        lock.unlock()
        return value
    }
}
