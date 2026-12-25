// Copyright (c) 2026 Andrew Jones
// Copyright (c) 2026 Samat Galimov
// Портировано из gsamat/amanu@fbccc13: Sources/amanu/Audio/SystemAudioRecorder.swift (MIT).
// Глобальный mono-tap без себя и порядок разборки — insidegui/AudioCap@6f609e8
// AudioCap/ProcessTap/ProcessTap.swift (BSD-2, Copyright (c) 2024 Guilherme Rambo).
@preconcurrency import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio
import EarmarkAudio
import EarmarkCore
import Foundation
import Synchronization
import os

/// Собеседники: Core Audio process tap → приватный aggregate только из tap → IOProc → CAFWriter
/// (синхронно, со своей очереди — SystemTrack).
///
/// Tap глобальный (всё, что звучит, кроме самого earmark): per-app tap тихо промахивается мимо
/// helper'ов браузеров, а час тишины на канале собеседников хуже уведомлений в нём.
///
/// Watchdog раз в 5 с: колбэков нет 45 с — пересобираем tap и aggregate и пишем дальше в тот же файл,
/// дыру закрывает тишиной первый буфер после неё. То же — по kAudioHardwarePropertyServiceRestarted: после
/// перезапуска coreaudiod все наши объекты недействительны.
///
/// Keep-alive output не нужен: по замеру S1 tap-only aggregate с tapautostart = 0 зовёт IOProc
/// непрерывно и в тишине. Не мерили случай «выход простаивает, микрофон на другом устройстве»: если
/// system.caf в бою выйдет короче mic.caf — вернуть тихий выход на время захвата.
final class SystemAudioRecorder: @unchecked Sendable {
    static let stallTimeout: TimeInterval = 45
    static let watchdogInterval: TimeInterval = 5
    /// Столько без единого кадра в файле — канал не пишется. Tap зовёт IOProc и в тишине.
    static let lostLimit: TimeInterval = 10

    private static let log = Logger(subsystem: "com.konayre.earmark", category: "system-audio")

    private let control = DispatchQueue(label: "com.konayre.earmark.system-audio")
    private let ioQueue = DispatchQueue(label: "com.konayre.earmark.system-audio.io", qos: .userInteractive)
    private let running = Atomic<Bool>(false)
    private let ticksPerSecond = AudioGetHostClockFrequency()
    /// Атомики track читаются с любого потока без control.sync: пересборка может держать control.
    private let track = SystemTrack()

    // Только на `control`.
    private var writer: CAFWriter?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    /// Когда IO последний раз (пере)запускался — отсчёт для watchdog, пока колбэков ещё не было.
    private var ioStartedAt: UInt64 = 0
    private var watchdog: DispatchSourceTimer?
    private var serviceRestartListener: AudioObjectPropertyListenerBlock?

    /// RMS последней полной секунды, 0…1. Пока рекордер не пишет — 0: монитор созвона на простое
    /// должен видеть тишину, а не уровень прошлой записи. В файл ничего не пишется дольше 2 с (stall,
    /// пересборка не удалась, диск) — тоже 0: на месте дыры будет тишина, и стоп-правила с
    /// far_end_digital_silence должны видеть её, а не застывший уровень последней живой секунды.
    var levelRMS: Float {
        isRunning && track.secondsSinceWrite < 2 ? track.level.load(ordering: .relaxed) : 0
    }
    /// Звук доходит до файла. Немой созвон — тоже true: пишутся нули.
    var isWriting: Bool { isRunning && track.secondsSinceWrite < Self.lostLimit }
    /// Host time первого сэмпла трека; nil, пока IOProc ни разу не вызывался.
    var startHostTime: UInt64? {
        let first = track.firstHostTime.load(ordering: .acquiring)
        return first == 0 ? nil : first
    }
    var isRunning: Bool { running.load(ordering: .relaxed) }

