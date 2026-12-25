// Copyright (c) 2026 Andrew Jones
// Copyright (c) 2026 Samat Galimov
// SPDX-License-Identifier: MIT
// Портировано из gsamat/amanu@fbccc13: Sources/amanu/Audio/MicRecorder.swift (MIT) — паддинг дыр
// (L855-873), рестарт по смене default input и выбор микрофона звонилки (в MicCapture.swift).
@preconcurrency import AVFoundation
import Accelerate
import CoreAudio
import EarmarkAudio
import EarmarkCore
import Foundation
import Synchronization
import os

/// Микрофон (я): IOProc на устройстве (MicInputs) → CAFWriter (синхронно, со своей очереди).
///
/// Voice processing (VPIO) не включаем никогда: он приглушает чужой звук, может заглушить микрофон в
/// Teams и Chrome и дестабилизирует aggregate с tap.
///
/// Пишем микрофон звонилки, а не системный default: микрофон выбирают в настройках звонилки (Teams,
/// Jitsi), и default об этом не знает. Какие входы держит звонилка, раз в секунду сообщает
/// CallActivityMonitor (`follow`), выбирает MicRoute. Без звонилки — default.
///
/// Формат входа не фиксирован (BT-гарнитура в HFP — 1 ch 16 kHz, замер S1), а формат файла задан
/// первой записью: каждый буфер приводим к `writer.clientFormat`.
///
/// Уведомлениям о здоровье устройства не верим: 24.12.2026 микрофон молчал всю запись без единого. Сторож
/// раз в секунду смотрит, когда пришёл последний буфер, и открывает устройство заново, а захват, зависший в
/// CoreAudio, меняет на новый. Дыру закрывает тишиной первый буфер после неё.
final class MicRecorder: @unchecked Sendable {
    /// Дольше start и stop не ждут CoreAudio: их зовут с main actor, а вызов может висеть часами. 01.12.2026
    /// рестарт после смены default input простоял 2 ч 15 мин, и stop держал main 74 минуты.
    static let controlWaitLimit: TimeInterval = 3
    /// Столько без буферов — микрофон пропал. BT-гарнитура после смены профиля молчит секунды.
    static let stallLimit: TimeInterval = 5
    /// Каждый зависший захват держит поток. Больше не заводим, пока хоть один не отвиснет.
    static let stuckLimit = 8

    private static let log = Logger(subsystem: EarmarkPaths.bundleID, category: "mic")

    /// Тесты подают синтетический PCM на ту же очередь, минуя устройства.
    let writeQueue = DispatchQueue(label: "com.konayre.earmark.mic.write", qos: .userInitiated)
    private let watchQueue = DispatchQueue(label: "com.konayre.earmark.mic.watch", qos: .utility)
    private let inputs: any MicInputs
    private let level = Atomic<Float>(0)
    private let firstHostTime = Atomic<UInt64>(0)
    /// Host time прихода последнего буфера: жив ли микрофон.
    private let lastTapHostTime = Atomic<UInt64>(0)
    /// Когда в файл последний раз что-то записалось.
    private let lastWriteAt = Atomic<UInt64>(0)
    private let running = Atomic<Bool>(false)
    private let generation = Atomic<Int>(0)
    private let ticksPerSecond = AudioGetHostClockFrequency()
    /// 50 мс, как допуск PaddingMath: меньше — дрожание.
    private let jumpTicks = UInt64(AudioGetHostClockFrequency() * 0.05)
    private let state = Mutex(State())

    private struct State {
        var session = 0
        var recording: Recording?
        /// Микрофоны звонилок с последнего опроса — хранятся и на простое: старт посреди созвона сразу берёт
        /// микрофон звонилки.
        var callInputs: [AudioObjectID] = []
        /// Брошенные захваты, чей вызов CoreAudio ещё не вернулся.
        var stuck: [MicCapture] = []
    }

    private struct Recording {
        let writer: CAFWriter
        let run: MicDiagnosticSession?
        let watchdog: any DispatchSourceTimer
        var capture: MicCapture
        /// На чём захваты этой записи уже висли: один раз — пробуем снова, второй — обходим.
        var hung: Set<AudioObjectID> = []
        var refused: Set<AudioObjectID> = []
    }

