import Foundation

public enum ExecutionStreamMode: String, Codable, Sendable { case pipes, pty }

public enum ExecutionStreamChannel: UInt8, Codable, Sendable {
    case stdout = 1
    case stderr = 2
    case pty = 3
}

public enum ExecutionStreamSignal: UInt8, Codable, Sendable {
    case interrupt = 1
    case terminate = 2
    case hangup = 3
    case quit = 4
}

public enum ExecutionStreamFailure: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidExecution
    case invalidChannel
    case invalidCursor
    case subscriberLimit
    case writerUnavailable
    case writerRequired
    case stdinClosed
    case invalidInput
    case invalidResize
    case resizeRateLimited
    case operationInProgress
    case sequenceOverflow
    case terminalConflict
    case upstreamUnavailable
}

public struct ExecutionStreamLimits: Equatable, Sendable {
    public let maximumFrameBytes: Int
    public let retentionBytes: Int
    public let maximumRetainedFrames: Int
    public let maximumPullEvents: Int
    public let maximumSubscribersPerExecution: Int
    public let maximumSubscribersPerVM: Int
    public let maximumSubscribersPerUser: Int
    public let resizeRatePerSecond: Double
    public let resizeBurst: Double

    public init(
        maximumFrameBytes: Int = 64 << 10,
        retentionBytes: Int = 4 << 20,
        maximumRetainedFrames: Int = 4096,
        maximumPullEvents: Int = 256,
        maximumSubscribersPerExecution: Int = 8,
        maximumSubscribersPerVM: Int = 32,
        maximumSubscribersPerUser: Int = 64,
        resizeRatePerSecond: Double = 10,
        resizeBurst: Double = 10
    ) throws {
        guard (1...(64 << 10)).contains(maximumFrameBytes),
              retentionBytes >= maximumFrameBytes,
              maximumRetainedFrames > 0, maximumPullEvents > 0,
              maximumSubscribersPerExecution > 0,
              maximumSubscribersPerVM >= maximumSubscribersPerExecution,
              maximumSubscribersPerUser >= maximumSubscribersPerExecution,
              resizeRatePerSecond > 0, resizeBurst >= 1 else {
            throw ExecutionStreamFailure.invalidConfiguration
        }
        self.maximumFrameBytes = maximumFrameBytes
        self.retentionBytes = retentionBytes
        self.maximumRetainedFrames = maximumRetainedFrames
        self.maximumPullEvents = maximumPullEvents
        self.maximumSubscribersPerExecution = maximumSubscribersPerExecution
        self.maximumSubscribersPerVM = maximumSubscribersPerVM
        self.maximumSubscribersPerUser = maximumSubscribersPerUser
        self.resizeRatePerSecond = resizeRatePerSecond
        self.resizeBurst = resizeBurst
    }

    public static let production = try! ExecutionStreamLimits()
}

public struct ExecutionOutputFrame: Equatable, Sendable {
    public let sequence: UInt64
    public let channel: ExecutionStreamChannel
    public let bytes: Data

    public init(sequence: UInt64, channel: ExecutionStreamChannel, bytes: Data) {
        self.sequence = sequence; self.channel = channel; self.bytes = bytes
    }
}

public enum ExecutionStreamEvent: Equatable, Sendable {
    case gap(from: UInt64, through: UInt64)
    case output(ExecutionOutputFrame)
    case result(WorkerExecutionStatus)
}

public struct ExecutionStreamAttachment: Equatable, Sendable {
    public let subscriberID: String
    public let executionID: String
    public let mode: ExecutionStreamMode
    public let writer: Bool
}

public struct ExecutionStreamSnapshot: Equatable, Sendable {
    public let executionID: String
    public let mode: ExecutionStreamMode
    public let retainedBytes: Int
    public let retainedFrames: Int
    public let firstAvailableSequence: UInt64
    public let nextSequence: UInt64
    public let subscriberCount: Int
    public let writerSubscriberID: String?
    public let stdinClosed: Bool
    public let failed: Bool
}

public protocol ExecutionStreamControlling: Sendable {
    func writeInput(executionID: String, bytes: Data) async throws
    func closeStdin(executionID: String) async throws
    func resize(executionID: String, columns: UInt16, rows: UInt16) async throws
    func signal(executionID: String, signal: ExecutionStreamSignal) async throws
    func failStream(executionID: String, reason: String) async
}

