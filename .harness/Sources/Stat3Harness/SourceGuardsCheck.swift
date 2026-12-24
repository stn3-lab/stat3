import Foundation

public struct SourceGuardsCheck: HarnessCheck {
    public init() {}

    public let id = "source-guards"
    public let scopes = ["Sources", "Tests", "scripts", "Resources", "Package.swift"]

    public static let needles = [
        "NSTask", "posix_spawn", "posix_spawnp", "popen", "system(", "Process(", "fork(", "vfork(",
        "execl", "execle", "execlp", "execv", "execve", "execvp", "execvpe",
        "NSAppleScript", "osascript",
        "URLSession", "NSURLConnection", "CFHTTP", "CFHTTPMessageCreateRequest", "getaddrinfo",
        "NWConnection", "NWListener",
        "NWBrowser", "NWConnectionGroup",
        "CFSocket", "CFStreamCreatePairWithSocketToHost", "CFHost",
        "connect(", "sendto(", "sendmsg(",
        "dlopen", "dlsym",
        "WKWebView", "WKWebViewConfiguration",
        "AXUIElement", "AXUIElementCreateSystemWide", "AXIsProcessTrusted", "CGEventTap",
        "CGEventPost", "CLLocation", "CLLocationManager",
        "SCShareableContent", "SCStream", "CGWindowListCreateImage", "CGDisplayStream",
        "CGPreflightScreenCaptureAccess", "CGRequestScreenCaptureAccess",
        "AlertRule", "AlertEvaluator", "UNUserNotificationCenter", "UNNotificationRequest",
        "NSUserNotification", "NSUserNotificationCenter", "NSAlert", "requestUserAttention",
        "badgeLabel",
        "CNContactStore", "CNSaveRequest", "CNContactFetchRequest",
        "SMJobBless", "SMAppService.daemon", "SMAppService.agent", "SMAppService.loginItem",
        "SMLoginItemSetEnabled", "NSXPCConnection", "NSXPCListener",
        "AuthorizationExecuteWithPrivileges", "AuthorizationCreate",
        "lockFocus", "lockFocusFlipped", "lockFocusIfCanDraw",
    ]

    public static let networkNeedles: Set<String> = [
        "URLSession", "NSURLConnection", "CFHTTP", "CFHTTPMessageCreateRequest", "getaddrinfo",
        "NWConnection", "NWListener",
        "NWBrowser", "NWConnectionGroup",
        "CFSocket", "CFStreamCreatePairWithSocketToHost", "CFHost",
        "connect(", "sendto(", "sendmsg(",
        "socket(AF_INET,", "socket(AF_INET6,", "socket(PF_INET,", "socket(PF_INET6,",
    ]

    public static let dynamicLoaderNeedles: Set<String> = ["dlopen", "dlsym"]
    public static let dlopenAllowlist: Set<String> = ["Sources/Stat3Sources/IOReportSupport.swift"]
    public static let uncheckedSendableAllowlist: Set<String> = [
        "Sources/Stat3Sources/OTLPReceiver.swift",
        "Sources/Stat3Store/MetricStore.swift",
    ]
    public static let visualEffectViewAllowlist: Set<String> = [
        "Sources/Stat3UI/PopupPanels.swift",
    ]

    public static let loopbackReceiver = "Sources/Stat3Sources/OTLPReceiver.swift"
    public static let publicIPLookup = "Sources/Stat3Sources/PublicIPService.swift"
    public static let networkDetailsSampler = "Sources/Stat3Sources/NetworkDetailsSampler.swift"
    public static let packagingScript = "scripts/build-app.sh"
    public static let dmgScript = "scripts/package-dmg.sh"
    public static let packagingScripts = [packagingScript, dmgScript]
    public static let localizationResourcesDirectory = "Sources/Stat3UI/Resources"
    public static let requiredPrivacyAPICategories: [(category: String, reason: String)] = [
        ("NSPrivacyAccessedAPICategorySystemBootTime", "35F9.1"),
        ("NSPrivacyAccessedAPICategoryFileTimestamp", "C617.1"),
        ("NSPrivacyAccessedAPICategoryDiskSpace", "85F4.1"),
    ]
    public static let namedFiles = [loopbackReceiver, publicIPLookup]
    public static let localizationFiles: Set<String> = ["Localization.swift"]
    public static let localizationNeedles = ["NSLocalizedString", "String(localized:"]
    public static let designSystemFile = "Sources/Stat3Charts/DesignSystem.swift"
    private static let designSystemRegex = try? NSRegularExpression(
        pattern: #"\b(?:NS(?:Color|Font)\s*(?:\(|\.\s*(?!self\b)[a-z][A-Za-z0-9_]*)|CGColor\s*\(\s*(?:red|gray)\s*:)"#
    )
    private static let crashOperatorRegex = try? NSRegularExpression(
        pattern: #"\b(try!|as!|fatalError\s*\(|preconditionFailure\s*\()|(?<=[A-Za-z0-9_)\]`>])(!)(?!=)"#
    )
    private static let coderInitRegex = try? NSRegularExpression(
        pattern: #"\binit\?\s*\(\s*coder\b"#
    )
    private static let uncheckedSendableRegex = try? NSRegularExpression(
        pattern: #"@unchecked\s+Sendable\b"#
    )
    private static let visualEffectViewRegex = try? NSRegularExpression(
        pattern: #"\bNSVisualEffectView\b"#
    )
    private static let inetSocketRegex = try? NSRegularExpression(
        pattern: #"\bsocket\s*\(\s*((?:AF|PF)_INET6?)\b"#
    )
    private static let swift62SyntaxRegex = try? NSRegularExpression(
        pattern: #"\b(weak\s+let|isolated\s+deinit)\b"#
    )

