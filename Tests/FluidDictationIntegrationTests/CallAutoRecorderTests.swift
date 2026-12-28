import AppKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

// MARK: - Fakes (protocols only — no CoreAudio, no capture)

@MainActor
private final class CallClock: MeetingClockProviding {
    var current = Date(timeIntervalSince1970: 1_700_000_000)
    func now() -> Date { self.current }
}

@MainActor
private final class CallAudio: AudioProcessActivityProviding {
    var processes: [AudioProcessDescriptor] = []
    var queryState = AudioProcessActivitySnapshot.QueryState.valid

    func snapshot() async -> AudioProcessActivitySnapshot {
        AudioProcessActivitySnapshot(processes: self.processes, owners: [], queryState: self.queryState)
    }
}

/// Follows the same order of states as the real recorder, one step at a time.
@MainActor
private final class CallRecorderFake: CallRecordingControlling {
    var state = MeetingCoordinatorState.idle {
        didSet { self.onState?(self.state) }
    }

    var onState: ((MeetingCoordinatorState) -> Void)?
    var preflight = DetectionPreflightState.ready
    var nextOutcome: CallRecordingStartOutcome?
    var duringStart: (() -> Void)?
    var resumeIsBusy = false
    private(set) var started: [String] = []
    private(set) var sessions: [MeetingSessionID] = []
    private(set) var stopped: [MeetingSessionID] = []
    private(set) var interrupted: [MeetingSessionID] = []
    private(set) var resumed: [InterruptedMeetingProcessing] = []

    func preflightState() -> DetectionPreflightState { self.preflight }

    func startRecording(bundleIdentifier: String, kind: CallAudioAppKind) async -> CallRecordingStartOutcome {
        self.started.append(bundleIdentifier)
        self.duringStart?()
        if let outcome = self.nextOutcome {
            self.nextOutcome = nil
            return outcome
        }
        let id = MeetingSessionID()
        self.sessions.append(id)
        self.state = .preparing(id)
        self.state = .recording(id)
        return .started(id)
    }

    func stopRecording(sessionID: MeetingSessionID) {
        self.stopped.append(sessionID)
        self.state = .stopping(sessionID)
    }

    func interruptProcessing() async -> InterruptedMeetingProcessing? {
        guard case let .processing(id, _) = self.state else { return nil }
        self.interrupted.append(id)
        self.state = .interrupted(id)
        return InterruptedMeetingProcessing(sessionID: id, languageCode: "ru")
    }

    func resumeProcessing(_ interrupted: InterruptedMeetingProcessing) async -> Bool {
        guard !self.resumeIsBusy else { return false }
        self.resumed.append(interrupted)
        self.state = .processing(interrupted.sessionID, .pending)
        return true
    }

    func stopByHand() {
        guard case let .recording(id) = self.state else { return }
        self.state = .stopping(id)
        self.state = .processing(id, .pending)
    }

    func breakCapture() {
        guard case let .recording(id) = self.state else { return }
        self.state = .interrupted(id)
    }
}

@MainActor
private final class CallHarness {
    let clock = CallClock()
    let audio = CallAudio()
    let recorder = CallRecorderFake()
    let settings = CallSettings()
    let autoRecorder: CallAutoRecorder
    private(set) var setupRequests: [CallAutoRecorder.SetupRequest] = []
    private(set) var questions: [MeetingSessionID] = []
    private(set) var withdrawnQuestions = 0

    init() {
        let settings = self.settings
        self.autoRecorder = CallAutoRecorder(
            audio: self.audio,
            recorder: self.recorder,
            clock: self.clock,
            isEnabled: { settings.isEnabled },
            excludedBundleIdentifiers: { settings.excluded },
            ownProcessID: 1,
            // Test bundles are named after their bundle ID: /Applications/us.zoom.xos.app
            bundleIdentifierOfApp: { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent },
            log: { _ in }
        )
        self.recorder.onState = { [weak self] in self?.autoRecorder.recordingStateChanged(to: $0) }
        self.autoRecorder.onSetupNeeded = { [weak self] in self?.setupRequests.append($0) }
        self.autoRecorder.onAskToStop = { [weak self] in self?.questions.append($0) }
        self.autoRecorder.onAskToStopWithdrawn = { [weak self] in self?.withdrawnQuestions += 1 }
    }