    // Только на `writeQueue`.
    /// Открыт от start до stop: буфер, который устройство отдало уже после stop, в закрытый writer не идёт.
    private var accepting = false
    /// Поколения младше — от прошлых записей: их зависший захват мог очнуться посреди этой.
    private var firstGeneration = 0
    private var writtenGeneration = 0
    /// Когда должен начаться следующий буфер, если устройство ничего не пропустит.
    private var expectedHostTime: UInt64 = 0
    private var windowSum: Float = 0
    private var windowFrames: Int = 0
    private var reportedWriteError = false

    init(inputs: any MicInputs = HALMicInputs()) { self.inputs = inputs }

    /// RMS последней полной секунды, 0…1. Пока рекордер не пишет — 0: монитор созвона на простое
    /// должен видеть тишину, а не уровень прошлой записи. В файл ничего не пишется дольше
    /// 2 с (рестарт, устройство ещё не поднялось, диск) — тоже 0, а не застывший уровень последней живой секунды.
    var levelRMS: Float {
        guard isRunning else { return 0 }
        let last = lastWriteAt.load(ordering: .relaxed)
        let now = AudioGetCurrentHostTime()
        guard now >= last, Double(now - last) < 2 * ticksPerSecond else { return 0 }
        return level.load(ordering: .relaxed)
    }
    /// Host time первого сэмпла трека; nil до первого буфера.
    var startHostTime: UInt64? {
        let first = firstHostTime.load(ordering: .acquiring)
        return first == 0 ? nil : first
    }
    var isRunning: Bool { running.load(ordering: .relaxed) }