    /// `writer` создан с форматом трека, и в него ещё ничего не записано: клиентский формат (формат tap)
    /// рекордер ставит сам. Первый старт tap показывает системный запрос на запись системного звука
    /// и блокирует поток до ответа (S1).
    func start(writer: CAFWriter) throws(EarmarkError) {
        // DispatchQueue.sync только rethrows и стирает тип ошибки — несём её наружу через Result.
        try control.sync { () -> Result<Void, EarmarkError> in
            guard self.writer == nil else { return .success(()) }
            track.begin(writer: writer)
            do throws(EarmarkError) {
                try build(writer, isFirst: true)
            } catch {
                track.finish()
                return .failure(error)
            }
            self.writer = writer
            listenForServiceRestart()
            startWatchdog()
            running.store(true, ordering: .relaxed)
            return .success(())
        }.get()
    }

    /// Останавливает IO и ждёт, пока отданное им допишется: после возврата writer можно закрывать.
    /// Сам writer рекордер не закрывает.
    func stop() {
        control.sync {
            guard writer != nil else { return }
            watchdog?.cancel()
            watchdog = nil
            stopListeningForServiceRestart()
            teardown()
            track.finish()
            writer = nil
            running.store(false, ordering: .relaxed)
        }
    }

    // MARK: - Сборка и разборка

    /// tap → формат → aggregate → IOProc → старт. На любой ошибке разбирает собранное.
    private func build(_ writer: CAFWriter, isFirst: Bool) throws(EarmarkError) {
        let description = CATapDescription(
            monoGlobalTapButExcludeProcesses: AudioProcessList.ownProcessObject().map { [$0] } ?? [])
        description.uuid = UUID()
        description.name = "earmark"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr else {
            throw .operationFailed("cannot create the process tap (OSStatus \(status))")
        }
        tapID = newTap
        do throws(EarmarkError) {
            let format = try Self.tapFormat(newTap)
            if isFirst {
                // Клиентский формат writer'а меняется только до первой записи (замер в Task 9).
                try Self.call { try writer.setClientFormat(format) }
            } else if format != writer.clientFormat {
                // Формат tap сменился между пересборками, а клиентский формат ExtAudioFile уже не
                // поменять: писать в старом — значит испортить шкалу времени. Ждём следующего тика.
                throw EarmarkError.operationFailed(
                    "tap format changed: \(writer.clientFormat) → \(format)")
            }
            // Рецепт S1: только tap, без sub-device вывода, drift compensation = 1.
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "earmark-tap",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                // Приватный aggregate не переживает процесс: после крэша в системе ничего не остаётся.
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                // 0: IO идёт с первой секунды и в тишине, иначе watchdog «45 с без колбэков» срабатывал бы
                // на любой паузе, а host time старта был бы неизвестен до первого звука.
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [] as [[String: Any]],
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
                ],
            ]
            var newAggregate = AudioObjectID(kAudioObjectUnknown)
            status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &newAggregate)
            guard status == noErr else {
                throw EarmarkError.operationFailed("cannot create the aggregate device (OSStatus \(status))")
            }
            aggregateID = newAggregate

            var newProc: AudioDeviceIOProcID?
            status = AudioDeviceCreateIOProcIDWithBlock(
                &newProc, newAggregate, ioQueue, Self.ioBlock(track, format: format))
            guard status == noErr, let newProc else {
                throw EarmarkError.operationFailed("cannot create the IOProc (OSStatus \(status))")
            }
            procID = newProc
            ioStartedAt = AudioGetCurrentHostTime()
            // Первый старт aggregate с tap и показывает системный запрос «запись системного звука».
            status = AudioDeviceStart(newAggregate, newProc)
            guard status == noErr else {
                throw EarmarkError.operationFailed("the aggregate device did not start (OSStatus \(status))")
            }
        } catch {
            teardown()
            throw error
        }
    }

    /// Обратный порядок: Stop → DestroyIOProcID → DestroyAggregateDevice → DestroyProcessTap. После
    /// перезапуска coreaudiod объекты уже мертвы — ошибки здесь безвредны и не проверяются.
    private func teardown() {
        if let procID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        // Блок, уже стоящий в IO-очереди, должен отдать свой буфер до того, как writer закроют.
        ioQueue.sync { /* барьер: дожидаемся последнего колбэка */  }
    }

    // MARK: - Watchdog и пересборка

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(
            deadline: .now() + Self.watchdogInterval, repeating: Self.watchdogInterval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.checkStall() }
        timer.resume()
        watchdog = timer
    }

    private func checkStall() {
        guard let writer else { return }
        guard procID != nil else {
            rebuild(writer, reason: "previous rebuild failed")
            return
        }
        let last = max(track.lastHostTime.load(ordering: .relaxed), ioStartedAt)
        let silent = Double(AudioGetCurrentHostTime() &- last) / ticksPerSecond
        if silent >= Self.stallTimeout { rebuild(writer, reason: "no callbacks for \(Int(silent)) s") }
    }

    /// Разобрать и собрать заново. Дыру закрывает первый буфер нового IO.
    private func rebuild(_ writer: CAFWriter, reason: String) {
        Self.log.warning("system tap: rebuilding (\(reason, privacy: .public))")
        teardown()
        do throws(EarmarkError) {
            try build(writer, isFirst: false)
        } catch {
            // procID остаётся nil — следующий тик watchdog попробует снова.
            Self.log.error("system tap: rebuild failed: \(error.message, privacy: .public)")
        }
    }

    private func listenForServiceRestart() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Слушатель уже на `control`; пересборку — следующим блоком, не изнутри слушателя HAL.
            self?.control.async { [weak self] in
                guard let self, let writer = self.writer else { return }
                self.rebuild(writer, reason: "coreaudiod restarted")
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, control, listener)
        if status == noErr { serviceRestartListener = listener }
    }

    private func stopListeningForServiceRestart() {
        guard let listener = serviceRestartListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, control, listener)
        serviceRestartListener = nil
    }

    // MARK: - IOProc

    /// IOProc синхронный, даже с очередью (AudioHardware.h): в нём только копия буфера, диск — на очереди track.
    /// Блок строится в nonisolated static-функции: замыкание, созданное в @MainActor-контексте, Swift 6
    /// изолирует на main и в рантайме ловит trap на IO-потоке.
    private static func ioBlock(_ track: SystemTrack, format: AVAudioFormat) -> AudioDeviceIOBlock {
        { _, input, inputTime, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input) else { return }
            let time = inputTime.pointee
            let host = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : AudioGetCurrentHostTime()
            track.receive(buffer, hostTime: host)
        }
    }

    private static func tapFormat(_ tap: AudioObjectID) throws(EarmarkError) -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &description)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &description),
            format.commonFormat == .pcmFormatFloat32
        else { throw .operationFailed("the tap format is unreadable or not Float32 (OSStatus \(status))") }
        return format
    }

    private static func call(_ body: () throws -> Void) throws(EarmarkError) {
        do { try body() } catch { throw .operationFailed(error.localizedDescription) }
    }
}

