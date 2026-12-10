import EarmarkAudio
import EarmarkCore
import Foundation

/// Одна задача транскрипции записи (§8.3): lock → meta → каналы → слияние → файлы → meta.
///
/// Очередь — это сами папки записей: состояние в meta.json, а живость задачи — во flock на
/// <папка>/.transcribe.lock. Ядро снимает lock со смертью процесса, поэтому `transcribing` при
/// свободном lock'е — протухшая задача, и pid для этого не нужен.
public struct Transcriber: Sendable {
    typealias EngineFactory = @Sendable () async throws(EarmarkError) -> any SpeechEngine

    /// После стольких засчитанных неудач запись уходит в transcription_failed (§7.3).
    static let maxAttempts = 3
    /// Версия whisper.cpp + начало sha модели + версия параметров. Совпал — готовый канал
    /// не пересчитываем; сменилось хоть что-то — пересчитываем.
    static let fingerprint =
        "whisper-b5130|" + String(Models.largeV3Turbo.sha256.prefix(12)) + "|" + WhisperParams.version

    private let store: RecordingStore
    private let config: Config
    private let makeEngine: EngineFactory
    /// Сервер расшифровки (RemoteTranscriber.swift): каналы считает он, makeEngine не зовётся никогда.
    private let remote: (server: RemoteTranscriptionClient, wait: RemoteWait)?

    public init(store: RecordingStore, modelPath: URL, vadModelPath: URL, config: Config) {
        self.init(store: store, config: config) { () async throws(EarmarkError) -> any SpeechEngine in
            // Загрузка модели блокирует 1–2 с, а первый запуск нового бинаря ещё ~20 с компилирует
            // шейдеры Metal — не в кооперативном пуле.
            try await DedicatedThread.run("whisper load") { () throws(EarmarkError) -> WhisperEngine in
                try WhisperEngine(modelPath: modelPath, vadModelPath: vadModelPath)
            }
        }
    }

    init(
        store: RecordingStore, config: Config, makeEngine: @escaping EngineFactory,
        remote: (server: RemoteTranscriptionClient, wait: RemoteWait)? = nil
    ) {
        self.store = store
        self.config = config
        self.makeEngine = makeEngine
        self.remote = remote
    }

    /// Lock → meta(transcribing, attempts++) → каналы → PostFilter → merge → transcript.json/txt
    /// → meta(transcribed).
    ///
    /// Ошибки: busy — lock у другого процесса (meta не тронута); unavailable — нет модели/VAD или сервер
    /// расшифровки недоступен (попытка возвращается, в meta — "waiting for server: …"); interrupted — SIGTERM или вытеснение (попытка возвращается);
    /// bad_data — аудио не читается (сразу transcription_failed); остальное — operation_failed
    /// (transcription_failed после maxAttempts засчитанных неудач, раньше — обратно в recorded).
    public func run(
        folder: URL, force: Bool, progress: @escaping @Sendable (TranscribeProgress) -> Void,
        shouldAbort: @escaping @Sendable () -> Bool
    ) async throws(EarmarkError) -> Transcript {
        guard let lock = try Self.tryLock(folder) else {
            throw .busy("another process is already transcribing this recording")
        }
        var published = false
        defer {
            lock.release()
            if published {
                // Сервис читает meta под тем же lock. Сигнал отправляем после его снятия.
                DistributedNotificationCenter.default().postNotificationName(
                    TranscriptPublication.didPublish, object: nil, userInfo: nil, deliverImmediately: true)
            }
        }
        // Удалённый fingerprint известен только из ответа сервера: в meta он попадает с результатом.
        let before = try claim(folder, force: force, fingerprint: remote == nil ? Self.fingerprint : nil)
        let language = self.language(of: before)
        do throws(EarmarkError) {
            let channels: (mic: ChannelTranscript, system: ChannelTranscript)
            // Задача на сервере, которую после результата удалить: готовые файлы каналов её не трогают.
            var serverJob = false
            if let remote {
                let result = try await RemoteAttempt(
                    id: before.id, language: language, server: remote.server, shouldAbort: shouldAbort
                ).transcribe(folder, meta: before, force: force, wait: remote.wait, progress: progress)
                channels = result.channels
                serverJob = !result.reused
            } else {
                channels = try await transcribeChannels(
                    folder, force: force, language: language, progress: progress, shouldAbort: shouldAbort)
            }
            if shouldAbort() { throw .interrupted }
            let transcript = Transcript(
                recordingId: before.id, model: channels.mic.model, language: language,
                segments: TranscriptMerge.merge(mic: channels.mic, system: channels.system))
            let revision = try publish(transcript, in: folder)
            try update(folder) { meta in
                meta.status = .transcribed
                if meta.transcriptPublication == nil {
                    meta.transcriptPublication = TranscriptPublication(readyAt: .now)
                }
                meta.transcriptPublication?.revision = revision
                meta.transcription.attempts = 0
                meta.transcription.error = nil
                meta.transcription.errorKind = nil
                meta.transcription.fingerprint = channels.mic.fingerprint
            }
            // Результат уже на диске: задача на сервере больше не нужна, её сбой успех не отменяет.
            // Держим lock до DELETE, чтобы повтор не создал свежую задачу под тем же ID раньше очистки.
            if let remote, serverJob { try? await remote.server.delete(before.id) }
            published = true
            return transcript
        } catch {
            // Отмену и настоящую ошибку разом отдаём как отмену: незасчитанная попытка и exit 75
            // должны совпадать, поэтому флаг читаем один раз.
            let failure = shouldAbort() ? EarmarkError.interrupted : error
            recordFailure(failure, in: folder, restoring: before)
            throw failure
        }
    }

