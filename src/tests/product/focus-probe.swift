// focus-probe — what focus-tests.sh needs to know about the screen, without
// any permission: the frontmost app, and whether any window of a given
// process lies above the frontmost app's windows.
//
//   focus-probe front              bundle id and pid of the frontmost app
//   focus-probe above PID          "above N" if N on-screen windows of PID are
//                                  above the frontmost app's topmost window,
//                                  else "ok"; also "windows M" (PID's on-screen windows)
//
// Built by focus-tests.sh into the build folder (swiftc), never into src/.
import AppKit
import CoreGraphics

let args = CommandLine.arguments.dropFirst()
guard let cmd = args.first else {
    FileHandle.standardError.write("usage: focus-probe front | above PID\n".data(using: .utf8)!)
    exit(2)
}

let front = NSWorkspace.shared.frontmostApplication
switch cmd {
case "front":
    print("\(front?.bundleIdentifier ?? "-") \(front?.processIdentifier ?? 0)")
case "above":
    guard let s = args.dropFirst().first, let pid = Int32(s) else { exit(2) }
    let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    // Front to back; normal windows only (layer 0).
    let normal = list.filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
    let owner = { (w: [String: Any]) -> Int32 in (w[kCGWindowOwnerPID as String] as? Int32) ?? Int32((w[kCGWindowOwnerPID as String] as? Int) ?? 0) }
    let mine = normal.filter { owner($0) == pid }
    guard let fpid = front?.processIdentifier, fpid != pid,
          let top = normal.firstIndex(where: { owner($0) == fpid }) else {
        print("ok (no other frontmost app with windows)")
        print("windows \(mine.count)")
        exit(0)
    }
    let above = normal[..<top].filter { owner($0) == pid }.count
    print(above == 0 ? "ok" : "above \(above)")
    print("windows \(mine.count)")
default:
    exit(2)
}
