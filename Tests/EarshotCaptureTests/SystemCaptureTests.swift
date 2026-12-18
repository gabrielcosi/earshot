@preconcurrency import AVFoundation
import EarshotKit
import Foundation
import Testing
import os

@testable import EarshotCapture

/// The real process tap and microphone. Plays a clip through the Mac's output and captures it,
/// so it makes sound, and opens the default microphone; it needs the audio-capture and
/// microphone permissions for the app running the tests (Terminal).
/// Serialized: each test would hear the other's sound through the global tap.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["EARSHOT_CAPTURE"] == "1"))
struct SystemCaptureTests {
    @Test func capturesWhatThisMacPlaysAtRealTime() async throws {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/two-speakers", withExtension: "wav"))
        let captured = OSAllocatedUnfairLock(initialState: Data())
        let capture = SystemAudioCapture()
        try capture.start { pcm in captured.withLock { $0.append(pcm) } }
        let player = try AVAudioPlayer(contentsOf: url)
        let clock = ContinuousClock()
        let started = clock.now
        player.play()
        try await Task.sleep(for: .seconds(player.duration + 0.5))
        capture.stop()
        let elapsed = (clock.now - started) / .seconds(1)

        let pcm = captured.withLock { $0 }
        let seconds = Double(pcm.count) / 32_000
        // A tap reading its rate wrong delivers 8% too little or too much: 44.1 vs 48 kHz.
        #expect(abs(seconds - elapsed) / elapsed < 0.03, "captured \(seconds) s in \(elapsed) s")
        let peak = pcm.withUnsafeBytes {
            $0.bindMemory(to: Int16.self).map { abs(Int(Int16(littleEndian: $0))) }.max() ?? 0
        }
        #expect(
            peak > 1_000, "the capture is silent (peak \(peak)): check the audio-capture permission"
        )
    }

    /// Setup's check: the ding Earshot plays itself reaches the global tap every session uses,
    /// and the check stops as soon as it arrives, before the ding ends. Prints how long after
    /// the tap's first buffer that was.
    @Test func hearsTheDingThisProcessPlays() async throws {
        let pcm = try await SystemAudioCheck.listen()

        #expect(!PCM.isSilent(pcm), "the tap heard only zeros: check the audio-capture permission")
        let samples = Tone.samples(pcm)
        let first = try #require(samples.firstIndex { $0 != 0 })
        print("the ding reached the tap \(Double(first) / 16_000) s after its first buffer")
        let listened = Double(samples.count) / 16_000
        let length = try AVAudioPlayer(contentsOf: SystemAudioCheck.ding).duration
        #expect(listened < length, "listened \(listened) s: it should stop once it hears the ding")
    }

    /// Stopping while the capture is busy, as when it is checking which processes play, must
    /// not wait on the HAL's IO thread, which meanwhile waits to deliver.
    @Test func stopReturnsWhileTheCaptureIsBusy() throws {
        let player = try LiveTap.silence()
        defer { player.stop() }
        for attempt in 1...Self.attempts {
            let capture = SystemAudioCapture()
            let delivered = DispatchSemaphore(value: 0)
            try capture.start { _ in delivered.signal() }
            try #require(delivered.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success)
            capture.queue.async { Thread.sleep(forTimeInterval: LiveTap.busy) }
            let stopped = LiveTap.returns { capture.stop() }
            #expect(stopped, "stop did not return on attempt \(attempt)")
            guard stopped else { return }
            while delivered.wait(timeout: .now()) == .success {}
            #expect(
                delivered.wait(timeout: .now() + LiveTap.afterStop) == .timedOut,
                "audio arrived after stop returned on attempt \(attempt)")
        }
    }

    /// Rebuilding the tap while the capture is busy, as switching apps or output devices does,
    /// must not wedge it: audio resumes after the switch, kept audio with it, and `stop` returns.
    @Test func switchingAppsWhileTheCaptureIsBusyKeepsCapturing() throws {
        let player = try LiveTap.silence()
        defer { player.stop() }
        for attempt in 1...Self.attempts {
            let capture = SystemAudioCapture()
            let delivered = DispatchSemaphore(value: 0)
            let restarted = DispatchSemaphore(value: 0)
            let keptBytes = OSAllocatedUnfairLock(initialState: 0)
            let kept = KeptOutput(rate: AudioQuality.medium.sampleRate) { pcm in
                keptBytes.withLock { $0 += pcm.count }
            }
            try capture.start(
                onAudio: { _ in delivered.signal() }, kept: kept,
                onRestart: { restarted.signal() })
            try #require(delivered.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success)
            capture.queue.async { Thread.sleep(forTimeInterval: LiveTap.busy) }
            // An app that is not running holds no process, so the tap comes down; then every
            // app again builds a new one.
            capture.listen(to: ["com.example.not-running"])
            capture.listen(to: [])
            // One restart for each `listen(to:)` above.
            let switched = (1...2).allSatisfy { _ in
                restarted.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success
            }
            // Discards buffers from before the switch, so `resumed` needs one from the new tap.
            while delivered.wait(timeout: .now()) == .success {}
            let keptBefore = keptBytes.withLock { $0 }
            // Two buffers: kept audio follows `onAudio` in the same IO cycle, so the first
            // buffer's kept audio is certain only once the next one arrives.
            let resumed =
                switched
                && (1...2).allSatisfy { _ in
                    delivered.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success
                }
            #expect(resumed, "no audio after switching apps on attempt \(attempt)")
            #expect(
                keptBytes.withLock { $0 } > keptBefore,
                "no kept audio after switching apps on attempt \(attempt)")
            let stopped = LiveTap.returns { capture.stop() }
            #expect(stopped, "stop did not return on attempt \(attempt)")
            guard resumed, stopped else { return }
        }
    }

    /// A session's captures as `SessionController.startCapture` builds them, with the echo
    /// canceller and Keep audio at Medium on, stopped in its order while each tap is busy: every
    /// stop returns, nothing arrives afterwards, and the app's recordings hold audio. Nothing
    /// restarts here, so the echo reference's `onRestart` is wired but not exercised.
    @Test func stopsASessionsCapturesInTheAppsOrder() async throws {
        if AudioDevices.inputs().isEmpty {
            try Test.cancel("this Mac has no microphone; the session test needs one")
        }
        try #require(
            await MicrophoneCapture.requestAccess(),
            "grant the app running the tests access to the microphone")
        try stopSession()
    }

    private func stopSession() throws {
        let player = try LiveTap.silence()
        defer { player.stop() }
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "EarshotCaptureTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try SessionCaptures(in: folder)

        try #require(
            session.heardMicrophone.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success)
        try #require(
            session.heardSystem.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success)
        Thread.sleep(forTimeInterval: Self.session)
        // SessionController.stop's order, each tap busy as its stop arrives.
        let stopped = LiveTap.returns {
            session.microphone.stop()
            session.system.queue.async { Thread.sleep(forTimeInterval: LiveTap.busy) }
            session.system.stop()
            session.reference.queue.async { Thread.sleep(forTimeInterval: LiveTap.busy) }
            session.reference.stop()
        }
        try #require(stopped, "the session's captures did not all stop")
        let atStop = session.callbacks.withLock { $0 }
        Thread.sleep(forTimeInterval: Self.afterSessionStop)
        #expect(
            session.callbacks.withLock { $0 } == atStop, "audio arrived after the captures stopped")

        let recordings = session.recordings
        recordings.finish()
        #expect(recordings.keptMicrophone == nil, "echo cancelled, the microphone is not kept")
        let files = [recordings.system, recordings.microphone, recordings.keptSystem]
        for recording in files.compactMap(\.self) {
            let bytes = try Data(contentsOf: recording.url).count
            #expect(bytes > 0, "\(recording.url.lastPathComponent) is empty")
        }
        #expect(files.allSatisfy { $0 != nil }, "the app records both sides and kept system audio")
    }

    /// Every attempt deadlocked when the IO block shared the capture's queue (40 of 40); a few
    /// more cover the rare one where the IO thread queues up before `stop` does.
    private static let attempts = 5
    /// Several of the microphone's ~85 ms buffers and dozens of the tap's ~10 ms ones.
    private static let session: TimeInterval = 0.5
    /// Longer than one microphone buffer (4096 frames at 48 kHz, ~85 ms), so a tap block still
    /// running after `stop` would show.
    private static let afterSessionStop: TimeInterval = 0.2
}

