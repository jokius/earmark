import EarmarkCore
import Foundation
import os

/// Внутрипроцессный диспетчер app. Сигнал от воркера ускоряет запуск, локальный обход восстанавливает
/// незавершённые попытки при старте, после сна и при потере сигнала.
@MainActor
final class TranscriptHookService {
    private var observer: (any NSObjectProtocol)?
    private var worker: Task<Void, Never>?
    private var retry: Task<Void, Never>?

    func start() {
        let (wakes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observer = DistributedNotificationCenter.default().addObserver(
            forName: TranscriptPublication.didPublish, object: nil, queue: nil
        ) { _ in signal.yield(()) }
        worker = Task.detached(priority: .utility) {
            let dispatcher = TranscriptHookDispatcher()
            let config = ConfigStore()
            let logger = Logger(subsystem: EarmarkPaths.bundleID, category: "transcript-hooks")
            for await _ in wakes {
                do {
                    let recordings = RecordingStore(root: try config.load().recordingsDir)
                    let result = try await dispatcher.dispatch(recordings: recordings)
                    if result.failed > 0 { logger.error("Orca transcript wakes failed: \(result.failed)") }
                } catch {
                    logger.debug("transcript hook scan did not complete")
                }
            }
        }
        retry = Task {
            defer { signal.finish() }
            while !Task.isCancelled {
                signal.yield(())
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    func stop() {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        retry?.cancel()
        worker?.cancel()
    }
}
