@preconcurrency import AVFoundation
import CoreAudio
import EarmarkAudio
import EarmarkCore
import Foundation
import Synchronization
import Testing

@testable import EarmarkCapture

/// Микрофон пишется до конца записи, что бы ни случилось с устройством, а зависший CoreAudio не мешает ни стопу,
/// ни следующей записи. 01.12.2026 вызов CoreAudio простоял 2 ч 15 мин, 24.12.2026 — больше трёх часов: весь
/// созвон без микрофона, и следующая запись тоже. Устройства здесь синтетические, время настоящее.
@Suite("MicRecorder: микрофон пропал")
struct MicRecorderLossTests {
    private let usb: AudioObjectID = 1
    private let builtIn: AudioObjectID = 2

    @Test("устройство замолчало без уведомления: запись продолжается, дыра закрыта тишиной")
    func silentStallRecovers() throws {
        let inputs = FakeInputs(defaultInput: usb, builtIn: builtIn)
        let (mic, writer) = try record(inputs)
        #expect(eventually { writer.framesWritten > 24_000 })
        inputs.stall(usb)
        #expect(eventually { inputs.opened == [usb, usb] })
        #expect(eventually { onTime(mic, writer) })
        mic.stop()
        #expect(inputs.live.isEmpty)
    }

    @Test("устройство не ожило и после повторного открытия: пишем встроенный микрофон")
    func deadDeviceFallsBack() throws {
        let inputs = FakeInputs(defaultInput: usb, builtIn: builtIn)
        inputs.stall(usb, forever: true)
        let (mic, writer) = try record(inputs)
        #expect(eventually { inputs.live == [builtIn] && writer.framesWritten > 24_000 })
        #expect(inputs.opened == [usb, usb, builtIn])
        mic.stop()
    }

    @Test("CoreAudio завис посреди записи: пишем дальше, а вернувшийся вызов закрывает за собой устройство")
    func hangMidRecording() throws {
        let inputs = FakeInputs(defaultInput: usb, builtIn: builtIn)
        let (mic, writer) = try record(inputs)
        #expect(eventually { writer.framesWritten > 24_000 })
        let hang = inputs.hangNextOpen()
        inputs.stall(usb)
        #expect(eventually(within: 25) { onTime(mic, writer) && inputs.opened.count == 2 })
        hang.signal()
        #expect(eventually { inputs.opened.count == 3 && inputs.live == [usb] })
        #expect(eventually { onTime(mic, writer) })
        mic.stop()
        #expect(inputs.live.isEmpty)
    }

    @Test("CoreAudio завис на старте: start и stop не ждут, следующая запись идёт, опоздавший в неё не пишет")
    func hangDoesNotReachTheNextRecording() throws {
        let inputs = FakeInputs(defaultInput: usb, builtIn: builtIn)
        let hang = inputs.hangNextOpen()
        let mic = MicRecorder(inputs: inputs)
        let lost = try makeWriter()
        let clock = ContinuousClock()
        let blocked = try clock.measure {
            try mic.start(writer: lost)
            mic.stop()
        }
        #expect(blocked < .seconds(2 * MicRecorder.controlWaitLimit + 2))
        try lost.close()

        let writer = try makeWriter()
        try mic.start(writer: writer)
        hang.signal()
        #expect(eventually { inputs.opened.count == 2 && inputs.live == [usb] })
        #expect(eventually { writer.framesWritten > 48_000 && onTime(mic, writer) })
        #expect(lost.framesWritten == 0)
        mic.stop()
    }

    @Test("смена default, микрофон звонилки и новая частота: время трека не уходит")
    func routeAndFormatChanges() throws {
        let inputs = FakeInputs(defaultInput: usb, builtIn: builtIn)
        let (mic, writer) = try record(inputs)
        #expect(eventually { writer.framesWritten > 24_000 })
        inputs.setDefault(builtIn)
        #expect(eventually { inputs.live == [builtIn] && onTime(mic, writer) })
        for _ in 0..<2 { mic.follow(callInputs: [usb]) }
        #expect(eventually { inputs.live == [usb] && onTime(mic, writer) })
        inputs.setRate(16_000, of: usb)
        #expect(eventually { inputs.opened.count == 4 && onTime(mic, writer) })
        // Звонилка держит свой микрофон: default ей не указ.
        inputs.setDefault(usb)
        inputs.setDefault(builtIn)
        Thread.sleep(forTimeInterval: 1)
        #expect(inputs.live == [usb])
        mic.stop()
    }

    @Test(
        "не открылся на старте: start говорит об этом, но микрофон поднимается позже; следом — новая запись")
    func failedStartIsRetried() throws {
        let inputs = FakeInputs(defaultInput: nil, builtIn: nil)
        let mic = MicRecorder(inputs: inputs)
        let writer = try makeWriter()
        #expect(throws: EarmarkError.self) { try mic.start(writer: writer) }
        inputs.setDefault(usb)
        #expect(eventually { writer.framesWritten > 24_000 })
        mic.stop()
        let frames = writer.framesWritten
        let next = try makeWriter()
        try mic.start(writer: next)
        #expect(eventually { next.framesWritten > 24_000 && onTime(mic, next) })
        mic.stop()
        #expect(writer.framesWritten == frames)
    }

    // MARK: -

    private func record(_ inputs: FakeInputs) throws -> (MicRecorder, CAFWriter) {
        let mic = MicRecorder(inputs: inputs)
        let writer = try makeWriter()
        try mic.start(writer: writer)
        return (mic, writer)
    }

