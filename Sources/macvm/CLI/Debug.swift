import Foundation

/// `macvm debug …` — developer tools for the disk engine (not in `help`).
enum DebugCommands {
    static func run(_ p: inout ArgParser) throws {
        let tool = p.next()
        if tool == "download" {
            // macvm debug download URL DEST — resumable download with progress
            guard let url = URL(string: try p.required("URL")) else { throw MacVMError("bad URL") }
            let dest = URL(fileURLWithPath: try p.required("DEST"))
            try p.finish()
            let d = Downloader(from: url, to: dest)
            d.onProgress = { w, t in FileHandle.standardError.write("\rmacvm: \(w) / \(t)\u{1B}[K".data(using: .utf8)!) }
            d.onFinish = { error in
                FileHandle.standardError.write("\n".data(using: .utf8)!)
                if let error { log("\(error)"); exit(1) }
                print("downloaded \(dest.path)")
                exit(0)
            }
            DispatchQueue.main.async { d.start() }
            dispatchMain()
        }
        if tool == "nbd" {
            // macvm debug nbd FILE SOCKET — serve FILE as export "disk0" until killed
            let file = try p.required("FILE")
            let sock = try p.required("SOCKET")
            try p.finish()
            let img = try QCOW2Image(url: URL(fileURLWithPath: file))
            let server = NBDServer(path: sock, exports: ["disk0": QCOW2Disk(image: img, head: nil)], defaultExport: "disk0")
            server.onError = { log($0) }
            try server.start()
            log("serving \(file) at \(server.url(for: "disk0").absoluteString)")
            dispatchMain()
        }
        guard tool == "qcow2" else { throw MacVMError("usage: macvm debug qcow2 <create|info|check|snapshot|compact|selftest|read|write> … | macvm debug nbd FILE SOCKET") }
        let action = try p.required("action")
        switch action {
        case "create":
            let file = try p.required("FILE")
            let mb = try p.required("SIZE_MB")
            try p.finish()
            guard let n = UInt64(mb) else { throw MacVMError("SIZE_MB must be a number") }
            try QCOW2Image.create(at: URL(fileURLWithPath: file), size: n << 20)
            print("created \(file) (\(n) MiB)")

        case "info":
            let img = try QCOW2Image(url: URL(fileURLWithPath: try p.required("FILE")), readOnly: true)
            try p.finish()
            print("version \(img.version), virtual size \(formatBytes(img.size)), cluster \(img.clusterSize) B, "
                  + "allocated \(formatBytes(try img.allocatedBytes()))")
            for s in img.snapshots {
                print("snapshot id=\(s.id) name=\(s.name) date=\(s.date) l1=\(s.l1Offset)")
            }

        case "check":
            let img = try QCOW2Image(url: URL(fileURLWithPath: try p.required("FILE")), readOnly: true)
            try p.finish()
            let r = try img.check()
            for e in r.errors.prefix(20) { print("ERROR \(e)") }
            print(r.ok ? "OK (\(r.leaked) leaked cluster(s))" : "\(r.errors.count) error(s), \(r.leaked) leaked")
            if !r.ok { exit(2) }

        case "snapshot":
            let file = try p.required("FILE")
            let op = try p.required("create|revert|delete")
            let name = try p.required("NAME")
            try p.finish()
            let img = try QCOW2Image(url: URL(fileURLWithPath: file))
            switch op {
            case "create": try img.createSnapshot(name: name)
            case "revert": try img.revert(to: name)
            case "delete": try img.deleteSnapshot(name: name)
            default: throw MacVMError("snapshot op must be create, revert or delete")
            }
            try img.flush()
            print("\(op) \(name): ok")

        case "compact":
            let img = try QCOW2Image(url: URL(fileURLWithPath: try p.required("FILE")))
            try p.finish()
            let r = try img.compact()
            print("freed \(r.zeroClustersFreed) zero cluster(s); host space \(formatBytes(r.hostBytesBefore)) -> \(formatBytes(r.hostBytesAfter))")

        case "write":
            // macvm debug qcow2 write FILE OFFSET SRC — copy SRC's bytes in at OFFSET
            let file = try p.required("FILE")
            guard let off = UInt64(try p.required("OFFSET")) else { throw MacVMError("bad OFFSET") }
            let src = try p.required("SRC")
            try p.finish()
            let img = try QCOW2Image(url: URL(fileURLWithPath: file))
            try img.write(try Data(contentsOf: URL(fileURLWithPath: src)), offset: off)
            try img.flush()

        case "read":
            // macvm debug qcow2 read FILE OUT — whole virtual disk to a raw file
            let img = try QCOW2Image(url: URL(fileURLWithPath: try p.required("FILE")), readOnly: true)
            let out = try p.required("OUT")
            try p.finish()
            FileManager.default.createFile(atPath: out, contents: nil)
            let h = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
            var off: UInt64 = 0
            while off < img.size {
                let n = Int(min(UInt64(8 << 20), img.size - off))
                try h.write(contentsOf: try img.read(offset: off, length: n))
                off += UInt64(n)
            }
            try h.close()

        case "selftest":
            let dir = try p.required("DIR")
            let rounds = try p.int("--rounds") ?? 400
            let seed = UInt64(try p.int("--seed") ?? 1)
            try p.finish()
            try selftest(dir: URL(fileURLWithPath: dir), rounds: rounds, seed: seed)

        default:
            throw MacVMError("unknown qcow2 action \(action)")
        }
    }

