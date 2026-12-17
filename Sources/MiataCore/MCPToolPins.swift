import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Pins the complete validated descriptor for each explicitly allowlisted tool.
enum MCPToolPins {
    struct Review {
        var pins: [String:String]
        var approved: [[String:Any]]
        var pending: [[String:Any]]
    }

    static func digest(_ data:Data) -> String {
        SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
    }

    static func identity(_ server:GatewayServer) -> String {
        digest(Data([server.name,server.endpoint,server.authentication,server.transport ?? "streamable-http"].joined(separator:"\0").utf8))
    }

    static func fingerprint(_ tool:[String:Any]) -> String? {
        guard let name = tool["name"] as? String, !name.isEmpty, name.utf8.count <= 256,
              tool["inputSchema"] is [String:Any],
              let data = try? JSONSerialization.data(withJSONObject:tool,options:[.sortedKeys]),
              data.count <= 65536,
              (tool["description"] as? String ?? "").utf8.count <= 10000,
              !name.unicodeScalars.contains(where:{ CharacterSet.controlCharacters.contains($0) }),
              !(tool["description"] as? String ?? "").unicodeScalars.contains(where:{
                  CharacterSet.controlCharacters.contains($0) && $0.value != 10 && $0.value != 13 && $0.value != 9
              }) else { return nil }
        return digest(data)
    }

    // New tools are candidates only, never an implicit allowlist.
    static func uniqueDescriptors(_ tools:[[String:Any]]) -> [[String:Any]] {
        let groups = Dictionary(grouping:tools.compactMap { tool -> (String,[String:Any])? in
            guard let name = tool["name"] as? String else { return nil }
            return (name,tool)
        },by:{$0.0})
        return groups.keys.sorted().compactMap { name in
            guard let rows=groups[name],rows.count==1,let tool=rows.first?.1,
                  fingerprint(tool) != nil else { return nil }
            return tool
        }
    }

    static func effectiveNames(tools:[[String:Any]],explicit:[String],allowAll:Bool) -> [String] {
        allowAll ? uniqueDescriptors(tools).compactMap{$0["name"] as? String} : explicit
    }

    static func initialApproval(name:String,expected:String,tools:[[String:Any]]) -> Bool {
        uniqueDescriptors(tools).contains {
            $0["name"] as? String == name && fingerprint($0) == expected
        }
    }

    static func review(tools:[[String:Any]],allowed:[String],pins:[String:String]) -> Review {
        var result = Review(pins:pins,approved:[],pending:[])
        let allowedSet = Set(allowed)
        let grouped = Dictionary(grouping:tools.compactMap { tool -> (String,[String:Any])? in
            guard let name = tool["name"] as? String, allowedSet.contains(name) else { return nil }
            return (name,tool)
        },by:{$0.0})
        for name in grouped.keys.sorted() {
            guard let rows = grouped[name], rows.count == 1,
                  let tool = rows.first?.1, let hash = fingerprint(tool) else { continue }
            if let previous = result.pins[name], previous != hash {
                result.pending.append(["name":name,"previous":previous,"fingerprint":hash,"descriptor":tool])
            } else {
                // Existing explicit name approval establishes the initial baseline.
                result.pins[name] = hash
                result.approved.append(tool)
            }
        }
        return result
    }

    static func approve(name:String,expected:String,tools:[[String:Any]],allowed:[String],pins:[String:String]) -> [String:String]? {
        let reviewed = review(tools:tools,allowed:allowed,pins:pins)
        guard reviewed.pending.contains(where:{$0["name"] as? String == name && $0["fingerprint"] as? String == expected}) else { return nil }
        var updated = pins
        updated[name] = expected
        return updated
    }
}
