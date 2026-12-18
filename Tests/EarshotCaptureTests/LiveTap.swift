@preconcurrency import AVFoundation
import Foundation

@testable import EarshotCapture

/// What the tests of the real process tap share.
enum LiveTap {
    /// Five ~10.7 ms IO cycles (512 frames at 48 kHz), so the IO thread is waiting on a capture's
    /// queue when it frees up.
    static let busy: TimeInterval = 0.05
    /// For a first buffer, a restart, or audio resuming after one. As `SystemAudioCheck`'s first
    /// buffer: buffers follow every ~10 ms once the device runs, and a restart and resume took
    /// under 170 ms.
    static let deliveryTimeout = DispatchTimeInterval.seconds(2)
    /// Five ~10.7 ms IO cycles: a tap still delivering after `stop` would signal several times
    /// within it.
    static let afterStop = DispatchTimeInterval.milliseconds(50)
    /// `stop` took 5–66 ms over 80 runs, the slowest behind the 50 ms `busy`.
    static let stopTimeout = DispatchTimeInterval.seconds(2)

    /// The tap's aggregate device starts only once a tapped process receives audio
    /// (`kAudioAggregateDeviceTapAutoStartKey`), so something must play; at volume 0 the test
    /// is silent.
    static func silence() throws -> AVAudioPlayer {
        let player = try AVAudioPlayer(contentsOf: SystemAudioCheck.ding)
        player.volume = 0
        player.numberOfLoops = -1
        player.play()
        return player
    }

    /// Whether `body` returned within `stopTimeout`. A deadlocked `body` stays blocked on its own
    /// thread, holding what it captured, so the test fails instead of hanging the process.
    static func returns(_ body: @escaping @Sendable () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            body()
            done.signal()
        }
        return done.wait(timeout: .now() + stopTimeout) == .success
    }
}
