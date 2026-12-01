// macvm-guest-agent — runs INSIDE the macOS guest as a root LaunchDaemon.
//
// Listens on virtio-vsock port 7219 (reachable only from the host process
// that runs this VM) and executes the commands it receives, streaming
// stdout/stderr back.  Protocol: MacVMWire.
//
// Installed by guest-tools/install-agent.sh.  Logs to
// /var/log/macvm-guest-agent.log.
//
// Security note: anything that can open the VM's vsock device gets root in
// the guest.  That is only the macvm process on the host — fine for a
// disposable test VM, never install this on a real Mac.

import Darwin
import Foundation
import IOKit
import MacVMWire

let agentVersion = "5"
let listenPort: UInt32 = 7219
let defaultPath = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

/// Log lines go to stderr (/var/log/macvm-guest-agent.log) from a serial
/// queue: when the guest's disk I/O is stalled a log write can block forever,
/// and that must not stop the agent from running commands or answering.
let logQueue = DispatchQueue(label: "macvm.agent.log")

func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    let line = "\(stamp) \(message)\n".data(using: .utf8)!
    logQueue.async {
        // write(2), not FileHandle.write: a closed stderr must not abort the agent.
        line.withUnsafeBytes { raw in if let b = raw.baseAddress { _ = Darwin.write(STDERR_FILENO, b, raw.count) } }
    }
}

// MARK: - stackshot (libsystem_kernel; the API spindump and tailspin use)

private typealias SSCreate = @convention(c) () -> UnsafeMutableRawPointer?
private typealias SSSetFlags = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Int32
private typealias SSCapture = @convention(c) (UnsafeMutableRawPointer?) -> Int32
private typealias SSBuffer = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
private typealias SSSize = @convention(c) (UnsafeMutableRawPointer?) -> UInt32
private typealias SSDealloc = @convention(c) (UnsafeMutableRawPointer?) -> Int32

/// Captures a kcdata stackshot of every task and thread.  Needs no disk I/O
/// and spawns nothing, so it works while the guest's I/O is stalled.
func captureStackshot() throws -> Data {
    guard let h = dlopen(nil, RTLD_NOW),
          let c = dlsym(h, "stackshot_config_create"),
          let f = dlsym(h, "stackshot_config_set_flags"),
          let cap = dlsym(h, "stackshot_capture_with_config"),
          let b = dlsym(h, "stackshot_config_get_stackshot_buffer"),
          let z = dlsym(h, "stackshot_config_get_stackshot_size"),
          let d = dlsym(h, "stackshot_config_dealloc") else {
        throw WireError("stackshot API not available")
    }
    let create = unsafeBitCast(c, to: SSCreate.self)
    let setFlags = unsafeBitCast(f, to: SSSetFlags.self)
    let capture = unsafeBitCast(cap, to: SSCapture.self)
    let buffer = unsafeBitCast(b, to: SSBuffer.self)
    let size = unsafeBitCast(z, to: SSSize.self)
    let dealloc = unsafeBitCast(d, to: SSDealloc.self)

    // XNU stackshot flags (osfmk/kern/debug.h).
    let GET_DQ: UInt64 = 0x01, SAVE_LOADINFO: UInt64 = 0x02, GLOBAL_MEM_STATS: UInt64 = 0x04
    let SAVE_KEXT_LOADINFO: UInt64 = 0x08, KCDATA_FORMAT: UInt64 = 0x10000
    let THREAD_WAITINFO: UInt64 = 0x1000000
    guard let config = create() else { throw WireError("stackshot_config_create failed") }
    defer { _ = dealloc(config) }
    _ = setFlags(config, KCDATA_FORMAT | SAVE_LOADINFO | SAVE_KEXT_LOADINFO | THREAD_WAITINFO
                         | GET_DQ | GLOBAL_MEM_STATS)
    var rc: Int32 = -1
    for _ in 0..<5 {                       // EBUSY/ENOSPC are transient
        rc = capture(config)
        if rc == 0 { break }
        usleep(100_000)
    }
    guard rc == 0, let base = buffer(config) else {
        throw WireError("stackshot_capture_with_config failed: \(String(cString: strerror(rc)))")
    }
    return Data(bytes: base, count: Int(size(config)))
}

// MARK: - ioreg (in-process IORegistry read)

