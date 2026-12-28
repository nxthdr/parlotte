#if DEBUG
import AppKit

/// Plays trackpad scroll gestures into a scroll view, in-process: no
/// Accessibility permission, works headless, never touches the real cursor.
@MainActor
enum DebugScroll {
    /// Two-finger flick up: accelerating, then decaying, then a second of
    /// rest. Samples the list once per frame (`ms`
    /// apart, ~17 when the app keeps up). `sent` is the total
    /// distance asked for so far; `fromBottom` is where the list really is.
    /// Whatever happens above the reader, `fromBottom` must only ever grow by
    /// what the fingers asked for.
    /// `times` flicks follow each other without a pause.
    static func flickUp(_ list: NSScrollView, speed scale: Double, times: Int) async throws -> [[String: Int]] {
        var samples: [[String: Int]] = []
        var sent = 0
        let start = ContinuousClock.now
        func sample() {
            let clip = list.contentView
            let height = list.documentView?.frame.height ?? 0
            samples.append([
                "ms": Int((ContinuousClock.now - start) / .milliseconds(1)),
                "sent": sent,
                "fromBottom": Int((height - clip.bounds.maxY).rounded()),
                "fromTop": Int(clip.bounds.minY.rounded()),
            ])
        }
        func frame() async throws { try await Task.sleep(for: .milliseconds(16)) }

        sample()
        // Accelerate, then decay like momentum. It's all sent as finger
        // movement: AppKit ignores momentum events it didn't generate.
        var deltas = [4, 10, 20, 30, 40, 40]
        var speed = 40.0
        while speed >= 1 { deltas.append(Int(speed)); speed *= 0.95 }

        // CGScrollPhase: 1 began, 2 changed, 4 ended.
        for _ in 0..<times {
            for (i, base) in deltas.enumerated() {
                let delta = Int(Double(base) * scale)
                sent += delta
                post(delta, phase: i == 0 ? 1 : 2, to: list)
                try await frame()
                sample()
            }
            // AppKit drops a movement it hasn't shown yet when the fingers
            // lift, which on a slow frame would look like the list jumping.
            // Real fingers rest for longer than that. If the list doesn't
            // catch up, the samples show it.
            for _ in 0..<10 where samples.last!["fromBottom"]! - samples[0]["fromBottom"]! < sent {
                try await frame()
                sample()
            }
            post(0, phase: 4, to: list)
        }
        for _ in 0..<60 {
            try await frame()
            sample()
        }
        return samples
    }

    private static func post(_ delta: Int, phase: Int64, to list: NSScrollView) {
        guard let cg = CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
            wheel1: Int32(delta), wheel2: 0, wheel3: 0
        ) else { return }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        guard let event = NSEvent(cgEvent: cg) else { return }
        list.scrollWheel(with: event)
    }
}
#endif
