import Darwin
import Foundation
import Testing
@testable import EasyMacTool

@Suite("P2 performance and boundary regressions")
struct P2RegressionTests {
    @Test func concurrentSavesPreserveExistingFileAndUseDistinctNames() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("Capture.compressed.png")
        let original = Data("original".utf8)
        let first = try SaveDestination.save(to: destination) { try original.write(to: $0) }
        #expect(first == destination)

        let saved = try await withThrowingTaskGroup(of: URL.self) { group in
            for index in 0..<4 {
                group.addTask {
                    try SaveDestination.save(to: destination) { try Data([UInt8(index)]).write(to: $0) }
                }
            }
            var urls: [URL] = []
            for try await url in group { urls.append(url) }
            return Set(urls)
        }
        #expect(saved.count == 4)
        #expect(saved.contains(directory.appendingPathComponent("Capture 2.compressed.png")))
        #expect(try Data(contentsOf: destination) == original)
        let payloads = try saved.map { try Data(contentsOf: $0) }
        #expect(Set(payloads) == Set((0..<4).map { Data([UInt8($0)]) }))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 5)
    }

    @Test func failedReplacementPreservesManualDestinationAndCleansStaging() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("Recording.mp4")
        let original = Data("old recording".utf8)
        _ = try SaveDestination.save(to: destination) { try original.write(to: $0) }

        #expect(throws: CocoaError.self) {
            try SaveDestination.save(to: destination, replacing: true) {
                try Data("incomplete".utf8).write(to: $0)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(try Data(contentsOf: destination) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Recording.mp4"])

        let new = Data("new recording".utf8)
        _ = try SaveDestination.save(to: destination, replacing: true) { try new.write(to: $0) }
        #expect(try Data(contentsOf: destination) == new)
    }

    @Test func savingOverTheRecoveryFileKeepsTheSavedRecording() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Recording.mp4")
        let original = Data("recording".utf8)
        _ = try SaveDestination.save(to: source) { try original.write(to: $0) }

        let saved = try SaveDestination.save(to: source, replacing: true) {
            try FileManager.default.copyItem(at: source, to: $0)
        }
        SaveDestination.removeSource(source, afterSavingTo: saved)
        #expect(try Data(contentsOf: saved) == original)

        let copied = try SaveDestination.save(to: source) { try FileManager.default.copyItem(at: source, to: $0) }
        SaveDestination.removeSource(source, afterSavingTo: copied)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: copied) == original)
    }

    @Test func failedGIFExportPreservesSourceAndExistingDestination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("Recording.mp4")
        let destination = directory.appendingPathComponent("Recording.gif")
        let invalidVideo = Data("invalid video".utf8)
        let oldGIF = Data("existing GIF".utf8)
        try invalidVideo.write(to: source)
        try oldGIF.write(to: destination)
        await #expect(throws: (any Error).self) {
            try await RecordingExporter.exportGIF(from: source, to: destination)
        }
        #expect(try Data(contentsOf: source) == invalidVideo)
        #expect(try Data(contentsOf: destination) == oldGIF)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == ["Recording.mp4", "Recording.gif"])
    }

    @MainActor @Test func metricReorderingNormalizesAndPersistsHiddenMetrics() throws {
        let moved = try #require(MenuBarMetric.moving(.memory, to: .cpu, in: ["cpu", "unknown", "cpu", "fanSpeed"]))
        #expect(MenuBarMetric.ordered(using: moved).first == .memory)
        #expect(Set(moved) == Set(MenuBarMetric.allCases.map(\.rawValue)))
        let visible = MenuBarMetric.ordered(using: moved).filter { $0 == .memory || $0 == .cpu }
        #expect(visible == [.memory, .cpu])
        let movedBack = try #require(MenuBarMetric.moving(.memory, to: .cpu, in: moved))
        #expect(MenuBarMetric.ordered(using: movedBack).prefix(2) == [.cpu, .memory])

        let suite = "EasyMacTool.metric-order.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.menuBarMetricOrder = moved
        settings.menuBarMetrics[MenuBarMetric.memory.settingsKey] = false
        settings.flushForTermination()
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.menuBarMetricOrder == moved)
        reloaded.menuBarMetrics[MenuBarMetric.memory.settingsKey] = true
        reloaded.flushForTermination()
        #expect(AppSettings(defaults: defaults).menuBarMetricOrder == moved)
    }

    @Test func processPathIndexUsesNearestEnclosingApplication() {
        let index = ProcessPathOwnerIndex([
            (prefix: "/Applications/Editor.app/", pid: pid_t(10)),
            (prefix: "/Applications/Editor.app/Contents/PlugIns/Preview.app/", pid: pid_t(20)),
        ])

        #expect(index.ownerPID(for: "/Applications/Editor.app/Contents/MacOS/Editor") == 10)
        #expect(index.ownerPID(for: "/Applications/Editor.app/Contents/Frameworks/Helper") == 10)
        #expect(index.ownerPID(for: "/Applications/Editor.app/Contents/PlugIns/Preview.app/Contents/MacOS/Preview") == 20)
        #expect(index.ownerPID(for: "/Applications/Other.app/Contents/MacOS/Other") == nil)
        #expect(index.ownerPID(for: "Applications/Editor.app/Contents/MacOS/Editor") == nil)
    }

    @Test func compactByteFormattingHandlesRoundingAcrossUnitBoundaries() {
        #expect(MetricFormat.bytesPerSecCompact(1023.4) == "1023B")
        #expect(MetricFormat.bytesPerSecCompact(1023.5) == "1.0K")
        #expect(MetricFormat.bytesPerSecCompact(1023.9) == "1.0K")
        #expect(MetricFormat.bytesPerSecCompact(1024 * 1023.5) == "1.0M")
    }

    @Test func multiDigitAppleSiliconNameDoesNotMasqueradeAsM1() {
        #expect(TemperatureSensorSelector.platform(brandString: "Apple M1") == .appleM1Family)
        #expect(TemperatureSensorSelector.platform(brandString: "Apple M1 Pro") == .appleM1Family)
        #expect(TemperatureSensorSelector.platform(brandString: "Apple M10") == .generic)
    }

    @Test func temperatureStabilizationHonorsBoundsAndExpiresCachedValues() {
        var cache: CachedSensorReading?
        #expect(TemperatureSensorSelector.stabilizedTemperature(
            1.0, cache: &cache, now: 0, maxAge: 10, minimum: 1
        ) == nil)
        #expect(TemperatureSensorSelector.stabilizedTemperature(
            1.1, cache: &cache, now: 1, maxAge: 10, minimum: 1
        ) == 1.1)
        #expect(TemperatureSensorSelector.stabilizedTemperature(
            125, cache: &cache, now: 2, maxAge: 10, minimum: 1
        ) == 1.1)
        for second in 3...5 {
            _ = TemperatureSensorSelector.stabilizedTemperature(
                nil, cache: &cache, now: Double(second), maxAge: 10, minimum: 1
            )
        }
        #expect(TemperatureSensorSelector.stabilizedTemperature(
            nil, cache: &cache, now: 6, maxAge: 10, minimum: 1
        ) == nil)
    }

    @MainActor @Test func largeClipboardTextSearchIsCaseAndDiacriticInsensitive() {
        let text = String(repeating: "prefix ", count: 3_000) + "CAFÉ Needle"
        let item = ClipboardItem(kind: .text(text))
        #expect(item.matchesSearch("cafe needle"))
        #expect(!item.matchesSearch("missing value"))
    }

    @MainActor @Test func processMemorySamplingDoesNotTrapOnRusageBuffer() {
        let candidates = AppMemorySampler.captureCandidates()
        _ = AppMemorySampler.sample(candidates: Array(candidates.prefix(1)), limit: 1)
    }
}