    static func process(
        _ bundleIdentifier: String,
        input: Bool = true,
        output: Bool = true,
        path: String? = nil,
        pid: Int32 = 100
    ) -> AudioProcessDescriptor {
        AudioProcessDescriptor(
            processID: pid,
            bundleIdentifier: bundleIdentifier,
            executablePath: path ?? "/Applications/\(bundleIdentifier).app/Contents/MacOS/app",
            isInputRunning: input,
            isOutputRunning: output
        )
    }

    func hear(_ processes: AudioProcessDescriptor...) {
        self.audio.processes = processes
    }

    /// Polls every two seconds, as the app does, up to and including `seconds` from now.
    func run(_ seconds: TimeInterval) async {
        await self.autoRecorder.tick()
        var elapsed: TimeInterval = 0
        while elapsed < seconds {
            let step = min(CallAutoRecorder.pollSeconds, seconds - elapsed)
            elapsed += step
            self.clock.current += step
            await self.autoRecorder.tick()
        }
    }

    /// Lets work the recorder started on its own finish.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
private final class CallSettings {
    var isEnabled = true
    var excluded: Set<String> = []
}

@MainActor
final class CallAutoRecorderTests: XCTestCase {
    private let zoom = "us.zoom.xos"
    private let chrome = "com.google.Chrome"

    // MARK: - Which app and how soon

    func testCallAppsStartAfterSixSeconds() async {
        let apps = [
            "us.zoom.xos", "ru.yandex.desktop.telemost", "ru.yandex.Telemost", "ru.bitrix.bitrix24desktop", "com.bitrixsoft.bitrix24desktop",
            "ru.keepcoder.Telegram", "net.whatsapp.WhatsApp", "com.apple.FaceTime", "com.tinyspeck.slackmacgap", "com.hnc.Discord",
            "com.microsoft.teams", "com.microsoft.teams2", "com.cisco.webexmeetingsapp", "Cisco-Systems.Spark",
            "org.whispersystems.signal-desktop", "com.skype.skype",
        ]
        for app in apps {
            await self.assertStart(of: app, after: 6, as: app)
        }
    }

    func testBrowsersStartAfterTenSeconds() async {
        let browsers = [
            "company.thebrowser.dia", "com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "com.brave.Browser",
            "com.microsoft.edgemac", "net.imput.helium", "org.mozilla.firefox", "com.duckduckgo.macos.browser",
        ]
        for browser in browsers {
            await self.assertStart(of: browser, after: 10, as: browser)
        }
    }

    func testAppsNobodyListedStartAfterTwentySeconds() async {
        await self.assertStart(of: "com.example.NewCallApp", after: 20, as: "com.example.NewCallApp")
    }

