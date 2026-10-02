import Dispatch
import Foundation

public final class DarwinMemoryPressureMonitor: @unchecked Sendable {
    private let source: DispatchSourceMemoryPressure

    public init(
        queue: DispatchQueue = DispatchQueue(label: "dev.koala.memory-pressure"),
        handler: @escaping @Sendable (MemoryPressureSignal) -> Void
    ) {
        let created = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: queue)
        self.source = created
        created.setEventHandler { [weak self] in
            guard let event = self?.source.data else { return }
            if event.contains(.critical) { handler(.critical) }
            else if event.contains(.warning) { handler(.warning) }
            else { handler(.normal) }
        }
        created.activate()
    }

    deinit { source.cancel() }
}
