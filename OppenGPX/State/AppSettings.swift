import Foundation
import Observation

/// The UI language: follow the system, or force Turkish or English.
public enum AppLanguage: String, CaseIterable, Sendable {
    case system, turkish = "tr", english = "en"

    public var catalogKey: String {
        switch self {
        case .system: "settings.language.system"
        case .turkish: "settings.language.turkish"
        case .english: "settings.language.english"
        }
    }

    /// The locale the UI uses: the system's for `.system`, else Turkish or English.
    public func locale(system: Locale = .current) -> Locale {
        switch self {
        case .system: system
        case .turkish: Locale(identifier: "tr_TR")
        case .english: Locale(identifier: "en_US")
        }
    }
}

/// User settings, stored in `UserDefaults` (a per-user convenience; no accounts, nothing leaves the device). Values read
/// from disk are sanitised (clamped or reset) so a hand-edited preference file cannot produce nonsense.
@MainActor
@Observable
public final class AppSettings {
    public static let languageKey = "ogpx.settings.language"
    public static let activityKey = "ogpx.settings.defaultActivity"
    public static let sizeKey = "ogpx.settings.defaultSizeKm"
    public static let runPaceKey = "ogpx.settings.runSecondsPerKm"
    public static let walkPaceKey = "ogpx.settings.walkSecondsPerKm"
    public static let ridePaceKey = "ogpx.settings.rideKmh"

    /// Ranges of the pace controls (also the clamp applied to stored values).
    public static let runWalkSecondsPerKmRange: ClosedRange<Double> = 150...1_200   // 2:30 ... 20:00 per km
    public static let rideKmhRange: ClosedRange<Double> = 5...50
    public static let paceStepSeconds = 5.0
    public static let rideStepKmh = 0.5

    public static let defaultPace = ActivityPace()

    public var language: AppLanguage = .system {
        didSet {
            guard language != oldValue else { return }
            defaults.set(language.rawValue, forKey: Self.languageKey)
            Self.syncSystemLanguage(language, in: defaults)
        }
    }

    public var defaultActivity: RoutingActivity = .running {
        didSet {
            guard defaultActivity != oldValue else { return }
            defaults.set(defaultActivity.rawValue, forKey: Self.activityKey)
            onDefaultActivityChange?(oldValue, defaultActivity)
        }
    }

    /// 1...30 km in 0.5 km steps.
    public var defaultSizeKm: Double = ShapeSizing.defaultTargetKm {
        didSet {
            let fixed = AppModel.snappedSize(defaultSizeKm)
            if fixed != defaultSizeKm { defaultSizeKm = fixed; return }
            guard defaultSizeKm != oldValue else { return }
            defaults.set(defaultSizeKm, forKey: Self.sizeKey)
            onDefaultSizeChange?(oldValue, defaultSizeKm)
        }
    }

    public var runningSecondsPerKilometer: Double = defaultPace.runningSecondsPerKilometer {
        didSet {
            let fixed = Self.clampedSeconds(runningSecondsPerKilometer, fallback: Self.defaultPace.runningSecondsPerKilometer)
            if fixed != runningSecondsPerKilometer { runningSecondsPerKilometer = fixed; return }
            defaults.set(runningSecondsPerKilometer, forKey: Self.runPaceKey)
        }
    }

    public var walkingSecondsPerKilometer: Double = defaultPace.walkingSecondsPerKilometer {
        didSet {
            let fixed = Self.clampedSeconds(walkingSecondsPerKilometer, fallback: Self.defaultPace.walkingSecondsPerKilometer)
            if fixed != walkingSecondsPerKilometer { walkingSecondsPerKilometer = fixed; return }
            defaults.set(walkingSecondsPerKilometer, forKey: Self.walkPaceKey)
        }
    }

