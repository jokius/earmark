@preconcurrency import AVFoundation
import CoreAudio
import EarmarkCore
import Foundation
import Synchronization
import os

/// One diagnostic run per recorder start. Publishing never needs the CoreAudio control queue.
final class MicDiagnosticSession: Sendable {
    private static let queue = DispatchQueue(label: "com.konayre.earmark.mic.diagnostics", qos: .utility)
    private static let log = Logger(subsystem: EarmarkPaths.bundleID, category: "mic-diagnostics")

    private struct State {
        var number = 0
        var open = true
        var current: MicDiagnosticAttempt?
    }

    private let state = Mutex(State())
    private let id: Int
    private let emit: @Sendable (String) -> Void

    init(id: Int, emit: (@Sendable (String) -> Void)? = nil) {
        self.id = id
        self.emit = emit ?? Self.persist
    }

    private static func persist(_ line: String) {
        log.notice("\(line, privacy: .public)")
    }

    func begin(_ operation: MicDiagnosticAttempt.Operation) -> MicDiagnosticAttempt? {
        let transition = state.withLock { state -> (MicDiagnosticAttempt?, MicDiagnosticAttempt)? in
            guard state.open else { return nil }
            state.number += 1
            let previous = state.current
            let next = MicDiagnosticAttempt(session: id, number: state.number, operation: operation)
            state.current = next
            return (previous, next)
        }
        guard let (previous, next) = transition else { return nil }
        if let previous {
            Self.queue.async { [self] in reportProgress(previous, phase: "replaced") }
        }
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(2_500)) { [weak self, weak next] in
            guard let self, let next, state.withLock({ $0.current === next }) else { return }
            let setup = next.setupSnapshot()
            guard setup.stage.isPending else { return }
            emit(next.header(phase: "setup_pending", setup: setup))
        }
        return next
    }

    func reportResult(_ attempt: MicDiagnosticAttempt?) {
        guard let attempt else { return }
        let setup = attempt.setupSnapshot()
        Self.queue.async { [self] in emit(attempt.header(phase: "result", setup: setup)) }
        guard setup.stage == .started else { return }
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(2_500)) { [weak self, weak attempt] in
            guard let self, let attempt, state.withLock({ $0.current === attempt }) else { return }
            reportProgress(attempt, phase: "after_2.5s")
        }
    }

    /// Invalidate delayed reports before stopping CoreAudio. The caller publishes the final counters after draining writes.
    func end() -> MicDiagnosticAttempt? {
        state.withLock { state in
            state.open = false
            let current = state.current
            state.current = nil
            return current
        }
    }

    func reportStop(_ attempt: MicDiagnosticAttempt?, controlCompleted: Bool) {
        guard let attempt else { return }
        Self.queue.async { [self] in
            let status = controlCompleted ? "returned" : "timeout"
            emit("\(attempt.line(phase: "stop")) stop_control=\(status)")
        }
    }

    private func reportProgress(_ attempt: MicDiagnosticAttempt, phase: String) {
        guard !attempt.progressReported.exchange(true, ordering: .relaxed) else { return }
        emit(attempt.line(phase: phase))
    }
}

final class MicDiagnosticAttempt: Sendable {
    enum Operation: String, Sendable {
        case attach, fallback, restart, move, rebuild, retry
    }

    enum Stage: String, Sendable {
        case queued, opening, binding, readingFormat, installingTap, starting, started
        case skipped, noInput, bindingFailed, tapFailed, startFailed

        var isPending: Bool {
            switch self {
            case .queued, .opening, .binding, .readingFormat, .installingTap, .starting: true
            case .started, .skipped, .noInput, .bindingFailed, .tapFailed, .startFailed: false
            }
        }
    }

    struct Setup: Sendable {
        var stage = Stage.queued
        var generation: Int?
        var route = "unknown"
        var bind = "not_attempted"
        var hardware = "unknown"
        var tap = "unknown"
        var writer = "unknown"
        var conversion = "unknown"
        var errorCode: Int?
    }

