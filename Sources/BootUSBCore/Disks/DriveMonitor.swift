import DiskArbitration
import Foundation

/// Watches for disks appearing, disappearing or changing (a card put into a reader) and calls `onChange` once per
/// burst: macOS reports a stick and each of its partitions separately, so events within `settle` seconds collapse
/// into one rescan. Paused while a write runs (the list is frozen then, B-P3.10).
public final class DriveMonitor {
    public var onChange: (() -> Void)?
    public var paused = false
    let settle: TimeInterval
    private var session: DASession?
    private var pending: DispatchWorkItem?

    public init(settle: TimeInterval = 0.8) { self.settle = settle }

    public func start() {
        guard session == nil, let s = DASessionCreate(kCFAllocatorDefault) else { return }
        session = s
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let cb: DADiskAppearedCallback = { _, ctx in
            guard let ctx else { return }
            Unmanaged<DriveMonitor>.fromOpaque(ctx).takeUnretainedValue().poke()
        }
        DARegisterDiskAppearedCallback(s, nil, cb, ctx)
        DARegisterDiskDisappearedCallback(s, nil, cb, ctx)
        let changed: DADiskDescriptionChangedCallback = { _, _, ctx in
            guard let ctx else { return }
            Unmanaged<DriveMonitor>.fromOpaque(ctx).takeUnretainedValue().poke()
        }
        DARegisterDiskDescriptionChangedCallback(s, nil, nil, changed, ctx)
        DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    public func stop() {
        pending?.cancel()
        if let s = session { DASessionUnscheduleFromRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) }
        session = nil
    }

    /// Called for every disk event: schedules one rescan after things settle.
    public func poke() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.paused else { return }
            self.onChange?()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: work)
    }

    deinit { stop() }
}
