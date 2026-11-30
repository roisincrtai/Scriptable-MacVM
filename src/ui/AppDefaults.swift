import Foundation

/// App-wide settings (the sidebar's Hardware and Network pages): defaults
/// for new virtual machines.  Stored in the app's user defaults.
enum AppDefaults {
    private static let d = UserDefaults.standard

    static var cpus: Int {
        get { d.object(forKey: "newVM.cpus") as? Int ?? 4 }
        set { d.set(newValue, forKey: "newVM.cpus") }
    }
    static var memoryGB: Int {
        get { d.object(forKey: "newVM.memoryGB") as? Int ?? 8 }
        set { d.set(newValue, forKey: "newVM.memoryGB") }
    }
    static var diskGB: Int {
        get { d.object(forKey: "newVM.diskGB") as? Int ?? 80 }
        set { d.set(newValue, forKey: "newVM.diskGB") }
    }
    static var display: String {
        get { d.string(forKey: "newVM.display") ?? "1920x1200" }
        set { d.set(newValue, forKey: "newVM.display") }
    }
    /// DNS servers for new VMs; empty means what DHCP provides.
    static var dns: [String] {
        get { d.stringArray(forKey: "newVM.dns") ?? [] }
        set { d.set(newValue, forKey: "newVM.dns") }
    }

    static func displaySize(_ text: String) -> (Int, Int)? {
        let p = text.lowercased().split(separator: "x").compactMap { Int($0) }
        return p.count == 2 ? (p[0], p[1]) : nil
    }

    /// Common guest display sizes (pixels).
    static let displayPresets = ["1280x800", "1440x900", "1680x1050", "1920x1080",
                                 "1920x1200", "2560x1440", "2560x1600", "3024x1964", "3456x2234"]
}
