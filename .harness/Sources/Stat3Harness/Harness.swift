import Foundation

public struct Finding: Equatable, Sendable, CustomStringConvertible {
    public let path: String
    public let line: Int?
    public let message: String
    public let fix: String

    public init(path: String, line: Int? = nil, message: String, fix: String) {
        self.path = path
        self.line = line
        self.message = message
        self.fix = fix
    }

    public var description: String {
        let location = line.map { "\(path):\($0)" } ?? path
        return "\(location): \(message)\n  fix: \(fix)"
    }
}

public protocol HarnessCheck: Sendable {
    var id: String { get }
    var scopes: [String] { get }
    func run(in repository: Repository, paths: [String]) -> [Finding]
}

public enum HarnessRegistry {
    public static let checks: [any HarnessCheck] = [
        LayerImportsCheck(),
        SourceGuardsCheck(),
        DocumentsCheck(),
    ]

    public static var ids: Set<String> { Set(checks.map(\.id)) }

    public static func run(
        in repository: Repository,
        paths: [String] = [],
        profile: ((String, TimeInterval) -> Void)? = nil
    ) -> [Finding] {
        let selected = paths.isEmpty
            ? checks
            : checks.filter { check in check.scopes.contains { scope in paths.contains { $0.isUnder(scope) } } }

        var findings: [Finding] = []
        for check in selected {
            let started = Date()
            findings += check.run(in: repository, paths: paths)
            profile?(check.id, Date().timeIntervalSince(started))
        }
        return findings.sorted {
            ($0.path, $0.line ?? 0, $0.message) < ($1.path, $1.line ?? 0, $1.message)
        }
    }
}

extension HarnessCheck {
    public func selectedFiles(
        in repository: Repository,
        paths: [String],
        extensions: Set<String>,
        under prefix: String? = nil
    ) -> [String] {
        let candidates = paths.isEmpty ? repository.allPaths() : paths
        return candidates.filter { path in
            let ext = (path as NSString).pathExtension
            guard extensions.contains(ext) || path == "Package.swift" else { return false }
            guard let prefix else { return true }
            return path.isUnder(prefix)
        }
    }
}

extension String {
    func isUnder(_ scope: String) -> Bool {
        if scope == "." || scope.isEmpty { return true }
        let trimmed = scope.hasSuffix("/") ? String(scope.dropLast()) : scope
        return self == trimmed || hasPrefix(trimmed + "/")
    }
}

public enum CheckOutput: Equatable, Sendable {
    case clean(elapsedMilliseconds: Int)
    case findings([Finding])

    public var exitCode: Int32 {
        switch self {
        case .clean: return 0
        case .findings: return 1
        }
    }

    public var text: String {
        switch self {
        case .clean(let milliseconds):
            return "all checks clean in \(milliseconds) ms"
        case .findings(let findings):
            return findings.map(\.description).joined(separator: "\n\n")
        }
    }
}

public enum HarnessCommand: Equatable, Sendable {
    case list(root: URL)
    case check(root: URL, paths: [String], profile: Bool)
}

public enum HarnessCLI {
    public static func parse(
        _ arguments: [String],
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> HarnessCommand? {
        var rootArg: String?
        var profile = false
        var positional: [String] = []
        var index = 0

        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--root" {
                guard index + 1 < arguments.count else { return nil }
                rootArg = arguments[index + 1]
                index += 2
            } else if arg.hasPrefix("--root=") {
                let value = String(arg.dropFirst("--root=".count))
                guard !value.isEmpty else { return nil }
                rootArg = value
                index += 1
            } else if arg == "--profile" {
                profile = true
                index += 1
            } else {
                positional.append(arg)
                index += 1
            }
        }

        let baseURL = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        let resolvedRoot = rootArg.map {
            URL(fileURLWithPath: $0, relativeTo: baseURL).standardizedFileURL
        } ?? baseURL.standardizedFileURL
        let rootURL = URL(fileURLWithPath: resolvedRoot.path)

        guard let command = positional.first else { return nil }
        switch command {
        case "list":
            return .list(root: rootURL)
        case "check":
            guard positional.count >= 2 else { return nil }
            switch positional[1] {
            case "--all":
                return .check(root: rootURL, paths: [], profile: profile)
            case "--fast":
                let paths = positional.dropFirst(2)
                    .filter { !$0.hasPrefix("--") }
                    .map { normalize($0, root: rootURL, baseURL: baseURL) }
                    .filter { !$0.isEmpty }
                guard !paths.isEmpty else { return nil }
                return .check(root: rootURL, paths: paths, profile: profile)
            default:
                return nil
            }
        default:
            return nil
        }
    }

    public static func formatProfileLine(id: String, seconds: TimeInterval) -> String {
        let paddedID = id.count < 16
            ? id + String(repeating: " ", count: 16 - id.count)
            : id
        let milliseconds = String(format: "%6.1f", seconds * 1000)
        return "  \(paddedID) \(milliseconds) ms\n"
    }

    private static func normalize(_ path: String, root: URL, baseURL: URL) -> String {
        let absolute = URL(fileURLWithPath: path, relativeTo: baseURL).standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        if absolute == rootPath { return "" }
        if absolute.hasPrefix(rootPath + "/") {
            return String(absolute.dropFirst(rootPath.count + 1))
        }
        return path
    }
}
