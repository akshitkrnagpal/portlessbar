import AppKit
import Darwin
import SwiftUI

struct PortlessSettingsDraft: Equatable {
    var port: String, tls: Bool, lan: Bool
    var ip = "", domains = "", wildcard = false, certificate = "", privateKey = ""
    private var preservedExtras: [String] = []

    init(_ configuration: ProxyConfiguration) {
        port = String(configuration.port); tls = configuration.tls; lan = configuration.lan
        let tokens = ProxyConfiguration.reconnectExtras(configuration.extras)
        var tlds: [String] = [], i = 0
        while i < tokens.count {
            let flag = tokens[i]
            if ["--ip", "--tld", "--cert", "--key", "--lan-ip-auto"].contains(flag), tokens.indices.contains(i + 1) {
                switch flag {
                case "--ip": ip = tokens[i + 1]
                case "--tld": if tokens[i + 1] != "local" { tlds.append(tokens[i + 1]) }
                case "--cert": certificate = tokens[i + 1]
                case "--key": privateKey = tokens[i + 1]
                default: break
                }
                i += 2
            } else {
                if flag == "--wildcard" { wildcard = true } else if flag != "--lan" { preservedExtras.append(flag) }
                i += 1
            }
        }
        domains = tlds.isEmpty ? "localhost" : tlds.joined(separator: ", ")
    }

    func configuration() throws -> ProxyConfiguration {
        guard let number = Int(port), (1...65535).contains(number) else { throw PortlessError.message("Enter a port between 1 and 65535.") }
        var extras = preservedExtras
        if lan {
            extras.append("--lan")
            let address = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            if !address.isEmpty {
                var v4 = in_addr(), v6 = in6_addr()
                guard inet_pton(AF_INET, address, &v4) == 1 || inet_pton(AF_INET6, address, &v6) == 1 else {
                    throw PortlessError.message("Enter a valid LAN IP address, or leave it blank for automatic detection.")
                }
                extras += ["--ip", address]
            }
        } else {
            let names = domains.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard !names.isEmpty, names.allSatisfy({ $0 != "local" && Integration.validDomain($0, requireDot: false) }) else {
                throw PortlessError.message("Enter domains separated by commas, such as localhost, test, or dev.example.com. Use Network mode for .local.")
            }
            var seen = Set<String>()
            for name in names where seen.insert(name).inserted { extras += ["--tld", name] }
        }
        if wildcard { extras.append("--wildcard") }
        if tls {
            let cert = certificate.trimmingCharacters(in: .whitespacesAndNewlines), key = privateKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cert.isEmpty == key.isEmpty else {
                throw PortlessError.message("Choose both a certificate and its private key, or leave both blank for Portless’s local CA.")
            }
            for (flag, path) in [("--cert", cert), ("--key", key)] where !path.isEmpty {
                let expanded = (path as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                guard expanded.hasPrefix("/"), FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir),
                      !isDir.boolValue, FileManager.default.isReadableFile(atPath: expanded) else {
                    throw PortlessError.message("Choose a readable file for \(flag).")
                }
                extras += [flag, expanded]
            }
        }
        return ProxyConfiguration(port: number, tls: tls, extras: extras, environmentOverrides: ["PORTLESS_WILDCARD": wildcard ? "1" : "0"])
    }
}

struct PortlessSettingsView: View {
    @ObservedObject var store: ServerStore
    @State private var draft: PortlessSettingsDraft
    @State private var validationError: String?
    @State private var advanced = false
    private let close: () -> Void

