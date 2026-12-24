@preconcurrency import AVFoundation
import AppKit
import EarmarkAudio
import EarmarkCore
import Foundation
import Testing

@testable import EarmarkCapture

/// Плашка «какой проект?» висела с «Saving…», пока длинная запись сводилась: минута на 4 часа звука.
/// Тесты держат main actor, поэтому до первого await сведение кончиться не может, сколько бы ни длилось.
@MainActor
@Suite("Ответ о проекте, пока запись сохраняется", .serialized)
struct ProjectAnswerSavingTests {
    private let store: RecordingStore
    private let model: AppModel
    /// Целые секунды, как в meta.json: иначе одна из двух записей теста оказалась бы раньше другой.
    private let started = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded() - 60)

    init() throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("earmark-saving-tests-\(UUID().uuidString)")
        store = RecordingStore(root: home.appendingPathComponent("recordings"))
        var config = Config()
        _ = try config.set("recordings_dir", raw: store.root.path)
        let configStore = ConfigStore(url: home.appendingPathComponent("config.json"))
        try configStore.save(config)
        model = AppModel(configStore: configStore)
        model.startRecordingServices()
        // Законченная запись прямо перед этими: вопрос появляется и на маке без календарей.
        let previous = try store.createRecordingFolder(
            calendarFolder: nil, title: "Previous", startedAt: started - 60)
        try Data([0]).write(to: previous.appendingPathComponent(RecordingFiles.audio))
        let audio = AudioInfo(
            file: RecordingFiles.audio, codec: "aac", sampleRate: 48_000, channels: ["mic", "system"],
            micOffsetMs: 0)
        try store.writeMeta(
            RecordingMeta(
                id: "previous", status: .transcribed, trigger: .manual, title: "Previous",
                startedAt: started - 60, endedAt: started - 1, audio: audio, appVersion: "test"),
            in: previous)
    }

    @Test("плашка закрывается сразу, выбор применяется после сохранения, значок гаснет после последней")
    func panelClosesWhileSaving() async throws {
        let first = try stop("first")
        let second = try stop("second")
        #expect(openPanels == 2)

        model.answerProject(id: "first", .move(nil))
        #expect(openPanels == 1)
        model.answerProject(id: "second", .move(nil))
        #expect(openPanels == 0)
        #expect(model.isSaving)

        _ = try await first.saving.value
        _ = try await second.saving.value
        #expect(!model.isSaving)
        #expect(!model.savingFailed)
        #expect(model.projectQuestions.isEmpty)
        for id in ["first", "second"] {
            let folder = try #require(try store.find(id: id))
            #expect(folder.meta?.calendar == nil)
            #expect(folder.url.deletingLastPathComponent().lastPathComponent == RecordingFiles.manualFolder)
        }
    }

    @Test("сбой сохранения после выбора виден и переживает старт следующей записи, звук на месте")
    func finalizeFailureStaysVisible() async throws {
        let recording = try stop("broken", readOnly: true)
        defer { chmod(recording.folder.path, 0o755) }
        model.answerProject(id: "broken", .move(nil))
        #expect(openPanels == 0)

        await #expect(throws: (any Error).self) { try await recording.saving.value }
        #expect(!model.isSaving)
        #expect(model.savingFailed)
        model.session.onStarted?()
        #expect(model.savingFailed)
        #expect(FileManager.default.fileExists(atPath: recording.folder.path + "/" + RecordingFiles.mic))
        #expect(try store.readManifest(in: recording.folder) != nil)
    }

    @Test("не вышло переложить запись — плашка возвращается с ошибкой, крестик её закрывает")
    func moveFailureReopensPanel() async throws {
        let recording = try stop("kept")
        model.answerProject(id: "kept", .move("no-such-calendar"))
        #expect(openPanels == 0)

        _ = try await recording.saving.value
        #expect(model.projectQuestions.first?.error != nil)
        let panel = try #require(panels.first)
        panel.performClose(nil)
        #expect(openPanels == 0)
        #expect(model.projectQuestions.isEmpty)
        #expect(try store.find(id: "kept")?.meta?.calendar?.id == "demo")
    }

    private var panels: [NSWindow] { NSApp.windows.filter { $0 is NSPanel && $0.isVisible } }
    private var openPanels: Int { panels.count }

    /// Остановленная ручная запись календаря Demo: секунда тишины в обоих треках.
    private func stop(_ id: String, readOnly: Bool = false) throws
        -> (folder: URL, saving: Task<RecordingMeta?, any Error>)
    {
        let folder = try store.createRecordingFolder(calendarFolder: "Demo", title: id, startedAt: started)
        let manifest = RecordingManifest(
            pid: getpid(), startedAt: started, appVersion: "test", id: id, trigger: .manual, title: id,
            calendar: CalendarRef(id: "demo", title: "Demo"))
        try store.writeManifest(manifest, in: folder)
        for name in [RecordingFiles.mic, RecordingFiles.system] {
            try writeSilentCAF(folder.appendingPathComponent(name))
        }
        if readOnly { chmod(folder.path, 0o555) }
        let saving = model.session.finalize(
            folder: folder, manifest: manifest, micOffsetMs: 0, callApps: [], reason: .manual)
        return (folder, saving)
    }
}

private func writeSilentCAF(_ url: URL) throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let writer = try CAFWriter(url: url, format: format)
    try writer.writeSilence(frames: 48_000)
    try writer.close()
}
