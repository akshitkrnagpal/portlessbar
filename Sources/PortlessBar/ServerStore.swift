import AppKit
import Combine
import Darwin

struct ProxyConfiguration: Codable, Equatable, Sendable {
    var port: Int
    var tls: Bool
    var extras: [String] = []
    var environmentOverrides: [String: String]? = nil

    var startArguments: [String] { ["proxy", "start", "-p", String(port), tls ? "--https" : "--no-tls"] + extras }
    var lan: Bool { extras.contains("--lan") || extras.contains("--ip") }

    // Portless keeps LAN mode across restarts through its proxy.lan marker, and
    // has no --no-lan flag. Only an explicit PORTLESS_LAN=0 starts without it,
    // and an inherited LAN address would turn it back on.
    var startEnvironment: [String: String] {
        var env = lan ? [:] : ["PORTLESS_LAN": "0", "PORTLESS_LAN_IP": ""]
        if environmentOverrides != nil {
            // An edited setting takes precedence over inherited shell defaults.
            env["PORTLESS_LAN"] = lan ? "1" : "0"
            env["PORTLESS_LAN_IP"] = ""
        }
        return env.merging(environmentOverrides ?? [:]) { $1 }
    }

    func settingLAN(_ enabled: Bool) -> ProxyConfiguration {
        var result = self; result.extras = []
        let tokens = Self.reconnectExtras(extras)
        var i = 0
        while i < tokens.count {
            let flag = tokens[i], next = tokens.indices.contains(i + 1) ? tokens[i + 1] : nil
            if flag == "--lan" { i += 1 }
            else if ["--ip", "--lan-ip-auto"].contains(flag), !enabled { i += 2 }
            // LAN mode forces .local, and .local only resolves through LAN mode's mDNS.
            else if flag == "--tld", enabled || next == "local" { i += 2 }
            else { result.extras.append(flag); i += 1 }
        }
        if enabled { result.extras.append("--lan") }
        return result
    }

    static func serviceInstall(plist: URL, directory: String, target: ProxyConfiguration) -> (executable: [String]?, arguments: [String], environment: [String: String])? {
        guard let data = try? Data(contentsOf: plist),
              let service = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let vars = service["EnvironmentVariables"] as? [String: Any], vars["PORTLESS_STATE_DIR"] as? String == directory,
              let args = service["ProgramArguments"] as? [String], let proxy = args.firstIndex(of: "proxy"),
              args.indices.contains(proxy + 1), args[proxy + 1] == "start" else { return nil }
        var env = target.startEnvironment
        // The installer copies this from its own environment rather than from the installed service.
        if let hosts = vars["PORTLESS_SYNC_HOSTS"] as? String { env["PORTLESS_SYNC_HOSTS"] = hosts }
        // Portless writes the service from the runtime and script running the installer.
        // Reuse the installed pair so a mode change cannot repoint the daemon to another build.
        let installed = Array(args.prefix(proxy))
        let usable = installed.count == 2 && FileManager.default.isExecutableFile(atPath: installed[0])
            && FileManager.default.fileExists(atPath: installed[1])
        return (usable ? installed : nil, ["service", "install"] + target.startArguments.dropFirst(2) + ["--state-dir", directory], env)
    }

    static func reconnectExtras(_ arguments: [String]) -> [String] {
        var result: [String] = [], i = 0
        while i < arguments.count {
            let parts = arguments[i].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let flag = String(parts[0])
            // Port/TLS come from observed state; --foreground would keep the CLI attached;
            // --state-dir is supplied by the app. Preserve newer unknown flags on reconnect.
            if ["-p", "--port", "--state-dir"].contains(flag) { i += parts.count == 2 ? 1 : 2; continue }
            if ["--https", "--no-tls", "--foreground"].contains(flag) { i += 1; continue }
            result += (["--tld", "--cert", "--key", "--ip"].contains(flag) && parts.count == 2) ? [flag, String(parts[1])] : [arguments[i]]
            i += 1
        }
        return result
    }