    public static let privacyKeyPattern = #"^NS[A-Za-z0-9]+UsageDescription$"#
    public static let privilegedEntitlements: Set<String> = [
        "com.apple.security.cs.allow-jit",
        "com.apple.security.cs.allow-unsigned-executable-memory",
        "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.cs.debugger",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.disable-executable-page-protection",
        "com.apple.security.get-task-allow",
        "com.apple.security.inherit",
    ]
    public static let privilegedEntitlementPrefixes = [
        "com.apple.private.",
        "com.apple.security.temporary-exception.",
        "com.apple.security.personal-information.",
        "com.apple.security.device.camera",
        "com.apple.security.device.microphone",
        "com.apple.security.automation.apple-events",
    ]

    public static func allowedNetworkNeedles(for path: String) -> Set<String> {
        if path == loopbackReceiver { return ["NWConnection", "NWListener"] }
        if path == publicIPLookup { return ["URLSession"] }
        if path == networkDetailsSampler { return ["socket(AF_INET6,"] }
        return []
    }

    public func run(in repository: Repository, paths: [String]) -> [Finding] {
        var findings: [Finding] = []
        let selected = selectedFiles(
            in: repository, paths: paths, extensions: ["swift"], under: "Sources"
        )

        for path in selected {
            guard let scan = repository.scan(path) else { continue }
            let allowed = SourceGuardsCheck.allowedNetworkNeedles(for: path)
            for needle in SourceGuardsCheck.needles {
                if SourceGuardsCheck.networkNeedles.contains(needle),
                   allowed.contains(needle) { continue }
                if SourceGuardsCheck.dynamicLoaderNeedles.contains(needle),
                   SourceGuardsCheck.dlopenAllowlist.contains(path) { continue }
                for line in SwiftSource.lineNumbers(containing: needle, in: scan.code) {
                    findings.append(Finding(
                        path: path, line: line,
                        message: "forbidden API `\(needle)`",
                        fix: SourceGuardsCheck.fix(for: needle)
                    ))
                }
            }
            findings += inetSocketAsserts(in: scan, path: path, allowed: allowed)
            if !SourceGuardsCheck.localizationFiles.contains((path as NSString).lastPathComponent) {
                for needle in SourceGuardsCheck.localizationNeedles {
                    for line in SwiftSource.lineNumbers(containing: needle, in: scan.code) {
                        findings.append(Finding(
                            path: path, line: line,
                            message: "localization call outside the localization layer: `\(needle)`",
                            fix: "use `L10n`/`DisplayText`; the key is resolved at render time"
                        ))
                    }
                }
            }
            if path != SourceGuardsCheck.designSystemFile {
                findings += designSystemAsserts(in: scan, path: path)
            }
            findings += crashGuardsAsserts(in: scan, path: path)
            if !SourceGuardsCheck.uncheckedSendableAllowlist.contains(path) {
                findings += uncheckedSendableAsserts(in: scan, path: path)
            }
            if !SourceGuardsCheck.visualEffectViewAllowlist.contains(path) {
                findings += visualEffectViewAsserts(in: scan, path: path)
            }
        }

        let selectedTests = selectedFiles(
            in: repository, paths: paths, extensions: ["swift"], under: "Tests"
        )
        for path in selected + selectedTests {
            guard let scan = repository.scan(path) else { continue }
            findings += swiftCompatibilityAsserts(in: scan, path: path)
        }

        if paths.isEmpty || !Set(SourceGuardsCheck.namedFiles).isDisjoint(with: selected) {
            findings += namedFileAsserts(in: repository, fullRun: paths.isEmpty)
        }
        if paths.isEmpty || paths.contains(where: { $0.isUnder(SourceGuardsCheck.localizationResourcesDirectory) }) {
            findings += localizationParityAsserts(in: repository)
        }
        findings += packagingAsserts(in: repository)
        return findings
    }

    private func regexMatches(_ regex: NSRegularExpression?, in text: String) -> [(Range<String.Index>, NSTextCheckingResult)] {
        guard let regex else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap { match in
            Range(match.range, in: text).map { ($0, match) }
        }
    }