    public var cyclingKilometersPerHour: Double = defaultPace.cyclingKilometersPerHour {
        didSet {
            let fixed = Self.clampedSpeed(cyclingKilometersPerHour, fallback: Self.defaultPace.cyclingKilometersPerHour)
            if fixed != cyclingKilometersPerHour { cyclingKilometersPerHour = fixed; return }
            defaults.set(cyclingKilometersPerHour, forKey: Self.ridePaceKey)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    /// Called with (old, new) when the default changes; the app model moves the current choice along if it was untouched.
    @ObservationIgnored public var onDefaultActivityChange: ((RoutingActivity, RoutingActivity) -> Void)?
    @ObservationIgnored public var onDefaultSizeChange: ((Double, Double) -> Void)?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Loading assigns through the property observers; writing the same (sanitised) value back is harmless.
        if let raw = defaults.string(forKey: Self.languageKey), let value = AppLanguage(rawValue: raw) { language = value }
        if let raw = defaults.string(forKey: Self.activityKey), let value = RoutingActivity(rawValue: raw) { defaultActivity = value }
        if defaults.object(forKey: Self.sizeKey) != nil { defaultSizeKm = AppModel.snappedSize(defaults.double(forKey: Self.sizeKey)) }
        if defaults.object(forKey: Self.runPaceKey) != nil {
            runningSecondsPerKilometer = Self.clampedSeconds(defaults.double(forKey: Self.runPaceKey), fallback: Self.defaultPace.runningSecondsPerKilometer)
        }
        if defaults.object(forKey: Self.walkPaceKey) != nil {
            walkingSecondsPerKilometer = Self.clampedSeconds(defaults.double(forKey: Self.walkPaceKey), fallback: Self.defaultPace.walkingSecondsPerKilometer)
        }
        if defaults.object(forKey: Self.ridePaceKey) != nil {
            cyclingKilometersPerHour = Self.clampedSpeed(defaults.double(forKey: Self.ridePaceKey), fallback: Self.defaultPace.cyclingKilometersPerHour)
        }
    }

    public var pace: ActivityPace {
        ActivityPace(runningSecondsPerKilometer: runningSecondsPerKilometer,
                     walkingSecondsPerKilometer: walkingSecondsPerKilometer,
                     cyclingKilometersPerHour: cyclingKilometersPerHour)
    }

    /// The locale of the UI under the current language setting.
    public var locale: Locale { language.locale() }

    /// Back to the factory values (language included).
    public func resetToDefaults() {
        language = .system
        defaultActivity = .running
        defaultSizeKm = ShapeSizing.defaultTargetKm
        runningSecondsPerKilometer = Self.defaultPace.runningSecondsPerKilometer
        walkingSecondsPerKilometer = Self.defaultPace.walkingSecondsPerKilometer
        cyclingKilometersPerHour = Self.defaultPace.cyclingKilometersPerHour
    }

    static func clampedSeconds(_ value: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        let clamped = min(max(value, runWalkSecondsPerKmRange.lowerBound), runWalkSecondsPerKmRange.upperBound)
        return (clamped / paceStepSeconds).rounded() * paceStepSeconds
    }

    static func clampedSpeed(_ value: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        let clamped = min(max(value, rideKmhRange.lowerBound), rideKmhRange.upperBound)
        return (clamped / rideStepKmh).rounded() * rideStepKmh
    }

    /// Menus the system builds itself (Edit, Window, the standard items) follow the system language, not the app's own
    /// override, until the app restarts: so the choice is also written as the app's preferred language for the next launch
    /// (`AppleLanguages`); "system" removes it again.
    static func syncSystemLanguage(_ language: AppLanguage, in defaults: UserDefaults) {
        switch language {
        case .system: defaults.removeObject(forKey: "AppleLanguages")
        case .turkish, .english: defaults.set([language.rawValue], forKey: "AppleLanguages")
        }
    }
}

/// "6:00 /km" (minutes and seconds per kilometre) and "20 km/h", locale-aware.
public enum PaceFormatting {
    /// "6:00" for 360 s. No locale-specific digits needed: minutes and seconds with a colon.
    public static func minutesSeconds(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):" + (total % 60 < 10 ? "0" : "") + "\(total % 60)"
    }

    public static func kilometersPerHour(_ value: Double, locale: Locale) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
    }
}
