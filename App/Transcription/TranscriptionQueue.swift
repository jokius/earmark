import EarmarkCore
import Foundation
import os

/// Очередь транскрипции (§8.4): по одной задаче, старые первыми, каждая — отдельный процесс
/// `earmark transcribe <id> --now`. В процессе app whisper не крутится никогда: ggml на любом
/// assert делает abort(), а после whisper_free остаётся ~233 MB (§3.1). В удалённом режиме воркер
/// только отдаёт звук серверу и забирает результат, а локальная модель не нужна вовсе.
///
/// Источник правды — папки записей и meta.json, а не память: после перезапуска очередь
/// восстанавливается сканом `pendingTranscription()`. meta во всех случаях пишет сам воркер
/// (Task 22); очередь трогает её только в revert.
@MainActor
final class TranscriptionQueue {
    private struct Job {
        let id: String
        let force: Bool
        /// Место явного запроса до запуска; nil для автоматического бэклога.
        let requestIndex: Int?
        let needsLocalModel: Bool
        let folder: URL
        /// meta до запуска — для revert, если воркер убит сигналом и не вернул её сам.
        let before: RecordingMeta
        let process: Process
        /// Чтение вывода воркера: завершение разбираем только после него, иначе последняя строка — конверт
        /// ошибки — могла бы прийти позже terminationHandler и потеряться.
        let output: Task<Void, Never>
        /// Когда воркеру послан SIGTERM (вытеснение); nil — не вытеснялся.
        var preemptedAt: Date?
    }

    private struct Request {
        let id: String
        var force: Bool
    }

    /// SIGTERM → SIGKILL. VAD внутри whisper_full (b5130) abort-хука не имеет: ~6 с на час канала,
    /// ~30 с на 5 ч (M3 Pro), холодная компиляция Metal — ещё до 20 с. Раньше этого SIGKILL убил бы
    /// воркер, который и так выходит; запас — на Mac медленнее.
    private static let killGrace: TimeInterval = 90
    /// Пауза для задачи, которую сейчас трогать не надо, и период фонового скана.
    private static let pause: TimeInterval = 60

    private(set) var progress: TranscribeProgress?
    private(set) var pendingCount = 0
    /// Воркер ждёт сервер расшифровки (недоступен или не настроен) или его не нашёл doctor
    /// (remote_unreachable); снимается успешным прогоном, ответом сервера (remote_pending) или doctor.
    var remoteUnreachable = false
    var runningID: String? { running?.id }

    private let store: () -> RecordingStore
    private let config: () -> Config
    private let isRecording: () -> Bool
    /// Запись, которую ещё сводят, или ручная, по которой не ответили «какой проект?»: из бэклога её
    /// не берём, иначе расшифровка пошла бы не на тех языках и в папке, откуда запись сейчас уедет. И та,
    /// чей стрим ещё досылает звук на сервер расшифровки.
    private let isHeld: (String) -> Bool
    private let provisioner: ModelProvisioner
    private let worker: URL?
    private var running: Job?
    /// Явные запросы (`earmark transcribe <id>`) идут раньше бэклога, в порядке поступления.
    private var requests: [Request] = []
    /// Бэклог с диска перечитывается по поводу (старт, конец записи, конец задачи, модель) и раз
    /// в минуту: так находятся задачи, чей lock освободил чужой процесс (воркер, переживший
    /// выход app, ручной `earmark transcribe --now`).
    private var needsScan = true
    private var nextScan = Date.distantPast
    /// Есть работа, а модели нет: каждый тик зовём ensure(), он сам держит паузу после неудачи.
    private var waitingForModel = false
    /// Задачи, которые сейчас не надо трогать: lock занят чужим воркером, воркер упал.
    private var cooldown: [String: Date] = [:]
    private var lastWorkerError: String?
    /// Сервер не ответил воркеру: бэклог ждёт паузу целиком, а не перебирает записи по одной, каждая
    /// со своим таймаутом health. Явные запросы идут и в паузу.
    private var remoteRetryAt = Date.distantPast
    private var ticker: Task<Void, Never>?
    private let logger = Logger(subsystem: EarmarkPaths.bundleID, category: "transcription")

