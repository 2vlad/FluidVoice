import AppKit
import Foundation

// MARK: - Which apps hold calls

/// How far the audio of an app can be trusted to mean "a call": an app made for calls needs the
/// least proof, a browser a little more, and an app nobody listed here the most.
nonisolated enum CallAudioAppKind: Equatable {
    case callApp
    case browser
    case other

    /// How long the microphone and the sound must run together before a recording starts.
    var startDelaySeconds: TimeInterval {
        switch self {
        case .callApp: return 6
        case .browser: return 10
        case .other: return 20
        }
    }
}

nonisolated enum CallAudioAppCatalog {
    private static let callApps = MeetingAppRegistry.nativeBundleIdentifiers
        .union(MeetingAppRegistry.otherCallAppBundleIdentifiers)
        .union([
            "com.apple.mobilephone",
            "com.bitrixsoft.bitrix24desktop",
            "com.microsoft.SkypeForBusiness",
            "com.tdesktop.Telegram",
            "com.viber.osx",
            "com.webex.meetingmanager",
            "kontur.talk",
            "ru.bitrix.bitrix24desktop",
            "ru.yandex.Telemost",
            "ru.yandex.desktop.telemost",
        ])

    private static let browsers = MeetingAppRegistry.browserBundleIdentifiers.union([
        "ai.perplexity.comet",
        "app.zen-browser.zen",
        "com.duckduckgo.macos.browser",
        "com.kagi.kagimacOS",
        "com.openai.atlas",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
        "company.thebrowser.dia",
        "org.mozilla.firefox",
        "ru.yandex.desktop.yandex-browser",
    ])

    /// Apps that use the microphone and play sound without a call: this app, other dictation and
    /// meeting recorders, recording studios, audio routers and voice assistants.
    private static let neverCalls: Set<String> = [
        "ai.krisp.krispMac",
        "com.FluidApp.app",
        "com.ableton.live",
        "com.anthropic.claudefordesktop",
        "com.apple.QuickTimePlayerX",
        "com.apple.VoiceMemos",
        "com.apple.garageband10",
        "com.apple.logic10",
        "com.cockos.reaper",
        "com.electron.wispr-flow",
        "com.granola.app",
        "com.hyprnote.stable",
        "com.obsproject.obs-studio",
        "com.openai.chat",
        "com.openai.codex",
        "com.rogueamoeba.Loopback",
        "com.rogueamoeba.audiohijack",
        "com.superduper.superwhisper",
        "uk.vladisdoing.fluidvoice",
    ]

    /// System processes that run the audio of an app, by bundle ID or by executable name.
    private static let appsBehindSystemHelpers: [String: String] = [
        "avconferenced": "com.apple.FaceTime",
        "com.apple.avconferenced": "com.apple.FaceTime",
        "com.apple.webkit.gpu": "com.apple.Safari",
    ]

    private enum Listing {
        case kind(CallAudioAppKind)
        case neverCall
    }

    /// Audio processes report bundle IDs in whatever case the app was built with.
    private static let listings: [String: (bundleIdentifier: String, listing: Listing)] = {
        var listings: [String: (bundleIdentifier: String, listing: Listing)] = [:]
        for app in Self.callApps {
            listings[app.lowercased()] = (app, .kind(.callApp))
        }
        for app in Self.browsers {
            listings[app.lowercased()] = (app, .kind(.browser))
        }
        for app in Self.neverCalls {
            listings[app.lowercased()] = (app, .neverCall)
        }
        return listings
    }()

    static func kind(ofBundleIdentifier bundleIdentifier: String) -> CallAudioAppKind {
        guard case let .kind(kind) = self.listings[bundleIdentifier.lowercased()]?.listing else { return .other }
        return kind
    }

    static func isNeverACall(bundleIdentifier: String) -> Bool {
        guard case .neverCall = self.listings[bundleIdentifier.lowercased()]?.listing else { return false }
        return true
    }

    static func appBehindSystemHelper(_ name: String) -> String? {
        self.appsBehindSystemHelpers[name.lowercased()]
    }

    /// `com.tinyspeck.slackmacgap.helper` runs the audio of `com.tinyspeck.slackmacgap`, and a web
    /// app window such as Google Meet's runs inside its browser.
    static func listedApp(forHelper bundleIdentifier: String) -> String? {
        if let browser = MeetingAppRegistry.parentBrowser(ofWebApp: bundleIdentifier) { return browser }
        var identifier = Substring(bundleIdentifier.lowercased())
        while true {
            if let listed = self.listings[String(identifier)] { return listed.bundleIdentifier }
            guard let dot = identifier.lastIndex(of: ".") else { return nil }
            identifier = identifier[..<dot]
        }
    }
}

