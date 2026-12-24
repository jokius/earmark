@preconcurrency import AVFoundation
import CoreAudio
import EarmarkAudio
import Foundation
import Synchronization
import Testing

@testable import EarmarkCapture

struct MicDiagnosticsTests {
    enum Input: CaseIterable {
        case zero, dc, tone

        func sample(_ index: Int) -> Float {
            switch self {
            case .zero: 0
            case .dc: -21 / 32_768
            case .tone: 0.2 * sin(Float(index) * (.pi / 32))
            }
        }
    }

    @Test(arguments: Input.allCases)
    func measuresOnlyTheSignalCharacteristics(input: Input) throws {
        let format = try format(rate: 48_000)
        let buffer = try buffer(format: format, input: input)
        let attempt = MicDiagnosticAttempt(session: 1, number: 1, operation: .attach)
        let stamp = AudioGetCurrentHostTime()
        attempt.input.observe(buffer, hostTime: stamp)
        attempt.output.observe(buffer, hostTime: stamp)
        let fields = fields(attempt.line(phase: "sample"))
        for stage in ["in", "out"] {
            let dc = try #require(fields["\(stage)_dc"].flatMap(Double.init))
            let ac = try #require(fields["\(stage)_ac"].flatMap(Double.init))
            switch input {
            case .zero:
                #expect(dc == 0)
                #expect(ac == 0)
            case .dc:
                #expect(abs(dc + 21.0 / 32_768) < 1e-8)
                #expect(ac < 1e-6)
            case .tone:
                #expect(abs(dc) < 0.01)
                #expect(ac > 0.13 && ac < 0.15)
            }
        }
    }

    @Test func missingInputAndWriterFailureHaveDifferentCounters() throws {
        let format = try format(rate: 48_000)
        let url = temporaryCAF()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try CAFWriter(url: url, format: format)
        let attempt = MicDiagnosticAttempt(session: 1, number: 1, operation: .attach)
        let tap = TapContext(
            generation: 1, writer: writer, converter: nil, target: format, diagnostic: attempt)
        let noInput = fields(attempt.line(phase: "sample"))
        #expect(noInput["in_buf"] == "0")
        #expect(noInput["in_first_ms"] == "-")
        #expect(noInput["in_ac"] == "-")

        let stamp = AudioGetCurrentHostTime()
        let input = try buffer(format: format, input: .tone)
        let owned = try #require(tap.own(input, hostTime: stamp))
        attempt.output.observe(owned, hostTime: stamp)
        try writer.close()
        #expect(throws: EarmarkAudioError.writerClosed) { try tap.write(owned, hostTime: stamp) }
        let failed = fields(attempt.line(phase: "stop"))
        #expect(failed["in_buf"] == "1")
        #expect(failed["convert_frames"] == "4096")
        #expect(failed["write_calls"] == "1")
        #expect(failed["write_fail"] == "1")
        #expect(failed["written"] == "0")
        #expect(failed["write_first_ms"] == "-")
    }

