import CoreMedia

enum HostClock {
    static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
}

/// Maps source timestamps (host clock) to output timestamps, removing paused stretches.
///
/// Every capture source (screen, system audio, mic, camera) is stamped on the host clock,
/// so one timeline can retime all of them consistently. Decisions are made by a sample's
/// own timestamp, not by when it arrives: a buffer captured just before Pause but
/// delivered just after still lands in the file.
struct PauseTimeline: Equatable {
    private(set) var start: CMTime = .invalid
    private(set) var end: CMTime = .invalid
    private(set) var pauses: [CMTimeRange] = []
    private(set) var openPauseStart: CMTime = .invalid

    var hasStarted: Bool { start.isValid }
    var isPaused: Bool { openPauseStart.isValid }
    var isStopped: Bool { end.isValid }

    mutating func begin(at t: CMTime) {
        start = t
        end = .invalid
        pauses = []
        openPauseStart = .invalid
    }

    mutating func pause(at t: CMTime) {
        guard hasStarted, !isPaused, !isStopped else { return }
        openPauseStart = max(t, start)
    }

    mutating func resume(at t: CMTime) {
        guard isPaused else { return }
        let resumeAt = max(t, openPauseStart)
        pauses.append(CMTimeRange(start: openPauseStart, end: resumeAt))
        openPauseStart = .invalid
    }

    /// Marks the end. If paused, the recording ends where the pause began.
    mutating func stop(at t: CMTime) {
        guard hasStarted, !isStopped else { return }
        if isPaused {
            // End where the pause began. Don't record the trailing pause as a range: the end
            // instant would fall inside it and be dropped.
            end = openPauseStart
            openPauseStart = .invalid
        } else {
            end = max(t, start)
        }
    }

    /// Output time for a source timestamp, or nil when the sample must be dropped
    /// (before start, after end, or inside a pause).
    func outputTime(for pts: CMTime) -> CMTime? {
        guard hasStarted, pts.isValid, pts >= start else { return nil }
        if isStopped && pts > end { return nil }
        if isPaused && pts >= openPauseStart { return nil }
        var offset = CMTime.zero
        for range in pauses {
            if pts >= range.end {
                offset = offset + range.duration
            } else if pts >= range.start {
                return nil
            }
        }
        return pts - offset
    }

    /// Total paused duration strictly before `pts`.
    func offset(for pts: CMTime) -> CMTime? {
        guard let out = outputTime(for: pts) else { return nil }
        return pts - out
    }

    /// Recorded (un-paused) seconds as of `now`.
    func elapsed(at now: CMTime) -> Double {
        guard hasStarted else { return 0 }
        let effectiveNow: CMTime
        if isStopped { effectiveNow = end }
        else if isPaused { effectiveNow = openPauseStart }
        else { effectiveNow = now }
        var total = effectiveNow - start
        for range in pauses where range.end <= effectiveNow {
            total = total - range.duration
        }
        return max(0, total.seconds)
    }

    var totalPaused: CMTime {
        pauses.reduce(CMTime.zero) { $0 + $1.duration }
    }
}
