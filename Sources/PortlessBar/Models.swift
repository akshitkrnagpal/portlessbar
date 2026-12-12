import Darwin
import Foundation

struct Route: Codable, Sendable, Equatable {
    var hostname: String
    var port: Int
    var pid: Int32?
    var tailscaleUrl: String?
    var ngrokUrl: String?
}

enum PortlessError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum System {
    static func executable(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    static func rawArguments(pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 262_144 else { return [] }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0, size > 4 else { return [] }
        let count = Int(data[0]) | (Int(data[1]) << 8) | (Int(data[2]) << 16) | (Int(data[3]) << 24)
        guard (1..<4096).contains(count) else { return [] }
        // KERN_PROCARGS2: argc, executable path, NUL padding, then argc arguments.
        var i = 4
        while i < size && data[i] != 0 { i += 1 }
        while i < size && data[i] == 0 { i += 1 }
        var result: [String] = []
        for _ in 0..<count {
            let start = i
            while i < size && data[i] != 0 { i += 1 }
            guard i < size else { return [] }
            result.append(String(decoding: data[start..<i], as: UTF8.self))
            i += 1
        }
        return result
    }

    /// Generation counter of the TCP listener serving the requested loopback address.
    /// Comparing it across a probe detects a replaced socket or reused PID.
    static func listener(pid: Int32, port: Int32, ipv6: Bool) -> UInt64 {
        guard pid > 1, (1...65535).contains(port) else { return 0 }
        let required = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard required > 0, required <= 16 * 1024 * 1024 else { return 0 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(required) / stride + 32)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        for fd in fds.prefix(max(0, Int(bytes) / stride)) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let sz = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, sz) == sz,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp, addr = tcp.tcpsi_ini
            guard tcp.tcpsi_state == TSI_S_LISTEN,
                  Int32(UInt16(bigEndian: UInt16(truncatingIfNeeded: addr.insi_lport))) == port else { continue }
            if ipv6 {
                var v6 = addr.insi_laddr.ina_6
                let ok = addr.insi_vflag & UInt8(INI_IPV6) != 0 && withUnsafeBytes(of: &v6) { $0.prefix(15).allSatisfy { $0 == 0 } && ($0[15] == 0 || $0[15] == 1) }
                if !ok { continue }
            } else {
                let ip = UInt32(bigEndian: addr.insi_laddr.ina_46.i46a_addr4.s_addr)
                guard addr.insi_vflag & UInt8(INI_IPV4) != 0, ip == INADDR_ANY || ip == INADDR_LOOPBACK else { continue }
            }
            return addr.insi_gencnt
        }
        return 0
    }

    static func isListening(port: Int32) -> Bool {
        guard (1...65535).contains(port) else { return false }
        var v4 = sockaddr_in(sin_len: 0, sin_family: sa_family_t(AF_INET), sin_port: UInt16(port).bigEndian, sin_addr: in_addr(s_addr: INADDR_LOOPBACK.bigEndian), sin_zero: (0,0,0,0,0,0,0,0))
        var v6 = sockaddr_in6(sin6_len: 0, sin6_family: sa_family_t(AF_INET6), sin6_port: UInt16(port).bigEndian, sin6_flowinfo: 0, sin6_addr: in6addr_loopback, sin6_scope_id: 0)
        return probe(&v4, family: AF_INET) || probe(&v6, family: AF_INET6)
    }

    private static func probe<T>(_ addr: inout T, family: Int32) -> Bool {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<T>.size)) }
        }
        if rc != 0 && errno == EINPROGRESS {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0), ready: Int32 = 0
            repeat { ready = poll(&pfd, 1, 180) } while ready < 0 && errno == EINTR
            var err: Int32 = 0, sz = socklen_t(MemoryLayout<Int32>.size)
            if ready > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &sz) == 0 && err == 0 { rc = 0 }
        }
        return rc == 0
    }
}

enum Integration {
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func arguments(pid: Int32) -> [String] {
        var result = System.rawArguments(pid: pid)
        guard !result.isEmpty else { return [] }
        // argv can retain a package-manager alias after its symlink has disappeared;
        // the kernel still knows the actual runtime used by the live process.
        if let exe = System.executable(pid: pid) { result[0] = exe }
        if result.count > 1, let script = portlessScript(result[1]) { result[1] = script.path }
        return result
    }