/// Дорожка собеседников: буферы с IO-потока → своя очередь → CAFWriter, дыры закрыты тишиной по host time.
///
/// Не ExtAudioFileWriteAsync: стоит его фоновому потоку опоздать на секунду, и кольцо (−66570) больше не
/// пишет ничего до конца файла. 25.12.2026 так пропали 75 минут собеседников. Синхронная запись со своей
/// очереди после затора диска или всей системы дописывает всё, что накопилось.
///
/// shortcut: очередь без предела, ~11 МБ на минуту затора; понадобится предел, если диск виснет на часы.
final class SystemTrack: Sendable {
    private static let log = Logger(subsystem: EarmarkPaths.bundleID, category: "system-audio")

    let level = Atomic<Float>(0)
    let firstHostTime = Atomic<UInt64>(0)
    /// Host time последнего буфера от tap: жив ли IO.
    let lastHostTime = Atomic<UInt64>(0)
    /// Когда в файл последний раз что-то записалось; до первой записи — старт.
    private let lastWriteAt = Atomic<UInt64>(0)

    /// Тесты останавливают её, чтобы изобразить затор диска.
    let writeQueue = DispatchQueue(label: "com.konayre.earmark.system-audio.write", qos: .userInitiated)
    private let ticksPerSecond = AudioGetHostClockFrequency()
    private let state = Mutex(State())