    static func read(directory: String, pid: Int32?) -> ProxyConfiguration? {
        guard let raw = try? String(contentsOfFile: directory + "/proxy.port", encoding: .utf8),
              let port = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), (1...65535).contains(port) else { return nil }
        var result = ProxyConfiguration(port: port, tls: FileManager.default.fileExists(atPath: directory + "/proxy.tls"))
        let args = pid.map(Integration.arguments) ?? []
        let tlds: [String] = (try? Data(contentsOf: URL(fileURLWithPath: directory + "/proxy.tlds")))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) }
            ?? (try? String(contentsOfFile: directory + "/proxy.tld", encoding: .utf8)).map { [$0.trimmingCharacters(in: .whitespacesAndNewlines)] }
            ?? []
        if let proxy = Integration.proxyStartIndex(args) { result.extras = reconnectExtras(Array(args.dropFirst(proxy + 2))) }
        else { for tld in tlds where !tld.isEmpty { result.extras += ["--tld", tld] } }
        // Portless removes proxy.lan while no LAN address is available,
        // but a proxy serving .local is still in LAN mode.
        if FileManager.default.fileExists(atPath: directory + "/proxy.lan") || tlds.contains("local") { result = result.settingLAN(true) }
        return result
    }
}

struct Snapshot: Sendable {
    var routes: [Route]
    var proxyRunning: Bool
    var proxyPID: Int32?
    var configuration: ProxyConfiguration?

    static func read(directory: String) throws -> Snapshot {
        let routes = try Integration.readRoutes(directory: directory)
        let pid = (try? String(contentsOfFile: directory + "/proxy.pid", encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 > 1 ? $0 : nil }
        let config = ProxyConfiguration.read(directory: directory, pid: pid)
        let alive = pid.map { kill($0, 0) == 0 || errno == EPERM } ?? false
        return Snapshot(routes: routes, proxyRunning: alive && config.map { System.isListening(port: Int32($0.port)) } == true,
                        proxyPID: pid, configuration: config)
    }
}

struct ProxyCommand: Sendable {
    var executable: [String] = ["portless"]
    var environment = ProcessInfo.processInfo.environment
    var timeout: TimeInterval = 30
    var authorize: @Sendable (String) async throws -> Void = { try await Authorization.execute($0) }
    private let versionManagerDirectories: [String]
    private let home: String

    init(executable: [String] = ["portless"], environment: [String: String] = ProcessInfo.processInfo.environment,
         homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.executable = executable; self.environment = environment; home = homeDirectory
        versionManagerDirectories = Self.discoverVersionManagers(environment: environment, home: homeDirectory)
    }

    var path: String {
        let dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + [
            home + "/.bun/bin", home + "/.local/bin", home + "/.volta/bin",
            environment["PNPM_HOME"] ?? home + "/Library/pnpm", home + "/.npm-global/bin",
            (environment["NPM_CONFIG_PREFIX"] ?? home + "/.npm-global") + "/bin",
            home + "/.asdf/shims", home + "/.local/share/mise/shims",
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ] + versionManagerDirectories
        var seen = Set<String>()
        return dirs.filter { $0.hasPrefix("/") && seen.insert($0).inserted }.joined(separator: ":")
    }

