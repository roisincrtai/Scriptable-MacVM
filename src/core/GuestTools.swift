import Foundation

/// Files placed in <bundle>/guest-tools/, shared read-only into the guest at
/// "/Volumes/My Shared Files/macvm-tools/".  Rewritten on every boot so the
/// guest always sees the agent that matches this host build.
enum GuestTools {
    static let agentBinaryName = "macvm-guest-agent"
    static let agentLabel = "com.cetuslab.macvm.guest-agent"
    /// Labels older MacVM builds installed the agent under.
    static let formerAgentLabels = ["io.github.roisincrtai.macvm.guest-agent", "com.swiftiscsi.macvm.guest-agent"]

    /// Writes the scripts and copies the agent binary.  Never throws: a
    /// missing agent binary only means `install-agent.sh` will complain.
    static func prepare(_ bundle: VMBundle) {
        let dir = bundle.guestToolsURL
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try write(installAgentScript, to: dir.appendingPathComponent("install-agent.sh"), executable: true)
            try write(enableDriverDevScript, to: dir.appendingPathComponent("enable-driver-dev.sh"), executable: true)
            try write(ioTraceScript, to: dir.appendingPathComponent("io-trace.d"), executable: false)
            try write(readme, to: dir.appendingPathComponent("README.txt"), executable: false)

            let agentDest = dir.appendingPathComponent(agentBinaryName)
            if let agent = locateAgentBinary() {
                try copyFileData(agent, to: agentDest)
                chmod(agentDest.path, 0o755)
            } else {
                log("warning: \(agentBinaryName) not found next to macvm; build with src/scripts/build.sh")
            }
        } catch {
            log("warning: could not prepare guest tools: \(error)")
        }
    }

    /// The agent ships in MacVM.app/Contents/Resources; during `swift run`
    /// it sits next to the macvm executable.
    static func locateAgentBinary() -> URL? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent(agentBinaryName))
        }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        candidates.append(exe.deletingLastPathComponent().appendingPathComponent(agentBinaryName))
        if let exeURL = Bundle.main.executableURL {
            candidates.append(exeURL.deletingLastPathComponent().appendingPathComponent(agentBinaryName))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// The Linux guest agent and its systemd unit: in
    /// MacVM.app/Contents/Resources/linux-guest-agent, or in the source tree
    /// (src/guest-agent/linux) during development.
    static func locateLinuxAgent() -> (script: URL, unit: URL)? { locateAgent(os: "linux") }

    /// The agent script and its service file for a Linux (systemd unit) or
    /// FreeBSD (rc.d script) guest.
    static func locateAgent(os: String) -> (script: URL, unit: URL)? {
        let folder = os == "freebsd" ? "freebsd-guest-agent" : "linux-guest-agent"
        let unitName = os == "freebsd" ? "macvm_guest_agent" : "\(agentBinaryName).service"
        var dirs: [URL] = []
        if let res = Bundle.main.resourceURL { dirs.append(res.appendingPathComponent(folder)) }
        // Run through the bin/macvm symlink, Bundle.main is not the app: go from
        // the real executable (MacVM.app/Contents/MacOS/MacVM) to Resources.
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        dirs.append(exe.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/\(folder)"))
        if let env = ProcessInfo.processInfo.environment["MACVM_LINUX_AGENT_DIR"] { dirs.append(URL(fileURLWithPath: env)) }
        for dir in dirs {
            let script = dir.appendingPathComponent(agentBinaryName)
            let unit = dir.appendingPathComponent(unitName)
            if FileManager.default.fileExists(atPath: script.path), FileManager.default.fileExists(atPath: unit.path) {
                return (script, unit)
            }
        }
        return nil
    }

    private static func write(_ text: String, to url: URL, executable: Bool) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644],
                                              ofItemAtPath: url.path)
    }

    static let installAgentScript = """
    #!/bin/bash
    # Installs the macvm guest agent as a root LaunchDaemon (run once, in the guest):
    #   sudo "/Volumes/My Shared Files/macvm-tools/install-agent.sh"
    # Re-run after updating MacVM to pick up a new agent build.
    set -euo pipefail
    if [[ $EUID -ne 0 ]]; then echo "run with sudo" >&2; exit 1; fi
    SRC="$(cd "$(dirname "$0")" && pwd)/\(agentBinaryName)"
    DST=/usr/local/libexec/\(agentBinaryName)
    PLIST=/Library/LaunchDaemons/\(agentLabel).plist
    [[ -x "$SRC" ]] || { echo "missing $SRC — rebuild MacVM with src/scripts/build.sh" >&2; exit 1; }

    mkdir -p /usr/local/libexec
    cp -f "$SRC" "$DST"
    chown root:wheel "$DST"
    chmod 755 "$DST"
    xattr -c "$DST" 2>/dev/null || true

    cat > "$PLIST" <<PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>Label</key><string>\(agentLabel)</string>
        <key>ProgramArguments</key><array><string>$DST</string></array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><true/>
        <key>StandardErrorPath</key><string>/var/log/\(agentBinaryName).log</string>
        <key>StandardOutPath</key><string>/var/log/\(agentBinaryName).log</string>
    </dict>
    </plist>
    PLIST
    chown root:wheel "$PLIST"
    chmod 644 "$PLIST"

    # An agent installed by an older MacVM under a former label would
    # compete for the same port: remove it.
    for OLD in \(formerAgentLabels.joined(separator: " ")); do
        launchctl bootout system/$OLD 2>/dev/null || true
        rm -f /Library/LaunchDaemons/$OLD.plist
    done
    launchctl bootout system/\(agentLabel) 2>/dev/null || true
    launchctl bootstrap system "$PLIST"
    launchctl enable system/\(agentLabel)
    sleep 1
    launchctl print system/\(agentLabel) | grep -E "state|pid" || true
    echo "guest agent installed; from the host try: macvm exec -- sw_vers"
    """

    static let enableDriverDevScript = """
    #!/bin/bash
    # Lets this TEST guest load an ad-hoc-signed DriverKit extension without a
    # provisioning profile — no device registration in the developer account.
    #
    # Prerequisite (once): boot to Recovery (`macvm run --recovery`, or Start
    # in Recovery in the app), open Utilities > Terminal, run
    #   csrutil disable
    # and restart.  Then, in the guest:
    #   sudo "/Volumes/My Shared Files/macvm-tools/enable-driver-dev.sh"
    #
    # Never do this on a real Mac: it turns off SIP and AMFI's entitlement
    # checks for the whole system.
    set -euo pipefail
    if [[ $EUID -ne 0 ]]; then echo "run with sudo" >&2; exit 1; fi

    if ! csrutil status | grep -qi "disabled"; then
        echo "SIP is still enabled: boot to Recovery and run 'csrutil disable' first." >&2
        csrutil status >&2
        exit 1
    fi

    # Accept restricted entitlements (DriverKit, userclient-access) without a
    # matching provisioning profile.
    CURRENT="$(nvram boot-args 2>/dev/null | cut -f2- || true)"
    if [[ "$CURRENT" != *amfi_get_out_of_my_way=* ]]; then
        nvram boot-args="${CURRENT:+$CURRENT }amfi_get_out_of_my_way=1"
    fi
    nvram boot-args

    # Load system extensions from outside /Applications, without notarization.
    systemextensionsctl developer on || true

    echo
    echo "Done.  Reboot the guest for the boot-arg to take effect:  sudo shutdown -r now"
    echo "Sign the driver and app ad-hoc with their entitlements (no profile), e.g."
    echo "  codesign -f -s - --entitlements <driver>.entitlements <dext>"
    echo "  codesign -f -s - --entitlements <app>.entitlements <app>"
    echo "The first activation still asks for approval in System Settings > General >"
    echo "Login Items & Extensions; approve it once in the guest window."
    """

    /// DTrace script: one line per block I/O request, for watching what the
    /// kernel sends to a disk while a storage driver is being tested.
    static let ioTraceScript = #"""
    /*
     * io-trace.d: every block I/O request the kernel issues, and how it ends.
     *
     *   S <usec> <process>/<thread> dev=<major>,<minor> bytes=<n> block=<n> flags=<hex>
     *   D <usec> dev=<major>,<minor> bytes=<n> block=<n> err=<errno>
     *   T <usec> started=<n> done=<n> failed=<n> zero-length=<n>     (once a second)
     *
     * Lines that deserve a look are marked "!!": a zero-length request, or one
     * that failed.  Needs System Integrity Protection disabled in the guest.
     * Stream it to the host; do not write the output to a guest disk under test:
     *
     *   macvm exec NAME -- dtrace -s "/Volumes/My Shared Files/macvm-tools/io-trace.d"
     *
     * `ls -l /dev/diskN` shows a disk's major and minor numbers.
     */
    #pragma D option quiet
    #pragma D option switchrate=50hz
    #pragma D option bufsize=16m

    int started, finished, failed, zero;

    io:::start
    {
        started++;
        zero += args[0]->b_bcount == 0 ? 1 : 0;
        printf("S %d %s/%d dev=%d,%d bytes=%d block=%d flags=%x%s\n", (timestamp / 1000) % 100000000,
            execname, tid, args[1]->dev_major, args[1]->dev_minor, args[0]->b_bcount, args[0]->b_blkno,
            args[0]->b_flags, args[0]->b_bcount == 0 ? " !!" : "");
    }

    io:::done
    {
        finished++;
        failed += args[0]->b_error != 0 ? 1 : 0;
        printf("D %d dev=%d,%d bytes=%d block=%d err=%d%s\n", (timestamp / 1000) % 100000000,
            args[1]->dev_major, args[1]->dev_minor, args[0]->b_bcount, args[0]->b_blkno,
            args[0]->b_error, args[0]->b_error != 0 ? " !!" : "");
    }

    tick-1s
    {
        printf("T %d started=%d done=%d failed=%d zero-length=%d\n", (timestamp / 1000) % 100000000,
            started, finished, failed, zero);
    }
    """#

    static let readme = """
    macvm guest tools (read-only share, rewritten by the host on every boot)

      install-agent.sh       sudo, once: installs the root LaunchDaemon that lets
                             the host run commands here (`macvm exec -- …`).
      enable-driver-dev.sh   sudo, once, after `csrutil disable` in Recovery:
                             lets this test guest load ad-hoc-signed dexts.
      io-trace.d             DTrace script: every block I/O request and its result.
      \(agentBinaryName)      the agent binary install-agent.sh copies.
    """
}
