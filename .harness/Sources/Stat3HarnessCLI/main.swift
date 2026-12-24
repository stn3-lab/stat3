import Foundation
import Stat3Harness

func usage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: stat3-harness check --all
           stat3-harness check --fast <path> [<path>…]
           stat3-harness list

    """.utf8))
    exit(2)
}

guard let command = HarnessCLI.parse(Array(CommandLine.arguments.dropFirst())) else {
    usage()
}

switch command {
case .list(let root):
    _ = root
    for check in HarnessRegistry.checks {
        print("\(check.id)\t\(check.scopes.joined(separator: ", "))")
    }
    exit(0)

case .check(let root, let paths, let profile):
    let repository = Repository(root: root)
    let started = Date()
    let findings = HarnessRegistry.run(
        in: repository,
        paths: paths,
        profile: profile ? { id, seconds in
            FileHandle.standardError.write(Data(HarnessCLI.formatProfileLine(id: id, seconds: seconds).utf8))
        } : nil
    )
    let output = findings.isEmpty
        ? CheckOutput.clean(elapsedMilliseconds: Int((Date().timeIntervalSince(started) * 1000).rounded()))
        : CheckOutput.findings(findings)

    var text = output.text
    if !findings.isEmpty {
        let count = "\(findings.count) finding\(findings.count == 1 ? "" : "s")"
        text += "\n\n\(count) in \(repository.root.path)"
    }
    print(text)
    exit(output.exitCode)
}