    init(store: ServerStore, close: @escaping () -> Void) {
        self.store = store; self.close = close
        _draft = State(initialValue: PortlessSettingsDraft(store.editableConfiguration))
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Portless settings").font(.system(size: 14, weight: .semibold)).frame(height: 46).frame(maxWidth: .infinity)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        SettingsSection(title: "Connection") {
                            SettingsRow(title: "Available on", help: "--lan · This device uses loopback; Network uses .local over mDNS.") {
                                Picker("Available on", selection: $draft.lan) { Text("This device").tag(false); Text("Network").tag(true) }
                                    .labelsHidden().pickerStyle(.segmented).frame(width: 220, alignment: .trailing).disabled(store.supportsLAN == false)
                            }
                            Divider()
                            SettingsRow(title: "HTTPS", help: "--https / --no-tls") {
                                Toggle("HTTPS", isOn: $draft.tls).labelsHidden().toggleStyle(.switch)
                                    .onChange(of: draft.tls) { old, on in if draft.port == (old ? "443" : "80") { draft.port = on ? "443" : "80" } }
                            }
                            Divider()
                            SettingsRow(title: "Proxy port", help: "-p / --port · Ports below 1024 may require administrator approval.") {
                                TextField("443", text: $draft.port).frame(width: 90)
                            }
                            if draft.lan {
                                Divider()
                                SettingsRow(title: "LAN IP address", help: "--ip · Blank follows network changes automatically.") {
                                    TextField("Automatic", text: $draft.ip).frame(width: 220)
                                }
                            }
                        }
                        SettingsSection(title: "Routing") {
                            if !draft.lan {
                                SettingsRow(title: "Domains", help: "--tld · Separate multiple domains with commas.") { TextField("localhost, test", text: $draft.domains).frame(width: 220) }
                                Divider()
                            }
                            SettingsRow(title: "Wildcard subdomains", help: "--wildcard · Unregistered subdomains fall back to the parent app.") {
                                Toggle("Wildcard subdomains", isOn: $draft.wildcard).labelsHidden().toggleStyle(.switch)
                            }
                        }
                        Text(draft.lan ? "Apps use .local on your network. Restart your apps after changing modes to update their URLs."
                             : "Apps use these domains on this Mac. The first domain is used for app URLs.").font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 12)
                        if store.supportsLAN == false {
                            Text("Update Portless to use Network mode.").font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 12)
                        }
                        DisclosureGroup("Advanced", isExpanded: $advanced) {
                            VStack(alignment: .leading, spacing: 14) {
                                SettingsSection(title: "TLS certificate") {
                                    fileRow("Certificate", value: $draft.certificate, help: "--cert")
                                    Divider()
                                    fileRow("Private key", value: $draft.privateKey, help: "--key")
                                }.disabled(!draft.tls)
                                Text("Leave both blank to use Portless’s local CA.").font(.system(size: 11)).foregroundStyle(.secondary)
                                Text("Portless runs in the background here. Use --foreground in Terminal for debugging. --state-dir applies to service install; this app uses the state directory below.")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                                Text(store.stateDirectory).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                Link("All Portless commands and flags ↗", destination: URL(string: "https://portless.sh/commands")!).font(.system(size: 12))
                            }.padding(.top, 10)
                        }.font(.system(size: 12, weight: .medium)).id("advanced")
                    }.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 20)
                }
                .onChange(of: advanced) { _, expanded in
                    if expanded { DispatchQueue.main.async { withAnimation(.easeInOut(duration: 0.2)) { scroll.scrollTo("advanced", anchor: .top) } } }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let msg = validationError ?? store.error ?? store.installationIssue { Text(msg).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    Text(store.proxyRunning ? "Saving restarts Portless." : "Applied next time you start Portless.").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    Button(store.proxyRunning ? "Save & Restart" : "Save") { save() }
                        .keyboardShortcut(.defaultAction).disabled(store.transitioning || store.installationIssue != nil)
                }
            }.padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea()
        .controlSize(.small).disabled(store.transitioning)
    }

    private func fileRow(_ title: String, value: Binding<String>, help: String) -> some View {
        SettingsRow(title: title, help: help) {
            TextField("Portless default", text: value).frame(width: 170)
            Button {
                let p = NSOpenPanel(); p.canChooseDirectories = false; p.allowsMultipleSelection = false
                if p.runModal() == .OK, let url = p.url { value.wrappedValue = url.path }
            } label: { Image(systemName: "folder") }.help("Choose \(title.lowercased()) file")
        }
    }

    private func save() {
        do { let cfg = try draft.configuration(); validationError = nil; Task { if await store.applyConfiguration(cfg) { close() } } }
        catch { validationError = error.localizedDescription }
    }
}