    private let session: Int
    private let number: Int
    private let operation: Operation
    private let origin = AudioGetCurrentHostTime()
    private let setup = Mutex(Setup())
    let progressReported = Atomic<Bool>(false)
    let input = MicDiagnosticSignal()
    let output = MicDiagnosticSignal()
    private let droppedBuffers = Atomic<Int>(0)
    private let droppedFrames = Atomic<Int>(0)
    private let convertedBuffers = Atomic<Int>(0)
    private let convertedFrames = Atomic<Int>(0)
    private let rejectedFrames = Atomic<Int>(0)
    private let writeAttempts = Atomic<Int>(0)
    private let writtenFrames = Atomic<Int>(0)
    private let writeFailures = Atomic<Int>(0)
    private let paddingFrames = Atomic<Int64>(0)
    private let firstWrite = Atomic<UInt64>(0)
    private let lastWrite = Atomic<UInt64>(0)

    init(session: Int, number: Int, operation: Operation) {
        self.session = session
        self.number = number
        self.operation = operation
    }

    func stage(_ stage: Stage, errorCode: Int? = nil) {
        setup.withLock {
            $0.stage = stage; $0.errorCode = errorCode
        }
    }

    func bindingSucceeded(_ succeeded: Bool) {
        setup.withLock { $0.bind = succeeded ? "ok" : "failed" }
    }

    func route(expected: AudioObjectID?, actual: AudioObjectID?) {
        guard let expected, let actual, actual != kAudioObjectUnknown else { return }
        setup.withLock { $0.route = expected == actual ? "match" : "mismatch" }
    }

    func inputFormat(_ format: AVAudioFormat) {
        setup.withLock { $0.hardware = Self.format(format) }
    }

    func tapInstalled(generation: Int, format: AVAudioFormat, writer: AVAudioFormat, converts: Bool) {
        setup.withLock {
            $0.generation = generation
            $0.tap = Self.format(format)
            $0.writer = Self.format(writer)
            $0.conversion = converts ? "resample" : "copy"
        }
    }

    private static func format(_ format: AVAudioFormat) -> String {
        "\(format.sampleRate)x\(format.channelCount)"
    }

    // Callback. These counters are independent of writeQueue and of the engine's control calls.
    func dropped(_ frames: AVAudioFrameCount) {
        droppedFrames.wrappingAdd(Int(frames), ordering: .relaxed)
        droppedBuffers.wrappingAdd(1, ordering: .relaxed)
    }

    func converted(_ frames: AVAudioFrameCount) {
        convertedFrames.wrappingAdd(Int(frames), ordering: .relaxed)
        convertedBuffers.wrappingAdd(1, ordering: .relaxed)
    }

    // writeQueue. Count real writer calls and their outcomes, and keep zero padding separate.
    func rejected(_ frames: AVAudioFrameCount) { rejectedFrames.wrappingAdd(Int(frames), ordering: .relaxed) }
    func willWrite() { writeAttempts.wrappingAdd(1, ordering: .relaxed) }
    func failedWrite() { writeFailures.wrappingAdd(1, ordering: .relaxed) }
    func padded(_ count: Int64) { paddingFrames.wrappingAdd(count, ordering: .relaxed) }

    func didWrite(_ frames: AVAudioFrameCount, hostTime: UInt64) {
        guard frames > 0 else { return }
        if firstWrite.load(ordering: .relaxed) == 0 { firstWrite.store(hostTime, ordering: .relaxed) }
        lastWrite.store(hostTime, ordering: .relaxed)
        writtenFrames.wrappingAdd(Int(frames), ordering: .relaxed)
    }

    func setupSnapshot() -> Setup { setup.withLock { $0 } }

    func header(phase: String, setup: Setup) -> String {
        let generation = setup.generation.map(String.init) ?? "-"
        let code = setup.errorCode.map(String.init) ?? "-"
        return """
            micdiag session=\(session) attempt=\(number) gen=\(generation) phase=\(phase) \
            op=\(operation.rawValue) stage=\(setup.stage.rawValue) code=\(code) route=\(setup.route) \
            bind=\(setup.bind) hw=\(setup.hardware) tap=\(setup.tap) writer=\(setup.writer) convert=\(setup.conversion)
            """
    }

