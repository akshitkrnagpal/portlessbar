import AppKit
import Carbon
import SwiftUI

@main
enum PortlessBarApp {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.count > 1, args[1] == "--verify-portless-proxy" {
            guard args.count == 4, let pid = Int32(args[2]), pid > 1 else { exit(1) }
            Task.detached { exit(await Integration.verifyProxy(pid: pid, directory: args[3]) ? 0 : 1) }
            dispatchMain()
        }
        let app = NSApplication.shared, delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ServerStore()
    private let login = LoginItemStore()
    private let updates = UpdateStore()
    private lazy var settings = SettingsPanel(title: "Settings", size: NSSize(width: 480, height: 470),
        autosave: "PortlessBarCompactSettings", onActivate: { [weak self] in self?.login.refresh() }) { [login, updates] _ in
        NSHostingController(rootView: SettingsView(login: login, updates: updates))
    }
    private lazy var portlessSettings = SettingsPanel(title: "Portless settings", size: NSSize(width: 480, height: 560),
        autosave: "PortlessBarProxySettings", rebuildOnShow: true) { [store] close in
        NSHostingController(rootView: PortlessSettingsView(store: store, close: close))
    }
    private var statusItem: NSStatusItem!
    private var statusMenu: StatusMenuController!
    #if DEBUG
    private var isPreview: Bool { Bundle.main.object(forInfoDictionaryKey: "PortlessBarPreview") as? Bool == true }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        updates.start()
        let mainMenu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu(title: "PortlessBar")
        for (title, action, key) in [("Portless settings…", #selector(showPortlessSettings), ""), ("PortlessBar settings…", #selector(showSettings), ",")] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; appMenu.addItem(item)
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit PortlessBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu; mainMenu.addItem(appItem); NSApp.mainMenu = mainMenu

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu = StatusMenuController(store: store, openSettings: { [weak self] in self?.settings.show() },
                                          openPortlessSettings: { [weak self] in self?.portlessSettings.show() })
        statusItem.menu = statusMenu.menu
        if let button = statusItem.button {
            button.title = "p_"; button.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
            button.toolTip = "PortlessBar — local servers"; button.setAccessibilityLabel("PortlessBar servers")
        }
        #if DEBUG
        if isPreview {
            let preview = NSMenuItem(title: "Preview menu", action: #selector(previewMenu), keyEquivalent: "m")
            preview.target = self; appMenu.insertItem(preview, at: 0); portlessSettings.show(); return
        }
        #endif
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !atLogin && !ProcessInfo.processInfo.arguments.contains("--background") {
            DispatchQueue.main.async { [weak self] in self?.statusItem.button?.performClick(nil) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        #if DEBUG
        if isPreview { portlessSettings.show(); return false }
        #endif
        statusItem.button?.performClick(nil); return false
    }

    func applicationWillTerminate(_ notification: Notification) { store.nearby.stop() }
    @objc private func showSettings() { settings.show() }
    @objc private func showPortlessSettings() { portlessSettings.show() }
    #if DEBUG
    @objc private func previewMenu() {
        if let view = portlessSettings.window?.contentView { statusMenu.menu.popUp(positioning: nil, at: NSPoint(x: 24, y: view.bounds.maxY - 60), in: view) }
    }
    #endif
}
