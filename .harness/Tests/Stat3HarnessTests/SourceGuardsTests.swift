import XCTest
@testable import Stat3Harness

final class SourceGuardsTests: XCTestCase {
    private func findings(in tree: FixtureTree) -> [Finding] {
        tree.rawFindings(SourceGuardsCheck())
    }

    func testEachExceptionFileAllowsOnlyItsOwnNetworkAPI() {
        XCTAssertEqual(
            SourceGuardsCheck.allowedNetworkNeedles(for: SourceGuardsCheck.loopbackReceiver),
            ["NWConnection", "NWListener"]
        )
        XCTAssertEqual(
            SourceGuardsCheck.allowedNetworkNeedles(for: SourceGuardsCheck.publicIPLookup),
            ["URLSession"]
        )
    }

    func testSubprocessAndWebViewAPIsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        for code in ["let task = Process ()", "let view = WKWebView()"] {
            try tree.write("Sources/Stat3UI/Bad.swift", code + "\n")
            XCTAssertFalse(findings(in: tree).isEmpty, "no finding for `\(code)`")
        }
    }

    func testCommentsDoNotTriggerTheGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            "Sources/Stat3UI/Comments.swift",
            """
            /* let client = URLSession.shared
               /* nested: connect( and NSAlert() */
               let alert = NSAlert() */
            let value = 1
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testMissingRequiredLocalEndpointIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.loopbackReceiver,
            """
            let host = "127.0.0.1"
            let listener = NWListener(using: .tcp)
            """
        )
        XCTAssertTrue(
            findings(in: tree).contains { $0.message.contains("requiredLocalEndpoint") },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )
    }

    func testSpacedCompoundNeedlesAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("Sources/Stat3UI/Socket.swift", "let fd = socket (AF_INET, 0, 0)\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("socket(AF_INET,") })

        try tree.write("Sources/Stat3UI/Socket.swift", "let fd = socket(AF_ROUTE, 0, 0)\n")
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))

        try tree.write("Sources/Stat3UI/Text.swift", "let text = String (localized: \"key\")\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("String(localized:") })
        try tree.remove("Sources/Stat3UI/Text.swift")

        try tree.write(
            SourceGuardsCheck.loopbackReceiver,
            CleanTree.receiver
                + "\nlet client = NWConnection (to: .hostPort(host: \"1.2.3.4\", port: 80), using: .tcp)\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("NWConnection(to:") })
    }

    func testNonLoopbackHostLiteralsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        for host in ["0.0.0.0", "::", "::0"] {
            try tree.write(
                SourceGuardsCheck.loopbackReceiver,
                CleanTree.receiver.replacingOccurrences(of: "127.0.0.1", with: host)
            )
            let messages = findings(in: tree).map(\.message)
            XCTAssertTrue(messages.contains { $0.contains(host) }, "no finding for `\(host)`")
            XCTAssertTrue(messages.contains { $0.contains("no longer names `127.0.0.1`") })
        }
    }

    func testWordBoundariesSeparateConnectFromDisconnect() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write("Sources/Stat3UI/Network.swift", "let closed = disconnect()\n")
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
        try tree.write("Sources/Stat3UI/Network.swift", "let opened = connect()\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("`connect(`") })
    }

    func testUndeclaredEndpointIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP + "\nlet c = URL(string: \"https://example.com\")!\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("undeclared endpoint") })
    }

    func testInterpolatedSchemeLessURLIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP + "\nlet evil = URL(string: \"\\(Self.ipv4Endpoint.absoluteString)@evil.example\")!\n"
        )
        XCTAssertTrue(
            findings(in: tree).contains { $0.message.contains("interpolated string") },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )
    }

    func testURLComponentsIsRejected() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP + "\nlet c = URLComponents(string: \"https://example.com\")!\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("URLComponents") })
    }

    func testTheReceiverCannotOpenAnOutboundConnection() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.loopbackReceiver,
            CleanTree.receiver + "\nlet client = NWConnection(to: .hostPort(host: \"1.2.3.4\", port: 80), using: .tcp)\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("NWConnection(to:") })
    }

    func testNetworkExceptionBelongsToTheNamedFilesOnly() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write("Sources/Stat3Sources/Other.swift", "let client = URLSession.shared\n")
        XCTAssertTrue(findings(in: tree).contains { $0.path == "Sources/Stat3Sources/Other.swift" })
    }

    func testLocalizationOutsideTheLayerIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            "Sources/Stat3UI/Bad.swift",
            "// let old = NSLocalizedString(\"old\", comment: \"\")\n"
                + "let text = NSLocalizedString(\"key\", comment: \"\")\n"
        )
        let messages = findings(in: tree).map(\.message)
        XCTAssertEqual(messages.filter { $0.contains("NSLocalizedString") }.count, 1)
    }

    func testAlertContactsAndNewPrivilegeAPIsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        let cases = [
            "let alert = NSAlert()",
            "let store = CNContactStore()",
            "let script = NSAppleScript()",
            "let trusted = AXIsProcessTrusted()",
            "let can = CGPreflightScreenCaptureAccess()",
            "let auth = AuthorizationCreate(nil, nil, [], nil)",
        ]
        for code in cases {
            try tree.write("Sources/Stat3UI/Bad.swift", code + "\n")
            XCTAssertFalse(findings(in: tree).isEmpty, "no finding for `\(code)`")
        }
    }

    func testSMAppServiceIsAllowedForLaunchAtLogin() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            "Sources/Stat3App/LoginItem.swift",
            "import ServiceManagement\n\nlet service = SMAppService.mainApp\n"
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testNestedStringInsideInterpolationCannotOpenABlockComment() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            "Sources/Stat3UI/Nested.swift",
            "let label = \"\\(foo(bar(\"baz\"))) /* \"\nlet task = Process()\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("Process(") })
    }

    func testMultilineRawEscapedAndInterpolatedURLsAreRejected() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        let extras = [
            "let c = URL(string: \"\"\"\nhttps://evil.example/multiline\n\"\"\")!",
            "let c = URL(string: #\"https://evil.example/raw\"#)!",
            "let c = URL(string: \"https:\\u{2F}\\u{2F}evil.example/escaped\")!",
            "let c = URL(string: \"https://\\(host)/dynamic\")!",
        ]
        for extra in extras {
            try tree.write(SourceGuardsCheck.publicIPLookup, CleanTree.publicIP + "\n" + extra + "\n")
            XCTAssertFalse(findings(in: tree).isEmpty, "no finding for `\(extra)`")
        }
    }

    func testMissingNamedExceptionFileIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.remove(SourceGuardsCheck.loopbackReceiver)
        XCTAssertTrue(
            findings(in: tree).contains {
                $0.path == SourceGuardsCheck.loopbackReceiver && $0.message.contains("missing")
            },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )
    }

    func testMultiLineAndEntityEncodedPlistKeysAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        let keys = [
            "<key>\n  NSLocationWhenInUseUsageDescription\n</key>\n",
            "<key>NSLocationWhenInUse&#85;sageDescription</key>\n",
        ]
        for key in keys {
            try tree.write("Resources/Info.plist", key)
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("NSLocationWhenInUseUsageDescription") },
                findings(in: tree).map(\.description).joined(separator: "\n")
            )
        }
    }

    func testBuildScriptKeysAreReportedButCommentsAreNot() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.packagingScript,
            """
            #!/bin/bash
            # <key>NSMicrophoneUsageDescription</key>
            cat > "$app/Contents/Info.plist" <<'PLIST'
            <key>NSCameraUsageDescription</key>
            PLIST
            """
        )
        let messages = findings(in: tree).map(\.message)
        XCTAssertTrue(messages.contains { $0.contains("NSCameraUsageDescription") })
        XCTAssertFalse(messages.contains { $0.contains("NSMicrophoneUsageDescription") })
    }

    func testUnrelatedKeysAndNonBundleFilesAreIgnored() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.packagingScript,
            "#!/bin/bash\n<key>NSHighResolutionCapable</key>\n<key>NSCameraUsageDescriptionExtra</key>\n"
        )
        try tree.write("docs/Info.plist", "<key>NSLocationWhenInUseUsageDescription</key>\n")
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testPrivilegedEntitlementIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            "Stat3.entitlements",
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<key>com.apple.security.cs.allow-jit</key>\n<true/>\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("allow-jit") })
    }

    func testExpandedNetworkAndDynamicLoaderGuards() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        let forbiddenCases = [
            ("let fd = socket(AF_INET6, 0, 0)", "socket(AF_INET6,"),
            ("let n = sendmsg(0, nil, 0)", "sendmsg("),
            ("CFStreamCreatePairWithSocketToHost(nil, nil, 80, nil, nil)", "CFStreamCreatePairWithSocketToHost"),
            ("let host = CFHost.self", "CFHost"),
            ("let browser = NWBrowser(for: .bonjour(type: \"_http._tcp\", domain: nil), using: .tcp)", "NWBrowser"),
            ("let group = NWConnectionGroup.self", "NWConnectionGroup"),
            ("let handle = dlopen(\"/usr/lib/libSystem.dylib\", 0)", "dlopen"),
            ("let sym = dlsym(nil, \"foo\")", "dlsym"),
        ]
        for (code, expected) in forbiddenCases {
            try tree.write("Sources/Stat3UI/Bad.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains(expected) },
                "expected finding for `\(expected)` in `\(code)`"
            )
        }
        try tree.remove("Sources/Stat3UI/Bad.swift")

        try tree.write(
            "Sources/Stat3Sources/IOReportSupport.swift",
            "let h = dlopen(\"/usr/lib/libIOReport.dylib\", 0)\nlet s = dlsym(h, \"IOReportCopyAllChannels\")\n"
        )
        try tree.write(
            SourceGuardsCheck.networkDetailsSampler,
            "let fd = socket(AF_INET6, SOCK_DGRAM, 0)\n"
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testPublicIPConcatenationDynamicURLAndRedirectGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP + "\nlet s = \"https\" + \"://evil.example\"\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("concatenates a URL string") })

        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP + "\nlet raw = \"foo\"\nlet u = URL(string: raw)\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("dynamic or non-literal") })

        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            """
            import Foundation

            final class PublicIPService {
                let a = URL(string: "https://ipv4.icanhazip.com")!
                let b = URL(string: "https://ipv6.icanhazip.com")!
                let session = URLSession.shared
            }
            """
        )
        let messages = findings(in: tree).map(\.message)
        XCTAssertTrue(messages.contains { $0.contains("willPerformHTTPRedirection") })
        XCTAssertTrue(messages.contains { $0.contains("NoRedirectDelegate") })
    }

    func testPackageDMGScriptIsAudited() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write(
            SourceGuardsCheck.dmgScript,
            """
            #!/bin/bash
            # <key>NSMicrophoneUsageDescription</key>
            cat > plist <<'PLIST'
            <key>NSCameraUsageDescription</key>
            PLIST
            """
        )
        let messages = findings(in: tree).map(\.message)
        XCTAssertTrue(messages.contains { $0.contains("NSCameraUsageDescription") })
        XCTAssertFalse(messages.contains { $0.contains("NSMicrophoneUsageDescription") })
    }

    func testRawNSColorAndNSFontOutsideDesignSystemAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        let forbidden = [
            "let c = NSColor.white",
            "let c = NSColor.labelColor",
            "let c = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)",
            "let c = CGColor(red: 1, green: 0, blue: 0, alpha: 1)",
            "let c = CGColor(gray: 0.5, alpha: 1)",
            "let f = NSFont.systemFont(ofSize: 12)",
            "let f = NSFont(descriptor: d, size: 10)",
        ]
        for code in forbidden {
            try tree.write("Sources/Stat3UI/Bad.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("outside DesignSystem") },
                "no finding for `\(code)`"
            )
        }
        try tree.remove("Sources/Stat3UI/Bad.swift")

        try tree.write(
            "Sources/Stat3UI/Allowed.swift",
            """
            // NSColor.white and NSFont.systemFont(ofSize: 12)
            let note = "NSColor.black NSFont(descriptor: d, size: 9)"
            func style(color: NSColor, font: NSFont, weight: NSFont.Weight, name: NSColor.Name) -> NSColor? {
                _ = NSColor.self
                return color
            }
            """
        )
        try tree.write(
            SourceGuardsCheck.designSystemFile,
            """
            import AppKit
            enum DS {
                static let c = NSColor.white
                static let g = CGColor(gray: 0.5, alpha: 1)
                static let f = NSFont.systemFont(ofSize: 12)
            }
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testLockFocusAPIsAreReportedAndCommentsAreIgnored() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for (code, needle) in [
            ("image.lockFocus()", "lockFocus"),
            ("image.lockFocusFlipped(true)", "lockFocusFlipped"),
            ("if view.lockFocusIfCanDraw() {}", "lockFocusIfCanDraw"),
        ] {
            try tree.write("Sources/Stat3UI/LegacyDraw.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("`\(needle)`") },
                "expected finding for `\(needle)` in `\(code)`"
            )
        }

        try tree.write(
            "Sources/Stat3UI/LegacyDraw.swift",
            "// Avoid image.lockFocus() and lockFocusFlipped(true)\nlet ok = 1\n"
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testCrashOperatorsAndFatalErrorGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for (code, expected) in [
            ("let value = try! decode()", "`try!`"),
            ("let value = any as! String", "`as!`"),
            ("func fail() {\n    fatalError(\"boom\")\n}", "`fatalError(`"),
            ("func fail() {\n    fatalError (\"boom\")\n}", "`fatalError(`"),
            ("func fail() {\n    preconditionFailure(\"boom\")\n}", "`preconditionFailure(`"),
            ("func fail() {\n    preconditionFailure (\"boom\")\n}", "`preconditionFailure(`"),
            ("required init?(coder: NSCoder) { fatalError(\"ok\") }\nfunc fail() {\n    fatalError(\"boom\")\n}", "`fatalError(`"),
            ("required init?(coder: NSCoder) {\n    let a = 1\n    let b = 2\n    let c = 3\n    fatalError(\"too far\")\n}", "`fatalError(`"),
        ] {
            try tree.write("Sources/Stat3UI/Crash.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains(expected) },
                "expected finding containing `\(expected)` for:\n\(code)"
            )
        }

        try tree.write(
            "Sources/Stat3UI/Crash.swift",
            """
            // try! as! fatalError("comment")
            let note = "try! as! fatalError(string)"
            let safeTry = try? decode()
            let negated = try !flag()
            let safeCast = any as? String
            final class SomeView {
                required init?(coder: NSCoder) { fatalError("created in code") }
            }
            final class AnotherView {
                @available(*, unavailable)
                required init?(coder: NSCoder) {
                    fatalError("created in code")
                }
            }
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testSpacedCompoundNeedlesInsideParenthesesAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for code in [
            "let fd = socket( AF_INET, 0, 0)",
            "let fd = socket ( AF_INET , 0, 0)",
            "let fd = socket(\n    AF_INET,\n    0, 0)",
        ] {
            try tree.write("Sources/Stat3UI/Socket.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("socket(AF_INET,") },
                "expected `socket(AF_INET,` finding for:\n\(code)"
            )
        }
        try tree.write("Sources/Stat3UI/Socket.swift", "let fd = socket( AF_ROUTE , 0, 0)\n")
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
        try tree.remove("Sources/Stat3UI/Socket.swift")

        try tree.write("Sources/Stat3UI/Text.swift", "let text = String( localized : \"key\")\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("String(localized:") })
        try tree.remove("Sources/Stat3UI/Text.swift")

        try tree.write(
            SourceGuardsCheck.loopbackReceiver,
            CleanTree.receiver
                + "\nlet client = NWConnection( to : .hostPort(host: \"1.2.3.4\", port: 80), using: .tcp)\n"
        )
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("NWConnection(to:") })
    }

    func testURLInitAndSpacedURLInitDynamicCallsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for extra in [
            "let raw = \"foo\"\nlet u = URL.init(string: raw)",
            "let raw = \"foo\"\nlet u = URL . init ( string: raw)",
            "let raw = \"foo\"\nlet u = URL . init ( string : raw )",
        ] {
            try tree.write(SourceGuardsCheck.publicIPLookup, CleanTree.publicIP + "\n" + extra + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("dynamic or non-literal") },
                "expected dynamic URL finding for:\n\(extra)"
            )
        }

        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP + "\nlet u = URL . init ( string: \"\\(Self.ipv4Endpoint.absoluteString)@evil.example\")!\n"
        )
        XCTAssertTrue(
            findings(in: tree).contains { $0.message.contains("interpolated string") },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )

        try tree.write(
            SourceGuardsCheck.publicIPLookup,
            CleanTree.publicIP.replacingOccurrences(
                of: "URL(string: \"https://ipv4.icanhazip.com\")",
                with: "URL.init(string: \"https://ipv4.icanhazip.com\")"
            )
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testUncheckedSendableAllowlistGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for code in [
            "final class UnlistedBox: @unchecked Sendable {}",
            "final class MultilineBox: @unchecked\n    Sendable {}",
        ] {
            try tree.write("Sources/Stat3Model/Box.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains {
                    $0.path == "Sources/Stat3Model/Box.swift"
                        && $0.message.contains("@unchecked Sendable")
                },
                "expected `@unchecked Sendable` finding for:\n\(code)"
            )
        }

        // Comments and string literals mentioning `@unchecked Sendable` do not trigger the guard.
        try tree.write(
            "Sources/Stat3Model/Box.swift",
            """
            // Avoid @unchecked Sendable in new types
            let note = "@unchecked Sendable"
            struct SafeBox: Sendable {}
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
        try tree.remove("Sources/Stat3Model/Box.swift")

        // Allowlisted files using `@unchecked Sendable` pass cleanly.
        try tree.write(
            "Sources/Stat3Store/MetricStore.swift",
            "public final class MetricStore: @unchecked Sendable {}\n"
        )
        try tree.write(
            SourceGuardsCheck.loopbackReceiver,
            CleanTree.receiver + "\nfinal class ReceiverBox: @unchecked Sendable {}\n"
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))

        // Previously allowlisted files are now rejected.
        try tree.write(
            "Sources/Stat3Charts/MetricFormatter.swift",
            "private final class DefaultsStorage: @unchecked Sendable {}\n"
        )
        XCTAssertTrue(
            findings(in: tree).contains {
                $0.path == "Sources/Stat3Charts/MetricFormatter.swift"
                    && $0.message.contains("@unchecked Sendable")
            }
        )
    }

    func testBuildScriptPrivacyManifestAndLocalizationsAreChecked() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write("Sources/Stat3UI/Resources/en.json", "{}\n")
        try tree.write("Sources/Stat3UI/Resources/zh-Hans.json", "{}\n")

        let validScript = """
        #!/bin/bash
        cat > "$app/Contents/Info.plist" <<PLIST
        <plist version="1.0"><dict>
            <key>CFBundleLocalizations</key>
            <array>
                <string>en</string>
                <string>zh-Hans</string>
            </array>
        </dict></plist>
        PLIST
        cat > "$app/Contents/Resources/PrivacyInfo.xcprivacy" <<'PRIVACY'
        <plist version="1.0"><dict>
            <key>NSPrivacyAccessedAPITypes</key>
            <array>
                <dict>
                    <key>NSPrivacyAccessedAPIType</key>
                    <string>NSPrivacyAccessedAPICategorySystemBootTime</string>
                    <key>NSPrivacyAccessedAPITypeReasons</key>
                    <array><string>35F9.1</string></array>
                </dict>
                <dict>
                    <key>NSPrivacyAccessedAPIType</key>
                    <string>NSPrivacyAccessedAPICategoryFileTimestamp</string>
                    <key>NSPrivacyAccessedAPITypeReasons</key>
                    <array><string>C617.1</string></array>
                </dict>
                <dict>
                    <key>NSPrivacyAccessedAPIType</key>
                    <string>NSPrivacyAccessedAPICategoryDiskSpace</string>
                    <key>NSPrivacyAccessedAPITypeReasons</key>
                    <array><string>85F4.1</string></array>
                </dict>
            </array>
        </dict></plist>
        PRIVACY
        """

        try tree.write(SourceGuardsCheck.packagingScript, validScript)
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))

        // Missing DiskSpace category is reported.
        let withoutDiskSpace = validScript.replacingOccurrences(
            of: "NSPrivacyAccessedAPICategoryDiskSpace",
            with: "NSPrivacyAccessedAPICategoryOther"
        )
        try tree.write(SourceGuardsCheck.packagingScript, withoutDiskSpace)
        XCTAssertTrue(
            findings(in: tree).contains { $0.message.contains("NSPrivacyAccessedAPICategoryDiskSpace") },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )

        // Wrong DiskSpace reason is reported.
        let wrongReason = validScript.replacingOccurrences(of: "85F4.1", with: "E174.1")
        try tree.write(SourceGuardsCheck.packagingScript, wrongReason)
        XCTAssertTrue(
            findings(in: tree).contains { $0.message.contains("85F4.1") },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )

        // Localization mismatch with Sources/Stat3UI/Resources/*.json is reported.
        try tree.write(SourceGuardsCheck.packagingScript, validScript)
        try tree.write("Sources/Stat3UI/Resources/ja.json", "{}\n")
        XCTAssertTrue(
            findings(in: tree).contains { $0.message.contains("CFBundleLocalizations") && $0.message.contains("ja") },
            findings(in: tree).map(\.description).joined(separator: "\n")
        )
    }

    func testVisualEffectViewAllowlistGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for code in [
            "let backdrop = NSVisualEffectView(frame: .zero)",
            "final class CustomMaterial: NSVisualEffectView {}",
        ] {
            try tree.write("Sources/Stat3UI/UnlistedBackdrop.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains {
                    $0.path == "Sources/Stat3UI/UnlistedBackdrop.swift"
                        && $0.message.contains("NSVisualEffectView")
                },
                "expected `NSVisualEffectView` finding for:\n\(code)"
            )
        }

        // Comments and string literals mentioning `NSVisualEffectView` do not trigger the guard.
        try tree.write(
            "Sources/Stat3UI/UnlistedBackdrop.swift",
            """
            // Wrap NSVisualEffectView via AccessibleMaterialView
            let note = "NSVisualEffectView"
            let view = AccessibleMaterialView(frame: .zero)
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
        try tree.remove("Sources/Stat3UI/UnlistedBackdrop.swift")

        // Allowlisted material wrapper file passes cleanly.
        try tree.write(
            "Sources/Stat3UI/PopupPanels.swift",
            "final class AccessibleMaterialView: NSVisualEffectView {}\n"
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))

        // Previously allowlisted SettingsWindowController is now rejected.
        try tree.write(
            "Sources/Stat3UI/SettingsWindowController.swift",
            "private final class SettingsSidebar: NSVisualEffectView {}\n"
        )
        XCTAssertTrue(
            findings(in: tree).contains {
                $0.path == "Sources/Stat3UI/SettingsWindowController.swift"
                    && $0.message.contains("NSVisualEffectView")
            }
        )
    }

    func testPFINETAndWhitespaceSocketVariantsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for (code, expected) in [
            ("let fd = socket(PF_INET, SOCK_STREAM, 0)", "socket(PF_INET,"),
            ("let fd = socket(PF_INET6, SOCK_DGRAM, 0)", "socket(PF_INET6,"),
            ("let fd = socket ( PF_INET , SOCK_STREAM, 0)", "socket(PF_INET,"),
            ("let fd = socket(\n    PF_INET6,\n    SOCK_DGRAM, 0)", "socket(PF_INET6,"),
        ] {
            try tree.write("Sources/Stat3UI/Socket.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains(expected) },
                "expected `\(expected)` finding for:\n\(code)"
            )
        }

        try tree.write(
            "Sources/Stat3UI/Socket.swift",
            """
            let unix = socket(PF_UNIX, SOCK_STREAM, 0)
            let custom = my_socket(PF_INET, 0, 0)
            let note = "socket(PF_INET, SOCK_STREAM, 0)"
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
        try tree.remove("Sources/Stat3UI/Socket.swift")

        // NetworkDetailsSampler allows AF_INET6 only, not PF_INET6 or AF_INET.
        try tree.write(SourceGuardsCheck.networkDetailsSampler, "let fd = socket(PF_INET6, SOCK_DGRAM, 0)\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("socket(PF_INET6,") })
        try tree.write(SourceGuardsCheck.networkDetailsSampler, "let fd = socket(AF_INET, SOCK_DGRAM, 0)\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("socket(AF_INET,") })
    }

    func testExpandedRedLineNeedlesAreReportedAndMainAppRemainsAllowed() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        let forbiddenCases = [
            ("let manager = CLLocationManager()", "CLLocationManager"),
            ("let req = CFHTTPMessageCreateRequest(nil, \"GET\" as CFString, url, kCFHTTPVersion1_1)", "CFHTTPMessageCreateRequest"),
            ("let elem = AXUIElementCreateSystemWide()", "AXUIElementCreateSystemWide"),
            ("let trusted = AXIsProcessTrusted()", "AXIsProcessTrusted"),
            ("let daemon = SMAppService.daemon(plistName: \"com.example.daemon.plist\")", "SMAppService.daemon"),
            ("let agent = SMAppService.agent(plistName: \"com.example.agent.plist\")", "SMAppService.agent"),
            ("let item = SMAppService.loginItem(identifier: \"com.example.helper\")", "SMAppService.loginItem"),
            ("let ok = SMLoginItemSetEnabled(\"com.example.helper\" as CFString, true)", "SMLoginItemSetEnabled"),
            ("let conn = NSXPCConnection(serviceName: \"com.example.xpc\")", "NSXPCConnection"),
            ("let listener = NSXPCListener(machServiceName: \"com.example.xpc\")", "NSXPCListener"),
        ]

        for (code, expected) in forbiddenCases {
            try tree.write("Sources/Stat3UI/Bad.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("`\(expected)`") },
                "expected finding for `\(expected)` in `\(code)`"
            )
        }
        try tree.remove("Sources/Stat3UI/Bad.swift")

        try tree.write(
            "Sources/Stat3App/LoginItem.swift",
            "import ServiceManagement\n\nlet service = SMAppService.mainApp\n"
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))

        // Dead L10n.swift allowlist entry was removed; only Localization.swift is exempt.
        try tree.write("Sources/Stat3UI/L10n.swift", "let text = NSLocalizedString(\"key\", comment: \"\")\n")
        XCTAssertTrue(findings(in: tree).contains { $0.message.contains("NSLocalizedString") })
    }

    func testInterpolatedExpressionsAreInspectedBySourceGuards() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for (code, expected) in [
            (#"let s = "\(try! decode())""#, "`try!`"),
            (#"let s = "\(any as! String)""#, "`as!`"),
            (#"let s = "\(NSColor.red)""#, "outside DesignSystem"),
            (#"let s = "\(socket(AF_INET, 0, 0))""#, "socket(AF_INET,"),
            (#"let s = "\(cluster!.rawValue)\(ordinal)""#, "force-unwrap"),
            (#"let s = "\(foo(bar("ok"))!)""#, "force-unwrap"),
            (##"let s = #"raw \#(try! decode()) \(try! literalText)"#"##, "`try!`"),
        ] {
            try tree.write("Sources/Stat3UI/Interp.swift", code + "\n")
            let found = findings(in: tree)
            XCTAssertTrue(
                found.contains { $0.message.contains(expected) },
                "expected finding containing `\(expected)` for:\n\(code)\ngot:\n\(found)"
            )
            if code.contains("literalText") {
                XCTAssertEqual(found.filter { $0.message.contains("`try!`") }.count, 1)
            }
        }

        try tree.write(
            "Sources/Stat3UI/Interp.swift",
            """
            let ok = "hello \\(foo("try! as! NSColor.red x!"))!"
            let raw = #"\\(try! x!) \\#(safeValue)!"#
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testPostfixForceUnwrapGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for code in [
            "let a = value!",
            "let b = items[0]!",
            "let c = makeValue()!",
            "let d = (opt ?? fallback)!",
            "let e = `default`!",
            "let f: String! = nil",
            "let g = alias!",
        ] {
            try tree.write("Sources/Stat3UI/Unwrap.swift", code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.message.contains("force-unwrap") },
                "expected force-unwrap finding for:\n\(code)"
            )
        }

        // `try!` and `as!` are reported once by their own rule, not double-reported as `!`.
        for (code, expected) in [("let t = try! decode()", "`try!`"), ("let c = any as! String", "`as!`")] {
            try tree.write("Sources/Stat3UI/Unwrap.swift", code + "\n")
            let found = findings(in: tree)
            XCTAssertEqual(found.count, 1, "expected single finding for `\(code)`, got: \(found)")
            XCTAssertTrue(found[0].message.contains(expected))
        }

        try tree.write(
            "Sources/Stat3UI/Unwrap.swift",
            """
            // value! items[0]! makeValue()!
            let note = "value! hello!"
            let ne = a != b
            let nEq = a !== b
            let tight = a!=b
            let notFlag = !flag && !(a || b)
            let safeTry = try !flag()
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }

    func testLocalizationKeyParityGuard() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        let validBuildScript = """
        #!/bin/bash
        cat > "$app/Contents/Info.plist" <<PLIST
        <plist version="1.0"><dict>
            <key>CFBundleLocalizations</key>
            <array><string>en</string><string>zh-Hans</string></array>
        </dict></plist>
        PLIST
        cat > "$app/Contents/Resources/PrivacyInfo.xcprivacy" <<'PRIVACY'
        <plist version="1.0"><dict>
            <key>NSPrivacyAccessedAPITypes</key>
            <array>
                <dict><key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategorySystemBootTime</string><key>NSPrivacyAccessedAPITypeReasons</key><array><string>35F9.1</string></array></dict>
                <dict><key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategoryFileTimestamp</string><key>NSPrivacyAccessedAPITypeReasons</key><array><string>C617.1</string></array></dict>
                <dict><key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategoryDiskSpace</string><key>NSPrivacyAccessedAPITypeReasons</key><array><string>85F4.1</string></array></dict>
            </array>
        </dict></plist>
        PRIVACY
        """
        try tree.write(SourceGuardsCheck.packagingScript, validBuildScript)
        try tree.write("Sources/Stat3UI/Resources/en.json", #"{"a.title": "A", "b.title": "B"}"# + "\n")
        try tree.write("Sources/Stat3UI/Resources/zh-Hans.json", #"{"a.title": "A-zh", "b.title": "B-zh"}"# + "\n")
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))

        // Missing key in zh-Hans.json is reported.
        try tree.write("Sources/Stat3UI/Resources/zh-Hans.json", #"{"a.title": "A-zh"}"# + "\n")
        XCTAssertTrue(findings(in: tree).contains {
            $0.path == "Sources/Stat3UI/Resources/zh-Hans.json" && $0.message.contains("missing") && $0.message.contains("b.title")
        })

        // Extra key in zh-Hans.json is reported.
        try tree.write("Sources/Stat3UI/Resources/zh-Hans.json", #"{"a.title": "A-zh", "b.title": "B-zh", "c.extra": "C-zh"}"# + "\n")
        XCTAssertTrue(findings(in: tree).contains {
            $0.path == "Sources/Stat3UI/Resources/zh-Hans.json" && $0.message.contains("extra") && $0.message.contains("c.extra")
        })

        // Malformed JSON is reported.
        try tree.write("Sources/Stat3UI/Resources/zh-Hans.json", "{not valid json\n")
        XCTAssertTrue(findings(in: tree).contains {
            $0.path == "Sources/Stat3UI/Resources/zh-Hans.json" && $0.message.contains("JSON string dictionary")
        })

        // Missing required zh-Hans.json is reported when en.json exists.
        try tree.remove("Sources/Stat3UI/Resources/zh-Hans.json")
        XCTAssertTrue(findings(in: tree).contains {
            $0.path == "Sources/Stat3UI/Resources/zh-Hans.json" && $0.message.contains("missing")
        })
    }

    func testSwift62SyntaxGuardForSourcesAndTests() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        for (path, code, expected) in [
            ("Sources/Stat3UI/Compat.swift", "final class Box { isolated deinit {} }", "`isolated deinit`"),
            ("Sources/Stat3UI/Compat.swift", "func f(_ x: AnyObject) { weak let r = x; _ = r }", "`weak let`"),
            ("Tests/Stat3UITests/CompatTests.swift", "func f(_ x: AnyObject) { weak\n    let r = x; _ = r }", "`weak let`"),
            ("Tests/Stat3UITests/CompatTests.swift", "final class Helper { isolated\n    deinit {} }", "`isolated deinit`"),
        ] {
            try tree.write(path, code + "\n")
            XCTAssertTrue(
                findings(in: tree).contains { $0.path == path && $0.message.contains(expected) },
                "expected finding containing `\(expected)` in \(path) for:\n\(code)"
            )
            try tree.remove(path)
        }

        // Comments and string literals must not false-positive in Sources/ or Tests/.
        try tree.write(
            "Sources/Stat3UI/Compat.swift",
            """
            // Avoid weak let and isolated deinit in Swift 6.0/6.1
            let note = "weak let isolated deinit"
            final class Safe {
                weak var ref: AnyObject?
                deinit {}
            }
            """
        )
        try tree.write(
            "Tests/Stat3UITests/CompatTests.swift",
            """
            /* weak let x = y; isolated deinit {} */
            let message = "isolated deinit and weak let in fixture"
            """
        )
        XCTAssertTrue(findings(in: tree).isEmpty, findings(in: tree).map(\.description).joined(separator: "\n"))
    }
}
