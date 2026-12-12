import Combine
import ServiceManagement

@MainActor
protocol LoginItemManaging: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() async throws
    func openLoginItemsSettings()
}

@MainActor
final class SystemLoginItem: LoginItemManaging {
    private let service = SMAppService.mainApp
    var status: SMAppService.Status { service.status }
    func register() throws { try service.register() }
    func unregister() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            service.unregister { $0.map(c.resume(throwing:)) ?? c.resume() }
        }
    }
    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}

@MainActor
final class LoginItemStore: ObservableObject {
    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var changing = false
    @Published var error: String?
    private let service: any LoginItemManaging
    var enabled: Bool { status == .enabled }

    init(service: any LoginItemManaging = SystemLoginItem()) { self.service = service; refresh() }
    func refresh() { status = service.status }

    func setEnabled(_ enabled: Bool) async {
        guard !changing else { return }
        changing = true; error = nil
        defer { refresh(); changing = false }
        do {
            if enabled {
                if service.status == .enabled { return }
                if service.status != .requiresApproval { try service.register() }
                if service.status == .requiresApproval { service.openLoginItemsSettings() }
            } else if service.status != .notRegistered { try await service.unregister() }
        } catch { self.error = error.localizedDescription }
    }
}
