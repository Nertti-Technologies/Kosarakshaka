import Foundation

/// Holds the latest value and hands it on once the changes stop for `delay`.
/// A run of stepper clicks becomes one write. `flush()` hands on a waiting
/// value at once (for example when the window closes before the delay ends).
@MainActor
final class Debouncer<Value> {
    private let delay: Duration
    private let deliver: (Value) -> Void
    private var waiting: Value?
    private var task: Task<Void, Never>?

    init(delay: Duration = .milliseconds(300), deliver: @escaping (Value) -> Void) {
        self.delay = delay
        self.deliver = deliver
    }

    /// The value waiting to be delivered, if any (what the control should show).
    var pending: Value? { waiting }

    func send(_ value: Value) {
        waiting = value
        task?.cancel()
        task = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        task?.cancel(); task = nil
        guard let v = waiting else { return }
        waiting = nil
        deliver(v)
    }
}