    private static func discoverVersionManagers(environment: [String: String], home: String) -> [String] {
        // Discover version-manager installations without sourcing any shell rc.
        let fm = FileManager.default
        let dirs = [environment["FNM_DIR"] ?? home + "/.local/share/fnm", home + "/Library/Application Support/fnm"].flatMap { root -> [String] in
            let base = root + "/node-versions"
            return ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted { $0.localizedStandardCompare($1) == .orderedDescending }
                .map { "\(base)/\($0)/installation/bin" }
        }
        let nvmRoot = environment["NVM_DIR"] ?? home + "/.nvm", nvm = nvmRoot + "/versions/node"
        let ordered = ((try? fm.contentsOfDirectory(atPath: nvm)) ?? []).sorted { $0.localizedStandardCompare($1) == .orderedDescending }
        var preferred = (try? String(contentsOfFile: nvmRoot + "/alias/default", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for _ in 0..<5 where preferred.hasPrefix("lts/") && !preferred.contains("..") {
            guard let alias = try? String(contentsOfFile: nvmRoot + "/alias/" + preferred, encoding: .utf8) else { break }
            preferred = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prefix = preferred.hasPrefix("v") ? preferred : "v" + preferred
        let matches = ordered.filter { $0 == prefix || $0.hasPrefix(prefix + ".") }
        return dirs + (matches + ordered.filter { !matches.contains($0) }).map { "\(nvm)/\($0)/bin" }
    }

    private func resolve(_ name: String, path: String) -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        guard !name.contains("/") else { return nil }
        return path.split(separator: ":").map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func prepare() async throws -> (executable: String, arguments: [String], path: String) {
        let first = executable.first ?? "portless"
        let selected = first == "portless" ? (environment["PORTLESSBAR_CLI"] ?? first) : first
        var searchPath = path
        guard let resolved = resolve(selected, path: searchPath) else {
            throw PortlessError.message("Install the Portless CLI with npm install -g portless using its supported Node.js runtime, then reopen this menu. If Portless is already installed, set PORTLESSBAR_CLI to its absolute path before launching PortlessBar.")
        }
        let real = URL(fileURLWithPath: resolved).resolvingSymlinksInPath()
        if ["node", "nodejs", "bun"].contains(real.lastPathComponent) {
            var args = Array(executable.dropFirst())
            if let script = args.first, let stable = Integration.portlessScript(script) { args[0] = stable.path }
            return (real.path, args, searchPath)
        }
        // A Node-based CLI must use a runtime compatible with its own package,
        // rather than whichever Homebrew/version-manager node happens to be first.
        guard let fh = try? FileHandle(forReadingFrom: real), let head = try? fh.read(upToCount: 64),
              String(decoding: head, as: UTF8.self).hasPrefix("#!/usr/bin/env node") else {
            return (resolved, Array(executable.dropFirst()), searchPath)
        }
        var minimum = 20, ancestor = real.deletingLastPathComponent()
        var candidates = [URL(fileURLWithPath: resolved).deletingLastPathComponent().appendingPathComponent("node").path]
        for _ in 0..<6 {
            if let data = try? Data(contentsOf: ancestor.appendingPathComponent("package.json")),
               let pkg = try? JSONSerialization.jsonObject(with: data) as? [String: Any], pkg["name"] as? String == "portless",
               let range = (pkg["engines"] as? [String: String])?["node"],
               let value = range.split(whereSeparator: { !$0.isNumber }).first.flatMap({ Int($0) }) { minimum = value }
            candidates.append(ancestor.appendingPathComponent("bin/node").path)
            ancestor.deleteLastPathComponent()
        }
        candidates += searchPath.split(separator: ":").map { "\($0)/node" }
        var seen = Set<String>(), chosen: String?
        for c in candidates where seen.insert(c).inserted && FileManager.default.isExecutableFile(atPath: c) {
            if let res = try? await Commands.execute(executable: c, arguments: ["--version"], environment: environment, timeout: 2),
               res.status == 0, let major = Int(res.output.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst().split(separator: ".").first ?? ""),
               major >= minimum { chosen = c; break }
        }
        guard let chosen else { throw PortlessError.message("This Portless installation needs Node.js \(minimum) or newer. Install a compatible runtime and try again.") }
        let node = URL(fileURLWithPath: chosen).resolvingSymlinksInPath()
        searchPath = node.deletingLastPathComponent().path + ":" + searchPath
        // Pass stable paths to Node so a proxy outlives its FNM shell.
        return (node.path, [real.path] + executable.dropFirst(), searchPath)
    }

    func installationIssue() async -> String? { do { _ = try await prepare(); return nil } catch { return error.localizedDescription } }

    func installation(directory: String) async -> (issue: String?, supportsLAN: Bool?) {
        do {
            let prepared = try await prepare()
            guard Integration.isPortless([prepared.executable] + prepared.arguments) else { return (nil, nil) }
            var inspector = self; inspector.timeout = min(timeout, 5)
            let help = try await inspector.run(["--help"], directory: directory)
            guard help.status == 0 else {
                return ("Could not run Portless: " + (help.output.isEmpty ? "exit status \(help.status)." : help.output.trimmingCharacters(in: .whitespacesAndNewlines)), nil)
            }
            return (nil, help.output.contains("--lan"))
        } catch { return (error.localizedDescription, nil) }
    }

    func validateSettings(_ configuration: ProxyConfiguration, directory: String) async throws {
        guard !configuration.lan else { return }
        let extras = configuration.extras
        let tlds = extras.indices.compactMap { extras[$0] == "--tld" && extras.indices.contains($0 + 1) ? extras[$0 + 1] : nil }
        guard tlds.count > 1 || tlds.contains(where: { $0.contains(".") || $0.contains("-") }) else { return }
        let prepared = try await prepare()
        guard Integration.isPortless([prepared.executable] + prepared.arguments) else { return }
        var inspector = self; inspector.timeout = min(timeout, 5)
        let result = try await inspector.run(["--version"], directory: directory)
        guard result.status == 0 else { throw PortlessError.message("Could not check Portless’s version before changing domains.") }
        try Self.validateDomains(tlds, version: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func validateDomains(_ tlds: [String], version: String) throws {
        let nums = version.replacingOccurrences(of: "v", with: "").split(separator: ".").compactMap { Int($0) }
        guard nums.count == 3 else { throw PortlessError.message("Could not determine Portless’s version before changing domains.") }
        if tlds.count > 1 && nums.lexicographicallyPrecedes([0, 15, 1]) {
            throw PortlessError.message("Multiple domains need Portless 0.15.1 or newer. Update Portless or use one domain.")
        }
        if tlds.contains(where: { $0.contains(".") || $0.contains("-") }) && nums.lexicographicallyPrecedes([0, 15, 5]) {
            throw PortlessError.message("Dotted or hyphenated domains need Portless 0.15.5 or newer. Update Portless or use a simple domain such as localhost or test.")
        }
    }

    func run(_ arguments: [String], directory: String, environment extra: [String: String] = [:]) async throws -> CommandResult {
        try Task.checkCancellation()
        let prepared = try await prepare()
        var env = environment.merging(extra) { $1 }
        env["PATH"] = prepared.path; env["PORTLESS_STATE_DIR"] = directory; env["TERM"] = "dumb"; env["NO_COLOR"] = "1"
        return try await Commands.execute(executable: prepared.executable, arguments: prepared.arguments + arguments, environment: env, timeout: timeout)
    }

    func runAsAdministrator(_ arguments: [String], directory: String, verifyingPID: Int32? = nil,
                            restarting: Bool = false, environment extra: [String: String] = [:]) async throws {
        // Resolve the CLI as the user. Never run their login-shell startup files as root.
        let prepared = try await prepare(), resolved = prepared.executable
        var cmd = ""
        if let pid = verifyingPID {
            // A root-owned proxy's sockets may be inaccessible to a normal user.
            // Validate ownership and protocol inside the authorized command.
            guard let verifier = Bundle.main.executableURL?.path else {
                throw PortlessError.message("Could not verify the proxy process. Reopen PortlessBar and try again.")
            }
            cmd = [verifier, "--verify-portless-proxy", String(pid), directory].map(Integration.quote).joined(separator: " ")
                + " || { echo 'The saved PID no longer identifies a Portless proxy. No process was stopped.'; exit 1; }; "
        }
        // A CLI given as a runtime and script, like an installed service's, brings its own Node.
        let node = URL(fileURLWithPath: resolved).lastPathComponent == "node" ? resolved : resolve("node", path: prepared.path)
        guard let node else { throw PortlessError.message("A Node.js runtime is required to safely run the administrator command.") }
        let privilegedPath = [URL(fileURLWithPath: node).deletingLastPathComponent().path,
                              "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        let safeExtra = extra.filter { $0.key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") } }
        let env = ["PATH=" + privilegedPath, "HOME=" + home, "SUDO_USER=" + NSUserName(),
                   "SUDO_UID=\(getuid())", "SUDO_GID=\(getgid())", "PORTLESS_STATE_DIR=" + directory, "NO_COLOR=1", "TERM=dumb"]
            + safeExtra.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let bounded = ["/usr/bin/env"] + env + [node, "-e", Self.administratorWatchdog, "--", String(timeout), resolved] + prepared.arguments
        if restarting, let pid = verifyingPID {
            // macOS prompts again for every script, so a restart is one script. Portless
            // only signals the proxy; wait for it to exit and release the port.
            cmd += (bounded + ["proxy", "stop"]).map(Integration.quote).joined(separator: " ")
                + " || exit $?; n=0; while /bin/kill -0 \(pid) 2>/dev/null; do n=$((n+1)); "
                + "if [ $n -gt 50 ]; then echo 'The proxy did not stop. Check Portless in Terminal and try again.'; exit 1; fi; /bin/sleep 0.2; done; "
        }
        cmd += (bounded + arguments).map(Integration.quote).joined(separator: " ")
        guard !cmd.contains("\0") else { throw PortlessError.message("Invalid command argument.") }
        let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
        try await authorize("do shell script \"\(escaped)\" with administrator privileges")
    }

    // Runs only after approval. Limit the CLI, not time spent at the password prompt,
    // and signal only that child process; development servers are never targeted.
    static let administratorWatchdog = "const {spawn}=require('node:child_process');const [s,e,...a]=process.argv.slice(1);const c=spawn(e,a,{stdio:'inherit'});let t=false,k;const d=setTimeout(()=>{t=true;console.error('The Portless command timed out. Check Portless in Terminal and try again.');c.kill('SIGTERM');k=setTimeout(()=>c.kill('SIGKILL'),2000);},Number(s)*1000);c.on('error',x=>{clearTimeout(d);console.error(x.message);process.exitCode=1;});c.on('close',x=>{clearTimeout(d);clearTimeout(k);process.exitCode=t?124:(x??1);});"
}

enum Authorization {
    // AppleScript instances are confined to this serial queue. A synchronous
    // authorization dialog never blocks the app's main actor or task executor.
    static let queue = DispatchQueue(label: "io.akshit.PortlessBar.authorization")

    static func execute(_ source: String) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                autoreleasepool {
                    var failure: NSDictionary?
                    guard let script = NSAppleScript(source: source) else {
                        c.resume(throwing: PortlessError.message("Could not prepare the macOS authorization prompt.")); return
                    }
                    script.executeAndReturnError(&failure)
                    if let failure {
                        let msg = (failure[NSAppleScript.errorNumber] as? Int) == -128 ? "Connection change cancelled."
                            : (failure[NSAppleScript.errorMessage] as? String ?? "Could not change the proxy connection.")
                        c.resume(throwing: PortlessError.message(msg))
                    } else { c.resume() }
                }
            }
        }
    }
}

@MainActor
final class ServerStore: ObservableObject {
    static let unsupportedLANMessage = "This Portless version does not support Network mode. Update it with npm install -g portless, then reopen this menu."