public struct UnavailableExecutionStreamController: ExecutionStreamControlling {
    public init() {}
    public func writeInput(executionID: String, bytes: Data) async throws {
        throw ExecutionStreamFailure.upstreamUnavailable
    }
    public func closeStdin(executionID: String) async throws {
        throw ExecutionStreamFailure.upstreamUnavailable
    }
    public func resize(
        executionID: String, columns: UInt16, rows: UInt16
    ) async throws { throw ExecutionStreamFailure.upstreamUnavailable }
    public func signal(
        executionID: String, signal: ExecutionStreamSignal
    ) async throws { throw ExecutionStreamFailure.upstreamUnavailable }
    public func failStream(executionID: String, reason: String) async {}
}

public actor ExecutionStreamHub {
    private struct Subscriber: Sendable {
        var cursor: UInt64
        var resultDelivered: Bool
        let writer: Bool
    }

    private struct Stream: Sendable {
        let mode: ExecutionStreamMode
        var frames: [ExecutionOutputFrame]
        var retainedBytes: Int
        var nextSequence: UInt64
        var terminal: WorkerExecutionStatus?
        var subscribers: [String: Subscriber]
        var writerSubscriberID: String?
        var stdinClosed: Bool
        var controlBusy: Bool
        var resizeTokens: Double
        var resizeRefillNanoseconds: UInt64
        var failed: Bool
    }

    private let runID: String
    private let limits: ExecutionStreamLimits
    private let controller: any ExecutionStreamControlling
    private var streams: [String: Stream] = [:]
    private var subscriberOwners: [String: String] = [:]

    public init(
        runID: String, limits: ExecutionStreamLimits = .production,
        controller: any ExecutionStreamControlling = UnavailableExecutionStreamController()
    ) throws {
        guard !runID.isEmpty, runID.utf8.count <= 128 else {
            throw ExecutionStreamFailure.invalidConfiguration
        }
        self.runID = runID; self.limits = limits; self.controller = controller
    }

    public func register(
        executionID: String, mode: ExecutionStreamMode,
        nowNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) throws {
        guard Self.validExecutionID(executionID) else {
            throw ExecutionStreamFailure.invalidExecution
        }
        if let existing = streams[executionID] {
            guard existing.mode == mode else { throw ExecutionStreamFailure.invalidExecution }
            return
        }
        streams[executionID] = Stream(
            mode: mode, frames: [], retainedBytes: 0, nextSequence: 1,
            terminal: nil, subscribers: [:], writerSubscriberID: nil,
            stdinClosed: false, controlBusy: false,
            resizeTokens: limits.resizeBurst,
            resizeRefillNanoseconds: nowNanoseconds, failed: false)
    }

    @discardableResult
    public func append(
        executionID: String, channel: ExecutionStreamChannel, bytes: Data
    ) async throws -> [ExecutionOutputFrame] {
        guard var stream = streams[executionID], !stream.failed,
              Self.allows(channel: channel, mode: stream.mode) else {
            throw streams[executionID] == nil
                ? ExecutionStreamFailure.invalidExecution
                : ExecutionStreamFailure.invalidChannel
        }
        guard stream.terminal == nil else { throw ExecutionStreamFailure.terminalConflict }
        if bytes.isEmpty { return [] }
        var generated: [ExecutionOutputFrame] = []
        generated.reserveCapacity((bytes.count + limits.maximumFrameBytes - 1)
            / limits.maximumFrameBytes)
        var offset = 0
        while offset < bytes.count {
            guard stream.nextSequence < UInt64.max else {
                stream.failed = true; streams[executionID] = stream
                await controller.failStream(
                    executionID: executionID, reason: "output sequence overflow")
                throw ExecutionStreamFailure.sequenceOverflow
            }
            let end = min(bytes.count, offset + limits.maximumFrameBytes)
            let frame = ExecutionOutputFrame(
                sequence: stream.nextSequence, channel: channel,
                bytes: bytes.subdata(in: offset..<end))
            stream.nextSequence += 1
            stream.frames.append(frame)
            stream.retainedBytes += frame.bytes.count
            generated.append(frame)
            offset = end
        }
        while stream.retainedBytes > limits.retentionBytes
            || stream.frames.count > limits.maximumRetainedFrames {
            let removed = stream.frames.removeFirst()
            stream.retainedBytes -= removed.bytes.count
        }
        streams[executionID] = stream
        return generated
    }

    public func finish(executionID: String, result: WorkerExecutionStatus) throws {
        guard var stream = streams[executionID], result.executionId == executionID,
              [.completed, .failed].contains(result.state) else {
            throw ExecutionStreamFailure.invalidExecution
        }
        if let terminal = stream.terminal {
            guard terminal == result else { throw ExecutionStreamFailure.terminalConflict }
            return
        }
        stream.terminal = result; streams[executionID] = stream
    }

    public func markFailed(executionID: String) throws {
        guard var stream = streams[executionID] else {
            throw ExecutionStreamFailure.invalidExecution
        }
        stream.failed = true
        stream.writerSubscriberID = nil
        stream.controlBusy = false
        streams[executionID] = stream
    }

    public func attach(
        executionID: String, expectedRunID: String, afterSequence: UInt64?,
        wantsWrite: Bool
    ) throws -> ExecutionStreamAttachment {
        guard expectedRunID == runID, var stream = streams[executionID],
              !stream.failed else { throw ExecutionStreamFailure.invalidExecution }
        let cursor = afterSequence ?? 0
        guard cursor < stream.nextSequence else { throw ExecutionStreamFailure.invalidCursor }
        guard stream.subscribers.count < limits.maximumSubscribersPerExecution,
              subscriberOwners.count < limits.maximumSubscribersPerVM,
              subscriberOwners.count < limits.maximumSubscribersPerUser else {
            throw ExecutionStreamFailure.subscriberLimit
        }
        if wantsWrite {
            guard !stream.stdinClosed else { throw ExecutionStreamFailure.stdinClosed }
            guard stream.writerSubscriberID == nil, !stream.controlBusy else {
                throw ExecutionStreamFailure.writerUnavailable
            }
        }
        let subscriberID = UUID().uuidString.lowercased()
        stream.subscribers[subscriberID] = Subscriber(
            cursor: cursor, resultDelivered: false, writer: wantsWrite)
        if wantsWrite { stream.writerSubscriberID = subscriberID }
        streams[executionID] = stream; subscriberOwners[subscriberID] = executionID
        return ExecutionStreamAttachment(
            subscriberID: subscriberID, executionID: executionID,
            mode: stream.mode, writer: wantsWrite)
    }

    public func pull(subscriberID: String) throws -> [ExecutionStreamEvent] {
        guard let executionID = subscriberOwners[subscriberID],
              var stream = streams[executionID],
              var subscriber = stream.subscribers[subscriberID] else {
            throw ExecutionStreamFailure.invalidExecution
        }
        var events: [ExecutionStreamEvent] = []
        var payloadBytes = 0
        let first = stream.frames.first?.sequence ?? stream.nextSequence
        if subscriber.cursor + 1 < first {
            events.append(.gap(from: subscriber.cursor + 1, through: first - 1))
            subscriber.cursor = first - 1
        }
        for frame in stream.frames where frame.sequence > subscriber.cursor {
            if events.count >= limits.maximumPullEvents { break }
            if payloadBytes + frame.bytes.count > limits.retentionBytes { break }
            events.append(.output(frame)); payloadBytes += frame.bytes.count
            subscriber.cursor = frame.sequence
        }
        let lastOutput = stream.nextSequence - 1
        if events.count < limits.maximumPullEvents,
           subscriber.cursor >= lastOutput, !subscriber.resultDelivered,
           let terminal = stream.terminal {
            events.append(.result(terminal)); subscriber.resultDelivered = true
        }
        stream.subscribers[subscriberID] = subscriber; streams[executionID] = stream
        return events
    }

    @discardableResult
    public func detach(subscriberID: String) -> Bool {
        guard let executionID = subscriberOwners.removeValue(forKey: subscriberID),
              var stream = streams[executionID],
              stream.subscribers.removeValue(forKey: subscriberID) != nil else { return false }
        if stream.writerSubscriberID == subscriberID { stream.writerSubscriberID = nil }
        streams[executionID] = stream
        return true
    }

    public func writeInput(subscriberID: String, bytes: Data) async throws {
        guard !bytes.isEmpty, bytes.count <= limits.maximumFrameBytes else {
            throw ExecutionStreamFailure.invalidInput
        }
        let executionID = try beginWriterControl(subscriberID: subscriberID)
        do { try await controller.writeInput(executionID: executionID, bytes: bytes) }
        catch { endControl(executionID: executionID); throw error }
        endControl(executionID: executionID)
    }

    public func closeStdin(subscriberID: String) async throws {
        guard let executionID = subscriberOwners[subscriberID],
              let current = streams[executionID],
              current.subscribers[subscriberID]?.writer == true else {
            throw ExecutionStreamFailure.invalidExecution
        }
        if current.stdinClosed { return }
        guard current.writerSubscriberID == subscriberID else {
            throw ExecutionStreamFailure.writerRequired
        }
        _ = try beginWriterControl(subscriberID: subscriberID)
        do { try await controller.closeStdin(executionID: executionID) }
        catch { endControl(executionID: executionID); throw error }
        guard var stream = streams[executionID] else { return }
        stream.controlBusy = false; stream.stdinClosed = true
        stream.writerSubscriberID = nil; streams[executionID] = stream
    }

    public func resize(
        subscriberID: String, columns: UInt16, rows: UInt16,
        nowNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) async throws {
        guard (1...4096).contains(Int(columns)), (1...4096).contains(Int(rows)),
              let executionID = subscriberOwners[subscriberID],
              var stream = streams[executionID], stream.mode == .pty,
              stream.writerSubscriberID == subscriberID else {
            throw ExecutionStreamFailure.invalidResize
        }
        guard !stream.controlBusy else { throw ExecutionStreamFailure.operationInProgress }
        if nowNanoseconds > stream.resizeRefillNanoseconds {
            let elapsed = Double(nowNanoseconds - stream.resizeRefillNanoseconds) / 1_000_000_000
            stream.resizeTokens = min(
                limits.resizeBurst,
                stream.resizeTokens + elapsed * limits.resizeRatePerSecond)
            stream.resizeRefillNanoseconds = nowNanoseconds
        }
        guard stream.resizeTokens >= 1 else {
            streams[executionID] = stream
            throw ExecutionStreamFailure.resizeRateLimited
        }
        stream.resizeTokens -= 1; stream.controlBusy = true; streams[executionID] = stream
        do {
            try await controller.resize(
                executionID: executionID, columns: columns, rows: rows)
        } catch { endControl(executionID: executionID); throw error }
        endControl(executionID: executionID)
    }

    public func signal(
        subscriberID: String, signal: ExecutionStreamSignal
    ) async throws {
        let executionID = try beginWriterControl(subscriberID: subscriberID)
        do { try await controller.signal(executionID: executionID, signal: signal) }
        catch { endControl(executionID: executionID); throw error }
        endControl(executionID: executionID)
    }

    public func snapshot(executionID: String) throws -> ExecutionStreamSnapshot {
        guard let stream = streams[executionID] else {
            throw ExecutionStreamFailure.invalidExecution
        }
        return ExecutionStreamSnapshot(
            executionID: executionID, mode: stream.mode,
            retainedBytes: stream.retainedBytes, retainedFrames: stream.frames.count,
            firstAvailableSequence: stream.frames.first?.sequence ?? stream.nextSequence,
            nextSequence: stream.nextSequence,
            subscriberCount: stream.subscribers.count,
            writerSubscriberID: stream.writerSubscriberID,
            stdinClosed: stream.stdinClosed, failed: stream.failed)
    }

    private func beginWriterControl(subscriberID: String) throws -> String {
        guard let executionID = subscriberOwners[subscriberID],
              var stream = streams[executionID],
              stream.subscribers[subscriberID]?.writer == true else {
            throw ExecutionStreamFailure.writerRequired
        }
        guard !stream.stdinClosed else { throw ExecutionStreamFailure.stdinClosed }
        guard stream.writerSubscriberID == subscriberID else {
            throw ExecutionStreamFailure.writerRequired
        }
        guard !stream.controlBusy else { throw ExecutionStreamFailure.operationInProgress }
        stream.controlBusy = true; streams[executionID] = stream
        return executionID
    }

    private func endControl(executionID: String) {
        guard var stream = streams[executionID] else { return }
        stream.controlBusy = false; streams[executionID] = stream
    }

    private static func allows(
        channel: ExecutionStreamChannel, mode: ExecutionStreamMode
    ) -> Bool {
        switch mode {
        case .pipes: channel == .stdout || channel == .stderr
        case .pty: channel == .pty
        }
    }

    private static func validExecutionID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }
}