    /// Ошибка — микрофон не поднялся сразу. Запись при этом идёт, и сторож пробует дальше, пока её не остановит
    /// stop: он обязателен и после ошибки. Опоздание микрофона сведение закроет тишиной.
    func start(writer: CAFWriter) throws(EarmarkError) {
        // Здесь, а не в захвате: stopNow читает startHostTime этой записи, даже если CoreAudio так и не вернулся.
        level.store(0, ordering: .relaxed)
        firstHostTime.store(0, ordering: .relaxed)
        startAcceptingBuffers()
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.checkStall() }
        let capture = state.withLock { state in
            state.session += 1
            #if EARMARK_MIC_DIAGNOSTICS
            let run: MicDiagnosticSession? = MicDiagnosticSession(id: state.session)
            #else
            let run: MicDiagnosticSession? = nil
            #endif
            let capture = makeCapture(writer: writer, run: run, callInputs: state.callInputs, refused: [])
            state.recording = Recording(writer: writer, run: run, watchdog: timer, capture: capture)
            return capture
        }
        running.store(true, ordering: .relaxed)
        timer.resume()
        let started = Self.wait { capture.start(done: $0) }
        guard let started else {
            Self.log.error("mic: CoreAudio does not return, retrying in the background")
            return
        }
        try started.get()
    }

    /// Останавливает захват и дожидается записи уже пришедших буферов: после возврата writer можно закрывать.
    /// CoreAudio не возвращается — захват бросаем: в writer он уже не попадёт, а следующей записи не мешает.
    func stop() {
        let recording = state.withLock { state in
            let recording = state.recording
            state.recording = nil
            return recording
        }
        recording?.watchdog.cancel()
        let stopped: Void? = recording.map(\.capture).flatMap { capture in
            Self.wait { done in capture.stop { done(()) } }
        }
        if let recording, stopped == nil {
            state.withLock { Self.abandon(recording.capture, in: &$0) }
            Self.log.error("mic: CoreAudio does not return, stopping without it")
        }
        running.store(false, ordering: .relaxed)
        let attempts = recording?.run?.end() ?? []
        // Барьер: всё, что устройство отдало до этой точки, уже в файле; опоздавшие буферы отбросит `accepting`.
        writeQueue.sync {
            accepting = false
            recording?.run?.reportStop(attempts, controlCompleted: stopped != nil)
        }
    }

    /// Входы звонилок с опроса CallActivityMonitor, с любого потока.
    func follow(callInputs inputs: [AudioObjectID]) {
        state.withLock { state in
            state.callInputs = inputs
            state.recording?.capture.follow(callInputs: inputs)
        }
    }

    // MARK: - Сторож

    /// На `watchQueue`, раз в секунду. Своя очередь: очередь захвата как раз и зависает.
    private func checkStall() {
        state.withLock { state in
            guard let recording = state.recording else { return }
            let now = AudioGetCurrentHostTime()
            let progress = recording.capture.progress
            let last = max(lastTapHostTime.load(ordering: .relaxed), progress.at)
            guard now > last, Double(now - last) >= Self.stallLimit * ticksPerSecond else { return }
            guard progress.busy else {
                recording.capture.recover()
                return
            }
            state.stuck.removeAll { !$0.progress.busy }
            guard state.stuck.count < Self.stuckLimit else { return }
            Self.log.error("mic: CoreAudio does not return, opening the microphone from scratch")
            var next = recording
            if let device = recording.capture.stuckDevice, !next.hung.insert(device).inserted {
                next.refused.insert(device)
            }
            Self.abandon(recording.capture, in: &state)
            next.capture = makeCapture(
                writer: recording.writer, run: recording.run, callInputs: state.callInputs,
                refused: next.refused)
            state.recording = next
            next.capture.start { result in
                if case .failure(let error) = result {
                    Self.log.error("mic: \(error.message, privacy: .public)")
                }
            }
        }
    }

    private static func abandon(_ capture: MicCapture, in state: inout State) {
        capture.abandon()
        state.stuck.append(capture)
    }

    private func makeCapture(
        writer: CAFWriter, run: MicDiagnosticSession?, callInputs: [AudioObjectID],
        refused: Set<AudioObjectID>
    ) -> MicCapture {
        MicCapture(
            inputs: inputs, writer: writer, run: run, callInputs: callInputs, refused: refused,
            nextGeneration: { [weak self] in self?.generation.add(1, ordering: .relaxed).newValue ?? 0 },
            receive: { [weak self] buffer, host, tap in self?.receive(buffer, hostTime: host, tap: tap) })
    }

    /// Поток IO: буфер приводим к формату файла здесь, пишем со своей очереди.
    private func receive(_ buffer: AVAudioPCMBuffer, hostTime: UInt64, tap: TapContext) {
        lastTapHostTime.store(AudioGetCurrentHostTime(), ordering: .relaxed)
        guard let owned = tap.own(buffer, hostTime: hostTime) else { return }
        writeQueue.async { [self] in write(owned, hostTime: hostTime, tap: tap) }
    }

    /// nil — `body` не ответил за `controlWaitLimit`.
    private static func wait<T: Sendable>(_ body: (@escaping @Sendable (T) -> Void) -> Void) -> T? {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<T?>(initialState: nil)
        body { value in
            result.withLock { $0 = value }
            done.signal()
        }
        return done.wait(timeout: .now() + controlWaitLimit) == .success ? result.withLock { $0 } : nil
    }

    // MARK: - Запись (writeQueue)

    func startAcceptingBuffers() {
        writeQueue.sync {
            accepting = true
            firstGeneration = generation.load(ordering: .relaxed) + 1
            expectedHostTime = 0
            windowSum = 0
            windowFrames = 0
            reportedWriteError = false
        }
    }

    func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64?, tap: TapContext) {
        tap.diagnostic?.output.observe(buffer, hostTime: hostTime ?? AudioGetCurrentHostTime())
        guard accepting, tap.generation >= firstGeneration else {
            tap.diagnostic?.rejected(buffer.frameLength)
            return
        }
        let writer = tap.writer
        do {
            // Дыра = host time буфера минус «где трек должен быть». Проверяем на первом буфере после открытия
            // устройства и на скачке времени: HAL ставит IO на паузу, пока другой клиент меняет устройство.
            // У первого буфера записи firstHostTime ещё 0 — паддить нечего.
            let jumped = hostTime.map { expectedHostTime != 0 && $0 > expectedHostTime + jumpTicks } ?? false
            if tap.generation != writtenGeneration || jumped {
                let first = firstHostTime.load(ordering: .acquiring)
                if first != 0, let hostTime {
                    let gap = PaddingMath.gapFrames(
                        startHostTime: first, framesWritten: writer.framesWritten, actualHostTime: hostTime,
                        sampleRate: writer.clientFormat.sampleRate, hostTicksPerSecond: ticksPerSecond)
                    if gap > 0 {
                        Self.log.notice("mic: gap, \(gap, privacy: .public) frames of silence")
                        let before = writer.framesWritten
                        defer { tap.diagnostic?.padded(writer.framesWritten - before) }
                        do {
                            try writer.writeSilence(frames: AVAudioFrameCount(clamping: gap))
                        } catch {
                            tap.diagnostic?.failedPadding()
                            throw error
                        }
                    }
                }
                writtenGeneration = tap.generation
            }
            let start = hostTime ?? AudioGetCurrentHostTime()
            if firstHostTime.load(ordering: .relaxed) == 0 {
                firstHostTime.store(start, ordering: .releasing)
                expectedHostTime = start
            }
            try tap.write(buffer, hostTime: hostTime)
            // Только после удачной записи: иначе потерянное при ошибке не считалось бы дырой.
            let length = Double(buffer.frameLength) / buffer.format.sampleRate * ticksPerSecond
            expectedHostTime = start + UInt64(length)
            lastWriteAt.store(AudioGetCurrentHostTime(), ordering: .relaxed)
            reportedWriteError = false
            measure(buffer)
        } catch {
            // Диск полон или writer закрыт — сообщаем один раз на сбой, а не на каждый буфер.
            if !reportedWriteError {
                Self.log.error("mic.caf: \(error.localizedDescription, privacy: .public)")
            }
            reportedWriteError = true
        }
    }

    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData?[0] else { return }
        var sum: Float = 0
        vDSP_svesq(data, 1, &sum, vDSP_Length(buffer.frameLength))
        windowSum += sum
        windowFrames += Int(buffer.frameLength)
        guard Double(windowFrames) >= buffer.format.sampleRate else { return }
        level.store((windowSum / Float(windowFrames)).squareRoot(), ordering: .relaxed)
        windowSum = 0
        windowFrames = 0
    }
}

