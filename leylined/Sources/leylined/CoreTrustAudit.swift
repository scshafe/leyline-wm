import Foundation

/// The existing permission cadence also checks for cleared operator faults.
/// Neither audit reads window geometry or polls a settled layout.
final class CoreTrustAudit: @unchecked Sendable {
    private let queue = DispatchQueue(label: "leylined.trust.audit")
    private let read: @Sendable () -> Bool
    private let audit: @Sendable () -> Void
    private let changed: @Sendable (Bool) -> Void
    private var last: Bool
    private var timer: DispatchSourceTimer?

    init(read: @escaping @Sendable () -> Bool, audit: @escaping @Sendable () -> Void = {}, changed: @escaping @Sendable (Bool) -> Void) {
        self.read = read; self.audit = audit; self.changed = changed; last = read()
    }
    func start() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            audit()
            let current = read()
            guard current != last else { return }
            last = current
            changed(current)
        }
        timer = source; source.resume()
    }
    func stop() { timer?.cancel(); timer = nil }
}
