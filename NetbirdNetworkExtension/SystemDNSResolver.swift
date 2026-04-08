//
//  SystemDNSResolver.swift
//  NetbirdNetworkExtension
//
//  Reads the system DNS servers from resolv.conf (iOS/tvOS).
//

import Foundation
import NetBirdSDK

/// Reads system DNS resolver addresses so they can be passed to the Go SDK
/// as fallback upstream servers.
enum SystemDNSResolver {

    /// Parse /etc/resolv.conf and return the nameserver addresses.
    /// Falls back to Quad9 (9.9.9.9, 149.112.112.112) when no servers are found.
    static func getSystemDNSServers() -> NetBirdSDKDNSList {
        let list = NetBirdSDKDNSList()
        var found = false

        if let contents = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) {
            for line in contents.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("nameserver") else { continue }
                let parts = trimmed.split(separator: " ", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let server = String(parts[1]).trimmingCharacters(in: .whitespaces)
                // Skip loopback — that is typically the tunnel's own DNS.
                if server == "127.0.0.1" || server == "::1" { continue }
                do {
                    try list.add(server)
                    found = true
                } catch {
                    // skip invalid entries
                }
            }
        }

        // Fallback: if no usable system DNS was found, use Quad9 as a safe default.
        if !found {
            try? list.add("9.9.9.9")
            try? list.add("149.112.112.112")
        }

        return list
    }
}