// MARK: - Who is using audio right now

/// One app and the audio all of its processes run together.
nonisolated struct CallAudioOwner: Equatable {
    var bundleIdentifier: String
    var processID: Int32
    var kind: CallAudioAppKind
    var isInputRunning: Bool
    var isOutputRunning: Bool
}

nonisolated enum CallAudioOwnerResolver {
    /// Owners by lowercased bundle ID. Processes that can never be a call are left out, so nothing
    /// later in the chain has to remember to ignore them.
    static func owners(
        in snapshot: AudioProcessActivitySnapshot,
        ownProcessID: Int32,
        excluding excludedBundleIdentifiers: Set<String>,
        bundleIdentifierOfApp: (String) -> String?
    ) -> [String: CallAudioOwner] {
        let excluded = Set(excludedBundleIdentifiers.map { $0.lowercased() })
        var owners: [String: CallAudioOwner] = [:]
        for process in snapshot.processes where process.processID != ownProcessID {
            guard let identifier = self.ownerIdentifier(of: process, bundleIdentifierOfApp: bundleIdentifierOfApp) else { continue }
            let key = identifier.lowercased()
            guard !excluded.contains(key), !CallAudioAppCatalog.isNeverACall(bundleIdentifier: key) else { continue }
            let known = owners[key]
            owners[key] = CallAudioOwner(
                bundleIdentifier: known?.bundleIdentifier ?? identifier,
                processID: known?.processID ?? process.processID,
                kind: CallAudioAppCatalog.kind(ofBundleIdentifier: key),
                isInputRunning: known?.isInputRunning == true || process.isInputRunning,
                isOutputRunning: known?.isOutputRunning == true || process.isOutputRunning
            )
        }
        return owners
    }

    /// Nil for a background tool or a system service nobody listed: `replayd` or `corespeechd` can
    /// hold the microphone and the sound for hours, and neither is ever a call.
    private static func ownerIdentifier(
        of process: AudioProcessDescriptor,
        bundleIdentifierOfApp: (String) -> String?
    ) -> String? {
        let executable = process.executablePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        for name in [process.bundleIdentifier, executable].compactMap(\.self) {
            if let app = CallAudioAppCatalog.appBehindSystemHelper(name) { return app }
        }
        // The outermost app bundle is what the user sees; helpers live inside it.
        let appPath = process.executablePath.flatMap(self.outermostAppPath)
        let identifier = appPath.flatMap(bundleIdentifierOfApp) ?? process.bundleIdentifier
        guard let identifier, !identifier.isEmpty else { return nil }
        if let listed = CallAudioAppCatalog.listedApp(forHelper: identifier) { return listed }
        guard let appPath, !appPath.hasPrefix("/System/") else { return nil }
        return identifier
    }

    static func outermostAppPath(_ executablePath: String) -> String? {
        guard let range = executablePath.range(of: ".app/") else { return nil }
        return String(executablePath[..<range.lowerBound]) + ".app"
    }
}

// MARK: - Recording control

/// Transcription that was stopped so a new call could be recorded, and the language it was using.
nonisolated struct InterruptedMeetingProcessing: Equatable {
    var sessionID: MeetingSessionID
    var languageCode: String?
}

nonisolated enum CallRecordingStartOutcome: Equatable {
    case started(MeetingSessionID)
    /// Something else holds the microphone or the recorder right now. Nothing is wrong.
    case busy
    case failed(String)
}

