import Foundation

/// Notes a speech-model load that ended with the process itself (adapted from anomalyco/hex's
/// `ParakeetLoadGuard`, MIT). iOS ends a keyboard extension that passes its memory limit while
/// Core ML loads a model, and a keyboard that loaded it again on every open would end the same
/// way every time. After two interrupted loads in a row the model is set aside for a day, and
/// only for this build, so dictation goes to another engine instead. The containing app forgets
/// the record when it installs the model again.
public struct KeyboardModelLoadGuard {
    /// How long a set-aside model stays set aside.
    public static let setAsideDuration: TimeInterval = 24 * 60 * 60

    private let loadingKey: String
    private let interruptionsKey: String
    private let setAsideAtKey: String
    private let setAsideBuildKey: String
    private let defaults: UserDefaults
    private let build: String
    private let now: () -> Date

    /// `model` names the keys (for example "keyboardCohereNano"); `defaults` should be the App
    /// Group's, so the app can forget them.
    public init(
        model: String,
        defaults: UserDefaults,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        now: @escaping () -> Date = Date.init
    ) {
        loadingKey = "\(model).loadStartedAt"
        interruptionsKey = "\(model).loadInterruptions"
        setAsideAtKey = "\(model).setAsideAt"
        setAsideBuildKey = "\(model).setAsideBuild"
        self.defaults = defaults
        self.build = build
        self.now = now
    }

    /// Once per process: a load still marked as running belonged to a process that ended. The
    /// second in a row sets the model aside.
    public func noteLaunch() {
        guard defaults.object(forKey: loadingKey) != nil else { return }
        defaults.removeObject(forKey: loadingKey)
        let interruptions = defaults.integer(forKey: interruptionsKey) + 1
        defaults.set(interruptions, forKey: interruptionsKey)
        if interruptions >= 2 { setAside() }
    }

    /// Set aside now: two loads in a row ended the process, within the last day, on this build.
    public var isSetAside: Bool {
        guard let at = defaults.object(forKey: setAsideAtKey) as? Double,
              defaults.string(forKey: setAsideBuildKey) == build else { return false }
        return now().timeIntervalSince1970 - at < Self.setAsideDuration
    }

    public func begin() {
        defaults.set(now().timeIntervalSince1970, forKey: loadingKey)
    }

    public func setAside() {
        defaults.set(now().timeIntervalSince1970, forKey: setAsideAtKey)
        defaults.set(build, forKey: setAsideBuildKey)
    }

    /// A load that returned, loaded or not; only a loaded one clears what came before.
    public func end(loaded: Bool) {
        defaults.removeObject(forKey: loadingKey)
        if loaded { forget() }
    }

    /// Forgets interrupted loads (a fresh install, or a person asking to try again).
    public func forget() {
        for key in [loadingKey, interruptionsKey, setAsideAtKey, setAsideBuildKey] {
            defaults.removeObject(forKey: key)
        }
    }
}