    /// Только на `writeQueue`; замок нужен компилятору, не нам.
    private struct State {
        /// nil вне записи: опоздавший буфер в закрытый writer не идёт.
        var writer: CAFWriter?
        /// Когда должен начаться следующий буфер, если tap ничего не пропустит.
        var expectedHostTime: UInt64 = 0
        var windowSum: Float = 0
        var windowFrames = 0
        var failing = false
    }

    var secondsSinceWrite: TimeInterval {
        let last = lastWriteAt.load(ordering: .relaxed)
        let now = AudioGetCurrentHostTime()
        return now > last ? Double(now - last) / ticksPerSecond : 0
    }

    func begin(writer: CAFWriter) {
        level.store(0, ordering: .relaxed)
        firstHostTime.store(0, ordering: .relaxed)
        lastHostTime.store(0, ordering: .relaxed)
        lastWriteAt.store(AudioGetCurrentHostTime(), ordering: .relaxed)
        writeQueue.sync { state.withLock { $0 = State(writer: writer) } }
    }

    /// Дожидается записи всего, что уже отдал IO.
    func finish() {
        writeQueue.sync { state.withLock { $0.writer = nil } }
    }

    /// Поток IO: память буфера принадлежит HAL, поэтому копируем здесь, пишем со своей очереди.
    func receive(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        guard buffer.frameLength > 0, let owned = buffer.owned() else { return }
        if firstHostTime.load(ordering: .relaxed) == 0 { firstHostTime.store(hostTime, ordering: .releasing) }
        lastHostTime.store(hostTime, ordering: .relaxed)
        writeQueue.async { [self] in state.withLock { write(owned, hostTime: hostTime, state: &$0) } }
    }

    private func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64, state: inout State) {
        guard let writer = state.writer else { return }
        let rate = writer.clientFormat.sampleRate
        if state.expectedHostTime == 0 { state.expectedHostTime = hostTime }
        do {
            // Скачок больше 50 мс (допуск PaddingMath) — IO пропустил циклы, tap пересобран или запись не шла.
            if hostTime > state.expectedHostTime + UInt64(ticksPerSecond * 0.05) {
                let gap = PaddingMath.gapFrames(
                    startHostTime: firstHostTime.load(ordering: .acquiring),
                    framesWritten: writer.framesWritten, actualHostTime: hostTime, sampleRate: rate,
                    hostTicksPerSecond: ticksPerSecond)
                if gap > 0 { Self.log.notice("system: gap, \(gap, privacy: .public) frames of silence") }
                try writer.writeSilence(frames: AVAudioFrameCount(clamping: gap))
            }
            try writer.write(buffer)
            // Только после удачной записи: иначе потерянное при ошибке не считалось бы дырой.
            state.expectedHostTime = hostTime + UInt64(Double(buffer.frameLength) / rate * ticksPerSecond)
            lastWriteAt.store(AudioGetCurrentHostTime(), ordering: .relaxed)
            state.failing = false
            measure(buffer, state: &state)
        } catch {
            // Один раз на сбой, а не на каждый буфер.
            if !state.failing {
                Self.log.error("system.caf: \(error.localizedDescription, privacy: .public)")
            }
            state.failing = true
        }
    }

    /// Окно ровно в секунду: «ровно ноль» (цифровая тишина) остаётся нулём, любой звук — нет.
    private func measure(_ buffer: AVAudioPCMBuffer, state: inout State) {
        guard let data = buffer.floatChannelData?[0] else { return }
        var sum: Float = 0
        vDSP_svesq(data, 1, &sum, vDSP_Length(buffer.frameLength))
        state.windowSum += sum
        state.windowFrames += Int(buffer.frameLength)
        guard Double(state.windowFrames) >= buffer.format.sampleRate else { return }
        level.store((state.windowSum / Float(state.windowFrames)).squareRoot(), ordering: .relaxed)
        state.windowSum = 0
        state.windowFrames = 0
    }
}