    // MARK: - шаги

    private static func tryLock(_ folder: URL) throws(EarmarkError) -> FileLock? {
        do {
            return try FileLock.tryAcquire(at: folder.appending(path: RecordingFiles.transcribeLock))
        } catch {
            throw .operationFailed("\(RecordingFiles.transcribeLock): \(error.localizedDescription)")
        }
    }

    /// Захват задачи: attempts++ сразу, так крэш посреди работы засчитается без лишнего кода.
    /// Возвращает meta до захвата: незасчитанная попытка возвращает из неё статус и блок transcription.
    /// fingerprint nil — не трогать (удалённый путь узнаёт его только из ответа сервера).
    private func claim(_ folder: URL, force: Bool, fingerprint: String?) throws(EarmarkError) -> RecordingMeta
    {
        guard let meta = try readMeta(folder) else {
            throw .notFound("\(folder.lastPathComponent) has no meta.json: the recording is not finished")
        }
        if !force && meta.transcription.attempts >= Self.maxAttempts {
            // Сюда приходят задачи, трижды оборвавшиеся крэшем (abort в ggml): без этой проверки
            // очередь гоняла бы их по кругу, каждый раз поднимая 1.6 GB модели.
            try update(folder) { meta in
                meta.status = .transcriptionFailed
                meta.transcription.errorKind = meta.transcription.errorKind ?? "retryable"
                meta.transcription.error =
                    meta.transcription.error ?? "the worker died \(Self.maxAttempts) times in a row"
            }
            throw .operationFailed(
                "attempts exhausted (\(meta.transcription.attempts)); "
                    + "retry with: earmark transcribe \(meta.id) --force")
        }
        try update(folder) { meta in
            if meta.status == .transcribed && meta.transcriptPublication == nil {
                meta.transcriptPublication = TranscriptPublication(readyAt: nil)
            }
            if force {
                meta.transcription.attempts = 0
                meta.transcription.error = nil
                meta.transcription.errorKind = nil
            }
            meta.status = .transcribing
            meta.transcription.attempts += 1
            if let fingerprint { meta.transcription.fingerprint = fingerprint }
            meta.transcription.language = language(of: meta)
        }
        return meta
    }

    /// Язык записи: свой у календаря, иначе глобальный (у ручной записи календаря нет).
    private func language(of meta: RecordingMeta) -> String {
        config.transcriptionLanguage(forCalendar: meta.calendar?.id)
    }

    /// Каналы по очереди: 0 — mic, 1 — system. Готовый канал (reusable) не пересчитываем (воркер мог
    /// упасть на втором канале). Модель грузим, только если хоть один канал нужно
    /// считать, и отпускаем вместе с этой функцией — до слияния.
    private func transcribeChannels(
        _ folder: URL, force: Bool, language: String,
        progress: @escaping @Sendable (TranscribeProgress) -> Void,
        shouldAbort: @escaping @Sendable () -> Bool
    ) async throws(EarmarkError) -> (mic: ChannelTranscript, system: ChannelTranscript) {
        var engine: (any SpeechEngine)?
        var done: [Channel: ChannelTranscript] = [:]
        for (index, channel) in [Channel.mic, .system].enumerated() {
            let url = folder.appending(
                path: channel == .mic ? RecordingFiles.transcriptMic : RecordingFiles.transcriptSystem)
            if !force, let existing = Self.reusable(url, fingerprint: Self.fingerprint, language: language) {
                done[channel] = existing
                continue
            }
            if shouldAbort() { throw .interrupted }
            // Декод раньше загрузки модели: битое аудио отсекаем, не поднимая 1.6 GB.
            let samples = try Self.extract(folder.appending(path: RecordingFiles.audio), channel: index)
            // Декод многочасовой записи и холодная компиляция Metal идут десятки секунд без abort:
            // флаг проверяем после каждого из них, а не только внутри whisper_full.
            if shouldAbort() { throw .interrupted }
            let active: any SpeechEngine
            if let engine {
                active = engine
            } else {
                active = try await makeEngine()
                engine = active
                if shouldAbort() { throw .interrupted }
            }
            let raw = try await active.transcribe(
                samples, params: .reference(language: language),
                progress: { progress(TranscribeProgress(channel: channel, percent: $0)) },
                shouldAbort: shouldAbort)
            let result = ChannelTranscript(
                channel: channel, model: Models.largeV3Turbo.name, language: language,
                fingerprint: Self.fingerprint, segments: PostFilter.apply(raw))
            try Self.writeJSON(result, to: url)
            done[channel] = result
        }
        guard let mic = done[.mic], let system = done[.system] else {
            throw .operationFailed("transcript channels are missing")
        }
        return (mic, system)
    }