    init(
        store: @escaping () -> RecordingStore, config: @escaping () -> Config,
        isRecording: @escaping () -> Bool, isHeld: @escaping (String) -> Bool, provisioner: ModelProvisioner,
        worker: URL?
    ) {
        self.store = store
        self.config = config
        self.isRecording = isRecording
        self.isHeld = isHeld
        self.provisioner = provisioner
        self.worker = worker
    }

    /// Секундный опрос вместо подписок: вытеснение должно сработать, откуда бы ни стартовала
    /// запись (меню, IPC, календарь), а почти бесплатная проверка раз в секунду проще трёх хуков.
    /// Нагрев читается так же — подписка на thermalStateDidChangeNotification ничего бы не добавила.
    func start() {
        guard worker != nil else {
            logger.error("earmark CLI is missing from Contents/Helpers; transcription is idle")
            return
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func requestScan() {
        needsScan = true
    }

    /// `{queued: true, position}`; position — сколько задач впереди (0 — следующая или уже идёт).
    func enqueue(id: String, force: Bool) throws(EarmarkError) -> JSONValue {
        guard worker != nil else {
            throw EarmarkError.unavailable("earmark CLI is missing from Earmark.app/Contents/Helpers")
        }
        let folder: RecordingFolder?
        do {
            folder = try store().find(id: id)
        } catch {
            throw EarmarkError.operationFailed("cannot read recordings: \(error.localizedDescription)")
        }
        guard let folder else { throw EarmarkError.notFound("no recording with id \(id)") }
        // Пока есть manifest, запись идёт (D7): финализация пишет meta.json раньше, чем удаляет его.
        guard !folder.isRecording, let meta = folder.meta else {
            throw EarmarkError.busy("recording \(id) is still in progress")
        }
        if meta.status == .transcribed && !force {
            throw EarmarkError.invalidArguments(
                "recording \(id) is already transcribed; pass force to redo it")
        }
        // transcription_failed скан очереди не берёт (D36): без --force отвечаем ошибкой, а не молчим.
        if meta.status == .transcriptionFailed && !force {
            throw EarmarkError.invalidArguments(
                "recording \(id) failed transcription (\(meta.transcription.error ?? "no details")); "
                    + "pass force to retry")
        }
        // Уже идёт — это та же задача. Кроме --force поверх обычного прогона: он встаёт в очередь после
        // него, иначе молча потерялся бы, а каналы остались бы старыми.
        if let running, running.id == id, running.force || !force { return Self.queued(position: 0) }
        if let index = requests.firstIndex(where: { $0.id == id }) {
            requests[index].force = requests[index].force || force
        } else {
            requests.append(Request(id: id, force: force))
        }
        let ahead = requests.firstIndex { $0.id == id } ?? 0
        return Self.queued(position: ahead + (running == nil ? 0 : 1))
    }

    /// Выход из app. Без SIGTERM воркер умер бы от SIGPIPE на первом же прогрессе в закрытый pipe —
    /// и попытка была бы засчитана. Ждём его до 2 с, пока pipe ещё открыт: на SIGTERM он сам
    /// возвращает meta и выходит с 75 (Task 22). Не успел (VAD без abort-хука) — после SIGTERM он
    /// прогресс не пишет, дойдёт до проверки флага и вернёт meta уже без нас; SIGPIPE настигнет его
    /// только на конверте ошибки, когда meta уже возвращена. Исключение — отладочный
    /// EARMARK_WHISPER_LOG: лог whisper в закрытый pipe убьёт воркер раньше. revert здесь не нужен:
    /// за 2 с сигналом умирает только воркер, не успевший поставить обработчик, а он meta не трогал.
    func shutdown() {
        ticker?.cancel()
        guard let job = running else { return }
        job.process.terminate()
        let deadline = Date().addingTimeInterval(2)
        while job.process.isRunning && Date() < deadline { usleep(20_000) }
    }

    // MARK: - внутреннее

    private func tick(now: Date = .now) {
        let settings = config()
        let needsModel = !settings.remoteTranscriptionEnabled
        let blocked =
            !settings.transcriptionEnabled || (running?.needsLocalModel ?? needsModel) && isRecording()
        if let job = running {
            if let preemptedAt = job.preemptedAt {
                if now.timeIntervalSince(preemptedAt) >= Self.killGrace && job.process.isRunning {
                    logger.error("worker for \(job.id, privacy: .public) ignored SIGTERM, killing it")
                    kill(job.process.processIdentifier, SIGKILL)
                }
            } else if blocked {
                // Запись вытесняет локальный whisper: SIGSTOP оставил бы его модель в памяти.
                // Выключение расшифровки останавливает воркер в обоих режимах.
                running?.preemptedAt = now
                job.process.terminate()
            }
            return
        }
        // Нагрев (§8.4): при .serious и выше новые задачи не стартуют.
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        guard !blocked, !hot else { return }
        // Удалённый режим модель на маке не использует: её не ждём и не качаем.
        if waitingForModel && needsModel {
            // Работа могла исчезнуть (записи удалили): раз в минуту сверяемся, иначе после неудачной
            // загрузки 1.6 ГБ качались бы впустую — модель нужна, только когда есть что расшифровать (§8.2).
            if now >= nextScan, nextRequest(now: now) == nil {
                waitingForModel = false
                return
            }
            // Готовая модель → onReady → requestScan; неудача → ensure() сам выждет 10 минут.
            provisioner.ensure(now: now)
            guard provisioner.isReady else { return }
            waitingForModel = false
        }
        guard let next = nextRequest(now: now) else { return }
        guard !needsModel || provisioner.isReady else {
            // Пока модели нет, записи ждут в recorded и попыток не тратят (§8.2).
            waitingForModel = true
            return
        }
        launch(next, needsLocalModel: needsModel, now: now)
    }

    private func nextRequest(now: Date) -> Request? {
        if cooldown.values.contains(where: { $0 <= now }) {
            cooldown = cooldown.filter { $0.value > now }
            needsScan = true
        }
        if let request = requests.first(where: { cooldown[$0.id] == nil }) { return request }
        guard now >= remoteRetryAt, needsScan || now >= nextScan else { return nil }
        nextScan = now.addingTimeInterval(Self.pause)
        let pending: [RecordingFolder]
        do {
            pending = try store().pendingTranscription()
        } catch {
            logger.error("scan failed: \(error.localizedDescription, privacy: .public)")
            needsScan = false
            return nil
        }
        pendingCount = pending.count
        // Удержанные пропускаем только здесь: явный `earmark transcribe <id>` — решение человека.
        guard let id = pending.compactMap(\.id).first(where: { cooldown[$0] == nil && !isHeld($0) }) else {
            needsScan = false
            return nil
        }
        return Request(id: id, force: false)
    }

    private func launch(_ request: Request, needsLocalModel: Bool, now: Date) {
        guard let worker else { return }
        let found: RecordingFolder?
        do {
            found = try store().find(id: request.id)
        } catch {
            cooldown[request.id] = now.addingTimeInterval(Self.pause)
            return
        }
        // Записи нет (удалили) или она ещё пишется: явный запрос снимаем, скан её не вернёт.
        guard let folder = found, let meta = folder.meta, !folder.isRecording else {
            requests.removeAll { $0.id == request.id }
            return
        }
        let process = Process()
        process.executableURL = worker
        process.arguments = ["transcribe", request.id, "--now"] + (request.force ? ["--force"] : [])
        var environment = ProcessInfo.processInfo.environment
        environment[EarmarkPaths.queueWorkerVariable] = "1"
        // CLI перечитывает конфиг в своём процессе. Смена режима после launch не должна
        // запустить локальный whisper, пока запись защищена только от локального воркера.
        environment[EarmarkPaths.remoteOnlyWorkerVariable] = needsLocalModel ? nil : "1"
        process.environment = environment
        // .utility, а не .background: на .background загрузка модели и VAD медленнее вчетверо
        // (замер, §8.4). Выставляется строго до run(): после запуска свойство только для чтения.
        process.qualityOfService = .utility
        // stderr — в тот же pipe. Два FileHandle.bytes в одном процессе читаются по очереди (общий
        // ридер Foundation с блокирующим read(2)): stderr, молчащий до выхода, держал бы весь прогресс,
        // а лог whisper (EARMARK_WHISPER_LOG) забил бы непрочитанный pipe и остановил воркер (замер).
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let id = request.id
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            let reason = finished.terminationReason
            Task { @MainActor in
                // pipe закрывается со смертью воркера (Foundation закрывает наш конец записи после run).
                await self?.running?.output.value
                self?.finished(id: id, status: status, reason: reason)
            }
        }
        do {
            try process.run()
        } catch {
            logger.error("cannot launch worker: \(error.localizedDescription, privacy: .public)")
            cooldown[request.id] = now.addingTimeInterval(Self.pause)
            return
        }
        let requestIndex = requests.firstIndex { $0.id == id }
        if let requestIndex { requests.remove(at: requestIndex) }
        running = Job(
            id: id, force: request.force, requestIndex: requestIndex, needsLocalModel: needsLocalModel,
            folder: folder.url, before: meta,
            process: process,
            output: read(output.fileHandleForReading, id: id))
        progress = nil
        lastWorkerError = nil
        pendingCount = max(0, pendingCount - 1)
    }

    /// stdout и stderr воркера — один pipe: JSON-строки прогресса (TranscribeProgress), каждая одним
    /// write(2), и последней строкой конверт CLI (ошибка — из stderr); с EARMARK_WHISPER_LOG ещё лог
    /// whisper. Всё, что не прогресс, — кандидат в причину сбоя. Читаем до конца: непрочитанный pipe
    /// заполнился бы и остановил воркер.
    private func read(_ output: FileHandle, id: String) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await line in output.bytes.lines {
                    guard let self, self.running?.id == id else { continue }
                    let data = Data(line.utf8)
                    if let progress = try? EarmarkJSON.decoder.decode(TranscribeProgress.self, from: data) {
                        self.progress = progress
                    } else {
                        self.lastWorkerError = line
                    }
                }
            } catch {
                // Обрыв pipe значит, что воркер умер; итог разберёт terminationHandler.
                self?.logger.debug("worker output closed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func finished(id: String, status: Int32, reason: Process.TerminationReason) {
        guard let job = running, job.id == id else { return }
        running = nil
        progress = nil
        needsScan = true
        let done = reason == .exit && status == 0
        if job.preemptedAt != nil && !done {
            // Вытеснение (D37): на SIGTERM воркер выходит штатно с 75 interrupted, уже вернув meta
            // (Task 22); revert — только если его убил сигнал. Cooldown не ставим.
            if reason == .uncaughtSignal { revert(job) }
            restoreRequest(job)
            return
        }
        let later = Date().addingTimeInterval(Self.pause)
        switch (reason, status) {
        case (.exit, 0):
            logger.notice("transcribed \(id, privacy: .public)")
            remoteUnreachable = false
        case (.exit, 75):
            // Lock держит другой воркер (например, `earmark transcribe --now` руками) или воркер
            // прервали не мы (SIGINT, SIGHUP): meta он вернул сам. Явный запрос ждёт паузу и повторяется.
            cooldown[id] = later
            restoreRequest(job)
        case (.exit, 69):
            restoreRequest(job)
            // При смене режима следующий тик заново проверит захват и готовность локальной модели.
            if Self.workerError(lastWorkerError)?.code == EarmarkError.remoteWorkerModeChanged.code { return }
            // Модели нет, не читается config.json, сервер недоступен или потерял задание — environmental,
            // попытку воркер не засчитал (D36). Пауза защищает от запуска каждую секунду.
            cooldown[id] = later
            workerUnavailable(until: later)
        case (.exit, 65):
            // Битое аудио — permanent: обычно воркер уже записал transcription_failed (D36). Пауза
            // защитная (D37): отказ до захвата meta не трогает, и скан перезапускал бы задачу каждую секунду.
            cooldown[id] = later
            logger.error("transcription of \(id, privacy: .public) failed permanently")
        default:
            // Сбой whisper (1, retryable — D36), сигнал (abort в ggml) или неожиданный код. Попытка
            // засчитана при захвате, после третьей воркер сам поставит transcription_failed; пауза
            // не даёт крутить сбой подряд.
            cooldown[id] = later
            logger.error(
                "worker for \(id, privacy: .public) ended: reason \(reason.rawValue) status \(status) \(self.lastWorkerError ?? "", privacy: .public)"
            )
        }
    }

    private func restoreRequest(_ job: Job) {
        guard let index = job.requestIndex else { return }
        // Пока работает воркер, новые запросы только дописываются или усиливают уже ожидающие.
        // Если поверх обычного запуска поступил --force, объединяем его с отложенным запросом.
        var force = job.force
        if let newer = requests.firstIndex(where: { $0.id == job.id }) {
            force = requests.remove(at: newer).force || force
        }
        requests.insert(Request(id: job.id, force: force), at: index)
    }

    /// Вытесненный воркер убит сигналом и meta сам не вернул: SIGKILL после killGrace оставил её
    /// transcribing с засчитанной попыткой, а SIGTERM до установки обработчика (чтение конфига,
    /// locate) не дал ему даже захватить задачу. Возвращаем снимок до запуска — ровно как сам воркер
    /// на interrupted. Только под .transcribe.lock и только из transcribing: занятый lock — задачу
    /// держит другой процесс, и его засчитанную попытку трогать нельзя; нетронутая meta со снимком
    /// совпадает, и возврат ничего не меняет.
    private func revert(_ job: Job) {
        do {
            guard
                let lock = try FileLock.tryAcquire(
                    at: job.folder.appending(path: RecordingFiles.transcribeLock))
            else { return }
            defer { lock.release() }
            try store().updateMeta(in: job.folder) { meta in
                guard meta.status == .transcribing else { return }
                meta.status = job.before.status
                meta.transcription = job.before.transcription
            }
        } catch {
            logger.error("cannot revert preempted job: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// exit 69 в удалённом режиме: сервер недоступен (remote_failed) или не настроен — пауза всему бэклогу и
    /// remote_unreachable до успешного прогона; если сервер ответил, но потерял задание (remote_pending),
    /// флаг снимается, ждёт только эта запись. В локальном — нет ли модели.
    private func workerUnavailable(until later: Date) {
        guard config().remoteTranscriptionEnabled else {
            provisioner.refresh()
            return
        }
        guard let error = Self.workerError(lastWorkerError) else { return }
        if error.code == "remote_pending" {
            remoteUnreachable = false
            return
        }
        guard
            error.code == "remote_failed"
                || error.code == "unavailable" && error.message.hasPrefix(RemoteTranscription.waitingPrefix)
        else { return }
        remoteUnreachable = true
        remoteRetryAt = later
    }

    /// Ошибка из конверта CLI — последней строки воркера.
    private static func workerError(_ line: String?) -> (code: String, message: String)? {
        struct Envelope: Decodable {
            struct Failure: Decodable {
                let code: String
                let message: String
            }
            let error: Failure
        }
        return line.flatMap { try? JSONDecoder().decode(Envelope.self, from: Data($0.utf8)) }
            .map { ($0.error.code, $0.error.message) }
    }

    private static func queued(position: Int) -> JSONValue {
        .object(["queued": .bool(true), "position": .number(Double(position))])
    }
}
