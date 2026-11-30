import Foundation

/// The guest's IPv4 address on the NAT network, from the host's DHCP leases
/// (Virtualization's NAT uses the system bootpd, which writes
/// /var/db/dhcpd_leases).  Lease entries look like:
///
///   {
///       name=guest
///       ip_address=192.168.64.5
///       hw_address=1,2:a:3b:4:5:6
///       ...
///   }
///
/// hw_address omits leading zeros per octet, so both sides are normalised.
enum GuestIP {
    static func lookup(macAddress: String) -> String? {
        if let ip = PrivateNetwork.shared.address(for: macAddress) { return ip }
        guard let text = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8) else {
            return nil
        }
        let wanted = normalize(macAddress)
        var ip: String?
        var hw: String?
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "{" {
                ip = nil
                hw = nil
            } else if line.hasPrefix("ip_address=") {
                ip = String(line.dropFirst("ip_address=".count))
            } else if line.hasPrefix("hw_address=") {
                var value = Substring(line.dropFirst("hw_address=".count))
                if let comma = value.firstIndex(of: ",") { value = value[value.index(after: comma)...] }
                hw = normalize(String(value))
            } else if line == "}" {
                // Newest leases come first in the file.
                if let ip, hw == wanted { return ip }
            }
        }
        return nil
    }

    struct Lease: Identifiable {
        var id: String { mac + ip }
        let name: String
        let ip: String
        let mac: String
    }

    /// Every lease the host's DHCP server (the NAT network) handed out,
    /// newest first.
    static func allLeases() -> [Lease] {
        guard let text = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8) else { return [] }
        var leases: [Lease] = []
        var name = "", ip = "", hw = ""
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "{" { name = ""; ip = ""; hw = "" }
            else if line.hasPrefix("name=") { name = String(line.dropFirst(5)) }
            else if line.hasPrefix("ip_address=") { ip = String(line.dropFirst("ip_address=".count)) }
            else if line.hasPrefix("hw_address=") {
                var value = Substring(line.dropFirst("hw_address=".count))
                if let comma = value.firstIndex(of: ",") { value = value[value.index(after: comma)...] }
                hw = normalize(String(value))
            } else if line == "}" && !ip.isEmpty {
                leases.append(Lease(name: name, ip: ip, mac: hw))
            }
        }
        return leases
    }

    static func normalizeMAC(_ mac: String) -> String { normalize(mac) }

    private static func normalize(_ mac: String) -> String {
        mac.lowercased().split(separator: ":").map { octet in
            String(Int(octet, radix: 16) ?? 0, radix: 16)
        }.joined(separator: ":")
    }
}
