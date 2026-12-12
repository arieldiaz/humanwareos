import Foundation

/// The elapsed time of a recording in progress, with tenths of a second, so
/// the display moves as soon as the microphone is live instead of sitting at
/// zero for the first second.
public enum ElapsedClock {
    /// `0:00.0`, `1:05.3`, `1:00:05.3`. Tenths are cut, never rounded up, so
    /// the clock never shows time that has not passed; a negative interval is zero.
    public static func text(_ seconds: TimeInterval) -> String {
        let tenths = Int((max(0, seconds.isFinite ? seconds : 0) * 10).rounded(.down))
        let (whole, tenth) = (tenths / 10, tenths % 10)
        let (hours, minutes, secs) = (whole / 3600, whole / 60 % 60, whole % 60)
        let two = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        return hours > 0 ? "\(hours):\(two(minutes)):\(two(secs)).\(tenth)" : "\(minutes):\(two(secs)).\(tenth)"
    }
}
