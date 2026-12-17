import Foundation

/// Local BM25 search over caller-supplied approved tool descriptors. No network or model calls.
enum MCPToolSearch {
    private static func tokens(_ value:String) -> [String] {
        String(value.prefix(10000)).lowercased().split(whereSeparator:{ !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    static func rank(query:String,tools:[[String:Any]],limit:Int = 8) -> [[String:Any]] {
        let terms = Set(tokens(query).prefix(32))
        guard !terms.isEmpty else { return [] }
        let docs = tools.prefix(5000).compactMap { tool -> (name:String,fields:[String],tool:[String:Any])? in
            guard let name = tool["name"] as? String else { return nil }
            let fields = tokens(name) + tokens(tool["description"] as? String ?? "")
            return (name,fields,tool)
        }
        guard !docs.isEmpty else { return [] }
        let avg = max(1,Double(docs.reduce(0){$0+$1.fields.count})/Double(docs.count))
        var df = [String:Int]()
        for doc in docs {
            for term in Set(doc.fields).intersection(terms) { df[term,default:0] += 1 }
        }
        let scored = docs.compactMap { doc -> (Double,String,[String:Any])? in
            let counts = Dictionary(doc.fields.map{($0,1)},uniquingKeysWith:+)
            var score = 0.0
            for term in terms.sorted() {
                guard let count = counts[term], let frequency = df[term] else { continue }
                let idf = log(1+(Double(docs.count-frequency)+0.5)/(Double(frequency)+0.5))
                let tf = Double(count)
                score += idf * (tf*2.2)/(tf+1.2*(0.25+0.75*Double(doc.fields.count)/avg))
            }
            guard score > 0 else { return nil }
            return (score,doc.name,doc.tool)
        }.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }
        return scored.prefix(min(20,max(1,limit))).map{$0.2}
    }
}
