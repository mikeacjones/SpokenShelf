import Foundation

/// Where synced settings travel: iCloud's key-value store in the app, an
/// in-memory one in tests (two of them joined stand in for two devices).
@MainActor
protocol CloudKeyValueStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    /// Every key the store holds.
    var keys: [String] { get }
    /// Called when another device changed something.
    var onExternalChange: (() -> Void)? { get set }
    func synchronize()
}

/// Keeps a chosen set of `UserDefaults` keys the same on every device
/// signed in to one iCloud account. It knows nothing of what the keys
/// mean: it mirrors values, and tells the app which keys it changed.
///
/// One rule, `reconcile`, serves launch, a local change and a change from
/// another device: per key, the side written last wins. Each write carries
/// a time, kept beside the value in the cloud and remembered locally, so a
/// device can tell "the cloud has something newer than I have seen" from
/// "I changed this since".
@MainActor
final class SettingsSync {
    static let enabledKey = "settings.icloudSync"
    /// A value larger than this is not sent: the whole store holds 1 MB.
    static let largestValue = 200_000

    private struct EntryCache {
        var local: Any?
        var remote: Entries
        var known: Entries
    }

    private let defaults: UserDefaults
    private let cloud: CloudKeyValueStore
    private let keys: Set<String>
    private let prefixes: [String]
    /// Keys whose value is many entries, one per book (each book's speed,
    /// as a dictionary; the books with voice boost on, as a list). They
    /// are synced entry by entry: see `reconcileEntries`.
    private let perEntry: Set<String>
    /// Those of them that the app keeps as a list of the entries that
    /// are on, not as a dictionary.
    private let perEntryLists: Set<String>
    private let now: () -> Date
    nonisolated(unsafe) private var observer: NSObjectProtocol?
    private var isApplying = false
    private var isStarted = false
    private var localChangeTask: Task<Void, Never>?
    private var lastSyncedSnapshot: [String: Any] = [:]
    private var pendingSnapshot: [String: Any]?
    private var entryCaches: [String: EntryCache] = [:]
    /// Told which keys were replaced by another device's values.
    var onPulled: (([String]) -> Void)?

    init(defaults: UserDefaults, cloud: CloudKeyValueStore, keys: [String], prefixes: [String] = [], perEntry: [String] = [],
         perEntryLists: [String] = [], now: @escaping () -> Date = Date.init) {
        self.perEntry = Set(perEntry).union(perEntryLists)
        self.perEntryLists = Set(perEntryLists)
        self.defaults = defaults
        self.cloud = cloud
        self.keys = Set(keys)
        self.prefixes = prefixes
        self.now = now
    }

    deinit {
        localChangeTask?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// On unless turned off; the choice itself stays on this device.
    var isEnabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set {
            let was = isEnabled
            if was, !newValue, localChangeTask != nil {
                reconcile()
            }
            isApplying = true
            defaults.set(newValue, forKey: Self.enabledKey)
            // Off: remember each value as it stands, so that a change made
            // while off is known for one when sync comes back on, and is
            // sent, not overwritten by what the cloud held meanwhile.
            if was, !newValue { defaults.set(try? PropertyListSerialization.data(fromPropertyList: syncedValues(), format: .binary, options: 0), forKey: Self.shadowKey) }
            isApplying = false
            if newValue, !was, isStarted {
                changedWhileOff = keysChangedSinceShadow()
                defaults.removeObject(forKey: Self.shadowKey)
                reconcile()
                changedWhileOff = []
            }
        }
    }

