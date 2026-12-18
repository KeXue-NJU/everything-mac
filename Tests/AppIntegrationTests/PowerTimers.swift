import AppKit
import Foundation
import IndexCore

private extension IndexCacheWriter {
    func hold(_ entered: DispatchSemaphore, until release: DispatchSemaphore) {
        entered.signal()
        precondition(release.wait(timeout: .now() + 10) == .success)
    }
}

@MainActor private final class TestClock {
    var waits: [(Duration, CheckedContinuation<Void, Never>)] = []
    func sleep(_ interval: Duration) async {
        await withCheckedContinuation { waits.append((interval, $0)) }
    }
    func tick() -> [Duration] {
        defer { waits.removeAll() }
        for (_, waiter) in waits { waiter.resume() }
        return waits.map(\.0).sorted()
    }
}

@main struct PowerTimers {
    @MainActor static func main() async throws {
        let suite = "power-\(UUID())", fm = FileManager.default
        let prefs = UserDefaults(suiteName: suite)!
        let base = fm.temporaryDirectory.appendingPathComponent(suite)
        let tree = base.appendingPathComponent("tree"), cache = tree.appendingPathComponent("index.idx")
        try fm.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: suite); try? fm.removeItem(at: base) }
        try Data().write(to: cache) // include the saved cache itself in the scanned tree
        let writer = IndexCacheWriter()
        let index = IndexActor(rules: .defaults, preferencesSuiteName: suite, cacheURL: cache, cacheWriter: writer,
            diskScanner: { ParallelScanner.scan(root: tree.path, rules: $0, volID: 1, workers: 2,
                                               isCancelled: $1, progress: $2) }, networkMounts: { [] })
        let model = AppModel(index: index, preferences: prefs)
        _ = NSApplication.shared
        let delegate = AppDelegate()
        delegate.model = model
        let clock = TestClock()
        func power(_ ac: Bool) {
            model.updatePowerTimers(onAC: ac) { await clock.sleep($0) }
        }
        var passed = true
        func saved() -> Int { index.activitySnapshot().events.filter { $0.kind == .cacheSaved }.count }
        func tick(_ label: String, ac: Bool, writes: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while clock.waits.count < (ac ? 2 : 1) {
                precondition(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
            let before = saved(), intervals = clock.tick()
            while clock.waits.count < intervals.count {
                precondition(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
            print(label, intervals, "writes", saved() - before)
            passed = passed && intervals == (ac ? [.seconds(2), .seconds(600)] : [.seconds(60)])
                && saved() - before == writes
        }
        func event(_ id: UInt64, add name: String? = nil) async throws {
            if let name { try Data([1]).write(to: tree.appendingPathComponent(name)) }
            await index.enqueueChanges([.init(path: tree.path, mustScanSubtree: false, eventID: id)])
            try await Task.sleep(for: .milliseconds(700))
            if let name {
                let hits = await index.search(name, matchPath: false, sort: .name, ascending: true)
                precondition(hits.count == 1)
            }
        }
        let built = await index.rescanAll()
        precondition(built)
        await index.flush()
        let id = try IndexCache.load(from: cache).1
        power(true)
        try await event(id + 1)
        try await tick("AC unchanged", ac: true, writes: 0)
        try await event(id + 2, add: "first.txt")
        try await tick("AC changed", ac: true, writes: 1)
        power(false)
        _ = clock.tick() // release cancelled sleeps
        try await event(id + 3, add: "second.txt")
        try await tick("battery changed", ac: false, writes: 0)
        power(true)
        _ = clock.tick()
        try await tick("AC resumed", ac: true, writes: 1)
        try await event(id + 4, add: "retry.txt")
        try fm.removeItem(at: cache)
        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        try await tick("write failure", ac: true, writes: 0)
        precondition(index.activitySnapshot().cache.lastOperation == .cacheSaveFailed)
        try fm.removeItem(at: cache)
        try await tick("retry", ac: true, writes: 1)
        try await tick("after retry", ac: true, writes: 0)
        let temporary = tree.appendingPathComponent(".index-\(UUID()).tmp")
        try Data().write(to: temporary)
        try await event(id + 4)
        try await tick("cache temporary file", ac: true, writes: 0)
        try fm.removeItem(at: temporary)
        for offset in 5...6 {
            power(offset == 5)
            try await event(id + UInt64(offset), add: "exit-\(offset).txt")
            delegate.applicationWillTerminate(Notification(name: .init("exit")))
            let (loaded, checkpoint, _) = try IndexCache.load(from: cache)
            precondition(loaded.liveCount(volID: 1) == offset + 1 && checkpoint == id + UInt64(offset))
            print("exit + reload", offset, checkpoint - id)
        }
        try await event(id + 7)
        delegate.applicationWillTerminate(Notification(name: .init("exit")))
        let checkpoint = try IndexCache.load(from: cache).1
        precondition(checkpoint == id + 7)

        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        Task.detached { await writer.hold(entered, until: release) }
        precondition(entered.wait(timeout: .now() + 5) == .success)
        let pending = Task { await index.flush() }
        let deadline = ContinuousClock.now + .seconds(5)
        while index.activitySnapshot().cache.lastOperation != .cacheSaveStarted {
            precondition(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await event(id + 8, add: "during-save.txt")
        release.signal()
        await pending.value
        let previous = try IndexCache.load(from: cache)
        precondition(previous.1 == id + 7 && previous.0.liveCount(volID: 1) == 7)
        power(true)
        _ = clock.tick()
        try await tick("edit during save", ac: true, writes: 1)
        let current = try IndexCache.load(from: cache)
        precondition(current.1 == id + 8 && current.0.liveCount(volID: 1) == 8)
        if !passed { print("Power policy mismatch"); exit(1) }
        print("PASS: power timers")
    }
}
