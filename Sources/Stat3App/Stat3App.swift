import AppKit
import Stat3UI

@main
enum Stat3AppMain {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        // Outside a bundle there is no compiled asset catalog: give the process the P3 mark so
        // system dialogs and the app switcher do not show the generic executable icon.
        if Bundle.main.bundleURL.pathExtension != "app" {
            application.applicationIconImage = AppIcon.image(size: 128)
        }
        application.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AppController?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier {
            let currentPID = ProcessInfo.processInfo.processIdentifier
            if let existing = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .first(where: { $0.processIdentifier != currentPID })
            {
                existing.activate()
                NSApp.terminate(nil)
                return
            }
        }
        let controller = AppController(loginItem: LaunchAtLoginService())
        self.controller = controller
        controller.start()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        controller?.handleDockClick()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller, !isTerminating else { return .terminateNow }
        isTerminating = true
        Task { @MainActor in
            await controller.stopAndFlush(timeout: .seconds(2))
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stopAndWaitForFlush(timeout: 2)
    }
}
