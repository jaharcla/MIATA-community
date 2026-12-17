import Foundation
import MiataProvider

struct ProviderObservation: Codable {
    var model: String
    var status: String
    var timestamp: Date
    var elapsedMs: Int
    var inputTokens: Int?
    var outputTokens: Int?
}

actor ProviderUsageLedger {
    private let database: UsageSQLiteStore?
    private var entries: [ProviderObservation]
    private var pending: [ProviderObservation] = []
    private var persistenceHealthy: Bool

    init(file: URL? = nil) {
        let legacy = file ?? FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("provider-usage.json")
        let databaseURL = file.map { $0.appendingPathExtension("sqlite3") } ??
            FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MIATA",isDirectory:true).appendingPathComponent("usage.sqlite3")
        do {
            let db = try UsageSQLiteStore(url:databaseURL,legacy:legacy)
            self.entries = try db.load()
            self.database = db
            self.persistenceHealthy = true
        } catch {
            // Never destroy or overwrite a legacy file or damaged database.
            self.entries = Array(((try? JSONDecoder().decode([ProviderObservation].self,from:Data(contentsOf:legacy))) ?? []).suffix(300))
            self.database = nil
            self.persistenceHealthy = false
        }
    }

    func storageStatus() -> String {
        database == nil ? "memory_only" : (persistenceHealthy ? "sqlite_wal" : "sqlite_write_pending")
    }

    static func model(_ body: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with:body) as? [String:Any],
              let model = obj["model"] as? String, model.utf8.count <= 160,
              model.range(of:"^[A-Za-z0-9_./:~+-]+$",options:.regularExpression) != nil else { return "unknown" }
        return model
    }

    static func category(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if error is ProviderCoolingDown { return "rate_limited" }
        if error is URLError { return "network_error" }
        if let error = error as? ProviderError {
            switch error {
            case .upstream(let status, _):
                if status == 429 { return "rate_limited" }
                if status == 401 || status == 403 { return "authentication_error" }
                return "upstream_error"
            case .invalidConfiguration: return "invalid_request"
            case .invalidResponse: return "invalid_response"
            }
        }
        return "failed"
    }

    static func usage(_ object: [String:Any]) -> (Int?,Int?) {
        let response = object["response"] as? [String:Any] ?? object["message"] as? [String:Any] ?? object
        let usage = response["usage"] as? [String:Any] ?? [:]
        func count(_ keys: [String]) -> Int? {
            for key in keys {
                if let n = usage[key] as? Int, n >= 0 { return n }
            }
            return nil
        }
        return (count(["input_tokens","prompt_tokens"]),count(["output_tokens","completion_tokens"]))
    }

    func record(model: String, status: String, start: Date, data: Data? = nil, tokens: (Int?,Int?)? = nil) {
        let object = data.flatMap { try? JSONSerialization.jsonObject(with:$0) as? [String:Any] }
        let counts = tokens ?? object.map(Self.usage) ?? (nil,nil)
        let observation = ProviderObservation(model:model,status:status,timestamp:Date(),
            elapsedMs:max(0,Int(Date().timeIntervalSince(start)*1000)),inputTokens:counts.0,outputTokens:counts.1)
        entries.append(observation)
        entries = Array(entries.suffix(300))
        if let database {
            pending.append(observation)
            pending = Array(pending.suffix(300))
            do {
                try database.append(pending)
                pending.removeAll()
                persistenceHealthy = true
            } catch { persistenceHealthy = false }
        }
    }

    func recent() -> [ProviderObservation] { entries }
    func latest() -> [String:ProviderObservation] {
        var result: [String:ProviderObservation] = [:]
        for entry in entries { result[entry.model] = entry }
        return result
    }

    func health() -> [String:String] {
        var result: [String:String] = [:]
        for entry in entries { result[entry.model] = entry.status }
        return result
    }

    nonisolated func observe(_ source: AsyncThrowingStream<Data,Error>, model: String, start: Date, lease:InferenceAdmission.Lease? = nil) -> AsyncThrowingStream<Data,Error> {
        AsyncThrowingStream(bufferingPolicy:.bufferingOldest(BoundedProviderStream.capacity)) { continuation in
            let task = Task {
                var pending = Data()
                var counts: (Int?,Int?) = (nil,nil)
                var status = "succeeded"
                do {
                    for try await chunk in source {
                        try Task.checkCancellation()
                        pending.append(chunk)
                        while let newline = pending.firstIndex(of:10) {
                            let line = Data(pending[..<newline])
                            pending.removeSubrange(...newline)
                            if line.starts(with:Data("data:".utf8)),
                               let obj = try? JSONSerialization.jsonObject(with:Data(line.dropFirst(5))) as? [String:Any] {
                                let usage = Self.usage(obj)
                                if usage.0 != nil { counts.0 = usage.0 }
                                if usage.1 != nil { counts.1 = usage.1 }
                                if ["response.failed","response.incomplete","error"].contains(obj["type"] as? String ?? "") {
                                    status = "upstream_error"
                                }
                            }
                        }
                        if pending.count > 1_048_576 { pending.removeAll() }
                        try BoundedProviderStream.yield(chunk,to:continuation)
                    }
                    if Task.isCancelled { status = "cancelled" }
                    await record(model:model,status:status,start:start,tokens:counts)
                    continuation.finish()
                } catch {
                    await record(model:model,status:Self.category(error),start:start,tokens:counts)
                    continuation.finish(throwing:error)
                }
                await lease?.release()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
