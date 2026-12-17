import Foundation

/// Bounds active inference work before reading request bodies, with a reduced cap when hot.
/// Existing work is allowed to finish; no automatic provider retry or cancellation.
actor InferenceAdmission {
    enum Pressure: Sendable { case nominal, fair, serious, critical }
    private var active = Set<UUID>()
    private let pressure: @Sendable () -> Pressure

    init(pressure: @escaping @Sendable () -> Pressure = { InferenceAdmission.systemPressure() }) {
        self.pressure = pressure
    }

    static func systemPressure() -> Pressure {
        #if os(iOS) || os(macOS)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .serious
        }
        #else
        return .nominal
        #endif
    }

    static func limit(_ pressure:Pressure) -> Int {
        switch pressure {
        case .nominal: return 8
        case .fair: return 4
        case .serious: return 2
        case .critical: return 1
        }
    }

    final class Lease: @unchecked Sendable {
        private let gate: InferenceAdmission
        private let id: UUID
        fileprivate init(gate:InferenceAdmission,id:UUID) { self.gate = gate; self.id = id }
        func release() async { await gate.release(id) }
        deinit {
            let gate = self.gate
            let id = self.id
            Task { await gate.release(id) }
        }
    }

    func acquire() -> Lease? {
        guard active.count < Self.limit(pressure()) else { return nil }
        let id = UUID()
        active.insert(id)
        return Lease(gate:self,id:id)
    }

    private func release(_ id:UUID) { active.remove(id) }

    func status() -> (active:Int,limit:Int) { (active.count,Self.limit(pressure())) }
}
