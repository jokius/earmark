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
        var activeTap: MicDiagnosticAttempt?
        var taps: [MicDiagnosticAttempt] = []
    }

    private struct StopCheckpoint {
        let attempt: MicDiagnosticAttempt
        let cutoff: UInt64
        let initial: MicDiagnosticAttempt.Counters
        let settled: Bool
        var last: MicDiagnosticAttempt.Counters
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
        let attempt = state.withLock { state -> MicDiagnosticAttempt? in
            guard state.open else { return nil }
            state.number += 1
            let next = MicDiagnosticAttempt(session: id, number: state.number, operation: operation)
            state.current = next
            return next
        }
        guard let attempt else { return nil }
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(2_500)) { [weak self, weak attempt] in
            guard let self, let attempt, state.withLock({ $0.current === attempt }) else { return }
            let setup = attempt.setupSnapshot()
            guard setup.stage.isPending else { return }
            emit(attempt.header(phase: "setup_pending", setup: setup))
        }
        return attempt
    }

    func activateTap(_ attempt: MicDiagnosticAttempt?) {
        guard let attempt else { return }
        let previous = state.withLock { state -> MicDiagnosticAttempt? in
            guard state.open else { return nil }
            let previous = state.activeTap
            state.activeTap = attempt
            state.taps.append(attempt)
            return previous
        }
        if let previous {
            Self.queue.async { [self] in emit(previous.line(phase: "replaced")) }
        }
    }

    func reportResult(_ attempt: MicDiagnosticAttempt?) {
        guard let attempt else { return }
        let setup = attempt.setupSnapshot()
        attempt.setupFinished()
        Self.queue.async { [self] in emit(attempt.header(phase: "result", setup: setup)) }
        guard setup.stage == .started else { return }
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(2_500)) { [weak self, weak attempt] in
            guard let self, let attempt, state.withLock({ $0.activeTap === attempt }) else { return }
            emit(attempt.line(phase: "after_2.5s"))
        }
    }

    /// Retain every installed generation and the last setup operation for the recorder's write barrier.
    func end() -> [MicDiagnosticAttempt] {
        state.withLock { state in
            state.open = false
            var attempts = state.taps
            if let current = state.current, current !== state.activeTap { attempts.append(current) }
            state.taps = []
            state.current = nil
            state.activeTap = nil
            return attempts
        }
    }

    /// Called inside the existing write barrier, after accepting is closed. Only scalar copies are taken here.
    func reportStop(_ attempts: [MicDiagnosticAttempt], controlCompleted: Bool) {
        guard !attempts.isEmpty else { return }
        let cutoff = AudioGetCurrentHostTime()
        let checkpoints = attempts.map { attempt in
            let settled = attempt.isSettled
            let counters = attempt.counters()
            return StopCheckpoint(
                attempt: attempt, cutoff: cutoff, initial: counters, settled: settled, last: counters)
        }
        Self.queue.async { [self] in
            let status = controlCompleted ? "returned" : "timeout"
            for checkpoint in checkpoints {
                let attempt = checkpoint.attempt
                let line = attempt.line(phase: "stop", counters: checkpoint.initial)
                emit(
                    "\(line) cutoff_ms=\(attempt.stamp.ms(cutoff)) settled=\(checkpoint.settled) stop_control=\(status)"
                )
            }
            reportLate(checkpoints.filter { !$0.settled })
        }
    }

    /// A context survives as long as a callback or its queued write can still update it. A timeout can leave
    /// the engine with a live tap, so check only outstanding contexts and publish changes off both audio queues.
    private func reportLate(_ checkpoints: [StopCheckpoint]) {
        let pending = checkpoints.compactMap { checkpoint -> StopCheckpoint? in
            var checkpoint = checkpoint
            let attempt = checkpoint.attempt
            let settled = attempt.isSettled
            let counters = attempt.counters()
            if counters != checkpoint.last || settled {
                let late = counters.delta(from: checkpoint.initial)
                let header = attempt.header(phase: "late", setup: attempt.setupSnapshot())
                emit("\(header) cutoff_ms=\(attempt.stamp.ms(checkpoint.cutoff)) settled=\(settled) \(late)")
                checkpoint.last = counters
            }
            return settled ? nil : checkpoint
        }
        guard !pending.isEmpty else { return }
        Self.queue.asyncAfter(deadline: .now() + .seconds(1)) { [self] in reportLate(pending) }
    }
}

final class MicDiagnosticAttempt: Sendable {
    enum Operation: String, Sendable {
        case attach, fallback, check, restart, move, rebuild, retry, stop
    }

    enum Stage: String, Sendable {
        case queued, drainingWrites, checkingEngine, selectingRoute, opening, openingInput, checkingDevice
        case binding, readingFormat, installingTap, preparing, starting, describingDevice, listening
        case unwatching, stoppingEngine, removingTap
        case started, checked, unchanged, stopped, skipped, noInput, bindingFailed, tapFailed, startFailed

