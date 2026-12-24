// Copyright (c) 2026 Andrew Jones
// Copyright (c) 2026 Samat Galimov
// SPDX-License-Identifier: MIT
// Рестарт по уведомлениям и привязка к микрофону звонилки — из gsamat/amanu@fbccc13:
// Sources/amanu/Audio/MicRecorder.swift (MIT).
@preconcurrency import AVFoundation
import CoreAudio
import EarmarkAudio
import EarmarkCore
import Foundation
import Synchronization
import os

/// Один захват микрофона со своей очередью. CoreAudio умеет не вернуться из вызова часами, и снять такой вызов
/// нечем, поэтому очередь одноразовая: зависший захват MicRecorder бросает (`abandon`) и заводит новый.
final class MicCapture: @unchecked Sendable {
    /// Пачка уведомлений при переключении устройства — один рестарт.
    static let restartDebounce: TimeInterval = 0.5

    private static let log = Logger(subsystem: EarmarkPaths.bundleID, category: "mic")

    private let control = DispatchQueue(label: "com.konayre.earmark.mic")
    private let inputs: any MicInputs
    private let writer: CAFWriter
    private let run: MicDiagnosticSession?
    private let nextGeneration: @Sendable () -> Int
    private let receive: @Sendable (AVAudioPCMBuffer, UInt64, TapContext) -> Void

    private let dropped = Atomic<Bool>(false)
    /// Устройство, на котором идёт вызов: зависший захват о нём уже не расскажет. 0 — никакое.
    private let touching = Atomic<AudioObjectID>(0)
    /// Дошёл ли хоть один буфер с последнего открытия.
    private let heard = Atomic<Bool>(false)
    private let work = Mutex(Work())

    private struct Work {
        /// Сколько работ ждут или идут на `control`.
        var pending = 0
        /// Когда очередь в последний раз продвинулась: взяла первую работу или закончила очередную.
        var progress = AudioGetCurrentHostTime()
    }

    // Только на `control`.
    private var closed = false
    private var stream: (any MicStream)?
    /// Устройство и формат, на которых открыт `stream`.
    private var device: AudioObjectID?
    private var format: AVAudioFormat?
    private var unwatchDefault: (() -> Void)?
    private var pendingRestart: DispatchWorkItem?
    private var callInputs: [AudioObjectID]
    /// Микрофон звонилки, на котором держим запись; nil — системный default.
    private var wanted: AudioObjectID?
    private var settle = MicRoute.Settle()
    /// Не отдали звук в этой записи: берём их, только если не осталось других.
    private var refused: Set<AudioObjectID>
    /// Прошлое открытие `device` так и не дало ни одного буфера.
    private var struck: AudioObjectID?

    /// `receive` зовётся на потоке IO; `refused` — от прежних захватов той же записи.
    init(
        inputs: any MicInputs, writer: CAFWriter, run: MicDiagnosticSession?, callInputs: [AudioObjectID],
        refused: Set<AudioObjectID>, nextGeneration: @escaping @Sendable () -> Int,
        receive: @escaping @Sendable (AVAudioPCMBuffer, UInt64, TapContext) -> Void
    ) {
        self.inputs = inputs
        self.writer = writer
        self.run = run
        self.callInputs = callInputs
        self.refused = refused
        self.nextGeneration = nextGeneration
        self.receive = receive
    }

    // MARK: - С любого потока

    var isAbandoned: Bool { dropped.load(ordering: .acquiring) }
    /// Устройство зависшего вызова.
    var stuckDevice: AudioObjectID? {
        let device = touching.load(ordering: .acquiring)
        return device == 0 ? nil : device
    }

    /// Host time последнего продвижения очереди и ждёт ли она чего-то сейчас.
    var progress: (at: UInt64, busy: Bool) { work.withLock { ($0.progress, $0.pending > 0) } }

    /// Больше ничего в запись не отдаёт; вызов, если когда-нибудь вернётся, закроет за собой устройство.
    func abandon() { dropped.store(true, ordering: .releasing) }