    func line(phase: String) -> String {
        let stamp = MicDiagnosticClock(origin: origin)
        return """
            \(header(phase: phase, setup: setupSnapshot())) \
            \(input.summary(prefix: "in", stamp: stamp)) \(output.summary(prefix: "out", stamp: stamp)) \
            drop_buf=\(droppedBuffers.load(ordering: .relaxed)) drop_frames=\(droppedFrames.load(ordering: .relaxed)) \
            convert_buf=\(convertedBuffers.load(ordering: .relaxed)) convert_frames=\(convertedFrames.load(ordering: .relaxed)) \
            reject_frames=\(rejectedFrames.load(ordering: .relaxed)) write_calls=\(writeAttempts.load(ordering: .relaxed)) \
            write_fail=\(writeFailures.load(ordering: .relaxed)) written=\(writtenFrames.load(ordering: .relaxed)) \
            pad=\(paddingFrames.load(ordering: .relaxed)) \
            write_first_ms=\(stamp.ms(firstWrite.load(ordering: .relaxed))) \
            write_last_ms=\(stamp.ms(lastWrite.load(ordering: .relaxed)))
            """
    }
}

struct MicDiagnosticClock {
    private static let frequency = AudioGetHostClockFrequency()
    let origin: UInt64

    func ms(_ host: UInt64) -> String {
        guard host != 0 else { return "-" }
        return String(Int(((Double(host) - Double(origin)) / Self.frequency * 1_000).rounded()))
    }
}

/// Single producer per signal (tap or writeQueue) and asynchronous readers. The two moments publish as one word.
final class MicDiagnosticSignal: Sendable {
    private let buffers = Atomic<Int>(0)
    private let frames = Atomic<Int>(0)
    private let first = Atomic<UInt64>(0)
    private let last = Atomic<UInt64>(0)
    private let sampled = Atomic<Int>(0)
    private let moments = Atomic<UInt64>(0)

    // At most 64 samples of channel 0 per buffer. No allocation, locks, logging, or copies of the signal.
    func observe(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        let length = Int(buffer.frameLength)
        if first.load(ordering: .relaxed) == 0 { first.store(hostTime, ordering: .relaxed) }
        last.store(hostTime, ordering: .relaxed)
        frames.wrappingAdd(length, ordering: .relaxed)
        buffers.wrappingAdd(1, ordering: .relaxed)
        guard length > 0, let samples = buffer.floatChannelData?[0] else { return }
        let count = min(length, 64)
        let step = length / count
        var sum = 0.0
        var squareSum = 0.0
        var offset = 0
        var advance = 0
        for index in 0..<count {
            // Vary the position within each stride to reduce bias from periodic signals.
            let sample = Double(samples[index * step + offset])
            sum += sample
            squareSum += sample * sample
            advance += 1
            if advance == step { advance = 0 }
            offset += advance
            if offset >= step { offset -= step }
        }
        let words = moments.load(ordering: .relaxed)
        let oldMean = Double(Float(bitPattern: UInt32(truncatingIfNeeded: words)))
        let oldSquare = Double(Float(bitPattern: UInt32(words >> 32)))
        let total = sampled.load(ordering: .relaxed) + count
        let mean = Float(oldMean + (sum - oldMean * Double(count)) / Double(total))
        let square = Float(oldSquare + (squareSum - oldSquare * Double(count)) / Double(total))
        moments.store(UInt64(square.bitPattern) << 32 | UInt64(mean.bitPattern), ordering: .relaxed)
        sampled.store(total, ordering: .releasing)
    }

    func summary(prefix: String, stamp: MicDiagnosticClock) -> String {
        let count = sampled.load(ordering: .acquiring)
        let words = moments.load(ordering: .relaxed)
        let mean = Double(Float(bitPattern: UInt32(truncatingIfNeeded: words)))
        let square = Double(Float(bitPattern: UInt32(words >> 32)))
        let dc = count == 0 ? "-" : String(format: "%.8g", mean)
        let rms = count == 0 ? "-" : String(format: "%.8g", sqrt(max(0, square - mean * mean)))
        return """
            \(prefix)_buf=\(buffers.load(ordering: .relaxed)) \(prefix)_frames=\(frames.load(ordering: .relaxed)) \
            \(prefix)_first_ms=\(stamp.ms(first.load(ordering: .relaxed))) \
            \(prefix)_last_ms=\(stamp.ms(last.load(ordering: .relaxed))) \(prefix)_dc=\(dc) \(prefix)_ac=\(rms)
            """
    }
}
