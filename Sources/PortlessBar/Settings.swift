import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class UpdateStore: ObservableObject {
    @Published var canCheck = false
    @Published var automaticallyChecks = true
    private var controller: SPUStandardUpdaterController?

    func start() {
        guard controller == nil, Bundle.main.bundleURL.pathExtension == "app",
              !ProcessInfo.processInfo.arguments.contains("--background"),
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") is String else { return }
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        controller = c
        c.updater.publisher(for: \.canCheckForUpdates).receive(on: RunLoop.main).assign(to: &$canCheck)
        c.updater.publisher(for: \.automaticallyChecksForUpdates).receive(on: RunLoop.main).assign(to: &$automaticallyChecks)
    }

    func setAutomaticChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
    func check() { controller?.checkForUpdates(nil) }
}

@MainActor
final class SettingsPanel: NSWindowController, NSWindowDelegate {
    private let buildContent: (@escaping () -> Void) -> NSViewController
    private let rebuildOnShow: Bool
    private let onActivate: () -> Void

    init(title: String, size: NSSize, autosave: String, rebuildOnShow: Bool = false,
         onActivate: @escaping () -> Void = {}, content: @escaping (@escaping () -> Void) -> NSViewController) {
        self.buildContent = content; self.rebuildOnShow = rebuildOnShow; self.onActivate = onActivate
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = title; window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.contentMinSize = size; window.isReleasedWhenClosed = false; window.setFrameAutosaveName(autosave)
        super.init(window: window)
        window.delegate = self
        if !rebuildOnShow { window.contentViewController = content { [weak self] in self?.close() }; window.setContentSize(size) }
        if !window.setFrameUsingName(autosave) { window.center() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show() {
        if rebuildOnShow, window?.isVisible != true {
            let frame = window?.frame
            window?.contentViewController = buildContent { [weak self] in self?.close() }
            if let frame { window?.setFrame(frame, display: false) }
        }
        onActivate(); showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate()
    }

    func windowDidBecomeKey(_ notification: Notification) { onActivate() }
}

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).padding(.leading, 12)
            VStack(spacing: 0) { content }.background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

struct SettingsRow<Control: View>: View {
    let title: String; var help: String? = nil
    @ViewBuilder let control: Control
    var body: some View {
        HStack { Text(title).font(.system(size: 13)); Spacer(minLength: 12); control }
            .padding(.horizontal, 12).padding(.vertical, 9).help(help ?? "")
    }
}

struct SettingsView: View {
    @ObservedObject var login: LoginItemStore
    @ObservedObject var updates: UpdateStore

    private static let links: [(title: String, detail: String, icon: String, pdf: Bool, url: URL)] = [
        ("GitHub", "akshitkrnagpal/portlessbar", "GitHubMark", true, URL(string: "https://github.com/akshitkrnagpal/portlessbar")!),
        ("X", "@akshit_io", "XMark", true, URL(string: "https://x.com/akshit_io")!),
        ("Email", "hello@akshit.io", "envelope", false, URL(string: "mailto:hello@akshit.io")!)
    ]

    var body: some View {
        VStack(spacing: 0) {
            Text("Settings").font(.system(size: 14, weight: .semibold)).frame(height: 40).frame(maxWidth: .infinity)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(spacing: 8) {
                        Text(PortlessWordmark.text).font(Font(PortlessWordmark.font(size: 22)))
                        Text("Portless in your macOS menu bar · \((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { "Version \($0)" } ?? "Development build")")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.horizontal, 12).padding(.vertical, 8)
                    SettingsSection(title: "General") {
                        SettingsRow(title: "Launch at Login", help: "Open PortlessBar automatically when you log in") {
                            Toggle("Launch at Login", isOn: Binding(get: { login.enabled }, set: { v in Task { await login.setEnabled(v) } }))
                                .labelsHidden().toggleStyle(.switch).disabled(login.changing)
                        }
                    }
                    SettingsSection(title: "Updates") {
                        SettingsRow(title: "Automatically check for updates") {
                            Toggle("Automatically check for updates", isOn: Binding(get: { updates.automaticallyChecks }, set: { updates.setAutomaticChecks($0) }))
                                .labelsHidden().toggleStyle(.switch)
                        }
                        Divider().padding(.horizontal, 12)
                        HStack {
                            Text("PortlessBar updates").font(.system(size: 13)).foregroundStyle(.secondary); Spacer()
                            Button("Check for Updates…") { updates.check() }.disabled(!updates.canCheck)
                        }.padding(.horizontal, 12).padding(.vertical, 9)
                    }
                    SettingsSection(title: "Links") {
                        ForEach(Array(Self.links.enumerated()), id: \.offset) { index, link in
                            if index > 0 { Divider().padding(.horizontal, 12) }
                            Button { NSWorkspace.shared.open(link.url) } label: {
                                HStack(spacing: 10) {
                                    (link.pdf ? Bundle.main.url(forResource: link.icon, withExtension: "pdf").flatMap(NSImage.init(contentsOf:)).map(Image.init(nsImage:)) ?? Image(systemName: "link") : Image(systemName: link.icon))
                                        .renderingMode(.template).resizable().scaledToFit().frame(width: 16, height: 16).accessibilityHidden(true)
                                    Text(link.title); Spacer(minLength: 12)
                                    Text(link.detail).foregroundStyle(.secondary).lineLimit(1)
                                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                                }.font(.system(size: 13)).padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
                            }.buttonStyle(.plain).help(link.url.absoluteString)
                        }
                    }
                    Text("Independent companion for Vercel’s Portless · Apache 2.0").font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }.frame(maxWidth: .infinity, alignment: .topLeading).padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea()
        .tint(.gray).controlSize(.small).onAppear { login.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login.refresh() }
        .alert("Could not change Launch at Login", isPresented: Binding(get: { login.error != nil }, set: { if !$0 { login.error = nil } })) {
            Button("OK", role: .cancel) { login.error = nil }
        } message: { Text(login.error ?? "") }
    }
}