    let nearby: NearbyDiscovery
    let stateDirectory: String
    @Published var routes: [Route] = []
    @Published var proxyRunning = false
    @Published var transitioning = false
    @Published private var pendingProxyState: Bool?
    @Published var error: String?
    @Published var installationIssue: String?
    @Published var supportsLAN: Bool?
    @Published private(set) var configuration: ProxyConfiguration?

    var proxyToggleOn: Bool { pendingProxyState ?? proxyRunning }
    var lanMode: Bool { configuration?.lan ?? false }
    var editableConfiguration: ProxyConfiguration { configuration ?? ProxyConfiguration(port: 443, tls: true) }
    var pollingInterval: Duration { menuOpen ? .seconds(2) : .seconds(15) }

    private let command: ProxyCommand
    private let servicePlist: URL
    private let configURL: URL
    private let monitorEnabled: Bool
    private var monitor: Task<Void, Never>?
    private var refreshTask: Task<Snapshot, Error>?
    private var installationTask: Task<(issue: String?, supportsLAN: Bool?), Never>?
    private var installationCheckedAt = Date.distantPast
    private var readError: String?
    private var menuOpen = false

    init(stateDirectory: String? = nil, storageDirectory: URL? = nil, command: ProxyCommand = ProxyCommand(), monitor: Bool = true,
         servicePlist: URL = URL(fileURLWithPath: "/Library/LaunchDaemons/sh.portless.proxy.plist"), nearby: NearbyDiscovery? = nil) {
        self.nearby = nearby ?? NearbyDiscovery(enabled: monitor)
        self.stateDirectory = stateDirectory ?? ProcessInfo.processInfo.environment["PORTLESS_STATE_DIR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".portless").path
        self.command = command; self.servicePlist = servicePlist; monitorEnabled = monitor
        let storage = storageDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PortlessBar", isDirectory: true)
        configURL = storage.appendingPathComponent("proxy.json")
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let data = try? Data(contentsOf: configURL) { configuration = try JSONDecoder().decode(ProxyConfiguration.self, from: data) }
        } catch { self.error = "Could not read the proxy configuration: \(error.localizedDescription)"; readError = self.error }
        restartMonitor()
    }

