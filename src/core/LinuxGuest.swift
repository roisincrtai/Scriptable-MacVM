import Compression
import Foundation
import Virtualization

// Linux guests: a VM made from a cloud image (`macvm import NAME IMAGE`).
//
// The guest boots with UEFI on Virtualization.framework's generic platform.
// Its first boot is configured by cloud-init from a small read-only seed disk
// (volume label "cidata", NoCloud data source) that macvm writes into the VM
// folder: the guest account from vm.yaml with passwordless sudo, logged in on
// the console (tty1), DHCP on any
// Ethernet interface (so linked clones with new MAC addresses keep working),
// the macvm shares mounted under /mnt/macvm, and the Linux guest agent
// (src/guest-agent/linux) as a systemd service on vsock port 7219 —
// the same protocol as the macOS agent, so exec/sh/push/pull work unchanged.

extension VMSettings {
    var isLinux: Bool { os == "linux" }
    var isFreeBSD: Bool { os == "freebsd" }
    /// Linux and FreeBSD guests: generic platform, UEFI, cloud-init seed.
    var usesGenericPlatform: Bool { isLinux || isFreeBSD }
}

extension VMBundle {
    /// cloud-init NoCloud seed (ISO 9660, label "cidata").
    /// A disposable clone uses its parent's, read-only.
    var seedURL: URL {
        if isDisposableClone, let parent = (try? loadSettings())?.disposable?.parent { return sibling(parent).seedURL }
        return url.appendingPathComponent("cidata.iso")
    }

    func loadGenericMachineIdentifier(_ settings: VMSettings) throws -> VZGenericMachineIdentifier {
        guard let data = settings.machineIdentifier, let id = VZGenericMachineIdentifier(dataRepresentation: data) else {
            throw MacVMError("vm.yaml has no valid machineIdentifier")
        }
        return id
    }
}

/// virtiofs tag of the shares in a Linux guest (mounted at /mnt/macvm/<name>).
let linuxShareTag = "macvm-share"

enum LinuxGuest {
    struct Options {
        var os = "linux"                // "linux" or "freebsd"
        var cpus = 4
        var memoryGB: UInt64 = 4
        var diskGB: UInt64 = 0          // 0: the image's own size
        // Same display as a macOS guest (1920x1200, a 960x600-point window).
        var displayWidth = 1920
        var displayHeight = 1200
        var network: NetworkSettings?
    }

