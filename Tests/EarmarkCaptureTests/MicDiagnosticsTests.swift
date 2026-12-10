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
        first.stage(.startFailed, errorCode: -1)
        run.reportResult(first)
        let second = try #require(run.begin(.move))
        second.stage(.started)
        run.reportResult(second)
        #expect(timed.wait(timeout: .now() + 6) == .success)
        #expect(run.end() === second)
        #expect(run.begin(.retry) == nil)
        run.reportStop(second, controlCompleted: false)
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
        let control = MicRecorder().control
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
        #expect(run.end() === attempt)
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
