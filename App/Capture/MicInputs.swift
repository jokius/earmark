@preconcurrency import AVFoundation
import CoreAudio
import EarmarkCore
import Foundation
import Synchronization

/// Входы мака глазами MicCapture. Шов для тестов: завис, замолчал и сменил формат здесь по команде, а не когда
/// повезёт. Любой вызов может не вернуться, поэтому зовут их только с очереди MicCapture.
protocol MicInputs: Sendable {
    func defaultInput() -> AudioObjectID?
    /// Встроенный микрофон — последний запасной; nil, если его нет.
    func builtInInput() -> AudioObjectID?
    /// Моно Float32 с текущей частотой устройства; nil — входа нет.
    func format(of device: AudioObjectID) -> AVAudioFormat?
    func name(of device: AudioObjectID) -> String
    /// `receive` — моно-буфер в `format` и host time его первого сэмпла, на потоке IO. `formatChanged` —
    /// устройство ушло с `format`, и буферов больше не будет: поток нужно открыть заново.
    func open(
        _ device: AudioObjectID, format: AVAudioFormat, attempt: MicDiagnosticAttempt?,
        receive: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void,
        formatChanged: @escaping @Sendable () -> Void
    ) throws(EarmarkError) -> any MicStream
    /// Возвращает отписку; nil — подписаться не вышло.
    func watchDefaultInput(on queue: DispatchQueue, changed: @escaping @Sendable () -> Void) -> (() -> Void)?
}

protocol MicStream {
    /// После возврата `receive` больше не зовётся.
    func close()
}

/// Микрофон через IOProc прямо на устройстве, без AVAudioEngine. Его AUHAL держит буфер на размер, с которым
/// поднялся: 24.12.2026 устройство перешло с 512 на 1024 кадра, и AUHAL три часа отбрасывал каждый буфер, пока
/// устройство не отключили. На тех же сменах буфера и частоты IOProc получает звук дальше.
struct HALMicInputs: MicInputs {
    func defaultInput() -> AudioObjectID? { AudioProcessList.defaultInputDevice() }

