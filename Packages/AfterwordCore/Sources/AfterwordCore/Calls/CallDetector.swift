import Foundation

/// Tells when a call begins and ends from which call apps use the microphone and play sound, looked at about once a
/// second. Only apps on the list (`CallSource`) are ever passed in: the system's own services open the microphone
/// whenever something plays.
public struct CallDetector: Sendable {
    /// One process of a call app. An app can have several.
    public struct Activity: Sendable, Equatable {
        public let source: CallSource
        public let usesMicrophone: Bool
        public let plays: Bool

        public init(source: CallSource, usesMicrophone: Bool, plays: Bool) {
            self.source = source
            self.usesMicrophone = usesMicrophone
            self.plays = plays
        }
    }

    public enum Event: Sendable, Equatable {
        case began(CallSource)
        case ended(CallSource)
    }

    /// How long an app has the microphone before it counts as a call: past a microphone test or a voice search.
    public static let beginsAfter: TimeInterval = 5
    /// How long an app is quiet before its call is over: past a reconnect or a change of headset.
    public static let endsAfter: TimeInterval = 30

    private struct Watch: Sendable {
        var microphoneSince: TimeInterval?
        var lastActive: TimeInterval
        var isCall = false
    }

    private var watches: [CallSource: Watch] = [:]

    public init() {}

    /// Whether an app has the microphone or is in a call, so it has to be looked at again even once its processes are
    /// gone.
    public var isWatching: Bool { !watches.isEmpty }

    /// The calls going on.
    public var calls: Set<CallSource> { Set(watches.filter(\.value.isCall).keys) }

    /// `now` is in seconds on a clock that only goes forward.
    public mutating func update(_ activities: [Activity], at now: TimeInterval) -> [Event] {
        var events: [Event] = []
        for source in Set(activities.map(\.source)).union(watches.keys).sorted(by: { $0.bundleID < $1.bundleID }) {
            let own = activities.filter { $0.source == source }
            let usesMicrophone = own.contains(where: \.usesMicrophone)
            var watch = watches[source] ?? Watch(lastActive: now)
            watch.microphoneSince = usesMicrophone ? watch.microphoneSince ?? now : nil

            if watch.isCall {
                // An app that lets go of the microphone while muted still plays the others. A browser may be playing
                // another tab, so there only the microphone counts.
                if usesMicrophone || (source.app != .browser && own.contains(where: \.plays)) {
                    watch.lastActive = now
                } else if now - watch.lastActive >= Self.endsAfter {
                    watches[source] = nil
                    events.append(.ended(source))
                    continue
                }
            } else if let since = watch.microphoneSince {
                if now - since >= Self.beginsAfter {
                    watch.isCall = true
                    watch.lastActive = now
                    events.append(.began(source))
                }
            } else {
                watches[source] = nil
                continue
            }
            watches[source] = watch
        }
        return events
    }
}
