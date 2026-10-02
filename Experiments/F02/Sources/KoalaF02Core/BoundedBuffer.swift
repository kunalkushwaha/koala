import Containerization
import Foundation
import Synchronization

public final class F02BoundedBuffer: @unchecked Sendable, Writer {
  private struct State {
    var data = Data()
    var discardedBytes = 0
  }

  private let limit: Int
  private let state = Mutex(State())

  public init(limit: Int) {
    precondition(limit >= 0)
    self.limit = limit
  }

  public func append(_ newData: Data) {
    state.withLock { state in
      guard limit > 0 else {
        state.discardedBytes += newData.count
        return
      }
      state.data.append(newData)
      if state.data.count > limit {
        let excess = state.data.count - limit
        state.data.removeFirst(excess)
        state.discardedBytes += excess
      }
    }
  }

  public func write(_ data: Data) throws {
    append(data)
  }

  public func close() throws {}

  public var snapshot: Data {
    state.withLock { $0.data }
  }

  public var discardedBytes: Int {
    state.withLock { $0.discardedBytes }
  }
}
