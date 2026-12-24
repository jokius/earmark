import Foundation
import Testing

@testable import EarmarkCLI

struct OpenAppEnvironmentTests {
    /// `open` отдаёт запущенному app окружение вызывающего. В чате агента Orca там ORCA_PROVIDER_TREE,
    /// а обёртка чата, закрывая его, убивает SIGKILL каждый процесс с этой меткой. Earmark, поднятый
    /// автозапуском CLI из такого чата, умирал бы вместе с чатом, в том числе посреди созвона.
    /// Пробный .app пишет своё окружение в файл. Контрольная переменная должна дойти: иначе метки
    /// не было бы и тогда, когда open вообще перестал передавать окружение.
    @Test func launchedAppDoesNotInheritOrcaChatTag() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("earmark-envprobe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("env.txt")
        let app = try makeProbeApp(in: dir, writingEnvironmentTo: output)

        var environment = ProcessInfo.processInfo.environment
        environment["ORCA_PROVIDER_TREE"] = "test-chat-tag"
        environment["EARMARK_ENVPROBE"] = "1"
        try IPCClient.open(["-g", app.path], environment: environment)

        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: output.path), Date() < deadline { usleep(100_000) }
        let lines = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
        #expect(lines.contains("EARMARK_ENVPROBE=1"))
        #expect(!lines.contains { $0.hasPrefix("ORCA_PROVIDER_TREE=") })
    }

    /// .app без окна и без значка в Dock: скрипт пишет окружение в файл и сразу выходит.
    /// Свой bundle id на запуск: иначе LaunchServices мог бы отдать запуск ещё живой прошлой пробе.
    private func makeProbeApp(in dir: URL, writingEnvironmentTo output: URL) throws -> URL {
        let app = dir.appendingPathComponent("EnvProbe.app")
        let executable = app.appendingPathComponent("Contents/MacOS/probe")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleExecutable": "probe",
            "CFBundleIdentifier": "dev.earmark.tests.envprobe.\(UUID().uuidString)",
            "CFBundlePackageType": "APPL",
            "LSUIElement": true,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        // Через .tmp и mv: тест не прочитает файл, записанный наполовину.
        let partial = "\(output.path).tmp"
        let script = "#!/bin/sh\n/usr/bin/env > '\(partial)' && mv '\(partial)' '\(output.path)'\n"
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }
}
