import CoreAudio
import Foundation
import Testing
import os

@testable import EarshotCapture

/// The real rate listener: changes the Mac's output sample rate while capturing, then puts it
/// back. Opt-in on its own (`mise run test-capture-rate`), so `test-capture` never touches the
/// output's settings.
@Suite(
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["EARSHOT_CAPTURE_RATE"] == "1"))
struct SystemCaptureRateTests {
    /// The tap is rebuilt at each new rate and keeps real time at it: a tap that read the wrong
    /// rate would deliver 8% too much or too little (44.1 vs 48 kHz).
    @Test func followsTheOutputsSampleRate() throws {
        let output = try SystemAudioCapture.defaultOutputDevice()
        let original = try SystemAudioCapture.rate(of: output)
        print("the output runs at \(original) Hz; this test puts it back afterwards")
        let available = try Self.availableRates(of: output)
        for rate in [44_100.0, 48_000] where !available.contains(where: { $0 ~= rate }) {
            try Test.cancel("the output does not offer \(rate) Hz, only \(available)")
        }
        defer {
            do {
                try Self.setRate(original, of: output)
            } catch {
                Issue.record("could not restore \(original) Hz: \(error)")
            }
        }
        let player = try LiveTap.silence()
        defer { player.stop() }

        let bytes = OSAllocatedUnfairLock(initialState: 0)
        let delivered = DispatchSemaphore(value: 0)
        let restarted = DispatchSemaphore(value: 0)
        let capture = SystemAudioCapture()
        try capture.start(
            onAudio: { pcm in
                bytes.withLock { $0 += pcm.count }
                delivered.signal()
            }, onRestart: { restarted.signal() })
        try #require(delivered.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success)

        for rate in [original == 44_100 ? 48_000 : 44_100, original] {
            try Self.setRate(rate, of: output)
            try #require(
                restarted.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success,
                "no restart at \(rate) Hz")
            while restarted.wait(timeout: .now() + Self.settle) == .success {}
            while delivered.wait(timeout: .now()) == .success {}
            try #require(
                delivered.wait(timeout: .now() + LiveTap.deliveryTimeout) == .success,
                "no audio at \(rate) Hz")
            let clock = ContinuousClock()
            let (started, before) = (clock.now, bytes.withLock { $0 })
            Thread.sleep(forTimeInterval: Self.window)
            let elapsed = (clock.now - started) / .seconds(1)
            let seconds = Double(bytes.withLock { $0 } - before) / 32_000
            #expect(
                abs(seconds - elapsed) / elapsed < 0.03,
                "captured \(seconds) s in \(elapsed) s at \(rate) Hz")
        }
        #expect(LiveTap.returns { capture.stop() }, "stop did not return")
    }

    /// Going back to 48 kHz restarted the tap twice, 69 ms apart; this waits out the second
    /// with room to spare, so it cannot cut into the measured window.
    private static let settle = DispatchTimeInterval.milliseconds(500)
    /// 3% of it, the tolerance, is 150 ms: over ten buffers of ~11.6 ms at 44.1 kHz, so the
    /// buffer the window starts on cannot decide it; the 8% error it exists for is 400 ms.
    private static let window: TimeInterval = 5

    private static func address(_ selector: AudioObjectPropertySelector)
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func check(_ status: OSStatus, _ call: String) throws {
        guard status == noErr else { throw CaptureError.coreAudio(call, status) }
    }

    private static func setRate(_ rate: Float64, of device: AudioObjectID) throws {
        var address = address(kAudioDevicePropertyNominalSampleRate)
        var rate = rate
        try check(
            AudioObjectSetPropertyData(
                device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &rate),
            "set rate")
    }

    /// The device's nominal rates, each a range or a single rate.
    private static func availableRates(of device: AudioObjectID) throws
        -> [ClosedRange<Float64>]
    {
        var address = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size = UInt32(0)
        try check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "rates size")
        var ranges = [AudioValueRange](
            repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges), "rates")
        return ranges.map { $0.mMinimum...$0.mMaximum }
    }
}
