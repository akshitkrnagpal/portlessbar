import Combine
import Darwin
import Foundation

struct NearbyRoute: Equatable, Hashable, Sendable {
    let url: URL
    let address: String
    var title: String { (url.host ?? "") + (url.port.map { ":\($0)" } ?? "") }
}

struct BonjourEndpoint: Equatable, Sendable {
    let hostname: String
    let port: Int
    let addresses: [String]

    init?(hostname: String, port: Int, addresses: [String]) {
        let name = (hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname).lowercased()
        let sorted = Array(Set(addresses)).sorted { ($0.contains(":") != $1.contains(":")) ? !$0.contains(":") : ($0 < $1) }
        guard name.hasSuffix(".local"), Integration.validHostname(name), (1...65535).contains(port), !sorted.isEmpty else { return nil }
        self.hostname = name; self.port = port; self.addresses = sorted
    }

    func isLocal(addresses local: Set<String>) -> Bool {
        addresses.contains { local.contains($0) || NetworkAddress.isLoopback($0) }
    }

    func url(scheme: String) -> URL? { Integration.buildURL(scheme: scheme, host: hostname, port: port) }
}

enum NetworkAddress {
    static func numeric(_ address: UnsafePointer<sockaddr>) -> String? {
        guard [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { return nil }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    static func numeric(_ data: Data) -> String? {
        var storage = sockaddr_storage()
        guard data.count >= MemoryLayout<sockaddr>.size, data.count <= MemoryLayout.size(ofValue: storage) else { return nil }
        _ = withUnsafeMutableBytes(of: &storage) { data.copyBytes(to: $0) }
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Int($0.pointee.sa_len) <= data.count ? numeric($0) : nil }
        }
    }

    static func localAddresses() -> Set<String> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(head) }
        var result = Set<String>(), cur: UnsafeMutablePointer<ifaddrs>? = head
        while let iface = cur {
            if let addr = iface.pointee.ifa_addr, let val = numeric(addr) { result.insert(val) }
            cur = iface.pointee.ifa_next
        }
        return result
    }

    static func isLoopback(_ address: String) -> Bool {
        address == "::1" || address == "::" || address == "0.0.0.0" || address.hasPrefix("127.") || address.hasPrefix("::ffff:127.")
    }
}

enum NearbyProbe {
    typealias Runner = @Sendable ([String]) async throws -> CommandResult
    /// A single-label `.local` name has no parent route, so Portless answers with its own 404 page,
    /// which lists the active apps, and never forwards the request to a development app.
    static let discoveryHost = "portlessbar-discovery.local"

    private static func split(_ output: String) -> (headers: [String], body: String) {
        let text = output.replacingOccurrences(of: "\r\n", with: "\n")
        guard let r = text.range(of: "\n\n") else { return (text.components(separatedBy: "\n"), "") }
        return (text[..<r.lowerBound].components(separatedBy: "\n"), String(text[r.upperBound...]))
    }

    static func identifiesPortless(_ result: CommandResult) -> Bool {
        result.status == 0 && Integration.hasPortlessHeader(split(result.output).headers)
    }

    /// Hostnames listed on Portless's 404 page, or nil when the response is not that page.
    /// A proxy keeps advertising a route after removing it when its mDNS publisher leaks
    /// (vercel-labs/portless#373), so the advert alone does not prove the route is live.
    static func activeHostnames(_ result: CommandResult) -> Set<String>? {
        let (headers, body) = split(result.output)
        guard headers.first?.split(separator: " ").dropFirst().first == "404" else { return nil }
        if body.contains("<p class=\"empty\">") { return [] }
        var names = Set<String>(), rest = Substring(body)
        while let open = rest.range(of: "<span class=\"name\">") {
            rest = rest[open.upperBound...]
            guard let close = rest.range(of: "</span>") else { break }
            names.insert(rest[..<close.lowerBound].lowercased())
            rest = rest[close.upperBound...]
        }
        return names.isEmpty ? nil : names
    }

    static func find(_ endpoint: BonjourEndpoint, run: Runner = {
        try await Commands.execute(executable: "/usr/bin/curl", arguments: $0, environment: [:], timeout: 4)
    }) async -> NearbyRoute? {
        // Portless advertises _http._tcp even for HTTPS, with no scheme in its TXT record.
        for scheme in ["https", "http"] {
            guard let url = endpoint.url(scheme: scheme) else { continue }
            for address in endpoint.addresses where !Task.isCancelled {
                let target = address.contains(":") ? "[\(address)]" : address
                let args = ["--disable", "--noproxy", "*", "--silent", "--include", "--insecure", "--max-time", "2",
                            "--resolve", "\(endpoint.hostname):\(endpoint.port):\(target)",
                            // Ask the proxy itself, without forwarding a request to the development app.
                            "--header", "Host: \(discoveryHost)", "--header", "Accept: text/html", url.absoluteString]
                guard let result = try? await run(args), identifiesPortless(result) else { continue }
                // Hide stale adverts. Keep the route when the page can't be read, e.g. an older proxy.
                if let active = activeHostnames(result), !active.contains(endpoint.hostname) { return nil }
                return NearbyRoute(url: url, address: address)
            }
        }
        return nil
    }
}