    deinit { monitor?.cancel() }

    func setMenuOpen(_ open: Bool) { guard menuOpen != open else { return }; menuOpen = open; restartMonitor() }

    private func restartMonitor() {
        guard monitorEnabled else { return }
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled { await self?.refresh(); try? await Task.sleep(for: self?.pollingInterval ?? .seconds(15)) }
        }
    }

    @discardableResult
    func refresh() async -> Snapshot? {
        let ownsTask = refreshTask == nil
        let task = refreshTask ?? { let s = stateDirectory; let t = Task.detached { try Snapshot.read(directory: s) }; refreshTask = t; return t }()
        defer { if ownsTask { refreshTask = nil } }
        await refreshInstallation()
        let snapshot: Snapshot
        do { snapshot = try await task.value }
        catch { readError = "Could not read Portless: \(error.localizedDescription)"; self.error = readError; return nil }
        do {
            if Task.isCancelled { return nil }
            routes = snapshot.routes; proxyRunning = snapshot.proxyRunning
            if snapshot.proxyRunning, var config = snapshot.configuration {
                config.environmentOverrides = configuration?.environmentOverrides
                if config != configuration { try remember(config) }
            }
            if error == readError { error = nil }; readError = nil
            return snapshot
        } catch { readError = "Could not save the proxy configuration: \(error.localizedDescription)"; self.error = readError; return nil }
    }