    func testHelpersAndWebAppsCountAsTheAppTheyBelongTo() async {
        await self.assertStart(of: "com.google.Chrome.app.meet", after: 10, as: "com.google.Chrome")
        await self.assertStart(of: "com.microsoft.edgemac.app.meet", after: 10, as: "com.microsoft.edgemac")
        await self.assertStart(
            of: CallHarness.process("com.apple.avconferenced", path: "/usr/libexec/avconferenced"),
            after: 6,
            as: "com.apple.FaceTime"
        )
        await self.assertStart(
            of: CallHarness.process("com.apple.WebKit.GPU", path: "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"),
            after: 10,
            as: "com.apple.Safari"
        )
        await self.assertStart(
            of: CallHarness.process(
                "com.google.Chrome.helper",
                path: "/Applications/com.google.Chrome.app/Contents/Frameworks/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
            after: 10,
            as: "com.google.Chrome"
        )
        // A helper whose bundle could not be read is still recognized by its own bundle ID.
        await self.assertStart(of: CallHarness.process("com.tinyspeck.slackmacgap.helper", path: "/private/tmp/helper"), after: 6, as: "com.tinyspeck.slackmacgap")
    }

    func testMicrophoneAndSoundMayComeFromDifferentProcessesOfOneApp() async {
        let harness = CallHarness()
        harness.hear(
            CallHarness.process(self.zoom, input: true, output: false, pid: 10),
            CallHarness.process("us.zoom.caphost", input: false, output: true, path: "/Applications/us.zoom.xos.app/Contents/Frameworks/caphost.app/Contents/MacOS/caphost", pid: 11)
        )
        await harness.run(6)
        XCTAssertEqual(harness.recorder.started, [self.zoom])
    }

    func testAppsThatAreNeverACallDoNotStart() async {
        let apps = [
            "uk.vladisdoing.fluidvoice", "uk.vladisdoing.fluidvoice.debug", "com.FluidApp.app", "com.electron.wispr-flow", "com.granola.app",
            "com.hyprnote.stable", "com.obsproject.obs-studio", "com.apple.QuickTimePlayerX", "com.apple.logic10", "com.apple.garageband10",
            "com.openai.chat", "com.anthropic.claudefordesktop",
        ]
        for app in apps {
            let harness = CallHarness()
            harness.hear(CallHarness.process(app))
            await harness.run(60)
            XCTAssertEqual(harness.recorder.started, [], app)
            XCTAssertFalse(harness.autoRecorder.handles(bundleIdentifier: app), app)
        }
    }

    func testOwnProcessAndSystemServicesDoNotStart() async {
        let harness = CallHarness()
        harness.hear(
            CallHarness.process("com.example.renamed-build", pid: 1),
            CallHarness.process("com.apple.replayd", path: "/usr/libexec/replayd", pid: 2),
            CallHarness.process("com.apple.CoreSpeech", path: "/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd", pid: 3),
            CallHarness.process("com.apple.SomeSystemApp", path: "/System/Applications/Some.app/Contents/MacOS/Some", pid: 4)
        )
        await harness.run(60)
        XCTAssertEqual(harness.recorder.started, [])
    }

    func testAppsTheUserLeftOutDoNotStartAndAreStillOffered() async {
        let harness = CallHarness()
        harness.settings.excluded = ["US.ZOOM.XOS"]
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(60)
        XCTAssertEqual(harness.recorder.started, [])
        XCTAssertFalse(harness.autoRecorder.handles(bundleIdentifier: self.zoom))
        XCTAssertTrue(harness.autoRecorder.handles(bundleIdentifier: self.chrome))
        XCTAssertTrue(harness.autoRecorder.handles(bundleIdentifier: "com.google.Chrome.app.meet"))
    }

    func testNothingStartsWhileTurnedOff() async {
        let harness = CallHarness()
        harness.settings.isEnabled = false
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(60)
        XCTAssertEqual(harness.recorder.started, [])
        XCTAssertFalse(harness.autoRecorder.handles(bundleIdentifier: self.zoom))
    }

    // MARK: - Audio that is not a call

    func testVoiceMessagesAndVideosDoNotStart() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process("ru.keepcoder.Telegram", input: true, output: false))
        await harness.run(120)
        harness.hear(CallHarness.process("ru.keepcoder.Telegram", input: false, output: true))
        await harness.run(30)
        harness.hear(CallHarness.process(self.chrome, input: false, output: true))
        await harness.run(600)
        XCTAssertEqual(harness.recorder.started, [])
    }

    func testFailedAudioQueryNeitherStartsNorStopsARecording() async {
        let harness = CallHarness()
        harness.audio.queryState = .unknown
        await harness.run(60)
        XCTAssertEqual(harness.recorder.started, [])

        harness.audio.queryState = .valid
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.hear()
        harness.audio.queryState = .unknown
        await harness.run(60)
        XCTAssertEqual(harness.recorder.stopped, [], "An unanswered question is not silence")

        harness.audio.queryState = .valid
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(10)
        XCTAssertEqual(harness.recorder.stopped, [])
    }