@MainActor
final class NearbyDiscovery: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    typealias Probe = @Sendable (BonjourEndpoint) async -> NearbyRoute?
    private static let serviceTypes = ["_http._tcp.", "_https._tcp."]
    private struct Entry {
        var service: NetService?
        var endpoint: BonjourEndpoint?
        var pending = false
        var check: (id: UUID, task: Task<Void, Never>)?
        var verified: NearbyRoute?
    }

    @Published private(set) var routes: [NearbyRoute] = []
    @Published private(set) var error: String?
    private var browsers: [NetServiceBrowser] = []
    private var entries: [String: Entry] = [:]
    private var monitor: Task<Void, Never>?
    private let probe: Probe
    private let localAddresses: () -> Set<String>

    init(enabled: Bool = true, probe: @escaping Probe = { await NearbyProbe.find($0) },
         localAddresses: @escaping () -> Set<String> = NetworkAddress.localAddresses) {
        self.probe = probe; self.localAddresses = localAddresses
        super.init()
        if enabled { start() }
    }

    deinit { monitor?.cancel() }

    private func start() {
        browsers = Self.serviceTypes.map { type in
            let b = NetServiceBrowser()
            b.delegate = self; b.schedule(in: .main, forMode: .common)
            b.searchForServices(ofType: type, inDomain: "local.")
            return b
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if !Task.isCancelled { self?.refresh() }
            }
        }
    }

    func stop() {
        monitor?.cancel(); monitor = nil
        for b in browsers { b.stop(); b.delegate = nil }
        browsers.removeAll()
        for e in entries.values { e.service?.stop(); e.service?.delegate = nil; e.check?.task.cancel() }
        entries.removeAll()
        publish()
    }

    func refresh() {
        if error != nil {
            error = nil
            for (b, type) in zip(browsers, Self.serviceTypes) { b.stop(); b.searchForServices(ofType: type, inDomain: "local.") }
        }
        let local = localAddresses()
        for key in entries.keys {
            if let r = entries[key]?.verified, local.contains(r.address) || NetworkAddress.isLoopback(r.address) { entries[key]?.verified = nil }
            if let s = entries[key]?.service { s.stop(); s.resolve(withTimeout: 5) }
        }
        publish()
    }

    private func id(_ s: NetService) -> String { "\(s.domain)|\(s.type)|\(s.name)".lowercased() }

    func netServiceBrowser(_ b: NetServiceBrowser, didFind s: NetService, moreComing: Bool) {
        let key = id(s); guard entries[key]?.service == nil else { return }
        entries[key, default: Entry()].service = s
        s.delegate = self; s.schedule(in: .main, forMode: .common); s.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ b: NetServiceBrowser, didRemove s: NetService, moreComing: Bool) {
        let key = id(s)
        entries[key]?.service?.stop(); entries[key]?.service?.delegate = nil; entries[key]?.service = nil
        remove(key)
    }

    func netServiceBrowser(_ b: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        error = "Could not discover nearby apps (error \(code)). Check PortlessBar's Local Network access in System Settings → Privacy & Security → Local Network."
    }

    func netServiceDidResolveAddress(_ s: NetService) {
        let key = id(s); guard entries[key]?.service === s else { return }
        guard let host = s.hostName,
              let ep = BonjourEndpoint(hostname: host, port: s.port, addresses: (s.addresses ?? []).compactMap(NetworkAddress.numeric)) else {
            remove(key); return
        }
        update(ep, for: key)
    }

    func netService(_ s: NetService, didNotResolve errorDict: [String: NSNumber]) {
        if entries[id(s)]?.service === s { remove(id(s)) }
    }

    func update(_ endpoint: BonjourEndpoint, for key: String) {
        guard !endpoint.isLocal(addresses: localAddresses()) else { remove(key); return }
        var entry = entries[key] ?? Entry()
        if entry.endpoint != endpoint { entry.check?.task.cancel(); entry.check = nil; entry.verified = nil }
        entry.endpoint = endpoint; entry.pending = true
        entries[key] = entry
        publish(); startChecks()
    }

    func remove(_ key: String) {
        guard var entry = entries[key] else { return }
        entry.check?.task.cancel(); entry.check = nil; entry.endpoint = nil; entry.pending = false; entry.verified = nil
        entries[key] = entry.service == nil ? nil : entry
        publish()
    }

    private func startChecks() {
        // Avoid launching an unbounded number of curl processes on a busy network.
        var active = entries.values.reduce(0) { $0 + ($1.check == nil ? 0 : 1) }
        while active < 4, let (key, entry) = entries.first(where: { $0.value.pending && $0.value.check == nil }), let ep = entry.endpoint {
            entries[key]?.pending = false; active += 1
            let probe = probe, token = UUID()
            entries[key]?.check = (token, Task { [weak self] in
                let route = await probe(ep)
                guard let self else { return }
                if self.entries[key]?.check?.id == token { self.entries[key]?.check = nil }
                if !Task.isCancelled, self.entries[key]?.endpoint == ep {
                    self.entries[key]?.verified = ep.isLocal(addresses: self.localAddresses()) ? nil : route
                    self.publish()
                }
                self.startChecks()
            })
        }
    }

    private func publish() {
        let next = Array(Set(entries.values.compactMap(\.verified))).sorted {
            $0.title != $1.title ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : ($0.address < $1.address)
        }
        if routes != next { routes = next }
    }
}
