import Foundation

// MARK: - Files

/// One readable file per meeting: `<YYYY-MM>/<YYYY-MM-DD>-<HHmm>-<id8>.md`. The name comes from the
/// start of the meeting and its ID, never from the title, so a new title does not make a new file.
nonisolated enum MeetingMarkdownExportFile {
    static func relativePath(sessionID: MeetingSessionID, startedAt: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM"
        let month = formatter.string(from: startedAt)
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "\(month)/\(formatter.string(from: startedAt))\(self.suffix(for: sessionID))"
    }

    /// The file this meeting already has. Its name holds local time, so a Mac that changed time zone
    /// since then must look for the ID instead of writing a second copy.
    static func existing(sessionID: MeetingSessionID, startedAt: Date, in root: URL, timeZone: TimeZone = .current) -> URL? {
        let expected = root.appendingPathComponent(self.relativePath(sessionID: sessionID, startedAt: startedAt, timeZone: timeZone), isDirectory: false)
        if FileManager.default.fileExists(atPath: expected.path) { return expected }
        let day: TimeInterval = 24 * 3600
        let months = Set([-day, 0, day].map { offset in
            root.appendingPathComponent(
                self.relativePath(sessionID: sessionID, startedAt: startedAt.addingTimeInterval(offset), timeZone: timeZone),
                isDirectory: false
            ).deletingLastPathComponent()
        })
        for month in months {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: month.path)) ?? []
            if let name = names.first(where: { $0.hasSuffix(self.suffix(for: sessionID)) }) {
                return month.appendingPathComponent(name, isDirectory: false)
            }
        }
        return nil
    }

    /// Replaces the file in one step, so a reader never sees half a transcript. Meetings are private:
    /// other accounts on this Mac cannot open the folder.
    static func write(_ markdown: String, to url: URL, root: URL) throws {
        let data = Data(markdown.utf8)
        if let current = try? Data(contentsOf: url), current == data { return }
        for directory in [root, url.deletingLastPathComponent()] where !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try data.write(to: url, options: .atomic)
    }

    private static func suffix(for sessionID: MeetingSessionID) -> String {
        "-\(sessionID.uuidString.prefix(8).lowercased()).md"
    }
}

// MARK: - Export

/// Keeps a Markdown copy of every finished meeting outside the app, where people and agents can
/// read it. The copy follows later edits; a copy the user deleted or moved stays gone.
@MainActor
final class MeetingMarkdownAutoExporter {
    /// Shorter recordings are mostly wrong numbers and microphone checks.
    static let minimumDurationSeconds: TimeInterval = 60

    private let root: URL
    private let store: any MeetingSessionStoring
    private let isEnabled: () -> Bool
    /// Exports of one meeting follow each other closely, and the last one must win.
    private var lastExport: Task<Void, Never>?

    init(
        root: URL = MeetingMarkdownAutoExporter.defaultRoot,
        store: any MeetingSessionStoring = MeetingSessionStore.shared,
        isEnabled: @escaping () -> Bool = { SettingsStore.shared.meetingAutoExportMarkdownEnabled }
    ) {
        self.root = root
        self.store = store
        self.isEnabled = isEnabled
    }

    nonisolated static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("FluidVoice Meetings", isDirectory: true)
    }

    /// Transcription finished, for the first time or again.
    func meetingCompleted(_ session: MeetingSession) {
        self.export(createsFile: true) { session }
    }

    /// The title, a speaker, a line or the notes of a saved meeting changed.
    func meetingChanged(_ session: MeetingSession) {
        self.export(createsFile: false) { session }
    }

    func summarySaved(sessionID: MeetingSessionID) {
        let store = self.store
        self.export(createsFile: false) { try? await store.loadTranscript(id: sessionID) }
    }

    /// For tests: everything asked for so far is on disk.
    func waitUntilIdle() async {
        await self.lastExport?.value
    }

    private func export(createsFile: Bool, session load: @escaping @Sendable () async -> MeetingSession?) {
        guard self.isEnabled() else { return }
        let root = self.root
        let store = self.store
        let previous = self.lastExport
        self.lastExport = Task.detached(priority: .utility) {
            await previous?.value
            guard let session = await load(), Self.isExportable(session) else { return }
            let known = MeetingMarkdownExportFile.existing(sessionID: session.id, startedAt: session.startedAt, in: root)
            guard createsFile || known != nil else { return }
            let url = known ?? root.appendingPathComponent(
                MeetingMarkdownExportFile.relativePath(sessionID: session.id, startedAt: session.startedAt),
                isDirectory: false
            )
            let directory = try? await store.existingSessionDirectory(for: session.id)
            let summaries = directory.map { MeetingSummaryController.SavedSummary.shown(in: $0, for: session) } ?? []
            do {
                try MeetingMarkdownExportFile.write(MeetingTranscriptExporter.markdown(for: session, summaries: summaries), to: url, root: root)
            } catch {
                DebugLogger.shared.log("Meeting \(session.id): Markdown copy was not saved: \(error)", level: .warning, source: "MeetingMarkdownExport")
            }
        }
    }

    nonisolated static func isExportable(_ session: MeetingSession) -> Bool {
        session.state == .completed && session.endedAt != nil && session.duration >= self.minimumDurationSeconds
    }
}