    func builtInInput() -> AudioObjectID? {
        let devices = AudioProcessList.objects(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        return devices.first {
            AudioProcessList.uint32($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
                && Self.inputStream(of: $0) != nil
        }
    }

    func name(of device: AudioObjectID) -> String { AudioProcessList.deviceName(device) ?? "?" }

    func format(of device: AudioObjectID) -> AVAudioFormat? {
        guard let stream = Self.inputStream(of: device) else { return nil }
        var address = Self.virtualFormat
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &description) == noErr,
            description.mSampleRate > 0, description.mBitsPerChannel == 32,
            description.mFormatFlags & kAudioFormatFlagIsFloat != 0
        else { return nil }
        return AVAudioFormat(standardFormatWithSampleRate: description.mSampleRate, channels: 1)
    }

    func open(
        _ device: AudioObjectID, format: AVAudioFormat, attempt: MicDiagnosticAttempt?,
        receive: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void,
        formatChanged: @escaping @Sendable () -> Void
    ) throws(EarmarkError) -> any MicStream {
        guard let input = Self.inputStream(of: device) else { throw .unavailable("no input device") }
        let stream = HALMicStream(device: device, input: input)
        attempt?.stage(.binding)
        stream.listen { [weak stream] in
            // Прежняя частота — уведомление не о нас. Иначе глушим сразу: сэмплы в новой частоте ушли бы
            // в файл с неверной скоростью.
            guard let stream, self.format(of: device) != format else { return }
            stream.stale.set()
            formatChanged()
        }
        var status = stream.create(Self.ioBlock(format: format, stale: stream.stale, receive: receive))
        guard status == noErr else {
            stream.close()
            attempt?.bindingSucceeded(false)
            attempt?.stage(.bindingFailed, errorCode: Int(status))
            throw .operationFailed("cannot create the microphone IOProc (OSStatus \(status))")
        }
        attempt?.bindingSucceeded(true)
        attempt?.stage(.starting)
        status = stream.start()
        guard status == noErr else {
            stream.close()
            attempt?.stage(.startFailed, errorCode: Int(status))
            throw .operationFailed("the microphone did not start (OSStatus \(status))")
        }
        return stream
    }

    func watchDefaultInput(on queue: DispatchQueue, changed: @escaping @Sendable () -> Void) -> (() -> Void)?
    {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let listener: AudioObjectPropertyListenerBlock = { @Sendable _, _ in changed() }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectAddPropertyListenerBlock(system, &address, queue, listener) == noErr else {
            return nil
        }
        return {
            var address = address
            AudioObjectRemovePropertyListenerBlock(system, &address, queue, listener)
        }
    }

    fileprivate static let virtualFormat = AudioObjectPropertyAddress(
        mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func inputStream(of device: AudioObjectID) -> AudioObjectID? {
        AudioProcessList.objects(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            .first
    }

    /// Канал 0 первого стрима: трек моно, и основной у многоканального микрофона — нулевой.
    /// shortcut: буфер выделяется прямо в IOProc; появятся overload'ы в журнале HAL — завести кольцо.
    private static func ioBlock(
        format: AVAudioFormat, stale: StaleFlag,
        receive: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void
    ) -> AudioDeviceIOBlock {
        { _, input, inputTime, _, _ in
            let source = input.pointee.mBuffers
            guard !stale.isSet, source.mNumberChannels > 0,
                let samples = source.mData?.assumingMemoryBound(to: Float.self)
            else { return }
            let channels = Int(source.mNumberChannels)
            let frames = Int(source.mDataByteSize) / MemoryLayout<Float>.size / channels
            guard frames > 0,
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                let mono = buffer.floatChannelData?[0]
            else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            for index in 0..<frames { mono[index] = samples[index * channels] }
            let time = inputTime.pointee
            let host = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : AudioGetCurrentHostTime()
            receive(buffer, host)
        }
    }
}

/// Atomic в классе: флаг делят IOProc и слушатель формата.
private final class StaleFlag: Sendable {
    private let value = Atomic<Bool>(false)
    var isSet: Bool { value.load(ordering: .acquiring) }
    func set() { value.store(true, ordering: .releasing) }
}

/// create, start и close зовёт одна очередь — MicCapture.control.
private final class HALMicStream: MicStream, @unchecked Sendable {
    let stale = StaleFlag()
    private let device: AudioObjectID
    private let input: AudioObjectID
    private let ioQueue = DispatchQueue(label: "com.konayre.earmark.mic.io", qos: .userInteractive)
    private let events = DispatchQueue(label: "com.konayre.earmark.mic.events")
    private var procID: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?

    init(device: AudioObjectID, input: AudioObjectID) {
        self.device = device
        self.input = input
    }

    func listen(_ changed: @escaping @Sendable () -> Void) {
        var address = HALMicInputs.virtualFormat
        let block: AudioObjectPropertyListenerBlock = { @Sendable _, _ in changed() }
        guard AudioObjectAddPropertyListenerBlock(input, &address, events, block) == noErr else { return }
        listener = block
    }

    func create(_ block: @escaping AudioDeviceIOBlock) -> OSStatus {
        AudioDeviceCreateIOProcIDWithBlock(&procID, device, ioQueue, block)
    }

    func start() -> OSStatus { AudioDeviceStart(device, procID) }

    /// Устройства уже может не быть — ошибки здесь безвредны.
    func close() {
        if let listener {
            var address = HALMicInputs.virtualFormat
            AudioObjectRemovePropertyListenerBlock(input, &address, events, listener)
        }
        listener = nil
        if let procID {
            AudioDeviceStop(device, procID)
            AudioDeviceDestroyIOProcID(device, procID)
        }
        procID = nil
        ioQueue.sync { /* барьер: последний колбэк доработал */  }
    }
}