    /// Creates VM `bundle` from a qcow2 or raw disk image and writes its seed.
    static func importImage(_ image: URL, into bundle: VMBundle, options: Options,
                            progress: ((Double) -> Void)? = nil) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: bundle.url.path), !bundle.isDisposableClone else { throw MacVMError("\(bundle.name) already exists") }
        let source = try SourceImage(url: image)
        let size = max(source.virtualSize, options.diskGB << 30)
        try bundle.createDirectory()
        do {
            var settings = VMSettings(cpuCount: options.cpus, memoryBytes: options.memoryGB << 30, diskBytes: size,
                                      macAddress: VZMACAddress.randomLocallyAdministered().string,
                                      displayWidth: options.displayWidth, displayHeight: options.displayHeight,
                                      shares: [])
            settings.os = options.os
            settings.network = options.network
            settings.machineIdentifier = VZGenericMachineIdentifier().dataRepresentation
            settings.guestAccount = GuestAccount(fullName: "MacVM", user: "macvm", password: GuestAccount.generatePassword())
            _ = try VZEFIVariableStore(creatingVariableStoreAt: bundle.auxStorageURL, options: [.allowOverwrite])
            try QCOW2Image.create(at: bundle.diskURL(0), size: size)
            let disk = try QCOW2Image(url: bundle.diskURL(0))
            try source.copy(into: disk, progress: progress)
            try disk.flush()
            try writeSeed(bundle: bundle, settings: settings, hostname: bundle.name)
            settings.installed = true
            try bundle.save(settings)
            GuestTools.prepare(bundle)
        } catch {
            try? fm.removeItem(at: bundle.url)
            throw error
        }
    }

    // MARK: - cloud-init seed

    /// Writes <vm>/cidata.iso: meta-data, user-data and network-config.
    static func writeSeed(bundle: VMBundle, settings: VMSettings, hostname: String) throws {
        guard let account = settings.guestAccount else { throw MacVMError("\(bundle.name) has no guest account") }
        guard let agent = GuestTools.locateAgent(os: settings.os ?? "linux") else {
            throw MacVMError("the \(settings.os ?? "linux") guest agent is not in this build; build macvm with src/scripts/build.sh")
        }
        if settings.isFreeBSD {
            try writeFreeBSDSeed(bundle: bundle, account: account, agent: agent, hostname: hostname)
            return
        }
        let agentScript = try Data(contentsOf: agent.script).base64EncodedString()
        let agentUnit = try String(contentsOf: agent.unit, encoding: .utf8)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("macvm-seed-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let metaData = "instance-id: macvm-\(UUID().uuidString.lowercased())\nlocal-hostname: \(hostname)\n"
        let network = """
        version: 2
        ethernets:
          macvm-net:
            match:
              name: "en*"
            dhcp4: true
            dhcp6: false

        """
        let unitLines = agentUnit.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "      " + $0 }.joined(separator: "\n")
        let userData = """
        #cloud-config
        hostname: \(hostname)
        users:
          - name: \(account.user)
            gecos: \(account.fullName)
            groups: [sudo, adm]
            shell: /bin/bash
            sudo: "ALL=(ALL) NOPASSWD:ALL"
            lock_passwd: false
            plain_text_passwd: "\(account.password)"
        ssh_pwauth: false
        growpart:
          mode: auto
          devices: ["/"]
        write_files:
          - path: /usr/local/libexec/macvm-guest-agent
            permissions: "0755"
            encoding: b64
            content: \(agentScript)
          - path: /etc/systemd/system/getty@tty1.service.d/macvm-autologin.conf
            permissions: "0644"
            content: |
              # The console is logged in as the guest account, like a macOS clone's desktop.
              [Service]
              ExecStart=
              ExecStart=-/sbin/agetty --autologin \(account.user) --noclear %I $TERM
          - path: /etc/systemd/system/macvm-guest-agent.service
            permissions: "0644"
            content: |
        \(unitLines)
        runcmd:
          - [systemctl, daemon-reload]
          - [systemctl, enable, --now, macvm-guest-agent.service]
          - [systemctl, restart, getty@tty1.service]
          # Console font: the kernel's own built-in 16x32 font (sharp at the
          # window's Retina pixels); Ubuntu's console-setup must not load its
          # 8x16 font over it.
          - [sh, -c, "mkdir -p /etc/default/grub.d && echo 'GRUB_CMDLINE_LINUX_DEFAULT=\\\"$GRUB_CMDLINE_LINUX_DEFAULT fbcon=font:TER16x32\\\"' > /etc/default/grub.d/90-macvm-console.cfg && (update-grub || true)"]
          - [sh, -c, "test -f /etc/default/console-setup && sed -i 's/^FONTFACE=.*/FONTFACE=\\\"\\\"/; s/^FONTSIZE=.*/FONTSIZE=\\\"\\\"/' /etc/default/console-setup && setupcon --save-only && update-initramfs -u || true"]
          - [sh, -c, "mkdir -p /mnt/macvm && (grep -q '^\(linuxShareTag) ' /etc/fstab || echo '\(linuxShareTag) /mnt/macvm virtiofs defaults,nofail 0 0' >> /etc/fstab) && mount -a || true"]

        """
        try metaData.write(to: dir.appendingPathComponent("meta-data"), atomically: true, encoding: .utf8)
        try userData.write(to: dir.appendingPathComponent("user-data"), atomically: true, encoding: .utf8)
        try network.write(to: dir.appendingPathComponent("network-config"), atomically: true, encoding: .utf8)

        let out = bundle.seedURL
        try? fm.removeItem(at: out)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "cidata",
                       "-o", out.path, dir.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, fm.fileExists(atPath: out.path) else {
            throw MacVMError("could not write the cloud-init seed (hdiutil exit \(p.terminationStatus))")
        }
        chmod(out.path, 0o600)       // it holds the guest password
    }

    /// FreeBSD seed (nuageinit / cloud-init NoCloud): the account, python3 and
    /// the guest agent as an rc.d service on TCP (FreeBSD has no stock vsock).
    /// Not yet exercised on a FreeBSD guest.
    static func writeFreeBSDSeed(bundle: VMBundle, account: GuestAccount, agent: (script: URL, unit: URL),
                                 hostname: String) throws {
        let agentScript = try Data(contentsOf: agent.script).base64EncodedString()
        let rcScript = try Data(contentsOf: agent.unit).base64EncodedString()
        let userData = """
        #cloud-config
        hostname: \(hostname)
        users:
          - name: \(account.user)
            gecos: \(account.fullName)
            groups: wheel
            shell: /bin/sh
            plain_text_passwd: "\(account.password)"
        write_files:
          - path: /usr/local/libexec/macvm-guest-agent
            permissions: "0755"
            encoding: b64
            content: \(agentScript)
          - path: /usr/local/etc/rc.d/macvm_guest_agent
            permissions: "0755"
            encoding: b64
            content: \(rcScript)
        runcmd:
          - env ASSUME_ALWAYS_YES=yes pkg install -y python3 sudo
          - sh -c "echo '%wheel ALL=(ALL) NOPASSWD: ALL' > /usr/local/etc/sudoers.d/macvm"
          - sysrc macvm_guest_agent_enable=YES
          - service macvm_guest_agent start

        """
        try writeSeedImage(bundle: bundle, files: [
            "meta-data": "instance-id: macvm-\(UUID().uuidString.lowercased())\nlocal-hostname: \(hostname)\n",
            "user-data": userData,
        ])
    }

    /// Writes <vm>/cidata.iso (ISO 9660, label "cidata") holding `files`.
    static func writeSeedImage(bundle: VMBundle, files: [String: String]) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("macvm-seed-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for (name, text) in files { try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let out = bundle.seedURL
        try? fm.removeItem(at: out)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", out.path, dir.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, fm.fileExists(atPath: out.path) else {
            throw MacVMError("could not write the cloud-init seed (hdiutil exit \(p.terminationStatus))")
        }
        chmod(out.path, 0o600)       // it holds the guest password
    }

    // MARK: - virtual hardware

    /// Platform, boot loader, display and input of a Linux guest.
    static func configure(_ config: VZVirtualMachineConfiguration, bundle: VMBundle, settings: VMSettings) throws {
        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = try bundle.loadGenericMachineIdentifier(settings)
        config.platform = platform
        let boot = VZEFIBootLoader()
        if FileManager.default.fileExists(atPath: bundle.auxStorageURL.path) {
            boot.variableStore = VZEFIVariableStore(url: bundle.auxStorageURL)
        } else {
            boot.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: bundle.auxStorageURL)
        }
        config.bootLoader = boot

        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: settings.displayWidth,
                                                                  heightInPixels: settings.displayHeight)]
        config.graphicsDevices = [graphics]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
    }

    /// The seed disk, attached read-only after the VM's own disks.
    static func seedDevice(_ bundle: VMBundle) throws -> VZStorageDeviceConfiguration? {
        guard FileManager.default.fileExists(atPath: bundle.seedURL.path) else { return nil }
        let attachment = try VZDiskImageStorageDeviceAttachment(url: bundle.seedURL, readOnly: true)
        return VZVirtioBlockDeviceConfiguration(attachment: attachment)
    }

    // MARK: - guest commands

    static func hostnameScript(_ name: String, os: String? = "linux") -> String {
        if os == "freebsd" { return "sysrc hostname=\(name) && hostname \(name)" }
        return "hostnamectl set-hostname \(name) && (grep -q ' \(name)$' /etc/hosts || echo '127.0.1.1 \(name)' >> /etc/hosts)"
    }

    static func dnsScript(_ servers: [String]?, os: String? = "linux") -> String {
        if os == "freebsd" {
            let list = (servers ?? []).map { "nameserver \($0)" }.joined(separator: "\\n")
            return list.isEmpty ? "dhclient -r 2>/dev/null; true" : "printf '\(list)\\n' > /etc/resolv.conf"
        }
        let list = (servers ?? []).joined(separator: " ")
        let iface = "$(ip -o route show default | awk '{print $5; exit}')"
        return list.isEmpty ? "resolvectl revert \(iface)" : "resolvectl dns \(iface) \(list)"
    }
}