    @Test func successiveTapGenerationsKeepTheWriterFormat() throws {
        let target = try format(rate: 48_000)
        let url = temporaryCAF()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try CAFWriter(url: url, format: target)
        var framesWritten: Int64 = 0
        for (index, rate) in [48_000.0, 16_000.0, 48_000.0].enumerated() {
            let generation = index + 1
            let source = try format(rate: rate)
            let converter: AVAudioConverter?
            if source == target {
                converter = nil
            } else {
                guard let resampler = AVAudioConverter(from: source, to: target) else {
                    Issue.record("Cannot create the synthetic 16 kHz to 48 kHz converter")
                    return
                }
                converter = resampler
            }
            let attempt = MicDiagnosticAttempt(session: 1, number: generation, operation: .move)
            attempt.tapInstalled(
                generation: generation, format: source, writer: target, converts: converter != nil)
            let tap = TapContext(
                generation: generation, writer: writer, converter: converter, target: target,
                diagnostic: attempt)
            let stamp = AudioGetCurrentHostTime()
            let input = try buffer(format: source, input: .tone)
            let owned = try #require(tap.own(input, hostTime: stamp))
            #expect(owned.format == target)
            #expect(owned.frameLength > 0)
            attempt.output.observe(owned, hostTime: stamp)
            try tap.write(owned, hostTime: stamp)
            let result = fields(attempt.line(phase: "sample"))
            #expect(result["gen"] == String(generation))
            #expect(result["in_buf"] == "1")
            #expect(result["written"] == String(owned.frameLength))
            #expect(result["write_fail"] == "0")
            framesWritten += Int64(owned.frameLength)
        }
        try writer.close()
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 48_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.length == framesWritten)
    }

    @Test func timedReportUsesOnlyTheCurrentAttempt() throws {
        let events = Mutex<[String]>([])
        let timed = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let run = MicDiagnosticSession(id: 11) { line in
            events.withLock { $0.append(line) }
            if line.contains("phase=after_2.5s") { timed.signal() }
            if line.contains("phase=stop") { stopped.signal() }
        }
        let first = try #require(run.begin(.attach))
        run.activateTap(first)
        first.stage(.startFailed, errorCode: -1)
        run.reportResult(first)
        let second = try #require(run.begin(.move))
        run.activateTap(second)
        second.stage(.started)
        run.reportResult(second)
        let probe = try #require(run.begin(.check))
        probe.stage(.unchanged)
        run.reportResult(probe)
        #expect(timed.wait(timeout: .now() + 6) == .success)
        let attempts = run.end()
        #expect(attempts.count == 3)
        #expect(attempts.last === probe)
        #expect(run.begin(.retry) == nil)
        run.reportStop(attempts, controlCompleted: false)
        #expect(stopped.wait(timeout: .now() + 3) == .success)
        let log = events.withLock { $0.map(fields) }
        #expect(log.filter { $0["phase"] == "after_2.5s" }.map { $0["attempt"] } == ["2"])
        #expect(log.contains { $0["phase"] == "replaced" && $0["attempt"] == "1" })
        #expect(
            log.contains { $0["phase"] == "result" && $0["stage"] == "startFailed" && $0["code"] == "-1" })
        #expect(log.last?["stop_control"] == "timeout")
    }

    @Test func pendingSetupIsVisibleWhileControlWaits() throws {
        let events = Mutex<[String]>([])
        let pending = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let control = DispatchQueue(label: "stuck")
        let run = MicDiagnosticSession(id: 12) { line in
            events.withLock { $0.append(line) }
            if line.contains("phase=setup_pending") { pending.signal() }
        }
        let attempt = try #require(run.begin(.attach))
        control.async {
            attempt.stage(.opening)
            release.wait()
        }
        defer { release.signal() }
        #expect(pending.wait(timeout: .now() + 6) == .success)
        let log = events.withLock { $0.map(fields) }
        #expect(log.contains { $0["session"] == "12" && $0["stage"] == "opening" && $0["gen"] == "-" })
        #expect(run.end().first === attempt)
    }

    @Test func stopIncludesOlderTapsAndLateChangesStaySeparate() throws {
        let events = Mutex<[String]>([])
        let sampled = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let late = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        let run = MicDiagnosticSession(id: 13) { line in
            events.withLock { $0.append(line) }
            if line.contains("gen=1 phase=after_2.5s") { sampled.signal() }
            if line.contains("gen=3 phase=stop") { stopped.signal() }
            if line.contains("gen=3 phase=late"), line.contains("late_reject_frames=4096"),
                line.contains("late_drop_frames=64")
            {
                late.signal()
                if line.contains("settled=true") { drained.signal() }
            }
        }
        let format = try format(rate: 48_000)
        let url = temporaryCAF()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try CAFWriter(url: url, format: format)
        let recorder = MicRecorder()
        let input = try buffer(format: format, input: .tone)
        recorder.startAcceptingBuffers()
        let host = AudioGetCurrentHostTime()
        let first = try makeTap(in: run, generation: 1, writer: writer)
        try push(input, at: 0, from: host, tap: first, to: recorder)
        #expect(sampled.wait(timeout: .now() + 6) == .success)
        let second = try makeTap(in: run, generation: 2, writer: writer)
        try push(input, at: 12_000, from: host, tap: second, to: recorder)
        try push(input, at: 4_096, from: host, tap: first, to: recorder)
        var third: TapContext? = try makeTap(in: run, generation: 3, writer: writer)
        try push(input, at: 20_000, from: host, tap: #require(third), to: recorder)
        try push(input, at: 16_096, from: host, tap: second, to: recorder)
        recorder.stop()
        let attempts = run.end()
        recorder.writeQueue.sync { run.reportStop(attempts, controlCompleted: true) }
        #expect(stopped.wait(timeout: .now() + 4) == .success)
        try push(input, at: 24_096, from: host, tap: #require(third), to: recorder)
        third?.diagnostic?.dropped(64)
        #expect(late.wait(timeout: .now() + 4) == .success)
        third = nil
        #expect(drained.wait(timeout: .now() + 4) == .success)
        try writer.close()

        let log = events.withLock { $0.map(fields) }
        let cutoff = log.filter { $0["phase"] == "stop" }
        #expect(cutoff.map { $0["gen"] } == ["1", "2", "3"])
        #expect(cutoff.map { $0["written"] } == ["8192", "8192", "4096"])
        #expect(cutoff.map { $0["pad"] } == ["0", "7904", "0"])
        #expect(cutoff.last?["reject_frames"] == "0")
        #expect(writer.framesWritten == 28_384)
        #expect(log.contains { $0["phase"] == "late" && $0["gen"] == "3" && $0["late_written"] == "0" })
    }

    @Test func closedWriterFailsOnPaddingBeforeAnyPCMWrite() throws {
        let format = try format(rate: 48_000)
        let url = temporaryCAF()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try CAFWriter(url: url, format: format)
        let run = MicDiagnosticSession(id: 14) { _ in /* No logging in the padding test. */ }
        let recorder = MicRecorder()
        recorder.startAcceptingBuffers()
        let input = try buffer(format: format, input: .tone)
        let host = AudioGetCurrentHostTime()
        let first = try makeTap(in: run, generation: 1, writer: writer)
        try push(input, at: 0, from: host, tap: first, to: recorder)
        try writer.close()
        let second = try makeTap(in: run, generation: 2, writer: writer)
        try push(input, at: 48_000, from: host, tap: second, to: recorder)
        recorder.stop()
        let probe = try #require(second.diagnostic)
        let failed = probe.counters()
        #expect(failed.output.frames == 4096)
        #expect(failed.paddingFailures == 1)
        #expect(failed.paddingFrames == 0)
        #expect(failed.writeAttempts == 0)
        #expect(failed.writeFailures == 0)
    }

    private func makeTap(in run: MicDiagnosticSession, generation: Int, writer: CAFWriter) throws
        -> TapContext
    {
        let attempt = try #require(run.begin(generation == 1 ? .attach : .move))
        let format = writer.clientFormat
        attempt.tapInstalled(generation: generation, format: format, writer: format, converts: false)
        let tap = TapContext(
            generation: generation, writer: writer, converter: nil, target: format, diagnostic: attempt)
        run.activateTap(attempt)
        attempt.stage(.started)
        run.reportResult(attempt)
        return tap
    }

    private func push(
        _ input: AVAudioPCMBuffer, at frame: Int, from host: UInt64, tap: TapContext, to recorder: MicRecorder
    ) throws {
        let timestamp = host + UInt64((Double(frame) * AudioGetHostClockFrequency() / 48_000).rounded())
        let owned = try #require(tap.own(input, hostTime: timestamp))
        recorder.writeQueue.sync { recorder.write(owned, hostTime: timestamp, tap: tap) }
    }

    private func format(rate: Double) throws -> AVAudioFormat {
        try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
    }

    private func buffer(format: AVAudioFormat, input: Input) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
        buffer.frameLength = 4_096
        let channel = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(buffer.frameLength) { channel[index] = input.sample(index) }
        return buffer
    }

    private func temporaryCAF() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mic-diagnostics-\(UUID()).caf")
    }

    private func fields(_ line: String) -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: line.split(separator: " ").compactMap { field in
                let parts = field.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return (String(parts[0]), String(parts[1]))
            })
    }
}