@MainActor
protocol CallRecordingControlling: AnyObject {
    var state: MeetingCoordinatorState { get }
    /// Whether a recording could start, apart from what the meeting recorder itself is doing.
    func preflightState() -> DetectionPreflightState
    func startRecording(bundleIdentifier: String, kind: CallAudioAppKind) async -> CallRecordingStartOutcome
    /// Returns at once. Transcription then runs for minutes and reports through `state`.
    func stopRecording(sessionID: MeetingSessionID)
    func interruptProcessing() async -> InterruptedMeetingProcessing?
    /// False when the recorder was busy and the same work should be offered again.
    func resumeProcessing(_ interrupted: InterruptedMeetingProcessing) async -> Bool
}

// MARK: - Automatic recording

/// Records every call without being asked: it starts when an app has held both the microphone and
/// the sound for a while, and stops when that app lets go of both.
///
/// It listens only to which processes run audio. Windows, tabs and the screen lock do not matter to
/// it, so a call keeps being recorded while the Mac is locked. `MeetingAutoDetector` still offers
/// recordings by hand when this is turned off or for apps the user left out.
@MainActor
final class CallAutoRecorder {
    /// Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    // MARK: - Tunables

    static let pollSeconds: TimeInterval = 2
    /// No microphone and no sound for this long means the call is over. Switching headphones or
    /// reconnecting stays under it.
    static let callEndSeconds: TimeInterval = 20
    /// A browser that keeps playing without the microphone is either a muted call or a video opened
    /// after it, and so is an app nobody listed. Only the user can tell, so ask, and stop when
    /// nobody answers.
    static let mutedSeconds: TimeInterval = 5 * 60
    /// The user stopped this call by hand. It is not recorded again until the app goes quiet.
    static let suppressionReleaseSeconds: TimeInterval = 15
    /// A browser can play music all day after the stopped call and never go quiet. A microphone that
    /// stayed off this long says the stopped call is over too.
    static let suppressionMicrophoneOffSeconds: TimeInterval = 10 * 60
    /// One failed query says nothing about the call. Failing for this long means the audio service
    /// stopped answering, and an unanswered question must not keep a recording running forever.
    static let unreadableSeconds: TimeInterval = 2 * 60
    static let forgetQuietAppSeconds: TimeInterval = 60
    static let retryAfterFailedStartSeconds: TimeInterval = 5
    /// The first failure gets one new attempt. A second one gives the call up.
    static let failureLimit = 2
    /// A recording that ran this long was fine, so a later failure starts counting from zero.
    static let healthyRecordingSeconds: TimeInterval = 5 * 60

    struct SetupRequest: Equatable {
        var bundleIdentifier: String
        var processID: Int32
        var kind: CallAudioAppKind
        var reason: DetectionSetupReason
    }

    /// A call is waiting for a permission or a device. Sent once per call.
    var onSetupNeeded: ((SetupRequest) -> Void)?
    /// The app went on playing without the microphone: ask whether the call is over.
    var onAskToStop: ((MeetingSessionID) -> Void)?
    var onAskToStopWithdrawn: (() -> Void)?

    private struct OwnerState {
        var owner: CallAudioOwner
        /// Both the microphone and the sound have been running since then.
        var callSince: Date?
        var microphoneOffSince: Date?
        /// Neither has been running since then.
        var quietSince: Date?
        /// Both ran together at some point and the app has not gone quiet since. A muted call is
        /// still this call.
        var wasInCall = false
        var isSuppressed = false
        var didAskForSetup = false
        var failures = 0
        var retryAfter: Date?

        /// What is remembered about one call must not leak into the next one.
        mutating func forgetCall() {
            self.wasInCall = false
            self.isSuppressed = false
            self.didAskForSetup = false
            self.failures = 0
            self.retryAfter = nil
        }
    }

    private struct Recording {
        var sessionID: MeetingSessionID
        var ownerKey: String
        var startedAt: Date
        var stopRequested = false
        var stoppedByUser = false
        var isAskingToStop = false
        /// The user answered "keep recording"; do not ask again until the microphone was used.
        var keepsRecordingMuted = false
    }

    private enum Phase {
        case watching
        case starting(stoppedByUser: Bool)
        case recording(Recording)
    }