    func refreshInstallation(force: Bool = false) async {
        guard force || Date().timeIntervalSince(installationCheckedAt) >= 15 else { return }
        let ownsTask = installationTask == nil
        let task = installationTask ?? { let c = command, d = stateDirectory; let t = Task { await c.installation(directory: d) }; installationTask = t; return t }()
        defer { if ownsTask { installationTask = nil } }
        let info = await task.value
        installationIssue = info.issue; supportsLAN = info.supportsLAN; installationCheckedAt = Date()
    }

    private func remember(_ config: ProxyConfiguration) throws {
        try JSONEncoder().encode(config).write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        configuration = config
    }

    private func run(_ arguments: [String], environment: [String: String] = [:]) async throws {
        let result = try await command.run(arguments, directory: stateDirectory, environment: environment)
        if result.status != 0 {
            let msg = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw PortlessError.message(msg.isEmpty ? "Portless exited with status \(result.status). Check it in Terminal and try again." : msg)
        }
    }

    private func settled(within seconds: TimeInterval, _ done: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat { await refresh(); if done() { return true }; try await Task.sleep(for: .milliseconds(250)) } while Date() < deadline
        return false
    }

    private func rootOwnedProxy(_ pid: Int32?) async throws -> Bool {
        // Socket inspection of another user's proxy may require elevation.
        // The same verifier runs inside the authorized command before stopping it.
        if let pid, kill(pid, 0) != 0 && errno == EPERM { return true }
        guard let pid, await Integration.verifyProxy(pid: pid, directory: stateDirectory) else {
            throw PortlessError.message("Portless's saved PID \(pid ?? 0) does not identify a Portless proxy. No process was stopped. Check the running proxy and its state directory in Terminal before trying again.")
        }
        return false
    }