// MARK: - source images (qcow2 v2/v3 including compressed clusters, or raw)

/// A disk image to import.  qcow2 images are read with their L1/L2 tables;
/// zlib-compressed clusters (common in cloud images) are inflated.  Anything
/// without the qcow2 magic is taken as a raw image.
struct SourceImage {
    let url: URL
    let virtualSize: UInt64
    private let isQcow2: Bool
    private var clusterBits: UInt32 = 0
    private var l1: [UInt64] = []

    init(url: URL) throws {
        self.url = url
        guard let h = FileHandle(forReadingAtPath: url.path) else { throw MacVMError("cannot read \(url.path)") }
        defer { try? h.close() }
        let header = h.readData(ofLength: 112)
        func be32(_ o: Int) -> UInt32 { header[o..<o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        func be64(_ o: Int) -> UInt64 { header[o..<o + 8].reduce(0) { $0 << 8 | UInt64($1) } }
        guard header.count >= 72, be32(0) == 0x5146_49FB else {        // "QFI\xfb"
            isQcow2 = false
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            virtualSize = (attrs[.size] as? UInt64) ?? 0
            guard virtualSize > 0, virtualSize % 512 == 0 else {
                throw MacVMError("\(url.lastPathComponent) is neither qcow2 nor a raw image (size must be a multiple of 512)")
            }
            return
        }
        isQcow2 = true
        let version = be32(4)
        guard version == 2 || version == 3 else { throw MacVMError("qcow2 version \(version) is not supported") }
        guard be64(8) == 0 else { throw MacVMError("qcow2 images with a backing file are not supported; flatten it first") }
        clusterBits = be32(20)
        guard (9...21).contains(clusterBits) else { throw MacVMError("bad qcow2 cluster size") }
        virtualSize = be64(24)
        guard be32(32) == 0 else { throw MacVMError("encrypted qcow2 images are not supported") }
        let l1Size = Int(be32(36))
        let l1Offset = be64(40)
        if version == 3, header.count >= 104 {
            let incompatible = be64(72)
            if incompatible & 0b10 != 0 { throw MacVMError("the qcow2 image is marked corrupt") }
            if incompatible & 0b1_0000 != 0 { throw MacVMError("qcow2 extended L2 entries are not supported") }
            if incompatible & 0b1000 != 0, header.count >= 105, header[104] != 0 {
                throw MacVMError("qcow2 images compressed with zstd are not supported (only zlib)")
            }
        }
        try h.seek(toOffset: l1Offset)
        let table = h.readData(ofLength: l1Size * 8)
        guard table.count == l1Size * 8 else { throw MacVMError("truncated qcow2 L1 table") }
        l1 = (0..<l1Size).map { i in table[i * 8..<i * 8 + 8].reduce(0) { $0 << 8 | UInt64($1) } }
    }

    /// Copies every non-zero cluster into `disk` (which stays sparse).
    func copy(into disk: QCOW2Image, progress: ((Double) -> Void)?) throws {
        guard let h = FileHandle(forReadingAtPath: url.path) else { throw MacVMError("cannot read \(url.path)") }
        defer { try? h.close() }
        if !isQcow2 {
            let chunk = 1 << 20
            var offset: UInt64 = 0
            while offset < virtualSize {
                try h.seek(toOffset: offset)
                let data = h.readData(ofLength: chunk)
                if data.isEmpty { break }
                if data.contains(where: { $0 != 0 }) { try disk.write(data, offset: offset) }
                offset += UInt64(data.count)
                progress?(Double(offset) / Double(virtualSize))
            }
            return
        }
        let clusterSize = 1 << Int(clusterBits)
        let l2Entries = clusterSize / 8
        let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00            // bits 9…55
        let compressedFlag: UInt64 = 1 << 62
        let sectorBits = 62 - (clusterBits - 8)                     // compressed descriptor split
        for (i, entry) in l1.enumerated() {
            progress?(Double(i) / Double(max(l1.count, 1)))
            let l2Offset = entry & offsetMask
            if l2Offset == 0 { continue }
            try h.seek(toOffset: l2Offset)
            let table = h.readData(ofLength: clusterSize)
            guard table.count == clusterSize else { throw MacVMError("truncated qcow2 L2 table") }
            for j in 0..<l2Entries {
                let e = table[j * 8..<j * 8 + 8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                let guestOffset = (UInt64(i) * UInt64(l2Entries) + UInt64(j)) << UInt64(clusterBits)
                if guestOffset >= virtualSize { break }
                var cluster: Data
                if e & compressedFlag != 0 {
                    let hostOffset = e & ((UInt64(1) << UInt64(sectorBits)) - 1)
                    let sectors = ((e >> UInt64(sectorBits)) & ((UInt64(1) << UInt64(clusterBits - 8)) - 1)) + 1
                    let length = Int(sectors * 512 - (hostOffset & 511))
                    try h.seek(toOffset: hostOffset)
                    let compressed = h.readData(ofLength: length)
                    cluster = try inflate(compressed, to: clusterSize)
                } else {
                    let hostOffset = e & offsetMask
                    if hostOffset == 0 || e & 1 != 0 { continue }   // unallocated or zero cluster
                    try h.seek(toOffset: hostOffset)
                    cluster = h.readData(ofLength: clusterSize)
                    guard cluster.count == clusterSize else { throw MacVMError("truncated qcow2 data cluster") }
                }
                let length = Int(min(UInt64(clusterSize), virtualSize - guestOffset))
                if cluster.count > length { cluster = cluster.prefix(length) }
                if cluster.contains(where: { $0 != 0 }) { try disk.write(cluster, offset: guestOffset) }
            }
        }
        progress?(1)
    }

    /// Raw DEFLATE (RFC 1951) → exactly `size` bytes (zero-padded).
    private func inflate(_ input: Data, to size: Int) throws -> Data {
        var out = Data(count: size)
        let n = out.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          src.bindMemory(to: UInt8.self).baseAddress!, input.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { throw MacVMError("could not inflate a compressed qcow2 cluster") }
        return out
    }
}