/// What `SessionController.startCapture` starts with the microphone, echo cancellation, and Keep
/// audio at Medium on, wired the same way, counting every callback.
private struct SessionCaptures {
    let microphone = MicrophoneCapture()
    let system = SystemAudioCapture()
    let reference = SystemAudioCapture()
    let recordings: SessionRecordings
    let callbacks = OSAllocatedUnfairLock(initialState: 0)
    let heardMicrophone = DispatchSemaphore(value: 0)
    let heardSystem = DispatchSemaphore(value: 0)

    init(in folder: URL) throws {
        let recordings = try SessionRecordings(
            microphone: true, keeping: .medium, echoCancelled: true, in: folder)
        self.recordings = recordings
        let canceller = try #require(EchoCanceller())
        let (callbacks, heardMicrophone, heardSystem) = (callbacks, heardMicrophone, heardSystem)
        let counted: @Sendable (@escaping @Sendable (Data) -> Void) -> @Sendable (Data) -> Void =
            { body in
                { pcm in
                    callbacks.withLock { $0 += 1 }
                    body(pcm)
                }
            }
        // SessionController.output.
        let output: (Recording?) -> KeptOutput? = { recording in
            recording.map { KeptOutput(rate: $0.rate, onAudio: counted($0.append)) }
        }

        let microphoneRecording = try #require(recordings.microphone)
        try microphone.start(
            deviceUID: nil, kept: output(recordings.keptMicrophone),
            onAudio: counted { pcm in
                heardMicrophone.signal()
                let heard = canceller.process(pcm)
                guard !heard.isEmpty else { return }
                microphoneRecording.append(heard)
            })
        let systemRecording = recordings.system
        try system.start(
            onAudio: counted { pcm in
                heardSystem.signal()
                systemRecording.append(pcm)
            }, kept: output(recordings.keptSystem))
        try reference.start(
            onAudio: counted(canceller.feedFarEnd), onRestart: { canceller.reset() })
    }
}