    private let audio: any AudioProcessActivityProviding
    private let recorder: any CallRecordingControlling
    private let clock: any MeetingClockProviding
    private let isEnabled: () -> Bool
    private let excludedBundleIdentifiers: () -> Set<String>
    private let ownProcessID: Int32
    private let bundleIdentifierOfApp: (String) -> String?
    private let log: (String) -> Void

    private var phase = Phase.watching
    private var owners: [String: OwnerState] = [:]
    private var appBundleIdentifiers: [String: String] = [:]
    private var unreadableSince: Date?
    private var interruptedProcessing: [InterruptedMeetingProcessing] = []
    private var resumeTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    init(
        audio: any AudioProcessActivityProviding,
        recorder: any CallRecordingControlling,
        clock: any MeetingClockProviding,
        isEnabled: @escaping () -> Bool,
        excludedBundleIdentifiers: @escaping () -> Set<String> = { [] },
        ownProcessID: Int32 = ProcessInfo.processInfo.processIdentifier,
        bundleIdentifierOfApp: @escaping (String) -> String? = { Bundle(path: $0)?.bundleIdentifier },
        log: @escaping (String) -> Void = { DebugLogger.shared.log($0, source: "CallAutoRecorder") }
    ) {
        self.audio = audio
        self.recorder = recorder
        self.clock = clock
        self.isEnabled = isEnabled
        self.excludedBundleIdentifiers = excludedBundleIdentifiers
        self.ownProcessID = ownProcessID
        self.bundleIdentifierOfApp = bundleIdentifierOfApp
        self.log = log
    }

    // MARK: - Lifecycle

