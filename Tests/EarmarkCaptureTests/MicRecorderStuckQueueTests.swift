@preconcurrency import AVFoundation
import EarmarkAudio
import Foundation
import Testing

@testable import EarmarkCapture

/// 01.12.2026: после смены default input рестарт микрофона повис в AVAudioEngine.inputNode на 2 ч 15 мин,
/// очередь `control` стояла всё это время, а stop с main actor ждал её через control.sync — main простоял
/// 74 минуты. Здесь очередь занята вызовом, который не возвращается, как тогда. Его не отпускаем: дальше
/// в очереди стоит настоящий AVAudioEngine, а тестам железо трогать нельзя.
@Suite("MicRecorder: очередь застряла в CoreAudio")
struct MicRecorderStuckQueueTests {
    /// С запасом над MicRecorder.controlWaitLimit, но далеко от часа.
    static let deadline: TimeInterval = 10

    @Test("stop не ждёт очередь, застрявшую в CoreAudio")
    func stopReturns() {
        let mic = MicRecorder()
        mic.control.async { DispatchSemaphore(value: 0).wait() }
        #expect(returns(within: Self.deadline) { mic.stop() })
    }

    @Test("start не ждёт очередь, застрявшую в CoreAudio")
    func startReturns() throws {
        let mic = MicRecorder()
        mic.control.async { DispatchSemaphore(value: 0).wait() }
        let writer = try makeWriter()
        #expect(returns(within: Self.deadline) { try? mic.start(writer: writer) })
        #expect(returns(within: Self.deadline) { mic.stop() })
    }

    /// true — `body` вернулся за `limit`. Нет — поток так и остаётся висеть: снять его нечем, как и в app.
    private func returns(within limit: TimeInterval, _ body: @escaping @Sendable () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            body()
            done.signal()
        }
        return done.wait(timeout: .now() + limit) == .success
    }

    private func makeWriter() throws -> CAFWriter {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("earmark-capture-tests-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        return try CAFWriter(url: url, format: format)
    }
}