    func open(_ hostname: String) {
        if let url = Integration.url(hostname: hostname, directory: stateDirectory, fallback: configuration) { NSWorkspace.shared.open(url) }
    }

    private func transition(pendingState: Bool? = nil, _ work: (Snapshot) async throws -> Void) async -> Bool {
        guard !transitioning else { return false }
        pendingProxyState = pendingState; transitioning = true; error = nil; readError = nil
        defer { pendingProxyState = nil; transitioning = false }
        do {
            guard let snapshot = await refresh() else { throw PortlessError.message(error ?? "Could not read Portless state.") }
            if let installationIssue { throw PortlessError.message(installationIssue) }
            try await work(snapshot)
            return true
        } catch { self.error = error.localizedDescription; readError = nil }
        await refresh()
        return false
    }

    func setProxyRunning(_ enabled: Bool) async {
        _ = await transition(pendingState: enabled) { snapshot in
            if snapshot.proxyRunning == enabled { return }
            let config = (configuration ?? snapshot.configuration)?.settingLAN(lanMode)
            if enabled && config?.lan == true && supportsLAN == false { throw PortlessError.message(Self.unsupportedLANMessage) }
            let rootOwned = enabled ? false : try await rootOwnedProxy(snapshot.proxyPID)
            let args = enabled ? (config?.startArguments ?? ["proxy", "start"]) : ["proxy", "stop"]
            let env = enabled ? (config?.startEnvironment ?? [:]) : [:]
            if (enabled && (config?.port ?? 65535) < 1024) || rootOwned {
                try await command.runAsAdministrator(args, directory: stateDirectory, verifyingPID: enabled ? nil : snapshot.proxyPID, environment: env)
            } else { try await run(args, environment: env) }
            guard try await settled(within: 10, { proxyRunning == enabled }) else {
                throw PortlessError.message("The proxy did not \(enabled ? "start" : "stop"). Check Portless in Terminal and try again.")
            }
        }
    }

    @discardableResult
    func applyConfiguration(_ target: ProxyConfiguration) async -> Bool {
        await transition { snapshot in
            if target.lan && supportsLAN == false { throw PortlessError.message(Self.unsupportedLANMessage) }
            try await command.validateSettings(target, directory: stateDirectory)
            if snapshot.proxyRunning {
                pendingProxyState = true
                let service = try await restartProxy(target, snapshot: snapshot)
                guard try await settled(within: service ? 20 : 10, {
                    proxyRunning && configuration?.port == target.port && configuration?.tls == target.tls && lanMode == target.lan
                }) else { throw PortlessError.message("Portless did not restart with the new settings. Check it in Terminal and try again.") }
            }
            try remember(target)
        }
    }

    private func restartProxy(_ target: ProxyConfiguration, snapshot: Snapshot) async throws -> Bool {
        if let install = ProxyConfiguration.serviceInstall(plist: servicePlist, directory: stateDirectory, target: target) {
            var installer = command
            if let executable = install.executable { installer.executable = executable }
            try await installer.runAsAdministrator(install.arguments, directory: stateDirectory, environment: install.environment)
            return true
        }
        if try await rootOwnedProxy(snapshot.proxyPID) || target.port < 1024 {
            try await command.runAsAdministrator(target.startArguments, directory: stateDirectory, verifyingPID: snapshot.proxyPID,
                                                 restarting: true, environment: target.startEnvironment)
        } else {
            let pid = snapshot.proxyPID
            try await run(["proxy", "stop"])
            guard try await settled(within: 10, { !proxyRunning && pid.map { kill($0, 0) != 0 } ?? true }) else {
                throw PortlessError.message("The proxy did not stop. Check Portless in Terminal and try again.")
            }
            try await run(target.startArguments, environment: target.startEnvironment)
        }
        return false
    }
}