    /// `done` не позовётся, если CoreAudio не вернётся.
    func start(done: @escaping @Sendable (Result<Void, EarmarkError>) -> Void) {
        perform { [self] in
            // Подписка до открытия: смена default во время него иначе потерялась бы.
            unwatchDefault = inputs.watchDefaultInput(on: control) { [weak self] in
                guard let self else { return }
                perform { self.defaultInputChanged() }
            }
            if unwatchDefault == nil { Self.log.error("mic: cannot watch the default input") }
            wanted = route()
            do throws(EarmarkError) {
                try openWithFallback(run?.begin(.attach))
                done(.success(()))
            } catch {
                done(.failure(error))
            }
        }
    }

    func stop(done: @escaping @Sendable () -> Void) {
        perform { [self] in
            let attempt = run?.begin(.stop)
            attempt?.stage(.stoppingEngine)
            tearDown()
            attempt?.stage(.stopped)
            run?.reportResult(attempt)
            done()
        }
    }

    /// Входы звонилок с опроса раз в секунду: переезд на микрофон звонилки, когда новый выбор устоялся.
    func follow(callInputs inputs: [AudioObjectID]) {
        perform { [self] in
            callInputs = inputs
            // nil — звонилка отпустила вход: остаёмся, где есть. Переключение внутри звонилки даёт пустой
            // опрос, и прыжок на default стоил бы двух рестартов.
            let choice = route()
            // Звонилка на том микрофоне, который уже пишем: закрепляем его, иначе смена default увела бы запись.
            if let choice, choice == device { wanted = choice }
            guard settle.observe(choice, current: device), let target = choice else { return }
            wanted = target
            scheduleRestart(reason: "call app moved to \(describe(target))")
        }
    }

    /// Звука нет дольше `MicRecorder.stallLimit`, хотя устройство открыто: открываем заново, а если и прошлое
    /// открытие ничего не дало — уходим на другое.
    func recover() {
        perform { [self] in
            if heard.load(ordering: .relaxed) {
                struck = nil
            } else if let device {
                if struck == device { refuse(device, because: "no audio after reopening") }
                struck = device
            }
            reopen(reason: "no audio", isRecovery: true)
        }
    }

    // MARK: - На `control`

    private func perform(_ body: @escaping @Sendable () -> Void) {
        work.withLock {
            if $0.pending == 0 { $0.progress = AudioGetCurrentHostTime() }
            $0.pending += 1
        }
        control.async { [self] in
            if !closed, !isAbandoned { body() }
            // Захват бросили, пока вызов висел: устройство за ним закрываем здесь, больше некому.
            if isAbandoned { tearDown() }
            work.withLock {
                $0.pending -= 1
                $0.progress = AudioGetCurrentHostTime()
            }
        }
    }

    private func tearDown() {
        guard !closed else { return }
        closed = true
        pendingRestart?.cancel()
        pendingRestart = nil
        unwatchDefault?()
        unwatchDefault = nil
        closeStream()
    }

    private func closeStream() {
        touching.store(device ?? 0, ordering: .releasing)
        stream?.close()
        touching.store(0, ordering: .releasing)
        stream = nil
    }

    private func defaultInputChanged() {
        // Его только что выбрали: прошлый отказ этого устройства больше не довод.
        if let chosen = inputs.defaultInput() { refused.remove(chosen) }
        scheduleRestart(reason: "default input changed")
    }