    func start() {
        guard self.pollTask == nil else { return }
        self.pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: UInt64(Self.pollSeconds * 1_000_000_000))
            }
        }
    }

    /// Leaves a running recording alone: the caller decides what happens to it.
    func stop() {
        self.pollTask?.cancel()
        self.pollTask = nil
        self.resumeTask?.cancel()
        self.resumeTask = nil
        self.withdrawQuestion()
        self.phase = .watching
        self.owners.removeAll()
        self.interruptedProcessing.removeAll()
    }

    // MARK: - What the rest of the app asks

    /// True from the moment a recording is being started for a call until it stops.
    var isRecordingAutomatically: Bool {
        switch self.phase {
        case .watching: return false
        case .starting: return true
        case let .recording(recording): return !recording.stopRequested && !recording.stoppedByUser
        }
    }

    /// Calls in this app are recorded without asking, so nothing else should offer to.
    func handles(bundleIdentifier: String) -> Bool {
        guard self.isEnabled() else { return false }
        let identifier = CallAudioAppCatalog.listedApp(forHelper: bundleIdentifier) ?? bundleIdentifier
        let excluded = Set(self.excludedBundleIdentifiers().map { $0.lowercased() })
        return !excluded.contains(identifier.lowercased()) && !CallAudioAppCatalog.isNeverACall(bundleIdentifier: identifier)
    }

    func isRecording(sessionID: MeetingSessionID) -> Bool {
        guard case let .recording(recording) = self.phase else { return false }
        return recording.sessionID == sessionID
    }

    func isAskingToStop(sessionID: MeetingSessionID) -> Bool {
        guard case let .recording(recording) = self.phase, recording.sessionID == sessionID else { return false }
        return recording.isAskingToStop && !recording.stopRequested
    }

    /// Nobody answered the question, or the user confirmed that the call is over.
    func stopAfterQuestion(sessionID: MeetingSessionID) {
        guard case let .recording(recording) = self.phase, self.isAskingToStop(sessionID: sessionID) else { return }
        self.requestStop(recording, reason: "muted-too-long")
    }

    func keepRecordingAfterQuestion(sessionID: MeetingSessionID) {
        guard case var .recording(recording) = self.phase, recording.sessionID == sessionID else { return }
        recording.isAskingToStop = false
        recording.keepsRecordingMuted = true
        self.phase = .recording(recording)
        self.log("keep-recording session=\(sessionID)")
    }

    /// Must see every state in order. A stop by hand and a broken capture can both be over before
    /// the next poll, and only `.stopping` tells them apart.
    func recordingStateChanged(to state: MeetingCoordinatorState) {
        switch state {
        case let .stopping(sessionID):
            switch self.phase {
            case .watching:
                // A recording the user started by hand. Stopping it means the same as stopping ours.
                self.suppressActiveCalls()
            case .starting:
                self.phase = .starting(stoppedByUser: true)
            case var .recording(recording):
                guard recording.sessionID == sessionID, !recording.stopRequested else { return }
                recording.stoppedByUser = true
                self.phase = .recording(recording)
            }
        case let .completed(sessionID):
            self.interruptedProcessing.removeAll { $0.sessionID == sessionID }
        case .idle, .preparing, .recording, .recordingDegraded, .processing, .interrupted, .failed:
            break
        }
    }

    // MARK: - Poll

    func tick() async {
        guard self.isEnabled() || self.isRecordingAutomatically else {
            self.owners.removeAll()
            self.phase = .watching
            self.resumeInterruptedProcessingIfQuiet()
            return
        }
        let snapshot = await self.audio.snapshot()
        guard !Task.isCancelled else { return }
        let now = self.clock.now()
        self.update(with: snapshot, at: now)

        switch self.phase {
        case .starting:
            return
        case let .recording(recording):
            self.follow(recording, at: now)
        case .watching:
            guard self.isEnabled() else { return }
            await self.startIfCallIsReady(at: now)
        }
    }

    private func update(with snapshot: AudioProcessActivitySnapshot, at now: Date) {
        let active = CallAudioOwnerResolver.owners(
            in: snapshot,
            ownProcessID: self.ownProcessID,
            excluding: self.excludedBundleIdentifiers(),
            bundleIdentifierOfApp: { self.cachedBundleIdentifier(ofApp: $0) }
        )
        // A failed query lists what it managed to read. An app it lists is running audio; an app it
        // does not list may be too, so only silence has to wait for a good answer.
        let silenceIsKnown: Bool
        if snapshot.queryState == .valid {
            self.unreadableSince = nil
            silenceIsKnown = true
        } else {
            let since = self.unreadableSince ?? now
            self.unreadableSince = since
            silenceIsKnown = now.timeIntervalSince(since) >= Self.unreadableSeconds
        }

        for (key, owner) in active {
            var state = self.owners[key] ?? OwnerState(owner: owner)
            state.owner = owner
            state.quietSince = nil
            if owner.isInputRunning {
                state.microphoneOffSince = nil
            } else if silenceIsKnown {
                state.microphoneOffSince = state.microphoneOffSince ?? now
            }
            if owner.isInputRunning, owner.isOutputRunning {
                state.callSince = state.callSince ?? now
                state.wasInCall = true
            } else if silenceIsKnown {
                state.callSince = nil
            }
            self.owners[key] = state
        }
        if silenceIsKnown {
            for (key, known) in self.owners where active[key] == nil {
                var state = known
                state.owner.isInputRunning = false
                state.owner.isOutputRunning = false
                state.callSince = nil
                state.microphoneOffSince = state.microphoneOffSince ?? now
                state.quietSince = state.quietSince ?? now
                self.owners[key] = state
            }
        }
        for (key, state) in self.owners {
            let quiet = state.quietSince.map { now.timeIntervalSince($0) } ?? 0
            let microphoneOff = state.microphoneOffSince.map { now.timeIntervalSince($0) } ?? 0
            let isOver = quiet >= Self.suppressionReleaseSeconds
                || (state.owner.kind != .callApp && microphoneOff >= Self.suppressionMicrophoneOffSeconds)
            guard isOver else { continue }
            if state.isSuppressed { self.log("call-released app=\(key)") }
            self.owners[key]?.forgetCall()
            if quiet >= Self.forgetQuietAppSeconds { self.owners[key] = nil }
        }
    }

    private func cachedBundleIdentifier(ofApp path: String) -> String? {
        if let known = self.appBundleIdentifiers[path] { return known }
        let identifier = self.bundleIdentifierOfApp(path)
        self.appBundleIdentifiers[path] = identifier
        return identifier
    }

    // MARK: - Start

    /// Calls that ran long enough to be sure, the most certain first.
    private func readyCalls(at now: Date) -> [String] {
        func rank(_ kind: CallAudioAppKind) -> Int {
            switch kind {
            case .callApp: return 0
            case .browser: return 1
            case .other: return 2
            }
        }
        return self.owners
            .filter { _, state in
                guard let since = state.callSince, !state.isSuppressed else { return false }
                return now.timeIntervalSince(since) >= state.owner.kind.startDelaySeconds && state.retryAfter.map { now >= $0 } ?? true
            }
            .sorted { lhs, rhs in
                let ranks = (rank(lhs.value.owner.kind), rank(rhs.value.owner.kind))
                if ranks.0 != ranks.1 { return ranks.0 < ranks.1 }
                return (lhs.value.callSince ?? now, lhs.key) < (rhs.value.callSince ?? now, rhs.key)
            }
            .map(\.key)
    }

    private func startIfCallIsReady(at now: Date) async {
        guard let key = self.readyCalls(at: now).first, let owner = self.owners[key]?.owner else {
            self.resumeInterruptedProcessingIfQuiet()
            return
        }
        switch self.recorder.state {
        case .preparing, .recording, .recordingDegraded, .stopping:
            // Someone else's recording, or audio still being saved. Look again at the next poll.
            return
        case .idle, .processing, .completed, .interrupted, .failed:
            break
        }
        switch self.recorder.preflightState() {
        case .busy:
            return
        case let .needsSetup(reason):
            guard self.owners[key]?.didAskForSetup == false else { return }
            self.owners[key]?.didAskForSetup = true
            self.log("setup-needed reason=\(reason.rawValue) app=\(key)")
            self.onSetupNeeded?(SetupRequest(bundleIdentifier: owner.bundleIdentifier, processID: owner.processID, kind: owner.kind, reason: reason))
            return
        case .ready:
            break
        }

        self.phase = .starting(stoppedByUser: false)
        if case .processing = self.recorder.state {
            // The new call cannot wait for the last one to be transcribed; its audio is already saved.
            if let interrupted = await self.recorder.interruptProcessing() {
                self.log("transcription-interrupted session=\(interrupted.sessionID)")
                self.queueProcessing(interrupted)
            }
        }
        self.log("start app=\(key) kind=\(owner.kind)")
        let outcome = await self.recorder.startRecording(bundleIdentifier: owner.bundleIdentifier, kind: owner.kind)
        guard case let .starting(stoppedByUser) = self.phase else { return }
        switch outcome {
        case let .started(sessionID):
            var recording = Recording(sessionID: sessionID, ownerKey: key, startedAt: self.clock.now())
            recording.stoppedByUser = stoppedByUser
            self.phase = .recording(recording)
            self.log("started session=\(sessionID) app=\(key)")
        case .busy:
            self.phase = .watching
            if stoppedByUser { self.owners[key]?.isSuppressed = true }
        case let .failed(message):
            self.phase = .watching
            self.log("start-failed app=\(key) error=\(message)")
            if stoppedByUser {
                self.owners[key]?.isSuppressed = true
            } else {
                self.registerFailure(ofCall: key, retryAt: self.clock.now().addingTimeInterval(Self.retryAfterFailedStartSeconds))
            }
        }
    }

    private func registerFailure(ofCall key: String, retryAt: Date?) {
        let failures = (self.owners[key]?.failures ?? 0) + 1
        self.owners[key]?.failures = failures
        self.owners[key]?.retryAfter = retryAt
        guard failures >= Self.failureLimit else { return }
        self.owners[key]?.isSuppressed = true
        self.log("call-given-up app=\(key) failures=\(failures)")
    }

    private func suppressActiveCalls() {
        for (key, state) in self.owners where state.wasInCall && !state.isSuppressed {
            self.owners[key]?.isSuppressed = true
            self.log("call-suppressed app=\(key)")
        }
    }

    // MARK: - Follow and stop

    private func follow(_ current: Recording, at now: Date) {
        var recording = current
        switch self.recorder.state {
        case let .recording(sessionID) where sessionID == recording.sessionID,
             let .recordingDegraded(sessionID) where sessionID == recording.sessionID:
            break
        default:
            self.finish(recording)
            return
        }
        guard !recording.stopRequested, !recording.stoppedByUser else { return }
        guard let call = self.owners[recording.ownerKey] else {
            self.requestStop(recording, reason: "call-ended")
            return
        }
        if call.failures > 0, now.timeIntervalSince(recording.startedAt) >= Self.healthyRecordingSeconds {
            self.owners[recording.ownerKey]?.failures = 0
        }

        if let quietSince = call.quietSince {
            let isOver = now.timeIntervalSince(quietSince) >= Self.callEndSeconds
            // The next call is already running in another app: give it its own recording.
            let nextCallIsWaiting = self.readyCalls(at: now).contains { $0 != recording.ownerKey }
            if isOver || nextCallIsWaiting {
                self.requestStop(recording, reason: isOver ? "call-ended" : "next-call")
            }
            return
        }

        // A muted call app is still in the call: it plays the others, and it closes its sound itself.
        guard call.owner.kind != .callApp else { return }
        if let microphoneOffSince = call.microphoneOffSince {
            guard !recording.isAskingToStop, !recording.keepsRecordingMuted,
                  now.timeIntervalSince(microphoneOffSince) >= Self.mutedSeconds
            else { return }
            recording.isAskingToStop = true
            self.phase = .recording(recording)
            self.log("ask-to-stop session=\(recording.sessionID)")
            self.onAskToStop?(recording.sessionID)
        } else {
            recording.keepsRecordingMuted = false
            self.phase = .recording(recording)
            self.withdrawQuestion()
        }
    }

    private func withdrawQuestion() {
        guard case var .recording(recording) = self.phase, recording.isAskingToStop else { return }
        recording.isAskingToStop = false
        self.phase = .recording(recording)
        self.onAskToStopWithdrawn?()
    }

    private func requestStop(_ current: Recording, reason: String) {
        var recording = current
        recording.stopRequested = true
        recording.isAskingToStop = false
        self.phase = .recording(recording)
        self.log("stop session=\(recording.sessionID) reason=\(reason)")
        if current.isAskingToStop { self.onAskToStopWithdrawn?() }
        self.recorder.stopRecording(sessionID: recording.sessionID)
    }

    /// The recording is no longer running. Why it ended decides whether the call may start another.
    private func finish(_ recording: Recording) {
        self.withdrawQuestion()
        self.phase = .watching
        switch self.recorder.state {
        case .interrupted(recording.sessionID), .failed(recording.sessionID, _):
            // The audio up to the break is saved. Transcribe it once the call is over.
            self.queueProcessing(InterruptedMeetingProcessing(sessionID: recording.sessionID, languageCode: nil))
        default:
            break
        }
        if recording.stoppedByUser {
            self.owners[recording.ownerKey]?.isSuppressed = true
            self.suppressActiveCalls()
            self.log("stopped-by-user session=\(recording.sessionID) app=\(recording.ownerKey)")
        } else if !recording.stopRequested {
            self.log("capture-failed session=\(recording.sessionID) app=\(recording.ownerKey)")
            self.registerFailure(ofCall: recording.ownerKey, retryAt: nil)
        }
    }

    // MARK: - Transcription that gave way to a call

    private func queueProcessing(_ interrupted: InterruptedMeetingProcessing) {
        guard !self.interruptedProcessing.contains(where: { $0.sessionID == interrupted.sessionID }) else { return }
        self.interruptedProcessing.append(interrupted)
    }

    private func resumeInterruptedProcessingIfQuiet() {
        guard self.resumeTask == nil, !self.interruptedProcessing.isEmpty,
              !self.owners.values.contains(where: { $0.callSince != nil && !$0.isSuppressed }),
              self.recorder.preflightState() != .busy
        else { return }
        let offered: MeetingSessionID?
        switch self.recorder.state {
        case .idle, .completed: offered = nil
        case let .interrupted(sessionID): offered = sessionID
        case let .failed(sessionID, _): offered = sessionID
        case .preparing, .recording, .recordingDegraded, .stopping, .processing: return
        }
        // Resuming another meeting would dismiss the one on offer, so that one goes first.
        let index = self.interruptedProcessing.firstIndex { $0.sessionID == offered } ?? 0
        let next = self.interruptedProcessing.remove(at: index)
        self.log("transcription-resumed session=\(next.sessionID)")
        self.resumeTask = Task { [weak self, recorder = self.recorder] in
            let didRun = await recorder.resumeProcessing(next)
            guard !Task.isCancelled, let self else { return }
            self.resumeTask = nil
            if !didRun { self.queueProcessing(next) }
        }
    }
}