        var isPending: Bool {
            switch self {
            case .started, .checked, .unchanged, .stopped, .skipped, .noInput, .bindingFailed, .tapFailed,
                .startFailed:
                false
            default:
                true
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

    struct Counters: Equatable, Sendable {
        let input: MicDiagnosticSignal.Snapshot
        let output: MicDiagnosticSignal.Snapshot
        let droppedBuffers: Int
        let droppedFrames: Int
        let convertedBuffers: Int
        let convertedFrames: Int
        let rejectedFrames: Int
        let writeAttempts: Int
        let writtenFrames: Int
        let writeFailures: Int
        let paddingFrames: Int64
        let paddingFailures: Int
        let firstWrite: UInt64
        let lastWrite: UInt64

        func delta(from initial: Self) -> String {
            """
            late_in_buf=\(input.buffers - initial.input.buffers) late_in_frames=\(input.frames - initial.input.frames) \
            late_convert_buf=\(convertedBuffers - initial.convertedBuffers) \
            late_convert_frames=\(convertedFrames - initial.convertedFrames) \
            late_drop_buf=\(droppedBuffers - initial.droppedBuffers) late_drop_frames=\(droppedFrames - initial.droppedFrames) \
            late_out_frames=\(output.frames - initial.output.frames) late_reject_frames=\(rejectedFrames - initial.rejectedFrames) \
            late_write_calls=\(writeAttempts - initial.writeAttempts) late_write_fail=\(writeFailures - initial.writeFailures) \
            late_written=\(writtenFrames - initial.writtenFrames) late_pad=\(paddingFrames - initial.paddingFrames) \
            late_pad_fail=\(paddingFailures - initial.paddingFailures)
            """
        }
    }

    private let session: Int
    private let number: Int
    private let operation: Operation
    private let origin = AudioGetCurrentHostTime()
    private let setup = Mutex(Setup())
    private let setupDone = Atomic<Bool>(false)
    private let liveTap = Atomic<Bool>(false)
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
    private let paddingFailures = Atomic<Int>(0)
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

    func setupFinished() { setupDone.store(true, ordering: .releasing) }
    func tapOpened() { liveTap.store(true, ordering: .releasing) }
    func tapClosed() { liveTap.store(false, ordering: .releasing) }

    var isSettled: Bool { setupDone.load(ordering: .acquiring) && !liveTap.load(ordering: .acquiring) }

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

    /// Reuse the check the ordinary restart path already made, before stopping or starting the engine.
    func reuseProbe(_ probe: MicDiagnosticAttempt?) {
        guard let observed = probe?.setupSnapshot() else { return }
        setup.withLock {
            $0.route = observed.route
            $0.hardware = observed.hardware
        }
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
    func failedPadding() { paddingFailures.wrappingAdd(1, ordering: .relaxed) }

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

    var stamp: MicDiagnosticClock { MicDiagnosticClock(origin: origin) }

    func counters() -> Counters {
        Counters(
            input: input.snapshot(), output: output.snapshot(),
            droppedBuffers: droppedBuffers.load(ordering: .relaxed),
            droppedFrames: droppedFrames.load(ordering: .relaxed),
            convertedBuffers: convertedBuffers.load(ordering: .relaxed),
            convertedFrames: convertedFrames.load(ordering: .relaxed),
            rejectedFrames: rejectedFrames.load(ordering: .relaxed),
            writeAttempts: writeAttempts.load(ordering: .relaxed),
            writtenFrames: writtenFrames.load(ordering: .relaxed),
            writeFailures: writeFailures.load(ordering: .relaxed),
            paddingFrames: paddingFrames.load(ordering: .relaxed),
            paddingFailures: paddingFailures.load(ordering: .relaxed),
            firstWrite: firstWrite.load(ordering: .relaxed), lastWrite: lastWrite.load(ordering: .relaxed))
    }

    func line(phase: String, counters captured: Counters? = nil) -> String {
        let captured = captured ?? counters()
        return """
            \(header(phase: phase, setup: setupSnapshot())) \
            \(captured.input.summary(prefix: "in", stamp: stamp)) \(captured.output.summary(prefix: "out", stamp: stamp)) \
            drop_buf=\(captured.droppedBuffers) drop_frames=\(captured.droppedFrames) \
            convert_buf=\(captured.convertedBuffers) convert_frames=\(captured.convertedFrames) \
            reject_frames=\(captured.rejectedFrames) write_calls=\(captured.writeAttempts) \
            write_fail=\(captured.writeFailures) written=\(captured.writtenFrames) \
            pad=\(captured.paddingFrames) pad_fail=\(captured.paddingFailures) \
            write_first_ms=\(stamp.ms(captured.firstWrite)) write_last_ms=\(stamp.ms(captured.lastWrite))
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
    struct Snapshot: Equatable, Sendable {
        let buffers: Int
        let frames: Int
        let first: UInt64
        let last: UInt64
        let sampleCount: Int
        let words: UInt64

        func summary(prefix: String, stamp: MicDiagnosticClock) -> String {
            let mean = Double(Float(bitPattern: UInt32(truncatingIfNeeded: words)))
            let square = Double(Float(bitPattern: UInt32(words >> 32)))
            let dc = sampleCount == 0 ? "-" : String(format: "%.8g", mean)
            let rms = sampleCount == 0 ? "-" : String(format: "%.8g", sqrt(max(0, square - mean * mean)))
            return """
                \(prefix)_buf=\(buffers) \(prefix)_frames=\(frames) \
                \(prefix)_first_ms=\(stamp.ms(first)) \(prefix)_last_ms=\(stamp.ms(last)) \
                \(prefix)_dc=\(dc) \(prefix)_ac=\(rms)
                """
        }
    }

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

    func snapshot() -> Snapshot {
        Snapshot(
            buffers: buffers.load(ordering: .relaxed), frames: frames.load(ordering: .relaxed),
            first: first.load(ordering: .relaxed), last: last.load(ordering: .relaxed),
            sampleCount: sampled.load(ordering: .acquiring), words: moments.load(ordering: .relaxed))
    }
}
