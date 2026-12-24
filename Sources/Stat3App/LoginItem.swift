import ServiceManagement
import Stat3UI

/// The real launch-at-login backend. `SMAppService.mainApp` registers the app itself with the
/// system: no helper bundle, no root and no additional permission. It lives in the app target so
/// `Stat3UI` stays free of `ServiceManagement`.
@MainActor
final class LaunchAtLoginService: LoginItemService {
    private static func mapStatus(_ raw: SMAppService.Status) -> LoginItemStatus {
        switch raw {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    var status: LoginItemStatus { Self.mapStatus(SMAppService.mainApp.status) }
    var isEnabled: Bool { status == .enabled }

    func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        try Self.mapStatus(service.status).apply(
            enabled: enabled,
            register: { try service.register() },
            unregister: { try service.unregister() }
        )
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