/// Состояние одного открытия устройства, нужное потоку IO. Буферы приходят последовательно, поэтому
/// конвертер без замков; новое открытие — новый контекст.
final class TapContext: @unchecked Sendable {
    let generation: Int
    let writer: CAFWriter
    let diagnostic: MicDiagnosticAttempt?
    private let converter: AVAudioConverter?
    private let target: AVAudioFormat

    init(
        generation: Int, writer: CAFWriter, converter: AVAudioConverter?, target: AVAudioFormat,
        diagnostic: MicDiagnosticAttempt? = nil
    ) {
        self.generation = generation
        self.writer = writer
        self.converter = converter
        self.target = target
        self.diagnostic = diagnostic
        diagnostic?.tapOpened()
    }

    deinit { diagnostic?.tapClosed() }

    /// Буфер в формате writer'а, принадлежащий нам: тап может переиспользовать свою память.
    func own(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) -> AVAudioPCMBuffer? {
        diagnostic?.input.observe(buffer, hostTime: hostTime)
        let owned = makeOwned(buffer)
        if let owned {
            diagnostic?.converted(owned.frameLength)
        } else {
            diagnostic?.dropped(buffer.frameLength)
        }
        return owned
    }

    /// The attempt and the successful PCM writes are separate, even when no frame reached the file.
    func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64?) throws {
        diagnostic?.willWrite()
        do {
            try writer.write(buffer)
            diagnostic?.didWrite(buffer.frameLength, hostTime: hostTime ?? AudioGetCurrentHostTime())
        } catch {
            diagnostic?.failedWrite()
            throw error
        }
    }

    private func makeOwned(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer.owned() }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        // Блок ввода @Sendable: «уже отдали» храним в ящике, а не в локальной var.
        final class Fed: @unchecked Sendable { var done = false }
        let fed = Fed()
        var error: NSError?
        // .noDataNow, а не .endOfStream: хвост ресэмплера остаётся в конвертере и выйдет со следующим
        // буфером, а не теряется на каждом стыке.
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard !fed.done else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            fed.done = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }
}

extension AVAudioPCMBuffer {
    /// Копия в своей памяти: память буфера из IO-потока принадлежит HAL.
    func owned() -> AVAudioPCMBuffer? {
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength)
        else {
            return nil
        }
        output.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(output.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            if let src = from.mData, let dst = to.mData {
                memcpy(dst, src, Int(min(from.mDataByteSize, to.mDataByteSize)))
            }
        }
        return output
    }
}
