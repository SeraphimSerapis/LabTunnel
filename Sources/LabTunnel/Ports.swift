import Darwin

private func bindBusy<Addr>(family: Int32, addr: Addr, configure: (Int32) -> Void = { _ in }) -> Bool {
    let fd = socket(family, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }

    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    configure(fd)

    var copy = addr
    let result = withUnsafePointer(to: &copy) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<Addr>.size))
        }
    }
    return result != 0 && errno == EADDRINUSE
}

private func sockaddr4(_ address: in_addr_t, port: Int) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port)).bigEndian
    addr.sin_addr.s_addr = address
    return addr
}

private func sockaddr6(_ address: in6_addr, port: Int) -> sockaddr_in6 {
    var addr = sockaddr_in6()
    addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    addr.sin6_family = sa_family_t(AF_INET6)
    addr.sin6_port = in_port_t(UInt16(port)).bigEndian
    addr.sin6_addr = address
    return addr
}

/// True if a live listener holds `port` on IPv4/IPv6 loopback or wildcard.
/// `SO_REUSEADDR` avoids false positives from lingering TIME_WAIT sockets.
func isLocalPortInUse(_ port: Int) -> Bool {
    guard (1...65535).contains(port) else { return false }
    let v6Only: (Int32) -> Void = { fd in
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
    }
    return bindBusy(family: AF_INET, addr: sockaddr4(inet_addr("127.0.0.1"), port: port))
        || bindBusy(family: AF_INET, addr: sockaddr4(INADDR_ANY, port: port))
        || bindBusy(family: AF_INET6, addr: sockaddr6(in6addr_loopback, port: port), configure: v6Only)
        || bindBusy(family: AF_INET6, addr: sockaddr6(in6addr_any, port: port), configure: v6Only)
}

/// True if `pid` has a listening IPv4 TCP socket on `127.0.0.1` or `0.0.0.0` at `port`.
func isProcessListening(pid: Int32, port: Int) -> Bool {
    guard pid > 0, (1...65535).contains(port) else { return false }
    let bytesNeeded = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard bytesNeeded > 0 else { return false }

    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytesNeeded) / MemoryLayout<proc_fdinfo>.stride + 16)
    let actualBytes = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
    guard actualBytes > 0 else { return false }

    let fdCount = Int(actualBytes) / MemoryLayout<proc_fdinfo>.stride
    let loopback = inet_addr("127.0.0.1")
    let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
    for i in 0..<fdCount where fds[i].proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
        var info = socket_fdinfo()
        guard proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize else { continue }
        let psi = info.psi
        guard psi.soi_family == AF_INET, psi.soi_kind == SOCKINFO_TCP else { continue }
        let tcp = psi.soi_proto.pri_tcp
        guard tcp.tcpsi_state == TSI_S_LISTEN,
              Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))) == port else { continue }
        let addr = tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr
        if addr == loopback || addr == INADDR_ANY { return true }
    }
    return false
}

func firstFreePort(from start: Int, skipping reserved: Set<Int> = [], attempts: Int = 200) -> Int? {
    guard (1...65535).contains(start) else { return nil }
    return (start...min(65535, start + attempts)).first { !reserved.contains($0) && !isLocalPortInUse($0) }
}

/// Probes whether anything answers behind a live forward on `127.0.0.1:localPort`.
/// Silence or received data means listening; EOF/reset means not listening; local connect failure returns nil.
func probeRemoteListening(localPort: Int, timeoutMs: Int32 = 600) -> Bool? {
    guard (1...65535).contains(localPort) else { return nil }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr4(inet_addr("127.0.0.1"), port: localPort)
    var connected: Int32 = 0
    repeat {
        connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    } while connected < 0 && errno == EINTR
    if connected < 0 && errno != EISCONN { return nil }

    let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &+ UInt64(max(0, timeoutMs)) * 1_000_000
    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    var ready: Int32 = 0
    while true {
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let remaining = nowNs >= deadlineNs ? 0 : Int32(min(UInt64(Int32.max), (deadlineNs - nowNs + 999_999) / 1_000_000))
        ready = poll(&pfd, 1, remaining)
        if ready < 0 && errno == EINTR {
            if nowNs >= deadlineNs {
                ready = 0
                break
            }
            continue
        }
        break
    }

    if ready == 0 { return true }
    if ready < 0 { return nil }

    var byte: UInt8 = 0
    var received = 0
    repeat { received = recv(fd, &byte, 1, MSG_PEEK) } while received < 0 && errno == EINTR
    return received > 0
}