    /// Random writes / discards / snapshots / reverts / deletes against a
    /// shadow copy in memory, verifying contents, refcounts and COPIED flags
    /// as it goes and across re-opens.  Leaves the final image and its raw
    /// expected contents in DIR for an external cross-check.
    static func selftest(dir: URL, rounds: Int, seed: UInt64) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("selftest.qcow2")
        try? FileManager.default.removeItem(at: file)
        let size: UInt64 = 96 << 20
        try QCOW2Image.create(at: file, size: size)
        var img = try QCOW2Image(url: file)
        // Trees: "" is the active disk, others are linked-clone heads.
        var shadows: [String: Data] = ["": Data(count: Int(size))]
        var snaps: [String: Data] = [:]
        var rng = SplitMix(seed: seed)
        var ops: [String: Int] = [:]
        var headCount = 0
        func h(_ tree: String) -> String? { tree.isEmpty ? nil : tree }

        func verify(_ label: String) throws {
            for (tree, expected) in shadows.sorted(by: { $0.key < $1.key }) {
                let actual = try img.read(offset: 0, length: Int(size), head: h(tree))
                if actual != expected {
                    let first = zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1
                    throw MacVMError("selftest: content mismatch in \(tree.isEmpty ? "active disk" : tree) after \(label) at byte \(first)")
                }
            }
            let r = try img.check()
            if !r.ok { throw MacVMError("selftest: check failed after \(label): \(r.errors.prefix(3).joined(separator: "; "))") }
            if r.leaked > 0 { throw MacVMError("selftest: \(r.leaked) leaked cluster(s) after \(label)") }
        }

        for round in 1...rounds {
            let r = rng.next() % 100
            let tree = shadows.keys.sorted()[Int(rng.next() % UInt64(shadows.count))]
            switch r {
            case 0..<50:                                   // write
                let len = Int(1 + rng.next() % 300_000)
                let off = rng.next() % (size - UInt64(len))
                var bytes = Data(count: len)
                if rng.next() % 5 != 0 {                    // 1 in 5 writes zeros (work for compact)
                    bytes.withUnsafeMutableBytes { raw in
                        for i in stride(from: 0, to: len, by: 8) {
                            var v = rng.next()
                            memcpy(raw.baseAddress! + i, &v, min(8, len - i))
                        }
                    }
                }
                try img.write(bytes, offset: off, head: h(tree))
                shadows[tree]!.replaceSubrange(Int(off)..<(Int(off) + len), with: bytes)
                ops["write", default: 0] += 1
            case 50..<58:                                  // discard / write-zeroes
                let len = UInt64(1 + rng.next() % 600_000)
                let off = rng.next() % (size - len)
                let zero = rng.next() % 2 == 0
                try img.discard(offset: off, length: len, zeroPartial: zero, head: h(tree))
                // Whole clusters become zeros; partial edges only when zeroing.
                let cs = UInt64(img.clusterSize)
                var pos = off
                while pos < off + len {
                    let inC = pos % cs
                    let n = min(off + len - pos, cs - inC)
                    if (inC == 0 && n == cs) || zero {
                        shadows[tree]!.replaceSubrange(Int(pos)..<Int(pos + n), with: Data(count: Int(n)))
                    }
                    pos += n
                }
                ops[zero ? "zero" : "trim", default: 0] += 1
            case 58..<67:                                  // snapshot of any tree
                let name = "s\(round)"
                try img.createSnapshot(name: name, head: h(tree))
                snaps[name] = shadows[tree]!
                ops["snapshot", default: 0] += 1
            case 67..<74:                                  // revert any tree
                guard let name = snaps.keys.sorted().randomElement(using: &rng) else { continue }
                try img.revert(to: name, head: h(tree))
                shadows[tree] = snaps[name]!
                ops["revert", default: 0] += 1
            case 74..<80:                                  // delete a snapshot
                guard let name = snaps.keys.sorted().randomElement(using: &rng) else { continue }
                try img.deleteSnapshot(name: name)
                snaps.removeValue(forKey: name)
                ops["delete", default: 0] += 1
            case 80..<87:                                  // linked clone: new head
                guard let name = snaps.keys.sorted().randomElement(using: &rng), shadows.count < 6 else { continue }
                headCount += 1
                let head = "clone:t\(headCount)"
                try img.createHead(head, from: name)
                shadows[head] = snaps[name]!
                ops["head", default: 0] += 1
            case 87..<89:                                  // compact: contents must not change
                let before = try img.allocatedBytes()
                _ = try img.compact()
                if try img.allocatedBytes() > before { throw MacVMError("selftest: compact grew the image") }
                ops["compact", default: 0] += 1
            case 89..<91:                                  // delete a clone's head
                guard let head = shadows.keys.filter({ !$0.isEmpty }).sorted().randomElement(using: &rng) else { continue }
                try img.deleteSnapshot(name: head)
                shadows.removeValue(forKey: head)
                ops["unhead", default: 0] += 1
            default:                                       // reopen
                try img.flush()
                img = try QCOW2Image(url: file)
                ops["reopen", default: 0] += 1
            }
            if round % 25 == 0 || r >= 58 { try verify("round \(round)") }
        }
        // Every surviving snapshot must still hold exactly what it held.
        for (name, expected) in snaps.sorted(by: { $0.key < $1.key }) {
            try img.revert(to: name)
            shadows[""] = expected
            try verify("final revert to \(name)")
        }
        let shadow = shadows[""]!
        try img.flush()
        try shadow.write(to: dir.appendingPathComponent("selftest.expected.raw"))
        let summary = ops.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        print("selftest OK: \(rounds) rounds (\(summary)); \(snaps.count) snapshot(s) and \(shadows.count - 1) clone head(s) remain; "
              + "allocated \(formatBytes(try img.allocatedBytes()))")
        print("image: \(file.path)")
    }
}

/// Small deterministic PRNG for repeatable tests.
struct SplitMix: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