/// XML plist: an array of {class, name, path, properties} for every service
/// of `className` (and subclasses).  No disk I/O, no spawn.
func registryDump(className: String) throws -> Data {
    var iterator: io_iterator_t = 0
    guard let matching = IOServiceMatching(className),
          IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
        throw WireError("no IORegistry class \(className)")
    }
    defer { IOObjectRelease(iterator) }
    var entries: [[String: Any]] = []
    while case let service = IOIteratorNext(iterator), service != 0 {
        defer { IOObjectRelease(service) }
        var entry: [String: Any] = [:]
        var name = [CChar](repeating: 0, count: 128)
        if IOObjectGetClass(service, &name) == KERN_SUCCESS { entry["class"] = String(cString: name) }
        if IORegistryEntryGetName(service, &name) == KERN_SUCCESS { entry["name"] = String(cString: name) }
        var path = [CChar](repeating: 0, count: 512)
        if IORegistryEntryGetPath(service, kIOServicePlane, &path) == KERN_SUCCESS {
            entry["path"] = String(cString: path)
        }
        var props: Unmanaged<CFMutableDictionary>?
        if IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
           let dict = props?.takeRetainedValue() as? [String: Any] {
            entry["properties"] = dict
        }
        entries.append(entry)
    }
    return try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
}

/// Mirrors struct sockaddr_vm from <sys/vsock.h> (not exported to Swift).
struct SockAddrVM {
    var svm_len: UInt8 = UInt8(MemoryLayout<SockAddrVM>.size)
    var svm_family: UInt8 = UInt8(AF_VSOCK)
    var svm_reserved1: UInt16 = 0
    var svm_port: UInt32
    var svm_cid: UInt32 = UInt32.max   // VMADDR_CID_ANY
}

func listenVsock(port: UInt32) -> Int32 {
    let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
    guard fd >= 0 else {
        log("socket(AF_VSOCK) failed: \(String(cString: strerror(errno)))")
        exit(1)
    }
    var addr = SockAddrVM(svm_port: port)
    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<SockAddrVM>.size))
        }
    }
    guard bound == 0 else {
        log("bind(vsock port \(port)) failed: \(String(cString: strerror(errno)))")
        exit(1)
    }
    guard listen(fd, 16) == 0 else {
        log("listen failed: \(String(cString: strerror(errno)))")
        exit(1)
    }
    return fd
}

// MARK: - exec

func resolveUser(_ name: String) -> (uid: uid_t, home: String)? {
    guard let pw = getpwnam(name) else { return nil }
    return (pw.pointee.pw_uid, String(cString: pw.pointee.pw_dir))
}

func spawn(_ argv: [String], env: [String: String], cwd: String,
           stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32) throws -> pid_t {
    var actions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, stdinFD, 0)
    posix_spawn_file_actions_adddup2(&actions, stdoutFD, 1)
    posix_spawn_file_actions_adddup2(&actions, stderrFD, 2)
    posix_spawn_file_actions_addchdir_np(&actions, cwd)

    var attrs: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attrs)
    defer { posix_spawnattr_destroy(&attrs) }
    // New process group so a timeout can kill the whole tree.
    posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attrs, 0)

    let cArgv = argv.map { strdup($0) } + [nil]
    let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
        cArgv.forEach { free($0) }
        cEnv.forEach { free($0) }
    }
    var pid: pid_t = 0
    let rc = posix_spawnp(&pid, argv[0], &actions, &attrs, cArgv, cEnv)
    guard rc == 0 else {
        throw WireError("cannot run \(argv[0]): \(String(cString: strerror(rc)))")
    }
    return pid
}