// MARK: - Live recording control

/// Drives the shared meeting recorder. Reading never creates it: that happens with the first call.
@MainActor
final class LiveCallRecordingController: CallRecordingControlling {
    var state: MeetingCoordinatorState {
        guard AppServices.shared.isMeetingSessionCoordinatorMaterialized else { return .idle }
        return AppServices.shared.meetingSessionCoordinator.state
    }

    func preflightState() -> DetectionPreflightState {
        // A meeting being transcribed holds the same lease, and that one can be interrupted.
        if let activity = AppServices.shared.activeExclusiveActivityIfASRMaterialized, activity != .meeting { return .busy }
        if let reason = LiveDetectionActivityGate.setupProblem() { return .needsSetup(reason) }
        return .ready
    }

    /// Records all computer audio: the far side of a call often plays in a helper process or another
    /// device than its window, and picking one app would miss it. No window opens or takes focus.
    func startRecording(bundleIdentifier: String, kind: CallAudioAppKind) async -> CallRecordingStartOutcome {
        let coordinator = AppServices.shared.meetingSessionCoordinator
        let appName = kind == .browser ? nil : Self.displayName(ofApp: bundleIdentifier)
        do {
            let configuration = try await coordinator.defaultConfiguration(
                mode: .systemAudio,
                title: MeetingTranscriptionSetupDraft.defaultTitle(mode: .onlineCall, applicationDisplayName: appName)
            )
            let session = try await coordinator.startRecording(configuration: configuration)
            return .started(session.id)
        } catch {
            return Self.isBusy(error) ? .busy : .failed(error.localizedDescription)
        }
    }

