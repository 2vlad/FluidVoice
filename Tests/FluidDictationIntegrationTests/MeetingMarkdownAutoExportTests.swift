@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class MeetingMarkdownAutoExportTests: XCTestCase {
    private var directory = URL(fileURLWithPath: NSTemporaryDirectory())
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())
    private let sessionID = UUID(uuidString: "AB12CD34-0000-4000-8000-000000000001") ?? UUID()
    /// 2026-12-28 14:05 UTC
    private let startedAt = Date(timeIntervalSince1970: 1_798_466_700)

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingMarkdownAutoExportTests-\(UUID().uuidString)", isDirectory: true)
        self.root = self.directory.appendingPathComponent("FluidVoice Meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    // MARK: - File name

    func testPathUsesLocalStartTimeAndTheMeetingID() throws {
        let almaty = try XCTUnwrap(TimeZone(identifier: "Asia/Almaty"))
        XCTAssertEqual(
            MeetingMarkdownExportFile.relativePath(sessionID: self.sessionID, startedAt: self.startedAt, timeZone: almaty),
            "2026-12/2026-12-28-1905-ab12cd34.md"
        )
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let newYearInAlmaty = Date(timeIntervalSince1970: 1_798_743_600)
        XCTAssertEqual(
            MeetingMarkdownExportFile.relativePath(sessionID: self.sessionID, startedAt: newYearInAlmaty, timeZone: utc),
            "2026-12/2026-12-31-1900-ab12cd34.md"
        )
        XCTAssertEqual(
            MeetingMarkdownExportFile.relativePath(sessionID: self.sessionID, startedAt: newYearInAlmaty, timeZone: almaty),
            "2027-01/2027-01-01-0000-ab12cd34.md"
        )
    }

    func testFileIsFoundAfterTheTimeZoneChanged() throws {
        let almaty = try XCTUnwrap(TimeZone(identifier: "Asia/Almaty"))
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let newYearInAlmaty = Date(timeIntervalSince1970: 1_798_743_600)
        let url = self.root.appendingPathComponent(
            MeetingMarkdownExportFile.relativePath(sessionID: self.sessionID, startedAt: newYearInAlmaty, timeZone: almaty)
        )
        try MeetingMarkdownExportFile.write("one", to: url, root: self.root)
        let found = MeetingMarkdownExportFile.existing(sessionID: self.sessionID, startedAt: newYearInAlmaty, in: self.root, timeZone: utc)
        XCTAssertEqual(found?.lastPathComponent, url.lastPathComponent)
        XCTAssertNil(MeetingMarkdownExportFile.existing(sessionID: UUID(), startedAt: newYearInAlmaty, in: self.root, timeZone: utc))
    }

    // MARK: - Writing

    func testWriteReplacesTheWholeFileAndLeavesNothingElseBehind() throws {
        let url = self.root.appendingPathComponent("2026-12/meeting.md")
        try MeetingMarkdownExportFile.write(String(repeating: "long text ", count: 500), to: url, root: self.root)
        try MeetingMarkdownExportFile.write("short", to: url, root: self.root)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "short")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["meeting.md"])
        let permissions = try FileManager.default.attributesOfItem(atPath: self.root.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)
    }

    func testUnchangedTextDoesNotTouchTheFile() throws {
        let url = self.root.appendingPathComponent("2026-12/meeting.md")
        try MeetingMarkdownExportFile.write("same", to: url, root: self.root)
        let old = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        try MeetingMarkdownExportFile.write("same", to: url, root: self.root)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, old)
    }

    // MARK: - Meetings

    func testCompletedMeetingIsSavedAndLaterEditsUpdateTheSameFile() async throws {
        let exporter = self.exporter()
        var session = self.session(duration: 60)
        exporter.meetingCompleted(session)
        session.title = "Планирование"
        exporter.meetingChanged(session)
        await exporter.waitUntilIdle()

        let files = self.files()
        XCTAssertEqual(files.count, 1)
        let text = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertEqual(text, MeetingTranscriptExporter.markdown(for: session))
        XCTAssertTrue(text.hasPrefix("# Планирование\n"))
    }

    func testShortAndUnfinishedRecordingsAreSkipped() async {
        let exporter = self.exporter()
        exporter.meetingCompleted(self.session(duration: 59.9))
        var interrupted = self.session(duration: 600)
        interrupted.state = .interrupted
        exporter.meetingCompleted(interrupted)
        await exporter.waitUntilIdle()
        XCTAssertEqual(self.files(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.root.path))
    }

    func testNothingIsSavedWhileTurnedOff() async {
        let exporter = MeetingMarkdownAutoExporter(root: self.root, store: self.store(), isEnabled: { false })
        exporter.meetingCompleted(self.session(duration: 600))
        await exporter.waitUntilIdle()
        XCTAssertEqual(self.files(), [])
    }

    func testEditingAMeetingWithoutACopyDoesNotCreateOne() async throws {
        let exporter = self.exporter()
        let session = self.session(duration: 600)
        exporter.meetingChanged(session)
        await exporter.waitUntilIdle()
        XCTAssertEqual(self.files(), [])

        exporter.meetingCompleted(session)
        await exporter.waitUntilIdle()
        try FileManager.default.removeItem(at: XCTUnwrap(self.files().first))
        exporter.meetingChanged(session)
        await exporter.waitUntilIdle()
        XCTAssertEqual(self.files(), [], "A copy the user deleted stays deleted")
    }

    func testSummaryIsAddedToTheSameFile() async throws {
        let store = self.store()
        let exporter = MeetingMarkdownAutoExporter(root: self.root, store: store, isEnabled: { true })
        let session = self.session(duration: 600)
        try await store.create(session)
        exporter.meetingCompleted(session)

        let summary = MeetingSummaryController.SavedSummary(
            transcriptHash: MeetingSummaryInput.contentFingerprint(for: session),
            modelID: "model",
            text: "- Решили запускаться",
            providerID: "provider",
            transcriptHashVersion: MeetingSummaryController.SavedSummary.currentTranscriptHashVersion
        )
        let directory = try await store.sessionDirectory(for: session.id)
        try JSONEncoder().encode(summary).write(to: directory.appendingPathComponent("manual-summary-executive.json"))
        exporter.summarySaved(sessionID: session.id)
        await exporter.waitUntilIdle()

        let files = self.files()
        XCTAssertEqual(files.count, 1)
        let text = try String(contentsOf: XCTUnwrap(files.first), encoding: .utf8)
        XCTAssertTrue(text.contains("## Executive summary\n\n- Решили запускаться\n\n## Transcript"))
    }

    // MARK: - Helpers

    private func store() -> MeetingSessionStore {
        MeetingSessionStore(rootDirectory: self.directory.appendingPathComponent("Store", isDirectory: true))
    }

    private func exporter() -> MeetingMarkdownAutoExporter {
        MeetingMarkdownAutoExporter(root: self.root, store: self.store(), isEnabled: { true })
    }

    private func session(duration: TimeInterval) -> MeetingSession {
        let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .systemAudio,
                title: "Meeting",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")
            ),
            startedAt: self.startedAt,
            timebase: timebase
        )
        session.id = self.sessionID
        session.audioTracks = [MeetingAudioTrackKind.applicationAudio, .microphone].map { kind in
            MeetingAudioTrack(
                id: UUID(),
                kind: kind,
                sourceIdentifier: kind.rawValue,
                sourceDisplayName: "Source",
                format: nil,
                timebase: timebase,
                health: .waiting,
                chunks: []
            )
        }
        session.endedAt = self.startedAt.addingTimeInterval(duration)
        session.state = .completed
        return session
    }

    private func files() -> [URL] {
        let names = FileManager.default.enumerator(at: self.root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return names.filter { $0.pathExtension == "md" }
    }
}