    /// Begins mirroring: brings this device and the cloud into step, then
    /// follows changes from either side.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        cloud.onExternalChange = { [weak self] in self?.reconcile() }
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.localChanged() }
        }
        cloud.synchronize()
        reconcile()
    }

    private func localChanged() {
        // Writing a pulled value is not a local change.
        guard !isApplying, isEnabled, isStarted else { return }
        let current = syncedValues()
        if localChangeTask != nil {
            if Self.same(current as NSDictionary, lastSyncedSnapshot as NSDictionary) {
                localChangeTask?.cancel()
                localChangeTask = nil
                pendingSnapshot = nil
                return
            }
            if let pendingSnapshot, Self.same(current as NSDictionary, pendingSnapshot as NSDictionary) {
                return
            }
        } else if Self.same(current as NSDictionary, lastSyncedSnapshot as NSDictionary) {
            return
        }
        pendingSnapshot = current
        localChangeTask?.cancel()
        localChangeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled, let self else { return }
            self.localChangeTask = nil
            self.pendingSnapshot = nil
            self.reconcile()
        }
    }

    private static let shadowKey = "icloud.valuesWhenTurnedOff"
    /// Keys the listener changed while sync was off; they go to the cloud
    /// when it is turned on again.
    private var changedWhileOff: Set<String> = []

    private func syncedValues() -> [String: Any] {
        if prefixes.isEmpty {
            var values: [String: Any] = [:]
            for key in keys.union(perEntry) {
                if let value = defaults.object(forKey: key) { values[key] = value }
            }
            return values
        }
        return defaults.dictionaryRepresentation().filter { isSynced($0.key) }
    }

    private func keysChangedSinceShadow() -> Set<String> {
        guard let data = defaults.data(forKey: Self.shadowKey),
              let shadow = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        let now = syncedValues()
        return Set(Set(shadow.keys).union(now.keys).filter { !Self.same(shadow[$0], now[$0]) })
    }

    private func isSynced(_ key: String) -> Bool {
        keys.contains(key) || perEntry.contains(key) || prefixes.contains { key.hasPrefix($0) }
    }

    private static func stampKey(_ key: String) -> String { "at." + key }
    private func localStampKey(_ key: String) -> String { "icloud.seen." + key }

    private var isReconciling = false
    private var reconcileAgain = false

    /// Brings both sides into step, key by key.
    func reconcile() {
        localChangeTask?.cancel()
        localChangeTask = nil
        pendingSnapshot = nil
        guard isEnabled, isStarted else { return }
        // A change that arrives while this runs is taken in a pass of its
        // own afterwards, not in the middle of this one.
        guard !isReconciling else { reconcileAgain = true; return }
        isReconciling = true
        defer {
            isReconciling = false
            if reconcileAgain {
                reconcileAgain = false
                reconcile()
            }
        }
        let cloudKeys = cloud.keys.filter { !$0.hasPrefix("at.") && isSynced($0) }
        let localKeys: [String]
        if prefixes.isEmpty {
            localKeys = keys.filter { defaults.object(forKey: $0) != nil }
        } else {
            localKeys = defaults.dictionaryRepresentation().keys.filter(isSynced)
        }
        var pulled: [String] = []
        var pushedAny = false
        // The per-entry keys always, present or not: a device that has
        // never had one still notes that it has synced it, so that its
        // first entry is given a time like any later one.
        for key in Set(cloudKeys).union(localKeys).union(perEntry).sorted() {
            if perEntry.contains(key) {
                let did = reconcileEntries(of: key)
                if did.pulled { pulled.append(key) }
                if did.pushed { pushedAny = true }
                continue
            }
            let local = defaults.object(forKey: key)
            let remote = cloud.object(forKey: key)
            let seen = defaults.double(forKey: localStampKey(key))
            let written = cloud.object(forKey: Self.stampKey(key)) as? Double ?? 0
            if Self.same(local, remote) {
                if written > seen { remember(written, for: key) }
                continue
            }
            if written > seen, !changedWhileOff.contains(key) {
                // The cloud has a write this device has not seen.
                isApplying = true
                if let remote { defaults.set(remote, forKey: key) } else { defaults.removeObject(forKey: key) }
                isApplying = false
                remember(written, for: key)
                pulled.append(key)
            } else {
                // Changed here since the cloud's value was last seen.
                if let local, Self.size(of: local) > Self.largestValue { continue }
                let stamp = max(now().timeIntervalSince1970, written + 0.001)
                cloud.set(local, forKey: key)
                cloud.set(stamp, forKey: Self.stampKey(key))
                remember(stamp, for: key)
                pushedAny = true
            }
        }
        lastSyncedSnapshot = syncedValues()
        if pushedAny { cloud.synchronize() }
        if !pulled.isEmpty { onPulled?(pulled) }
    }

    // MARK: Values of many entries

    /// One entry of a per-entry value as it travels: when it was last
    /// changed ("t") and its value ("v"); no value means it was removed.
    private typealias Entries = [String: [String: Any]]
    private func entriesKey(_ key: String) -> String { "icloud.entries." + key }
    /// A removed entry is remembered this long, so that a device that
    /// has been away does not bring it back.
    static let removedEntryLife: TimeInterval = 180 * 86_400

    /// Syncs a value of many entries entry by entry, so that two devices
    /// each changing a different book while apart both keep both, and a
    /// book turned off on one stays off. Every entry carries the time it
    /// was last changed; for each entry the later change wins, on every
    /// device alike. The cloud holds the entries with their times; the
    /// app's own value on the device is rebuilt from them.
    private func reconcileEntries(of key: String) -> (pulled: Bool, pushed: Bool) {
        let local = defaults.object(forKey: key)
        let theirs = cloudEntries(key)
        if let cached = entryCaches[key],
           Self.same(local, cached.local),
           Self.same(theirs as NSDictionary, cached.remote as NSDictionary) {
            return (false, false)
        }
        let isList = perEntryLists.contains(key)
        let current: [String: Any] = (local as? [String: Any]) ?? Dictionary(uniqueKeysWithValues: ((local as? [String]) ?? []).map { ($0, true as Any) })
        let known = entryCaches[key]?.known ?? (defaults.dictionary(forKey: entriesKey(key)) as? Entries)
        // What this device has not synced before is older than anything
        // with a time: on a first sync the two sides are combined, and
        // where they differ the cloud's entry stands.
        let clock = now().timeIntervalSince1970
        // A change made here is later than what it changes, whatever
        // this device's clock says: a clock that runs behind must not
        // have its own change undone by the entry it just replaced.
        // Later, too, than every entry this device has seen: with more
        // entries than are kept, a new one stamped by a slow clock would
        // otherwise be the first to be dropped.
        let newestSeen = (Array((known ?? [:]).values) + Array(theirs.values)).reduce(0.0) { max($0, $1["t"] as? Double ?? 0) }
        let stamp = known == nil ? 0 : max(clock, newestSeen + 0.001)
        var mine = known ?? [:]
        for (entry, value) in current where !Self.same(mine[entry]?["v"], value) { mine[entry] = ["t": stamp, "v": value] }
        for (entry, record) in mine where record["v"] != nil && current[entry] == nil { mine[entry] = ["t": stamp] }

        var merged = mine
        for (entry, record) in theirs where merged[entry].map({ Self.isLater(record, than: $0) }) ?? true { merged[entry] = record }
        let cutoff = clock - Self.removedEntryLife
        merged = merged.filter { $0.value["v"] != nil || ($0.value["t"] as? Double ?? 0) > cutoff }
        // No more than fits: the entries changed longest ago are let go,
        // removal markers before values. A book whose speed was set years
        // ago goes back to the default speed, on every device alike.
        if merged.count > Self.mostEntries {
            let newestFirst = merged.sorted {
                let (a, b) = ($0.value["t"] as? Double ?? 0, $1.value["t"] as? Double ?? 0)
                return a != b ? a > b : $0.key < $1.key
            }
            merged = Dictionary(uniqueKeysWithValues: newestFirst.prefix(Self.mostEntries).map { ($0.key, $0.value) })
        }

        let kept = merged.compactMapValues { $0["v"] }
        var result = (pulled: false, pushed: false)
        var nextLocal = local
        isApplying = true
        if !Self.same(kept as NSDictionary, current as NSDictionary) {
            if kept.isEmpty {
                defaults.removeObject(forKey: key)
                nextLocal = nil
            } else {
                let value: Any = isList ? kept.keys.sorted() : kept
                defaults.set(value, forKey: key)
                nextLocal = value
            }
            result.pulled = true
        }
        if !Self.same(merged as NSDictionary, (known ?? [:]) as NSDictionary) || known == nil { defaults.set(merged, forKey: entriesKey(key)) }
        isApplying = false
        if !Self.same(merged as NSDictionary, theirs as NSDictionary) {
            cloud.set(merged, forKey: key)
            result.pushed = true
        }
        entryCaches[key] = EntryCache(local: nextLocal, remote: result.pushed ? merged : theirs, known: merged)
        return result
    }

    /// The most entries one per-entry value keeps. At about 75 bytes an
    /// entry this is well inside `largestValue`.
    static let mostEntries = 1_500

    /// The cloud's entries, each checked: a time, and a value that is a
    /// number or a flag (a speed, or "on") or none at all. Anything else
    /// is not one of ours and is left out, so that one bad entry cannot
    /// spoil the value the app reads.
    private func cloudEntries(_ key: String) -> Entries {
        guard let raw = cloud.object(forKey: key) as? Entries else { return [:] }
        return raw.filter { $0.value["t"] is Double && ($0.value["v"] == nil || $0.value["v"] is NSNumber) }
    }

    /// Later by time; at the same time, by a fixed order of the values,
    /// so that every device picks the same one.
    private static func isLater(_ a: [String: Any], than b: [String: Any]) -> Bool {
        let (at, bt) = (a["t"] as? Double ?? 0, b["t"] as? Double ?? 0)
        if at != bt { return at > bt }
        return String(describing: a["v"] ?? "") > String(describing: b["v"] ?? "")
    }

    private func remember(_ stamp: Double, for key: String) {
        isApplying = true
        defaults.set(stamp, forKey: localStampKey(key))
        isApplying = false
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case (let a as NSObject, let b as NSObject): a.isEqual(b)
        default: false
        }
    }

    private static func size(of value: Any) -> Int {
        (try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).count) ?? 0
    }
}

/// iCloud's key-value store. Without the iCloud capability, or signed out
/// of iCloud, it holds nothing and changes nothing, and the app is as it
/// was.
@MainActor
final class UbiquitousCloudStore: CloudKeyValueStore {
    private let store = NSUbiquitousKeyValueStore.default
    nonisolated(unsafe) private var observer: NSObjectProtocol?
    var onExternalChange: (() -> Void)?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onExternalChange?() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func object(forKey key: String) -> Any? { store.object(forKey: key) }
    func set(_ value: Any?, forKey key: String) {
        if let value { store.set(value, forKey: key) } else { store.removeObject(forKey: key) }
    }
    var keys: [String] { Array(store.dictionaryRepresentation.keys) }
    func synchronize() { store.synchronize() }
}
