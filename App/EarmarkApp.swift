import AppKit
import EarmarkCore
import SwiftUI
import os

@main
struct EarmarkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model)
        } label: {
            if delegate.model.session.isMicSilent {
                Image(nsImage: MenuIcon.micSilent)
                    .accessibilityLabel("Earmark is recording without the microphone")
            } else if delegate.model.session.isSystemLost {
                Image(nsImage: MenuIcon.systemLost)
                    .accessibilityLabel("Earmark is recording without the system audio")
            } else if delegate.model.showsRecordingIcon {
                Image(nsImage: MenuIcon.recording)
                    .accessibilityLabel("Earmark is recording")
            } else if delegate.model.isSaving {
                // Неподвижный символ: Reduce Motion соблюдён сам собой.
                Image(systemName: "arrow.triangle.2.circlepath")
                    .accessibilityLabel("Earmark is saving a recording")
            } else if delegate.model.savingFailed {
                Image(systemName: "exclamationmark.triangle")
                    .accessibilityLabel("Earmark could not save a recording")
            } else if let idle = NSImage(named: "MenuIdle") {
                Image(nsImage: idle)
                    .accessibilityLabel("Earmark")
            } else {
                Image(systemName: "ear")
                    .accessibilityLabel("Earmark")
            }
        }

        Settings {
            SettingsView(model: delegate.model)
        }
    }
}

/// Значок «идёт запись». .foregroundStyle(.red) и .symbolRenderingMode(.multicolor) в лейбле
/// MenuBarExtra молча превращают символ в template и он рисуется цветом строки меню (замерено на
/// 27.0.1). Цвет переживает только NSImage с isTemplate = false.
enum MenuIcon {
    @MainActor static let recording: NSImage = {
        if let glyph = NSImage(named: "MenuRecording") {
            // Рисуем в масштабе экрана, сохраняя прозрачность обеих версий глифа.
            let image = NSImage(size: glyph.size, flipped: false) { rect in
                glyph.draw(in: rect)
                NSColor.systemRed.setFill()
                rect.fill(using: .sourceIn)
                return true
            }
            image.isTemplate = false
            image.accessibilityDescription = "Earmark is recording"
            return image
        }

        return symbol("record.circle.fill", description: "Earmark is recording")
    }()

    @MainActor static let micSilent = symbol(
        "mic.slash.fill", description: "Earmark is recording without the microphone")

    @MainActor static let systemLost = symbol(
        "speaker.slash.fill", description: "Earmark is recording without the system audio")

    @MainActor private static func symbol(_ name: String, description: String) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
        let image =
            NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = false
        return image
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private let transcriptHooks = TranscriptHookService()
    private let logger = Logger(subsystem: EarmarkPaths.bundleID, category: "app")
    private var terminateSignal: (any DispatchSourceSignal)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Пара к «exiting» в applicationWillTerminate. Старт без неё в журнале — SIGKILL или падение:
        // их приложение не перехватит, и по-другому этого не увидеть.
        logger.notice("started, pid \(ProcessInfo.processInfo.processIdentifier)")
        if ProcessInfo.processInfo.environment["ORCA_PROVIDER_TREE"] != nil {
            logger.warning(
                "launched with ORCA_PROVIDER_TREE: Orca will SIGKILL Earmark when that agent chat closes")
        }
        // App, поднятый хостом тестов, не должен трогать конфиг, login item и тем более запись.
        guard !TestEnvironment.isRunningTests else {
            logger.notice("test environment: services are not started")
            return
        }
        // SIGTERM (`kill`, pkill в make install/uninstall) по умолчанию убивает процесс мимо
        // applicationWillTerminate: CAF записи не закрыты, а воркер транскрипции, которого никто
        // не остановил, тратит одну из трёх попыток. Переводим сигнал в обычный выход.
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [logger] in
            logger.notice("SIGTERM, exiting")
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        // Источник раньше SIG_IGN, как у воркера: сигнал в этом окне просто убьёт процесс, а не потеряется.
        source.resume()
        signal(SIGTERM, SIG_IGN)
        terminateSignal = source
        if let other = Self.otherInstance() {
            logger.notice("another instance is running (pid \(other.processIdentifier)), exiting")
            NSApp.terminate(nil)
            return
        }
        // Вторая линия single instance: сокет отвечает — значит, его держит живой экземпляр.
        guard model.startIPC() else {
            logger.notice("another instance is serving the socket, exiting")
            NSApp.terminate(nil)
            return
        }
        model.start()
        transcriptHooks.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        logger.notice("exiting, pid \(ProcessInfo.processInfo.processIdentifier)")
        transcriptHooks.stop()
        model.shutdown()
    }

    /// Второй экземпляр — второй владелец микрофона, tap и сокета: созвон разъехался бы на две
    /// половинки в двух папках. LaunchServices второй копии по тому же пути не запустит, но сборка
    /// из build/ (`make run`) и копия в /Applications — разные пути с одним bundle id.
    private static func otherInstance() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: EarmarkPaths.bundleID)
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
    }
}