    private func inetSocketAsserts(in scan: SwiftScan, path: String, allowed: Set<String>) -> [Finding] {
        regexMatches(SourceGuardsCheck.inetSocketRegex, in: scan.structure).compactMap { matched, match in
            guard let domainRange = Range(match.range(at: 1), in: scan.structure) else { return nil }
            let needle = "socket(\(scan.structure[domainRange]),"
            guard !allowed.contains(needle) else { return nil }
            return Finding(path: path, line: lineNumber(at: matched.lowerBound, in: scan.structure), message: "forbidden API `\(needle)`", fix: SourceGuardsCheck.fix(for: needle))
        }
    }

    private func designSystemAsserts(in scan: SwiftScan, path: String) -> [Finding] {
        regexMatches(SourceGuardsCheck.designSystemRegex, in: scan.structure).map { matched, _ in
            let snippet = String(scan.structure[matched]).trimmingCharacters(in: .whitespacesAndNewlines)
            return Finding(path: path, line: lineNumber(at: matched.lowerBound, in: scan.structure), message: "raw `\(snippet)` outside DesignSystem",
                           fix: "use a `DS.Color` or `DS.Font` token from `Sources/Stat3Charts/DesignSystem.swift`")
        }
    }

    private func crashGuardsAsserts(in scan: SwiftScan, path: String) -> [Finding] {
        guard let regex = SourceGuardsCheck.crashOperatorRegex else { return [] }
        let text = scan.structure
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            let tokenRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let matched = Range(tokenRange, in: text) else { return nil }
            let token = String(text[matched])
            let line = lineNumber(at: matched.lowerBound, in: text)
            if token == "!" {
                return Finding(
                    path: path, line: line,
                    message: "forbidden force-unwrap operator `!`",
                    fix: "unwrap safely with `guard let`, `if let`, or `??` instead of force-unwrapping"
                )
            }
            if token.hasPrefix("fatalError") {
                if isInsideCoderInit(at: matched.lowerBound, in: text) {
                    return nil
                }
                return Finding(
                    path: path, line: line,
                    message: "forbidden crash call `fatalError(` outside `init?(coder:)`",
                    fix: "return an error or handle the invalid state cleanly; `fatalError` is only allowed in AppKit `init?(coder:)` boilerplate"
                )
            }
            if token.hasPrefix("preconditionFailure") {
                return Finding(
                    path: path, line: line,
                    message: "forbidden crash call `preconditionFailure(`",
                    fix: "return an error or handle the invalid state cleanly instead of terminating the process"
                )
            }
            if token == "try!" {
                return Finding(
                    path: path, line: line,
                    message: "forbidden crash operator `try!`",
                    fix: "handle the error with `do`/`catch`, `try?`, or propagate it with `throws`"
                )
            }
            return Finding(
                path: path, line: line,
                message: "forbidden crash operator `as!`",
                fix: "use a safe conditional cast `as?` and handle the `nil` case"
            )
        }
    }

    private func isInsideCoderInit(at index: String.Index, in text: String) -> Bool {
        var windowStart = index
        var newlinesSeen = 0
        while windowStart > text.startIndex {
            let previous = text.index(before: windowStart)
            if text[previous] == "\n" {
                newlinesSeen += 1
                if newlinesSeen > 3 { break }
            }
            windowStart = previous
        }
        let prefix = String(text[windowStart..<index])
        guard let regex = SourceGuardsCheck.coderInitRegex else { return false }
        let range = NSRange(prefix.startIndex..<prefix.endIndex, in: prefix)
        guard let last = regex.matches(in: prefix, range: range).last,
              let matched = Range(last.range, in: prefix) else {
            return false
        }
        return !prefix[matched.upperBound...].contains("}")
    }

    private func uncheckedSendableAsserts(in scan: SwiftScan, path: String) -> [Finding] {
        regexMatches(SourceGuardsCheck.uncheckedSendableRegex, in: scan.structure).map { matched, _ in
            Finding(path: path, line: lineNumber(at: matched.lowerBound, in: scan.structure), message: "unapproved `@unchecked Sendable` outside allowlist",
                    fix: "prefer an `actor`, `@MainActor`, or value type, or audit lock/queue-confined `@unchecked Sendable` and add the file to `SourceGuardsCheck.uncheckedSendableAllowlist`")
        }
    }

    private func visualEffectViewAsserts(in scan: SwiftScan, path: String) -> [Finding] {
        regexMatches(SourceGuardsCheck.visualEffectViewRegex, in: scan.structure).map { matched, _ in
            Finding(path: path, line: lineNumber(at: matched.lowerBound, in: scan.structure), message: "raw `NSVisualEffectView` outside Reduce Transparency allowlist",
                    fix: "use `AccessibleMaterialView` so macOS Reduce Transparency switches to an opaque backing, as only allowlisted material wrappers may reference `NSVisualEffectView` directly")
        }
    }

    private func swiftCompatibilityAsserts(in scan: SwiftScan, path: String) -> [Finding] {
        regexMatches(SourceGuardsCheck.swift62SyntaxRegex, in: scan.structure).map { matched, _ in
            let token = String(scan.structure[matched])
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            let fix = token.hasPrefix("weak")
                ? "use `weak var` instead of an immutable weak binding for Swift 6.0/6.1 CI compatibility"
                : "use standard `deinit` instead of an actor-isolated deinitializer for Swift 6.0/6.1 CI compatibility"
            return Finding(
                path: path,
                line: lineNumber(at: matched.lowerBound, in: scan.structure),
                message: "Swift 6.2-only syntax `\(token)` breaks Swift 6.0/6.1 compatibility",
                fix: fix
            )
        }
    }

    private func namedFileAsserts(in repository: Repository, fullRun: Bool) -> [Finding] {
        var findings: [Finding] = []
        if fullRun {
            for path in SourceGuardsCheck.namedFiles where repository.scan(path) == nil {
                findings.append(Finding(
                    path: path,
                    message: "a named red-line file is missing, so its invariant cannot be checked",
                    fix: "restore the file, or update SourceGuardsCheck.namedFiles if the red-line file moved"
                ))
            }
        }
        if let scan = repository.scan(SourceGuardsCheck.loopbackReceiver) {
            findings += receiverAsserts(scan)
        }
        if let scan = repository.scan(SourceGuardsCheck.publicIPLookup) {
            findings += publicIPAsserts(scan)
        }
        return findings
    }

    private func receiverAsserts(_ scan: SwiftScan) -> [Finding] {
        var findings: [Finding] = []
        if !SwiftSource.contains("127.0.0.1", in: scan.code) {
            findings.append(Finding(
                path: SourceGuardsCheck.loopbackReceiver,
                message: "the OTLP receiver no longer names `127.0.0.1` in non-comment code",
                fix: "bind `NWEndpoint.Host(\"127.0.0.1\")`; the runtime loopback proof is `OTLPReceiverTests`"
            ))
        }
        if !SwiftSource.contains("requiredLocalEndpoint", in: scan.structure) {
            findings.append(Finding(
                path: SourceGuardsCheck.loopbackReceiver,
                message: "the OTLP receiver no longer names `requiredLocalEndpoint` in non-comment code",
                fix: "assign `NWParameters.requiredLocalEndpoint`; a literal address alone does not bind the listener"
            ))
        }
        for host in ["0.0.0.0", "::", "::0"] {
            for literal in scan.literals where literal.value.trimmingCharacters(in: .whitespaces) == host {
                findings.append(Finding(
                    path: SourceGuardsCheck.loopbackReceiver, line: literal.line,
                    message: "the OTLP receiver contains a non-loopback bind host `\(host)`",
                    fix: "bind `127.0.0.1`; a LAN or wildcard bind requires an architecture change"
                ))
            }
        }
        for forbidden in ["NWConnection(host", "NWConnection(to:"] {
            for line in SwiftSource.lineNumbers(containing: forbidden, in: scan.structure) {
                findings.append(Finding(
                    path: SourceGuardsCheck.loopbackReceiver, line: line,
                    message: "the OTLP receiver contains `\(forbidden)` in code",
                    fix: "keep the listener loopback-only; an outbound client requires an architecture change"
                ))
            }
        }
        return findings
    }

    private func publicIPAsserts(_ scan: SwiftScan) -> [Finding] {
        var findings: [Finding] = []
        let allowed: Set<String> = [
            "https://ipv4.icanhazip.com", "https://ipv6.icanhazip.com",
        ]
        let urls = SwiftSource.urlLiterals(in: scan.literals)

        for endpoint in allowed.sorted() where !urls.contains(where: { $0.url == endpoint }) {
            findings.append(Finding(
                path: SourceGuardsCheck.publicIPLookup,
                message: "the public-IP client no longer declares `\(endpoint)` as a literal",
                fix: "keep the two declared endpoints; a third endpoint needs a decision"
            ))
        }
        for url in urls {
            if url.interpolated {
                findings.append(Finding(
                    path: SourceGuardsCheck.publicIPLookup, line: url.line,
                    message: "the public-IP client builds a URL dynamically: `\(url.url)`",
                    fix: "use one of the two declared literal endpoints; a dynamic endpoint cannot be reviewed"
                ))
            } else if !allowed.contains(url.url) {
                findings.append(Finding(
                    path: SourceGuardsCheck.publicIPLookup, line: url.line,
                    message: "the public-IP client calls an undeclared endpoint `\(url.url)`",
                    fix: "keep the two declared endpoints; a third endpoint needs a decision"
                ))
            }
        }
        if SwiftSource.contains("URLComponents", in: scan.structure) {
            findings.append(Finding(
                path: SourceGuardsCheck.publicIPLookup,
                message: "`URLComponents` is not allowed in the one outbound client",
                fix: "use `URL(string:)` with one of the two declared literal endpoints"
            ))
        }
        findings += interpolatedURLLiterals(in: scan)
        findings += concatenatedURLStrings(in: scan)
        findings += dynamicURLStringCalls(in: scan)
        if !SwiftSource.contains("willPerformHTTPRedirection", in: scan.structure) {
            findings.append(Finding(
                path: SourceGuardsCheck.publicIPLookup,
                message: "the public-IP client no longer implements `willPerformHTTPRedirection`",
                fix: "keep `NoRedirectDelegate` returning `nil` from `willPerformHTTPRedirection` so redirects cannot leave the two-host allowlist"
            ))
        }
        if !SwiftSource.contains("NoRedirectDelegate", in: scan.structure) {
            findings.append(Finding(
                path: SourceGuardsCheck.publicIPLookup,
                message: "the public-IP client no longer references `NoRedirectDelegate`",
                fix: "keep `NoRedirectDelegate` attached to `URLSession` requests so redirects are blocked"
            ))
        }
        if !SwiftSource.contains("URLSession", in: scan.structure) {
            findings.append(Finding(
                path: SourceGuardsCheck.publicIPLookup,
                message: "the public-IP client no longer uses `URLSession`",
                fix: "the one outbound client uses `URLSession` for the two declared endpoints only"
            ))
        }
        for forbidden in [
            "NWListener", "NWConnection", "CFHTTP", "getaddrinfo", "NSURLConnection", "CFSocket",
        ] {
            for line in SwiftSource.lineNumbers(containing: forbidden, in: scan.structure) {
                findings.append(Finding(
                    path: SourceGuardsCheck.publicIPLookup, line: line,
                    message: "the public-IP client contains `\(forbidden)`",
                    fix: "the one outbound client uses `URLSession` for the two declared endpoints only"
                ))
            }
        }
        return findings
    }

    private func interpolatedURLLiterals(in scan: SwiftScan) -> [Finding] {
        var findings: [Finding] = []
        for call in callArguments(in: scan.structure) {
            for literal in literals(in: call, scan: scan) where literal.containsInterpolation {
                let value = literal.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.lowercased().contains("http://")
                    || value.lowercased().contains("https://") { continue }
                findings.append(Finding(
                    path: SourceGuardsCheck.publicIPLookup, line: literal.line,
                    message: "`URL` receives an interpolated string: `\(value)`",
                    fix: "pass one of the two declared literal endpoints; a dynamic URL cannot be reviewed"
                ))
            }
        }
        return findings
    }

    private func concatenatedURLStrings(in scan: SwiftScan) -> [Finding] {
        var findings: [Finding] = []
        let chars = Array(scan.structure)
        for literal in scan.literals {
            let lower = literal.value.lowercased()
            guard lower.contains("http") || lower.contains("://") else { continue }
            var before = literal.start - 1
            while before >= 0, chars[before].isWhitespace || chars[before].isNewline { before -= 1 }
            var after = literal.end
            while after < chars.count, chars[after].isWhitespace || chars[after].isNewline { after += 1 }
            let hasLeadingPlus = before >= 0 && chars[before] == "+"
            let hasTrailingPlus = after < chars.count && chars[after] == "+"
            if hasLeadingPlus || hasTrailingPlus {
                findings.append(Finding(
                    path: SourceGuardsCheck.publicIPLookup, line: literal.line,
                    message: "the public-IP client concatenates a URL string with `+`: `\(literal.value)`",
                    fix: "use one of the two declared literal endpoints; do not build URLs by string concatenation"
                ))
            }
        }
        return findings
    }

    private func dynamicURLStringCalls(in scan: SwiftScan) -> [Finding] {
        var findings: [Finding] = []
        guard let stringLabel = try? NSRegularExpression(pattern: #"^string\s*:"#) else {
            return []
        }
        for call in callArguments(in: scan.structure) {
            let args = scan.structure[call.start..<call.end].trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(args.startIndex..<args.endIndex, in: args)
            guard let labelMatch = stringLabel.firstMatch(in: args, range: range),
                  let labelRange = Range(labelMatch.range, in: args) else { continue }
            let remainder = args[labelRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            let callLiterals = literals(in: call, scan: scan)
            if !remainder.isEmpty || callLiterals.count != 1 {
                let line = lineNumber(at: call.start, in: scan.structure)
                findings.append(Finding(
                    path: SourceGuardsCheck.publicIPLookup, line: line,
                    message: "`URL(string:)` receives a dynamic or non-literal argument",
                    fix: "pass one of the two declared literal endpoints directly to `URL(string:)`"
                ))
            }
        }
        return findings
    }

    private func lineNumber(at index: String.Index, in text: String) -> Int {
        var line = 1
        var cursor = text.startIndex
        while cursor < index {
            if text[cursor] == "\n" { line += 1 }
            cursor = text.index(after: cursor)
        }
        return line
    }

    private struct CallRange {
        let start: String.Index
        let end: String.Index
    }

    private func callArguments(in text: String) -> [CallRange] {
        guard let regex = try? NSRegularExpression(
            pattern: #"\b(?:URL|URLRequest)(?:\s*\.\s*init)?\s*\("#
        ) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let matched = Range(match.range, in: text),
                  let open = text[matched].firstIndex(of: "("),
                  let close = matchingCloseParen(from: open, in: text) else { return nil }
            return CallRange(start: matched.upperBound, end: close)
        }
    }

    private func literals(in call: CallRange, scan: SwiftScan) -> [SwiftStringLiteral] {
        let start = scan.structure.distance(from: scan.structure.startIndex, to: call.start)
        let end = scan.structure.distance(from: scan.structure.startIndex, to: call.end)
        return scan.literals.filter { $0.start >= start && $0.end <= end }
    }

    private func matchingCloseParen(from open: String.Index, in text: String) -> String.Index? {
        var depth = 0
        var cursor = open
        while cursor < text.endIndex {
            switch text[cursor] {
            case "(": depth += 1
            case ")":
                depth -= 1
                if depth == 0 { return cursor }
            default: break
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private func packagingAsserts(in repository: Repository) -> [Finding] {
        var findings: [Finding] = []
        var paths: Set<String> = []
        for script in SourceGuardsCheck.packagingScripts where repository.exists(script) {
            paths.insert(script)
        }
        for path in repository.allPaths() where isBundleInput(path) {
            paths.insert(path)
        }

        for path in paths.sorted() {
            guard let text = repository.text(path) else { continue }
            let content = SourceGuardsCheck.packagingScripts.contains(path)
                ? shellWithoutComments(text)
                : text
            for (number, key) in plistKeys(in: content) {
                if key.range(of: SourceGuardsCheck.privacyKeyPattern, options: .regularExpression) != nil {
                    findings.append(Finding(
                        path: path, line: number,
                        message: "bundle declares the privacy permission key `\(key)`",
                        fix: "remove it; Stat3 requests no camera, microphone, location, contacts or screen recording access"
                    ))
                }
                if isPrivilegedEntitlement(key) {
                    findings.append(Finding(
                        path: path, line: number,
                        message: "bundle declares the privileged entitlement `\(key)`",
                        fix: "remove it; the app is one unprivileged process and needs no debugger, private-API or personal-data grant"
                    ))
                }
            }
        }
        if let text = repository.text(SourceGuardsCheck.packagingScript) {
            findings += manifestAsserts(in: shellWithoutComments(text), repository: repository)
        }
        return findings
    }

    private func manifestAsserts(in content: String, repository: Repository) -> [Finding] {
        var findings: [Finding] = []
        let resourceLocalizations = Set(
            repository.paths(withExtension: "json", under: SourceGuardsCheck.localizationResourcesDirectory)
                .map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        )

        if content.contains("PrivacyInfo.xcprivacy")
            || content.contains("Info.plist")
            || !resourceLocalizations.isEmpty {
            let declared = privacyAPICategories(in: content)
            for (category, reason) in SourceGuardsCheck.requiredPrivacyAPICategories {
                guard let reasons = declared[category] else {
                    findings.append(Finding(
                        path: SourceGuardsCheck.packagingScript,
                        message: "PrivacyInfo.xcprivacy is missing required API category `\(category)`",
                        fix: "declare `\(category)` with reason `\(reason)` in `scripts/build-app.sh`'s `PrivacyInfo.xcprivacy` block"
                    ))
                    continue
                }
                if !reasons.contains(reason) {
                    findings.append(Finding(
                        path: SourceGuardsCheck.packagingScript,
                        message: "PrivacyInfo.xcprivacy category `\(category)` is missing required reason `\(reason)`",
                        fix: "add `<string>\(reason)</string>` under `NSPrivacyAccessedAPITypeReasons` for `\(category)` in `scripts/build-app.sh`"
                    ))
                }
            }
        }

        if !resourceLocalizations.isEmpty || content.contains("CFBundleLocalizations") {
            if let declared = plistStringArray(forKey: "CFBundleLocalizations", in: content) {
                let declaredSet = Set(declared)
                let missing = resourceLocalizations.subtracting(declaredSet).sorted()
                let extra = declaredSet.subtracting(resourceLocalizations).sorted()
                if !missing.isEmpty || !extra.isEmpty {
                    var details: [String] = []
                    if !missing.isEmpty { details.append("missing: \(missing.joined(separator: ", "))") }
                    if !extra.isEmpty { details.append("extra: \(extra.joined(separator: ", "))") }
                    findings.append(Finding(
                        path: SourceGuardsCheck.packagingScript,
                        message: "`CFBundleLocalizations` does not match `\(SourceGuardsCheck.localizationResourcesDirectory)/*.json` (\(details.joined(separator: "; ")))",
                        fix: "keep `CFBundleLocalizations` in `scripts/build-app.sh` equal to the localization JSON files in `\(SourceGuardsCheck.localizationResourcesDirectory)/`"
                    ))
                }
            } else {
                findings.append(Finding(
                    path: SourceGuardsCheck.packagingScript,
                    message: "bundle Info.plist is missing `CFBundleLocalizations` for `\(SourceGuardsCheck.localizationResourcesDirectory)/*.json`",
                    fix: "declare `<key>CFBundleLocalizations</key>` in `scripts/build-app.sh` matching `\(resourceLocalizations.sorted().joined(separator: ", "))`"
                ))
            }
        }

        return findings
    }

    private func localizationParityAsserts(in repository: Repository) -> [Finding] {
        let dir = SourceGuardsCheck.localizationResourcesDirectory
        let localePaths = repository.paths(withExtension: "json", under: dir).sorted()
        guard !localePaths.isEmpty else { return [] }

        var findings: [Finding] = []
        let enPath = "\(dir)/en.json"
        let zhPath = "\(dir)/zh-Hans.json"
        for required in [enPath, zhPath] where !localePaths.contains(required) {
            findings.append(Finding(
                path: required,
                message: "required localization resource is missing",
                fix: "keep both `\(enPath)` and `\(zhPath)` in step with identical keys"
            ))
        }

        var tables: [String: Set<String>] = [:]
        for path in localePaths {
            guard let text = repository.text(path),
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                findings.append(Finding(
                    path: path,
                    message: "localization resource is not a valid JSON string dictionary",
                    fix: "store a flat `{\"key\": \"value\"}` JSON object in `\(path)`"
                ))
                continue
            }
            tables[path] = Set(object.keys)
        }

        guard let enKeys = tables[enPath] else { return findings }
        for path in localePaths where path != enPath {
            guard let keys = tables[path] else { continue }
            let missing = enKeys.subtracting(keys).sorted()
            let extra = keys.subtracting(enKeys).sorted()
            if !missing.isEmpty {
                let sample = missing.prefix(5).joined(separator: ", ")
                let suffix = missing.count > 5 ? " (+\(missing.count - 5) more)" : ""
                findings.append(Finding(
                    path: path,
                    message: "localization table is missing \(missing.count) key(s) present in `en.json`: \(sample)\(suffix)",
                    fix: "add the missing key(s) to `\(path)` so `en.json` and `\(path)` stay in key parity"
                ))
            }
            if !extra.isEmpty {
                let sample = extra.prefix(5).joined(separator: ", ")
                let suffix = extra.count > 5 ? " (+\(extra.count - 5) more)" : ""
                findings.append(Finding(
                    path: path,
                    message: "localization table has \(extra.count) extra key(s) absent from `en.json`: \(sample)\(suffix)",
                    fix: "remove the extra key(s) from `\(path)` or add them to `\(enPath)`"
                ))
            }
        }
        return findings
    }

    private func privacyAPICategories(in text: String) -> [String: Set<String>] {
        guard let dictRegex = try? NSRegularExpression(pattern: #"<dict>((?:(?!<dict>)[\s\S])*?)</dict>"#),
              let typeRegex = try? NSRegularExpression(
                  pattern: #"<key>\s*NSPrivacyAccessedAPIType\s*</key>\s*<string>([\s\S]*?)</string>"#
              ) else {
            return [:]
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var result: [String: Set<String>] = [:]
        for match in dictRegex.matches(in: text, range: range) {
            guard let bodyRange = Range(match.range(at: 1), in: text) else { continue }
            let body = String(text[bodyRange])
            let bodyNSRange = NSRange(body.startIndex..<body.endIndex, in: body)
            guard let typeMatch = typeRegex.firstMatch(in: body, range: bodyNSRange),
                  let typeValueRange = Range(typeMatch.range(at: 1), in: body) else { continue }
            let category = decodeXML(String(body[typeValueRange]).trimmingCharacters(in: .whitespacesAndNewlines))
            let reasons = plistStringArray(forKey: "NSPrivacyAccessedAPITypeReasons", in: body) ?? []
            result[category, default: []].formUnion(reasons)
        }
        return result
    }

    private func plistStringArray(forKey key: String, in text: String) -> [String]? {
        let escapedKey = NSRegularExpression.escapedPattern(for: key)
        guard let arrayRegex = try? NSRegularExpression(
            pattern: "<key>\\s*\(escapedKey)\\s*</key>\\s*<array>([\\s\\S]*?)</array>"
        ),
              let stringRegex = try? NSRegularExpression(pattern: #"<string>([\s\S]*?)</string>"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = arrayRegex.firstMatch(in: text, range: range),
              let innerRange = Range(match.range(at: 1), in: text) else { return nil }
        let inner = String(text[innerRange])
        let innerNSRange = NSRange(inner.startIndex..<inner.endIndex, in: inner)
        return stringRegex.matches(in: inner, range: innerNSRange).compactMap { item in
            guard let valueRange = Range(item.range(at: 1), in: inner) else { return nil }
            return decodeXML(String(inner[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func isBundleInput(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard name == "Info.plist" || path.hasSuffix(".entitlements") else { return false }
        if path.isUnder("docs") || path.isUnder("Tests") || path.isUnder(".harness")
            || path.isUnder("Sources") { return false }
        return !path.contains("/") || path.isUnder("Resources") || path.isUnder("scripts")
    }

    private func plistKeys(in text: String) -> [(line: Int, key: String)] {
        guard let regex = try? NSRegularExpression(pattern: #"<key>([\s\S]*?)</key>"#) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let keyRange = Range(match.range(at: 1), in: text),
                  let matched = Range(match.range, in: text) else { return nil }
            let raw = String(text[keyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (lineNumber(at: matched.lowerBound, in: text), decodeXML(raw))
        }
    }

    private func decodeXML(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "&", let semicolon = text[index...].firstIndex(of: ";") {
                let entity = String(text[text.index(after: index)..<semicolon])
                if let decoded = xmlEntity(entity) {
                    result.append(decoded)
                    index = text.index(after: semicolon)
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private func xmlEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default: break
        }
        let value: UInt32?
        if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
            value = UInt32(entity.dropFirst(2), radix: 16)
        } else if entity.hasPrefix("#") {
            value = UInt32(entity.dropFirst(), radix: 10)
        } else {
            value = nil
        }
        guard let value, let scalar = UnicodeScalar(value) else { return nil }
        return String(scalar)
    }

    private func isPrivilegedEntitlement(_ key: String) -> Bool {
        if SourceGuardsCheck.privilegedEntitlements.contains(key) { return true }
        return SourceGuardsCheck.privilegedEntitlementPrefixes.contains { key.hasPrefix($0) }
    }

    private func shellWithoutComments(_ text: String) -> String {
        var result: [String] = []
        var heredoc: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let string = String(line)
            if let delimiter = heredoc {
                result.append(string)
                if string.trimmingCharacters(in: .whitespaces) == delimiter { heredoc = nil }
                continue
            }
            let uncommented = stripShellComment(string)
            if let delimiter = heredocDelimiter(in: uncommented) {
                heredoc = delimiter
                result.append(string)
                continue
            }
            result.append(uncommented)
        }
        return result.joined(separator: "\n")
    }

    private func heredocDelimiter(in line: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<<-?\s*['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?"#
        ) else { return nil }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, range: range),
              let delimiter = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[delimiter])
    }

    private func stripShellComment(_ line: String) -> String {
        var single = false
        var double = false
        var previous: Character = " "
        for index in line.indices {
            let character = line[index]
            if character == "'", !double { single.toggle() }
            if character == "\"", !single { double.toggle() }
            if character == "#", !single, !double,
               index == line.startIndex || previous == " " || previous == "\t" {
                return String(line[..<index])
            }
            previous = character
        }
        return line
    }

    private static func fix(for needle: String) -> String {
        if networkNeedles.contains(needle) {
            return "only OTLPReceiver.swift (loopback) and PublicIPService.swift (opt-in) may use it"
        }
        if dynamicLoaderNeedles.contains(needle) {
            return "only IOReportSupport.swift may load dynamic symbols; use public frameworks directly"
        }
        if needle == "WKWebView" || needle == "WKWebViewConfiguration" {
            return "the app is one process; render with AppKit views"
        }
        if needle == "NSAppleScript" || needle == "osascript" {
            return "do not run AppleScript or a shell command; read the value in-process"
        }
        if ["Process(", "NSTask", "posix_spawn", "posix_spawnp", "popen", "system(", "fork(", "vfork("].contains(needle)
            || needle.hasPrefix("exec") {
            return "read the value in-process; a subprocess is a red line"
        }
        if needle.hasPrefix("UN") || needle.hasPrefix("NSUserNotification")
            || needle == "NSAlert" || needle == "requestUserAttention" || needle == "badgeLabel" {
            return "nothing appears unless the user configured it"
        }
        if needle.hasPrefix("CN") {
            return "no contacts permission; the app reads only public system counters"
        }
        if needle.hasPrefix("AX") || needle.hasPrefix("CG") || needle.hasPrefix("SC") {
            return "no Accessibility or Screen Recording permission; use the public API instead"
        }
        if needle.hasPrefix("CLLocation") {
            return "no location permission; the app reads only public system counters"
        }
        if needle.hasPrefix("SMAppService.") || needle == "SMLoginItemSetEnabled"
            || needle.hasPrefix("NSXPC") {
            return "the app is one process; do not register daemons, agents, helper login items, or XPC services"
        }
        if needle == "SMJobBless" || needle.hasPrefix("Authorization") {
            return "a reading that needs privilege does not ship"
        }
        if needle.hasPrefix("lockFocus") {
            return "use `NSImage(size:flipped:drawingHandler:)` or `draw(_:)` instead of deprecated `lockFocus` APIs"
        }
        return "remove it; if the platform offers no alternative, stop and ask the user"
    }
}