    func stopRecording(sessionID: MeetingSessionID) {
        let coordinator = AppServices.shared.meetingSessionCoordinator
        guard coordinator.activeSession?.id == sessionID else { return }
        Task { @MainActor in
            do {
                _ = try await coordinator.stopAndTranscribe()
            } catch {
                // Capture and transcription failures publish the coordinator's own recovery state.
                DebugLogger.shared.log("stop-finished-with-error session=\(sessionID) error=\(error)", source: "CallAutoRecorder")
            }
        }
    }

    func interruptProcessing() async -> InterruptedMeetingProcessing? {
        await AppServices.shared.meetingSessionCoordinator.interruptProcessingForNewRecording()
    }

    func resumeProcessing(_ interrupted: InterruptedMeetingProcessing) async -> Bool {
        do {
            _ = try await AppServices.shared.meetingSessionCoordinator.retryProcessing(
                sessionID: interrupted.sessionID,
                languageCode: interrupted.languageCode
            )
            return true
        } catch is CancellationError {
            // Another call took over, and whoever interrupted the work also queued it again.
            return true
        } catch {
            guard !Self.isBusy(error) else { return false }
            DebugLogger.shared.log("resume-finished-with-error session=\(interrupted.sessionID) error=\(error)", source: "CallAutoRecorder")
            return true
        }
    }

    static func isBusy(_ error: Error) -> Bool {
        if error is ASRActivityError || error is CancellationError { return true }
        switch error as? MeetingCoordinatorError {
        case .recordingAlreadyActive, .activityInProgress, .dictationActive, .maintenanceInProgress, .summaryInProgress:
            return true
        case .featureDisabled, .noActiveMeeting, .noRecoverableAudio, .noCorrectionToUndo, .unsupportedRetranscriptionLanguage, nil:
            return false
        }
    }

    private static func displayName(ofApp bundleIdentifier: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