    static func portlessScript(_ path: String) -> URL? {
        let script = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: script.path) else { return nil }
        // Package metadata identifies the entry point independently of the
        // installer's directory layout, package folder name, or bin symlink.
        var root = script.deletingLastPathComponent()
        while root.path != "/" {
            defer { root.deleteLastPathComponent() }
            guard let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
                  let pkg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  pkg["name"] as? String == "portless",
                  let bin = pkg["bin"] as? String ?? (pkg["bin"] as? [String: String])?["portless"],
                  root.appendingPathComponent(bin).standardizedFileURL.resolvingSymlinksInPath() == script else { continue }
            return script
        }
        return nil
    }

    static func isPortless(_ arguments: [String]) -> Bool {
        guard arguments.count > 1 else { return false }
        let exe = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath().lastPathComponent
        guard ["node", "nodejs", "bun", "portless"].contains(exe) else { return false }
        return exe == "portless" || portlessScript(arguments[1]) != nil
    }

    static func isPortlessProxy(_ arguments: [String]) -> Bool { isPortless(arguments) && proxyStartIndex(arguments) != nil }

    // Only used to recover reconnect options; process authorization uses the
    // live protocol and socket owner, never a guess about these arguments.
    static func proxyStartIndex(_ arguments: [String]) -> Int? {
        [1, 2].first { arguments.indices.contains($0 + 1) && arguments[$0] == "proxy" && arguments[$0 + 1] == "start" }
    }

    static func hasPortlessHeader(_ headers: [String]) -> Bool {
        headers.contains { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "x-portless" && parts[1].trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        }
    }

    static func verifyProxy(pid: Int32, directory: String) async -> Bool {
        func state() -> ProxyConfiguration? {
            guard let raw = try? String(contentsOfFile: directory + "/proxy.pid", encoding: .utf8),
                  Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)) == pid else { return nil }
            return ProxyConfiguration.read(directory: directory, pid: nil)
        }
        guard pid > 1, let cfg = state() else { return false }
        for ipv6 in [false, true] {
            let gen = System.listener(pid: pid, port: Int32(cfg.port), ipv6: ipv6)
            guard gen != 0 else { continue }
            let url = "\(cfg.tls ? "https" : "http")://\(ipv6 ? "[::1]" : "127.0.0.1"):\(cfg.port)/"
            // Match Portless's own HEAD probe. Disable user curl config, proxy
            // routing and redirects; trust local TLS only for this identity probe.
            guard let res = try? await Commands.execute(executable: "/usr/bin/curl",
                arguments: ["--disable", "--noproxy", "*", "--silent", "--head", "--insecure", "--max-time", "2", url],
                environment: [:], timeout: 3),
                  res.status == 0, hasPortlessHeader(res.output.components(separatedBy: .newlines)),
                  state() == cfg, System.listener(pid: pid, port: Int32(cfg.port), ipv6: ipv6) == gen else { continue }
            return true
        }
        return false
    }

    static func readRoutes(directory: String) throws -> [Route] {
        let file = URL(fileURLWithPath: directory).appendingPathComponent("routes.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        // Decode records independently so a new or malformed record cannot hide
        // unrelated registrations. The registry remains strictly read-only.
        struct Record: Decodable {
            let route: Route?
            init(from decoder: Decoder) throws { route = try? decoder.singleValueContainer().decode(Route.self) }
        }
        return try JSONDecoder().decode([Record].self, from: Data(contentsOf: file)).compactMap(\.route).filter {
            validHostname($0.hostname) && (1...65535).contains($0.port) && ($0.pid ?? 0) >= 0
        }
    }

    static func validDomain(_ value: String, requireDot: Bool = true) -> Bool {
        value.utf8.count <= 253 && (!requireDot || value.contains(".")) &&
        value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    static func validHostname(_ value: String) -> Bool { validDomain(value, requireDot: true) }

    static func buildURL(scheme: String, host: String, port: Int) -> URL? {
        var c = URLComponents()
        c.scheme = scheme; c.host = host
        if port != (scheme == "https" ? 443 : 80) { c.port = port }
        return c.url
    }

    static func url(hostname: String, directory: String, fallback: ProxyConfiguration? = nil) -> URL? {
        let storedPort = (try? String(contentsOfFile: directory + "/proxy.port", encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let tls = storedPort == nil ? (fallback?.tls ?? false) : FileManager.default.fileExists(atPath: directory + "/proxy.tls")
        return buildURL(scheme: tls ? "https" : "http", host: hostname, port: storedPort ?? fallback?.port ?? (tls ? 443 : 80))
    }
}