    /// Готовый файл канала, который не пересчитываем: тот же fingerprint и язык записи. Язык в fingerprint
    /// не входит (D4), поэтому сверяем его отдельно: иначе после смены языка в конфиге старый канал
    /// выдавался бы за новый язык.
    static func reusable(_ url: URL, fingerprint: String, language: String) -> ChannelTranscript? {
        guard let existing = try? decode(ChannelTranscript.self, at: url),
            existing.fingerprint == fingerprint, existing.language == language
        else { return nil }
        return existing
    }

    /// txt раньше json: потребители считают появление transcript.json сигналом «готово» (§7.3),
    /// и к этому моменту txt уже должен лежать рядом.
    private func publish(_ transcript: Transcript, in folder: URL) throws(EarmarkError) -> String {
        let text = TranscriptRender.text(transcript, labelMe: config.labelMe, labelThem: config.labelThem)
        let textData = Data(text.utf8)
        let url = folder.appending(path: RecordingFiles.transcript)
        let jsonData = try Self.encodeJSON(transcript, for: url)
        try Self.writeData(textData, to: folder.appending(path: RecordingFiles.transcriptText))
        try Self.writeData(jsonData, to: url)
        return TranscriptPublication.revision(json: jsonData, text: textData)
    }

    /// Сколько стоила неудача: вытеснение и environmental — ничего (статус и весь блок transcription —
    /// как до захвата, будто попытки не было: прерванный --force-повтор transcription_failed не должен
    /// стать recorded с обнулёнными attempts, иначе очередь молча возьмёт его снова; файлы каналов,
    /// записанные за попытку, остаются — их переиспользование проверяется по каждому файлу);
    /// остальное засчитано. Битое аудио (permanent) повтор не починит — сразу transcription_failed;
    /// сбой whisper (retryable) — после maxAttempts. Пишем best effort: если не вышло, meta останется
    /// `transcribing` при свободном lock'е — очередь сочтёт задачу протухшей.
    private func recordFailure(_ error: EarmarkError, in folder: URL, restoring previous: RecordingMeta) {
        let environmental = error.exitCode == ExitCode.unavailable.rawValue
        let notCounted = error.code == EarmarkError.interrupted.code || environmental
        let permanent = error.exitCode == ExitCode.badData.rawValue
        _ = try? store.updateMeta(in: folder) { meta in
            if notCounted {
                meta.transcription = previous.transcription
                meta.status = previous.status
                if environmental {
                    meta.transcription.errorKind = "environmental"
                    meta.transcription.error = error.message
                }
                return
            }
            meta.transcription.errorKind = permanent ? "permanent" : "retryable"
            meta.transcription.error = error.message
            let exhausted = meta.transcription.attempts >= Self.maxAttempts
            meta.status = permanent || exhausted ? .transcriptionFailed : .recorded
        }
    }

    // MARK: - ввод-вывод с типизированными ошибками

    /// Любая ошибка декода — EarmarkAudioError или NSError от AVAudioFile — значит битое аудио: bad_data.
    /// Текст — localizedDescription: у EarmarkAudioError английский errorDescription (Task 9, D21).
    static func extract(_ audio: URL, channel: Int) throws(EarmarkError) -> [Float] {
        do {
            return try ChannelExtractor.extract(from: audio, channel: channel)
        } catch {
            let reason = error.localizedDescription
            throw .badData("\(audio.lastPathComponent) is unreadable (channel \(channel)): \(reason)")
        }
    }

    /// Длина канала (16 kHz) по заголовку файла, без декода; ошибка — битое аудио, как у extract.
    static func length(_ audio: URL) throws(EarmarkError) -> Int {
        do {
            return try ChannelExtractor.length(of: audio)
        } catch {
            throw .badData("\(audio.lastPathComponent) is unreadable: \(error.localizedDescription)")
        }
    }

    private func readMeta(_ folder: URL) throws(EarmarkError) -> RecordingMeta? {
        do { return try store.readMeta(in: folder) } catch {
            throw .badData("meta.json: \(error.localizedDescription)")
        }
    }

    @discardableResult
    private func update(_ folder: URL, _ body: (inout RecordingMeta) -> Void) throws(EarmarkError)
        -> RecordingMeta
    {
        do {
            return try store.updateMeta(in: folder, body)
        } catch {
            throw .operationFailed("meta.json: \(error.localizedDescription)")
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        try EarmarkJSON.decoder.decode(T.self, from: Data(contentsOf: url))
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws(EarmarkError) {
        try writeData(encodeJSON(value, for: url), to: url)
    }

    private static func encodeJSON<T: Encodable>(_ value: T, for url: URL) throws(EarmarkError) -> Data {
        do {
            return try EarmarkJSON.encoder.encode(value)
        } catch {
            throw .operationFailed("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private static func writeData(_ data: Data, to url: URL) throws(EarmarkError) {
        do {
            try AtomicFile.write(data, to: url)
        } catch {
            throw .operationFailed("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
