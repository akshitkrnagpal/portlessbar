import AppKit
import Combine
import QuartzCore

enum PortlessWordmark {
    static let text = "portlessbar"
    static func font(size: CGFloat) -> NSFont { NSFont(name: "Menlo-Regular", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular) }
}

@MainActor
final class ProxyHeader: NSView {
    let title = NSTextField(labelWithString: PortlessWordmark.text)
    let toggle = NSSwitch()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 270, height: 44))
        autoresizingMask = [.width]
        title.font = PortlessWordmark.font(size: NSFont.menuFont(ofSize: 0).pointSize + 3); title.alignment = .left
        toggle.setAccessibilityLabel("Portless proxy")
        for view in [title, toggle] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            title.centerYAnchor.constraint(equalTo: centerYAnchor), title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -12),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), toggle.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func setConnected(_ connected: Bool) {
        let state: NSControl.StateValue = connected ? .on : .off
        guard toggle.state != state else { return }
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { toggle.state = state; return }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.2; $0.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut); toggle.animator().state = state
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    let menu = NSMenu(), header = ProxyHeader()
    private let store: ServerStore, openSettings: () -> Void, openPortlessSettings: () -> Void
    private var subscription: AnyCancellable?, updateScheduled = false, errorItem: NSMenuItem!
    private let emptyItem = NSMenuItem(title: "No servers registered", action: nil, keyEquivalent: ""), routesEnd = NSMenuItem.separator()
    private var serverItems: [NSMenuItem] = [], displayedLocal: [String]?, displayedNearby: [NearbyRoute]?

    init(store: ServerStore, openSettings: @escaping () -> Void = {}, openPortlessSettings: @escaping () -> Void = {}) {
        self.store = store; self.openSettings = openSettings; self.openPortlessSettings = openPortlessSettings
        super.init()
        menu.autoenablesItems = false; menu.showsStateColumn = false; menu.delegate = self
        header.toggle.target = self; header.toggle.action = #selector(toggleProxy(_:))
        let logo = NSMenuItem(); logo.view = header
        errorItem = item("Portless Error…", action: #selector(showError))
        for row in [logo, item("Portless settings…", action: #selector(showPortlessSettings)), .separator(),
                    routesEnd, errorItem!, item("PortlessBar settings…", action: #selector(showSettings), key: ","),
                    item("Quit PortlessBar", action: #selector(quit), key: "q")] { menu.addItem(row) }
        updateState()
        subscription = Publishers.Merge(store.objectWillChange, store.nearby.objectWillChange).sink { [weak self] in
            guard let self, !self.updateScheduled else { return }
            self.updateScheduled = true
            DispatchQueue.main.async { [weak self] in self?.updateScheduled = false; self?.updateState() }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateState(); store.setMenuOpen(true); store.nearby.refresh()
        Task { await store.refreshInstallation(force: true); await store.refresh() }
    }
    func menuDidClose(_ menu: NSMenu) { store.setMenuOpen(false) }

    private func item(_ title: String, action: Selector? = nil, key: String = "") -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: key); row.target = self; row.isEnabled = action != nil; return row
    }

    private func updateRoutes() {
        let names = Set(store.routes.map(\.hostname)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let nearby = store.nearby.routes
        guard names != displayedLocal || nearby != displayedNearby else { return }
        let localRows = Dictionary(uniqueKeysWithValues: serverItems.compactMap { row in (row.representedObject as? String).map { ($0, row) } })
        let networkRows = Dictionary(uniqueKeysWithValues: serverItems.compactMap { row in (row.representedObject as? NearbyRoute).map { ($0, row) } })
        serverItems.forEach(menu.removeItem); serverItems = []; displayedLocal = names; displayedNearby = nearby
        if !names.isEmpty {
            serverItems.append(.sectionHeader(title: "On this device"))
            serverItems += names.map { name in
                let r = localRows[name] ?? item(name, action: #selector(openServer(_:)))
                r.representedObject = name; r.toolTip = "Open in browser"; return r
            }
        }
        if !nearby.isEmpty {
            if !serverItems.isEmpty { serverItems.append(.separator()) }
            serverItems.append(.sectionHeader(title: "On this network"))
            serverItems += nearby.map { route in
                let r = networkRows[route] ?? item(route.title, action: #selector(openNearbyServer(_:)))
                r.representedObject = route; r.toolTip = "\(route.url.absoluteString)\n\(route.address)"; return r
            }
        }
        if serverItems.isEmpty { emptyItem.isEnabled = false; serverItems = [emptyItem] }
        for row in serverItems { menu.insertItem(row, at: menu.index(of: routesEnd)) }
    }

    private func updateState() {
        header.setConnected(store.proxyToggleOn)
        header.toggle.isEnabled = !store.transitioning && store.installationIssue == nil
        header.toggle.toolTip = store.installationIssue ?? (store.transitioning ? "Changing the Portless connection…" : "Start or stop the Portless proxy")
        errorItem.title = store.installationIssue != nil ? "Portless setup…" : store.supportsLAN == false ? "Network mode setup…" : "Portless Error…"
        errorItem.isHidden = store.error == nil && store.installationIssue == nil && store.supportsLAN != false && store.nearby.error == nil
        updateRoutes(); menu.update()
    }

    @objc private func toggleProxy(_ sender: NSSwitch) { let on = sender.state == .on; Task { await store.setProxyRunning(on) } }
    @objc private func showPortlessSettings() { openPortlessSettings() }
    @objc private func openServer(_ item: NSMenuItem) { if let host = item.representedObject as? String { store.open(host) } }
    @objc private func openNearbyServer(_ item: NSMenuItem) { if let r = item.representedObject as? NearbyRoute { NSWorkspace.shared.open(r.url) } }
    @objc private func showSettings() { openSettings() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showError() {
        guard let message = store.error ?? store.installationIssue ?? store.nearby.error ?? (store.supportsLAN == false ? ServerStore.unsupportedLANMessage : nil) else { return }
        let alert = NSAlert(); alert.messageText = "Portless needs attention"; alert.informativeText = message; alert.addButton(withTitle: "OK")
        if store.installationIssue != nil || store.supportsLAN == false { alert.addButton(withTitle: "Installation guide") }
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(URL(string: "https://github.com/vercel-labs/portless#install")!) }
        store.error = nil; updateState()
    }
}