    private func scheduleRestart(reason: String) {
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            perform { self.reopen(reason: reason, isRecovery: false) }
        }
        pendingRestart = work
        control.asyncAfter(deadline: .now() + Self.restartDebounce, execute: work)
    }

    /// Какой микрофон держит звонилка, без отказавших; nil — никакого.
    private func route() -> AudioObjectID? {
        MicRoute.choose(
            callInputs: callInputs.filter { !refused.contains($0) }, current: device,
            systemDefault: inputs.defaultInput())
    }

    /// Микрофон звонилки, иначе default, иначе встроенный. Отказали все — начинаем круг заново.
    private func target() -> AudioObjectID? {
        let candidates = [wanted, inputs.defaultInput(), inputs.builtInInput()].compactMap(\.self)
        if let next = candidates.first(where: { !refused.contains($0) }) { return next }
        refused = []
        return candidates.first
    }

    private func reopen(reason: String, isRecovery: Bool) {
        let target = target()
        // Уведомление ещё не значит, что звук пропал: лишний рестарт дал бы дыру.
        if !isRecovery, stream != nil, let target, target == device, inputs.format(of: target) == format,
            heard.load(ordering: .relaxed)
        {
            Self.log.notice("mic: \(reason, privacy: .public), nothing to change")
            return
        }
        Self.log.notice("mic: reopening (\(reason, privacy: .public))")
        do throws(EarmarkError) {
            closeStream()
            let attempt = run?.begin(isRecovery ? .retry : .move)
            // Сразу после уведомления устройство часто ещё поднимается (BT-гарнитура сменила профиль): первая
            // неудача — повод для новой попытки на нём же, её сделает сторож, а не отказ от него.
            if isRecovery { try openWithFallback(attempt) } else { try open(attempt) }
        } catch {
            Self.log.error("mic: reopening failed: \(error.message, privacy: .public)")
        }
    }

    /// Не открылся микрофон звонилки — сразу пробуем следующий.
    private func openWithFallback(_ attempt: MicDiagnosticAttempt?) throws(EarmarkError) {
        do throws(EarmarkError) {
            try open(attempt)
        } catch {
            guard let failed = device else { throw error }
            refuse(failed, because: error.message)
            guard target() != failed else { throw error }
            try open(run?.begin(.fallback))
        }
    }

    private func open(_ attempt: MicDiagnosticAttempt?) throws(EarmarkError) {
        defer {
            touching.store(0, ordering: .releasing)
            run?.reportResult(attempt)
        }
        attempt?.stage(.selectingRoute)
        device = nil
        guard let target = target() else {
            attempt?.stage(.noInput)
            throw .unavailable("no input device")
        }
        device = target
        touching.store(target, ordering: .releasing)
        heard.store(false, ordering: .relaxed)
        attempt?.stage(.readingFormat)
        guard let format = inputs.format(of: target) else {
            attempt?.stage(.noInput)
            throw .unavailable("no input device")
        }
        self.format = format
        attempt?.inputFormat(format)
        attempt?.stage(.installingTap)
        // Файл держит формат первой записи; устройство (48k USB, 16k HFP) приводим к нему.
        var converter: AVAudioConverter?
        if format != writer.clientFormat {
            converter = AVAudioConverter(from: format, to: writer.clientFormat)
            guard converter != nil else {
                attempt?.stage(.tapFailed)
                throw .operationFailed("no converter from \(format) to \(writer.clientFormat)")
            }
        }
        let generation = nextGeneration()
        attempt?.tapInstalled(
            generation: generation, format: format, writer: writer.clientFormat, converts: converter != nil)
        let tap = TapContext(
            generation: generation, writer: writer, converter: converter, target: writer.clientFormat,
            diagnostic: attempt)
        run?.activateTap(attempt)
        stream = try inputs.open(
            target, format: format, attempt: attempt,
            receive: { [weak self] buffer, host in
                guard let self, !isAbandoned else { return }
                heard.store(true, ordering: .relaxed)
                receive(buffer, host, tap)
            },
            formatChanged: { [weak self] in
                guard let self else { return }
                perform { self.formatChanged() }
            })
        attempt?.stage(.describingDevice)
        let source = target == wanted ? "call app" : "default"
        Self.log.notice(
            """
            mic: device \(self.describe(target), privacy: .public) (\(source, privacy: .public)), \
            \(format.sampleRate, privacy: .public) Hz
            """)
        attempt?.stage(.started)
    }

    /// Поток уже замолчал сам. `heard` снимаем, чтобы вернувшаяся прежняя частота не сошла за живой поток.
    private func formatChanged() {
        heard.store(false, ordering: .relaxed)
        scheduleRestart(reason: "device format changed")
    }

    private func refuse(_ device: AudioObjectID, because reason: String) {
        refused.insert(device)
        if wanted == device { wanted = nil }
        Self.log.warning(
            "mic: giving up on \(self.describe(device), privacy: .public) (\(reason, privacy: .public))")
    }

    /// «Имя (id)» для логов.
    private func describe(_ device: AudioObjectID) -> String { "\(inputs.name(of: device)) (\(device))" }
}
