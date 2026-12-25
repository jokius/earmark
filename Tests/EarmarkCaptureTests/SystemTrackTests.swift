@preconcurrency import AVFoundation
import CoreAudio
import EarmarkAudio
import Foundation
import Testing

@testable import EarmarkCapture

/// Собеседники пишутся до конца записи, что бы ни случилось с диском или tap. 25.12.2026 один затор на секунду
/// оставил созвон без них. Tap здесь синтетический: каждый буфер — номер его кадра, поэтому видно и потерю, и сдвиг.
@Suite("SystemTrack: затор и дыры")
struct SystemTrackTests {
    private let rate = 48_000.0
    private let ticks = AudioGetHostClockFrequency()

    @Test("запись на диск встала на 30 с звука: после затора в файле всё, без потерь и сдвига")
    func stallLosesNothing() throws {
        let track = SystemTrack()
        let (writer, url) = try start(track)
        defer { try? FileManager.default.removeItem(at: url) }
        try feed(track, from: 0, to: 48_000)
        track.writeQueue.suspend()
        try feed(track, from: 48_000, to: 48_000 * 31)
        track.writeQueue.resume()
        try feed(track, from: 48_000 * 31, to: 48_000 * 33)
        try expectAligned(track, writer, url, frames: 48_000 * 33, missing: 0..<0)
    }

    @Test("tap пропустил кусок: на его месте тишина той же длины, дальше звук на своём месте")
    func gapIsPadded() throws {
        let track = SystemTrack()
        let (writer, url) = try start(track)
        defer { try? FileManager.default.removeItem(at: url) }
        try feed(track, from: 0, to: 48_000)
        try feed(track, from: 96_000, to: 144_000)
        try expectAligned(track, writer, url, frames: 144_000, missing: 48_000..<96_000)
    }

    @Test("тишина — не потеря: нули от tap пишутся, и канал считается живым")
    func silenceIsNotLoss() throws {
        let track = SystemTrack()
        let (writer, url) = try start(track)
        defer { try? FileManager.default.removeItem(at: url) }
        Thread.sleep(forTimeInterval: 1.1)
        #expect(track.secondsSinceWrite > 1)
        let zeros = try #require(AVAudioPCMBuffer(pcmFormat: format(), frameCapacity: 48_000))
        zeros.frameLength = 48_000
        track.receive(zeros, hostTime: 1_000_000)
        track.finish()
        #expect(track.secondsSinceWrite < 1)
        #expect(track.level.load(ordering: .relaxed) == 0)
        #expect(writer.framesWritten == 48_000)
    }

    @Test("ничего не доходит до файла — это видно, хотя tap жив; прошлая запись следующей не мешает")
    func lostWritesAreVisible() throws {
        let track = SystemTrack()
        let (writer, url) = try start(track)
        defer { try? FileManager.default.removeItem(at: url) }
        try feed(track, from: 0, to: 48_000)
        track.writeQueue.sync { /* барьер */  }
        #expect(track.secondsSinceWrite < 1)
        #expect(track.level.load(ordering: .relaxed) > 0)
        try writer.close()
        try feed(track, from: 48_000, to: 96_000)
        Thread.sleep(forTimeInterval: 1.1)
        #expect(track.secondsSinceWrite > 1)
        track.finish()

        try feed(track, from: 0, to: 480)
        let (next, nextURL) = try start(track)
        defer { try? FileManager.default.removeItem(at: nextURL) }
        track.finish()
        #expect(next.framesWritten == 0)
    }

    // MARK: -

    private func start(_ track: SystemTrack) throws -> (CAFWriter, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("earmark-capture-tests-\(UUID().uuidString).caf")
        let writer = try CAFWriter(url: url, format: format())
        track.begin(writer: writer)
        return (writer, url)
    }

    private func format() throws -> AVAudioFormat {
        try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
    }

    /// Сэмпл кодирует номер кадра: пила с периодом 30 000 кадров, ноль занят тишиной.
    private func sample(_ frame: Int) -> Int { frame % 30_000 + 1 }

    private func feed(_ track: SystemTrack, from: Int, to end: Int) throws {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format(), frameCapacity: 480))
        let samples = try #require(buffer.floatChannelData?[0])
        buffer.frameLength = 480
        for start in stride(from: from, to: end, by: 480) {
            for index in 0..<480 { samples[index] = Float(sample(start + index)) / 32_768 }
            track.receive(buffer, hostTime: 1_000_000 + UInt64(Double(start) / rate * ticks))
        }
    }

    private func expectAligned(
        _ track: SystemTrack, _ writer: CAFWriter, _ url: URL, frames: Int, missing: Range<Int>
    ) throws {
        track.finish()
        try writer.close()
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == frames)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?[0])
        let wrong = (0..<Int(buffer.frameLength)).filter {
            let expected = missing.contains($0) ? 0 : sample($0)
            return abs(Int((samples[$0] * 32_768).rounded()) - expected) > 1
        }
        #expect(wrong.isEmpty, "не на месте \(wrong.count) кадров, первый \(wrong.first ?? -1)")
    }
}