    func testAudioServiceThatNeverAnswersAgainStillEndsTheRecording() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.hear()
        harness.audio.queryState = .unknown
        await harness.run(CallAutoRecorder.unreadableSeconds + CallAutoRecorder.callEndSeconds + 2)
        XCTAssertEqual(harness.recorder.stopped, harness.recorder.sessions)
    }

    func testPartlyFailedQueryStillCountsTheCallItSaw() async {
        let harness = CallHarness()
        harness.audio.queryState = .unknown
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        XCTAssertEqual(harness.recorder.started, [self.zoom])
    }

    // MARK: - Start

    func testDictationDelaysTheStartWithoutAsking() async {
        let harness = CallHarness()
        harness.recorder.preflight = .busy
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(30)
        XCTAssertEqual(harness.recorder.started, [])
        XCTAssertTrue(harness.setupRequests.isEmpty)

        harness.recorder.preflight = .ready
        await harness.run(2)
        XCTAssertEqual(harness.recorder.started.count, 1)
    }

    func testRecorderThatIsBusyIsAskedAgainWithoutGivingUp() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(4)
        for _ in 0..<5 {
            harness.recorder.nextOutcome = .busy
            harness.clock.current += CallAutoRecorder.pollSeconds
            await harness.autoRecorder.tick()
        }
        XCTAssertEqual(harness.recorder.sessions.count, 0)
        await harness.run(2)
        XCTAssertEqual(harness.recorder.sessions.count, 1)
    }

    func testMissingPermissionAsksOncePerCall() async throws {
        let harness = CallHarness()
        harness.recorder.preflight = .needsSetup(.screenRecording)
        harness.hear(CallHarness.process(self.zoom, pid: 77))
        await harness.run(120)
        let request = try XCTUnwrap(harness.setupRequests.first)
        XCTAssertEqual(harness.setupRequests.count, 1)
        XCTAssertEqual(request, .init(bundleIdentifier: self.zoom, processID: 77, kind: .callApp, reason: .screenRecording))
        XCTAssertEqual(harness.recorder.started, [])

        harness.hear()
        await harness.run(20)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(20)
        XCTAssertEqual(harness.setupRequests.count, 2)
    }

    func testFailedStartIsRetriedOnceThenLeavesTheCallAlone() async {
        let harness = CallHarness()
        harness.recorder.duringStart = { harness.recorder.nextOutcome = .failed("no stream") }
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(120)
        XCTAssertEqual(harness.recorder.started.count, 2)

        harness.recorder.duringStart = nil
        harness.hear()
        await harness.run(20)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        XCTAssertEqual(harness.recorder.sessions.count, 1, "The next call starts clean")
    }

    func testRecordingStartedByHandIsLeftAlone() async {
        let harness = CallHarness()
        let manual = MeetingSessionID()
        harness.recorder.state = .recording(manual)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(60)
        harness.hear()
        await harness.run(60)
        XCTAssertEqual(harness.recorder.started, [])
        XCTAssertEqual(harness.recorder.stopped, [])
        XCTAssertFalse(harness.autoRecorder.isRecordingAutomatically)
    }

    // MARK: - Stop

    func testCallEndsAfterTwentySecondsWithoutMicrophoneAndSound() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        XCTAssertTrue(harness.autoRecorder.isRecordingAutomatically)
        harness.hear()
        await harness.run(18)
        XCTAssertEqual(harness.recorder.stopped, [])
        await harness.run(2)
        XCTAssertEqual(harness.recorder.stopped, harness.recorder.sessions)
        XCTAssertFalse(harness.autoRecorder.isRecordingAutomatically)
    }

    func testShortBreakKeepsOneRecording() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.hear()
        await harness.run(16)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(60)
        XCTAssertEqual(harness.recorder.stopped, [])
        XCTAssertEqual(harness.recorder.sessions.count, 1)
    }

    func testMutedCallAppKeepsRecording() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process("com.microsoft.teams2"))
        await harness.run(6)
        harness.hear(CallHarness.process("com.microsoft.teams2", input: false))
        await harness.run(30 * 60)
        XCTAssertEqual(harness.recorder.stopped, [])
        XCTAssertEqual(harness.questions, [])
    }

    func testMutedBrowserAsksAfterFiveMinutesAndStopsWhenNobodyAnswers() async throws {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.chrome))
        await harness.run(10)
        let session = try XCTUnwrap(harness.recorder.sessions.first)
        harness.hear(CallHarness.process(self.chrome, input: false))
        await harness.run(5 * 60 - 2)
        XCTAssertEqual(harness.questions, [])
        await harness.run(2)
        XCTAssertEqual(harness.questions, [session])
        XCTAssertTrue(harness.autoRecorder.isAskingToStop(sessionID: session))
        XCTAssertEqual(harness.recorder.stopped, [], "The countdown decides, not the poll")

        harness.autoRecorder.stopAfterQuestion(sessionID: session)
        XCTAssertEqual(harness.recorder.stopped, [session])
    }

    func testUnmutingTakesTheQuestionBack() async throws {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.chrome))
        await harness.run(10)
        let session = try XCTUnwrap(harness.recorder.sessions.first)
        harness.hear(CallHarness.process(self.chrome, input: false))
        await harness.run(5 * 60)
        harness.hear(CallHarness.process(self.chrome))
        await harness.run(2)
        XCTAssertEqual(harness.withdrawnQuestions, 1)
        XCTAssertFalse(harness.autoRecorder.isAskingToStop(sessionID: session))
        harness.autoRecorder.stopAfterQuestion(sessionID: session)
        XCTAssertEqual(harness.recorder.stopped, [], "A countdown that fires late must not stop the call")
    }

    func testKeepRecordingIsNotAskedAgainUntilTheMicrophoneWasUsed() async throws {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.chrome))
        await harness.run(10)
        let session = try XCTUnwrap(harness.recorder.sessions.first)
        harness.hear(CallHarness.process(self.chrome, input: false))
        await harness.run(5 * 60)
        harness.autoRecorder.keepRecordingAfterQuestion(sessionID: session)
        await harness.run(20 * 60)
        XCTAssertEqual(harness.questions.count, 1)
        XCTAssertEqual(harness.recorder.stopped, [])

        harness.hear(CallHarness.process(self.chrome))
        await harness.run(4)
        harness.hear(CallHarness.process(self.chrome, input: false))
        await harness.run(5 * 60)
        XCTAssertEqual(harness.questions.count, 2)
    }

    func testTurningTheFeatureOffLetsTheCurrentCallFinish() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.settings.isEnabled = false
        await harness.run(60)
        XCTAssertEqual(harness.recorder.stopped, [])
        harness.hear()
        await harness.run(20)
        XCTAssertEqual(harness.recorder.stopped, harness.recorder.sessions)
    }

    // MARK: - Stopped by hand or broken

    func testStopByHandIsRespectedUntilTheAppGoesQuiet() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.recorder.stopByHand()
        await harness.run(10 * 60)
        XCTAssertEqual(harness.recorder.sessions.count, 1)

        // The microphone alone going quiet is a mute, not the end of the call.
        harness.hear(CallHarness.process(self.zoom, input: false))
        await harness.run(20 * 60)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(60)
        XCTAssertEqual(harness.recorder.sessions.count, 1)

        harness.hear()
        await harness.run(12)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(60)
        XCTAssertEqual(harness.recorder.sessions.count, 1, "A reconnect is the same call")

        harness.hear()
        await harness.run(16)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        XCTAssertEqual(harness.recorder.sessions.count, 2)
    }

    func testStopByHandBeforeTheNextPollIsNotMistakenForAFailure() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.recorder.stopByHand()
        if let session = harness.recorder.sessions.first { harness.recorder.state = .completed(session) }
        await harness.run(120)
        XCTAssertEqual(harness.recorder.sessions.count, 1)
    }

    func testStopWhileTheRecordingIsStillStartingIsRespected() async {
        let harness = CallHarness()
        harness.recorder.duringStart = {
            harness.recorder.duringStart = nil
            harness.recorder.state = .stopping(MeetingSessionID())
            harness.recorder.state = .idle
            harness.recorder.nextOutcome = .failed("stopped")
        }
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(120)
        XCTAssertEqual(harness.recorder.started.count, 1)
    }

    func testStoppingAManualRecordingWhileMutedLeavesThatCallAlone() async {
        let harness = CallHarness()
        let manual = MeetingSessionID()
        harness.recorder.state = .recording(manual)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(20)
        harness.hear(CallHarness.process(self.zoom, input: false))
        await harness.run(20)
        harness.recorder.stopByHand()
        harness.recorder.state = .completed(manual)
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(120)
        XCTAssertEqual(harness.recorder.started, [])
    }

    func testBrowserThatNeverGoesQuietIsRecordedAgainAfterALongPause() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.chrome))
        await harness.run(10)
        harness.recorder.stopByHand()
        if let session = harness.recorder.sessions.first { harness.recorder.state = .completed(session) }
        harness.hear(CallHarness.process(self.chrome, input: false))
        await harness.run(CallAutoRecorder.suppressionMicrophoneOffSeconds)
        harness.hear(CallHarness.process(self.chrome))
        await harness.run(10)
        XCTAssertEqual(harness.recorder.sessions.count, 2)
    }

    func testBrokenCaptureRestartsOnceAndTranscribesBothPartsLater() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.recorder.breakCapture()
        await harness.run(4)
        XCTAssertEqual(harness.recorder.sessions.count, 2)
        harness.recorder.breakCapture()
        await harness.run(120)
        XCTAssertEqual(harness.recorder.sessions.count, 2, "The second failure gives this call up")

        harness.hear()
        await harness.run(20)
        await harness.settle()
        XCTAssertEqual(harness.recorder.resumed.map(\.sessionID), [harness.recorder.sessions[1]], "The meeting on offer goes first")
        harness.recorder.state = .completed(harness.recorder.sessions[1])
        await harness.run(2)
        await harness.settle()
        XCTAssertEqual(harness.recorder.resumed.map(\.sessionID), harness.recorder.sessions.reversed())
    }

    func testFailureAfterALongHealthyRecordingIsRestartedAgain() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        for expected in 2...4 {
            await harness.run(CallAutoRecorder.healthyRecordingSeconds)
            harness.recorder.breakCapture()
            await harness.run(4)
            XCTAssertEqual(harness.recorder.sessions.count, expected)
        }
    }

    // MARK: - Screen lock

    func testRecordingSurvivesScreenLockAndSleepNotifications() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(4)
        self.postLock()
        await harness.run(2)
        XCTAssertEqual(harness.recorder.sessions.count, 1, "A call that began before the lock is still recorded")
        self.postLock()
        await harness.run(60)
        XCTAssertEqual(harness.recorder.stopped, [])
        harness.hear()
        await harness.run(20)
        XCTAssertEqual(harness.recorder.stopped.count, 1)
    }

    // MARK: - Calls back to back

    func testNextCallInterruptsTranscriptionAndItResumesAfterwards() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.hear()
        await harness.run(20)
        let first = harness.recorder.sessions[0]
        harness.recorder.state = .processing(first, .pending)

        harness.hear(CallHarness.process("ru.yandex.desktop.telemost"))
        await harness.run(6)
        XCTAssertEqual(harness.recorder.interrupted, [first])
        XCTAssertEqual(harness.recorder.sessions.count, 2)
        XCTAssertEqual(harness.recorder.resumed, [])

        harness.hear()
        await harness.run(20)
        let second = harness.recorder.sessions[1]
        harness.recorder.state = .processing(second, .pending)
        await harness.run(30)
        XCTAssertEqual(harness.recorder.resumed, [], "The second call is transcribed first")

        harness.recorder.state = .completed(second)
        await harness.run(2)
        await harness.settle()
        XCTAssertEqual(harness.recorder.resumed, [InterruptedMeetingProcessing(sessionID: first, languageCode: "ru")])
        harness.recorder.state = .completed(first)
        await harness.run(30)
        await harness.settle()
        XCTAssertEqual(harness.recorder.resumed.count, 1)
    }

    func testAudioThatIsStillBeingSavedIsNeverInterrupted() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.hear()
        await harness.run(20)
        let first = harness.recorder.sessions[0]
        XCTAssertEqual(harness.recorder.state, .stopping(first))

        harness.hear(CallHarness.process(self.zoom))
        await harness.run(30)
        XCTAssertEqual(harness.recorder.interrupted, [])
        XCTAssertEqual(harness.recorder.sessions.count, 1)

        harness.recorder.state = .processing(first, .pending)
        await harness.run(2)
        XCTAssertEqual(harness.recorder.interrupted, [first])
        XCTAssertEqual(harness.recorder.sessions.count, 2)
    }

    func testNextCallInAnotherAppGetsItsOwnRecordingWithoutWaiting() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.hear(CallHarness.process("net.whatsapp.WhatsApp"))
        await harness.run(8)
        XCTAssertEqual(harness.recorder.stopped, [harness.recorder.sessions[0]])
        harness.recorder.state = .processing(harness.recorder.sessions[0], .pending)
        await harness.run(4)
        XCTAssertEqual(harness.recorder.started, [self.zoom, "net.whatsapp.WhatsApp"])
    }

    func testInterruptedTranscriptionWaitsWhileTheRecorderIsBusy() async {
        let harness = CallHarness()
        harness.hear(CallHarness.process(self.zoom))
        await harness.run(6)
        harness.recorder.breakCapture()
        harness.hear()
        harness.recorder.resumeIsBusy = true
        await harness.run(10)
        await harness.settle()
        XCTAssertEqual(harness.recorder.resumed, [])
        harness.recorder.resumeIsBusy = false
        await harness.run(4)
        await harness.settle()
        XCTAssertEqual(harness.recorder.resumed.map(\.sessionID), harness.recorder.sessions)
    }

    // MARK: - Helpers

    private func assertStart(of bundleIdentifier: String, after seconds: TimeInterval, as expected: String, line: UInt = #line) async {
        await self.assertStart(of: CallHarness.process(bundleIdentifier), after: seconds, as: expected, line: line)
    }

    private func assertStart(of process: AudioProcessDescriptor, after seconds: TimeInterval, as expected: String, line: UInt = #line) async {
        let harness = CallHarness()
        harness.hear(process)
        await harness.run(seconds - 2)
        XCTAssertEqual(harness.recorder.started, [], "\(expected) started too early", line: line)
        await harness.run(2)
        XCTAssertEqual(harness.recorder.started, [expected], line: line)
    }

    /// Only inside this process: the system-wide lock notification would reach other apps.
    private func postLock() {
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    }
}
