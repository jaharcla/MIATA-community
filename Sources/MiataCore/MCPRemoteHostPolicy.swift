import Foundation

/// Lexical check for public MCP/OAuth hosts. This is not DNS or peer validation.
enum MCPRemoteHostPolicy {
    static func accepts(_ host: String) -> Bool {
        let name = host.lowercased()
        let labels = name.split(separator:".",omittingEmptySubsequences:false)
        let letters = "abcdefghijklmnopqrstuvwxyz"
        let digits = "0123456789"
        guard name.utf8.count <= 253, labels.count >= 2, let last = labels.last,
              last.first.map({ letters.contains($0) }) == true,
              !["local","localhost","internal"].contains(String(last)),
              !name.hasSuffix(".home.arpa") else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty, label.utf8.count <= 63, label.first != "-", label.last != "-" else { return false }
            if label.hasPrefix("0x"), label.dropFirst(2).allSatisfy({ "0123456789abcdef".contains($0) }) { return false }
            return label.allSatisfy { letters.contains($0) || digits.contains($0) || $0 == "-" }
        }
    }
}