func runExec(_ req: ExecRequest, channel: LineChannel) throws {
    guard !req.argv.isEmpty else { throw WireError("empty argv") }

    var argv = req.argv
    var env: [String: String] = ["PATH": defaultPath, "HOME": "/var/root", "LANG": "en_US.UTF-8"]
    if let user = req.user {
        guard let info = resolveUser(user) else { throw WireError("no such guest user \(user)") }
        // Run inside the user's login (GUI) session, as that user.
        argv = ["/bin/launchctl", "asuser", String(info.uid), "/usr/bin/sudo", "-H", "-u", user,
                "/usr/bin/env", "PATH=\(defaultPath)"] + argv
        env["HOME"] = info.home
    }
    for (key, value) in req.env ?? [:] { env[key] = value }

    var inPipe: [Int32] = [0, 0], outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
    guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
        throw WireError("pipe: \(String(cString: strerror(errno)))")
    }
    let pid: pid_t
    do {
        pid = try spawn(argv, env: env, cwd: req.cwd ?? "/",
                        stdinFD: inPipe[0], stdoutFD: outPipe[1], stderrFD: errPipe[1])
    } catch {
        [inPipe[0], inPipe[1], outPipe[0], outPipe[1], errPipe[0], errPipe[1]].forEach { close($0) }
        throw error
    }
    close(inPipe[0]); close(outPipe[1]); close(errPipe[1])

    // Feed stdin on its own thread so a large payload can't deadlock
    // against a command that writes before it reads.
    let stdinData = req.stdin ?? Data()
    let stdinWriter = inPipe[1]
    Thread.detachNewThread {
        stdinData.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(stdinWriter, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { if n < 0 && errno == EINTR { continue }; break }
                offset += n
            }
        }
        close(stdinWriter)
    }

    let deadline = req.timeout.map { Date().addingTimeInterval($0) }
    var fds = [pollfd(fd: outPipe[0], events: Int16(POLLIN), revents: 0),
               pollfd(fd: errPipe[0], events: Int16(POLLIN), revents: 0),
               pollfd(fd: channel.fd, events: Int16(POLLIN), revents: 0)]
    var openPipes = 2
    var killedReason: String? = nil
    var buffer = [UInt8](repeating: 0, count: 65536)

    pumping: while openPipes > 0 {
        var waitMs: Int32 = 1000
        if let deadline {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 {
                killedReason = "timed out after \(Int(req.timeout ?? 0))s"
                kill(-pid, SIGKILL)
                break
            }
            waitMs = Int32(min(1000, max(1, left * 1000)))
        }
        let rc = poll(&fds, nfds_t(fds.count), waitMs)
        if rc < 0 {
            if errno == EINTR { continue }
            break
        }
        // Host went away: kill the command rather than leave it running.
        if fds[2].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
            var probe: UInt8 = 0
            if recv(channel.fd, &probe, 1, MSG_PEEK | MSG_DONTWAIT) <= 0 {
                killedReason = "host disconnected"
                kill(-pid, SIGKILL)
                break
            }
        }
        for i in 0..<2 where fds[i].fd >= 0 && fds[i].revents != 0 {
            let n = read(fds[i].fd, &buffer, buffer.count)
            if n > 0 {
                do {
                    try channel.send(Frame(kind: i == 0 ? .stdout : .stderr, data: Data(buffer[0..<n])))
                } catch {
                    killedReason = "host disconnected"
                    kill(-pid, SIGKILL)
                    break pumping
                }
            } else if n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN) {
                close(fds[i].fd)
                fds[i].fd = -1
                openPipes -= 1
            }
        }
    }
    for i in 0..<2 where fds[i].fd >= 0 { close(fds[i].fd) }

    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    if let killedReason {
        try? channel.send(Frame(kind: .error, message: killedReason))
        return
    }
    let code: Int32
    if status & 0x7f == 0 {
        code = (status >> 8) & 0xff          // exited
    } else {
        code = 128 + (status & 0x7f)          // killed by signal
    }
    try channel.send(Frame(kind: .exit, code: code))
}

func handle(connection fd: Int32) {
    let channel = LineChannel(fd: fd)
    do {
        guard let request = try channel.receive(AgentRequest.self) else { return }
        switch request.op {
        case .ping:
            let os = ProcessInfo.processInfo.operatingSystemVersionString
            try channel.send(Frame(kind: .hello, message: "macvm-guest-agent \(agentVersion) wire \(macvmWireVersion); \(os)"))
        case .ioreg:
            let data = try registryDump(className: request.message ?? "IOService")
            try channel.send(Frame(kind: .stdout, data: data))
            try channel.send(Frame(kind: .exit, code: 0))
        case .stackshot:
            let data = try captureStackshot()
            try channel.send(Frame(kind: .stdout, data: data))
            try channel.send(Frame(kind: .exit, code: 0))
        case .exec:
            guard let exec = request.exec else { throw WireError("exec request without payload") }
            log("exec \(exec.user.map { "as \($0) " } ?? "")\(exec.argv.joined(separator: " "))")
            try runExec(exec, channel: channel)
        }
    } catch {
        log("request failed: \(error)")
        try? channel.send(Frame(kind: .error, message: "\(error)"))
    }
}

/// Test-only: listen on a Unix socket instead of vsock, so the exec path can
/// be exercised on the host (`macvm-guest-agent --listen-unix /tmp/a.sock`).
func listenUnix(path: String) -> Int32 {
    guard path.utf8.count < 104 else {
        log("socket path too long (max 103 bytes): \(path)")
        exit(1)
    }
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        path.utf8CString.withUnsafeBytes { src in
            raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: src.prefix(raw.count - 1)))
        }
    }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    } == 0 && listen(fd, 16) == 0
    guard fd >= 0, ok else {
        log("cannot listen on \(path): \(String(cString: strerror(errno)))")
        exit(1)
    }
    return fd
}

signal(SIGPIPE, SIG_IGN)
let listener: Int32
let cliArgs = CommandLine.arguments
if let i = cliArgs.firstIndex(of: "--listen-unix"), i + 1 < cliArgs.count {
    listener = listenUnix(path: cliArgs[i + 1])
    log("macvm-guest-agent \(agentVersion) TEST MODE listening on \(cliArgs[i + 1])")
} else {
    listener = listenVsock(port: listenPort)
    log("macvm-guest-agent \(agentVersion) listening on vsock port \(listenPort)")
}
while true {
    let client = accept(listener, nil, nil)
    if client < 0 {
        if errno == EINTR { continue }
        log("accept failed: \(String(cString: strerror(errno)))")
        sleep(1)
        continue
    }
    Thread.detachNewThread { handle(connection: client) }
}