    /// Трек не отстаёт от часов и не обгоняет их: дыры закрыты, лишнего нет.
    private func onTime(_ mic: MicRecorder, _ writer: CAFWriter) -> Bool {
        guard let start = mic.startHostTime else { return false }
        let elapsed = Double(AudioGetCurrentHostTime() - start) / AudioGetHostClockFrequency()
        return abs(elapsed - Double(writer.framesWritten) / 48_000) < 0.2
    }

    private func eventually(within limit: TimeInterval = 20, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: limit)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    private func makeWriter() throws -> CAFWriter {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("earmark-capture-tests-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        return try CAFWriter(url: url, format: format)
    }
}

/// Устройства, которые отдают ровный звук по 10 мс, пока им не велели зависнуть, замолчать или сменить частоту.
private final class FakeInputs: MicInputs {
    private struct State {
        var defaultInput: AudioObjectID?
        var rates: [AudioObjectID: Double] = [:]
        var opened: [AudioObjectID] = []
        var streams: [FakeStream] = []
        var dead: Set<AudioObjectID> = []
        var hang: DispatchSemaphore?
        var watchers: [UUID: @Sendable () -> Void] = [:]
    }

    private let state: Mutex<State>
    private let builtIn: AudioObjectID?

    init(defaultInput: AudioObjectID?, builtIn: AudioObjectID?) {
        state = Mutex(State(defaultInput: defaultInput))
        self.builtIn = builtIn
    }

    /// Все открытия по порядку.
    var opened: [AudioObjectID] { state.withLock(\.opened) }
    /// Открыты сейчас.
    var live: [AudioObjectID] { state.withLock { $0.streams.filter { !$0.isClosed }.map(\.device) } }

    func stall(_ device: AudioObjectID, forever: Bool = false) {
        state.withLock {
            if forever { $0.dead.insert(device) }
            for stream in $0.streams where stream.device == device { stream.silence() }
        }
    }

    /// Следующий open не вернётся, пока семафор не отпустят.
    func hangNextOpen() -> DispatchSemaphore {
        let semaphore = DispatchSemaphore(value: 0)
        state.withLock { $0.hang = semaphore }
        return semaphore
    }

    func setDefault(_ device: AudioObjectID) {
        let watchers = state.withLock {
            $0.defaultInput = device
            return Array($0.watchers.values)
        }
        for changed in watchers { changed() }
    }

    func setRate(_ rate: Double, of device: AudioObjectID) {
        let streams = state.withLock {
            $0.rates[device] = rate
            return $0.streams.filter { $0.device == device && !$0.isClosed }
        }
        for stream in streams {
            stream.silence()
            stream.formatChanged()
        }
    }

    func defaultInput() -> AudioObjectID? { state.withLock(\.defaultInput) }
    func builtInInput() -> AudioObjectID? { builtIn }
    func name(of device: AudioObjectID) -> String { "fake" }
    func format(of device: AudioObjectID) -> AVAudioFormat? {
        AVAudioFormat(
            standardFormatWithSampleRate: state.withLock { $0.rates[device] ?? 48_000 }, channels: 1)
    }

    func open(
        _ device: AudioObjectID, format: AVAudioFormat, attempt: MicDiagnosticAttempt?,
        receive: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void,
        formatChanged: @escaping @Sendable () -> Void
    ) throws(EarmarkError) -> any MicStream {
        let hang = state.withLock {
            let hang = $0.hang
            $0.hang = nil
            return hang
        }
        hang?.wait()
        let stream = FakeStream(
            device: device, format: format, receive: receive, formatChanged: formatChanged)
        state.withLock {
            $0.opened.append(device)
            $0.streams.append(stream)
            if $0.dead.contains(device) { stream.silence() }
        }
        return stream
    }

    func watchDefaultInput(on queue: DispatchQueue, changed: @escaping @Sendable () -> Void) -> (() -> Void)?
    {
        let id = UUID()
        state.withLock { $0.watchers[id] = { queue.async(execute: changed) } }
        return { [self] in state.withLock { _ = $0.watchers.removeValue(forKey: id) } }
    }
}

private final class FakeStream: MicStream, Sendable {
    let device: AudioObjectID
    let formatChanged: @Sendable () -> Void
    private let queue = DispatchQueue(label: "fake-mic")
    private let silent = Atomic<Bool>(false)
    private let closed = Atomic<Bool>(false)

    init(
        device: AudioObjectID, format: AVAudioFormat,
        receive: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void,
        formatChanged: @escaping @Sendable () -> Void
    ) {
        self.device = device
        self.formatChanged = formatChanged
        let rate = format.sampleRate
        queue.async { [self] in
            // По часам, а не по sleep: на загруженном раннере буферы опаздывают, но не теряются.
            let start = AudioGetCurrentHostTime()
            var sent = 0.0
            while !closed.load(ordering: .relaxed) {
                Thread.sleep(forTimeInterval: 0.01)
                let elapsed = Double(AudioGetCurrentHostTime() - start) / AudioGetHostClockFrequency()
                while sent + 0.01 <= elapsed {
                    let frames = AVAudioFrameCount(rate / 100)
                    if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                        let samples = buffer.floatChannelData?[0], !silent.load(ordering: .relaxed)
                    {
                        buffer.frameLength = frames
                        for index in 0..<Int(frames) { samples[index] = 0.1 }
                        receive(buffer, start + UInt64(sent * AudioGetHostClockFrequency()))
                    }
                    sent += 0.01
                }
            }
        }
    }

    var isClosed: Bool { closed.load(ordering: .relaxed) }
    func silence() { silent.store(true, ordering: .relaxed) }
    func close() {
        closed.store(true, ordering: .relaxed)
        queue.sync { /* барьер: последний буфер отдан */  }
    }
}
