import Foundation

enum DefaultsKey {
    static let refreshInterval = "refreshInterval"
    static let showActiveApps = "showActiveApps"
    static let showMenuBarLabel = "showMenuBarLabel"
    static let compactMenuBar = "compactMenuBar"
    static let compactStyle = "compactStyle"
    static let showChargingRate = "showChargingRate"
    static let showNetworkSpeeds = "showNetworkSpeeds"
    static let trackEnergyUsage = "trackEnergyUsage"
    static let accumulatedEnergyWh = "accumulatedEnergyWh"
    static let accumulatedTrackingSeconds = "accumulatedTrackingSeconds"
    static let southAfricaTariff = "southAfricaTariffRandPerKWh"
    static let unitedKingdomTariff = "unitedKingdomTariffPoundsPerKWh"
    static let menuBarGraph = "menuBarGraph"
    static let menuBarGraphPeaks = "menuBarGraphPeaks"
    static let menuBarGraphStyle = "menuBarGraphStyle"
}

enum CompactStyle: String, CaseIterable {
    case dial, numbersOnly, slim, flowTile

    var title: String {
        switch self {
        case .dial: return "Dial"
        case .flowTile: return "Flow Tile"
        case .slim: return "Slim"
        case .numbersOnly: return "Numbers Only"
        }
    }

    var width: CGFloat {
        switch self {
        case .dial: return 24
        case .flowTile: return 52
        case .slim: return 36
        case .numbersOnly: return 26
        }
    }
}

enum DefaultTariff {
    // Electricity prices vary by provider, region, payment method, and time.
    // These are editable example unit rates, not universal or guaranteed prices.
    static let southAfricaRandPerKWh = 3.50
    static let unitedKingdomPoundsPerKWh = 0.2611
}

final class AppSettings {
    let defaults: UserDefaults
    private let cacheEnabled: Bool
    private var defaultsObserver: NSObjectProtocol?

    private struct Cache {
        var refreshInterval: TimeInterval?
        var showActiveApps: Bool?
        var showMenuBarLabel: Bool?
        var compactMenuBar: Bool?
        var compactStyle: CompactStyle?
        var showChargingRate: Bool?
        var showNetworkSpeeds: Bool?
        var trackEnergyUsage: Bool?
        var southAfricaTariff: Double?
        var unitedKingdomTariff: Double?
        var graphMetric: GraphMetric?
        var graphStyle: GraphStyle?
    }
    private var cache = Cache()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.cacheEnabled = type(of: defaults) == UserDefaults.self
        if cacheEnabled {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: defaults,
                queue: nil
            ) { [weak self] _ in
                // Energy totals are saved on a worker. Keep cache mutation on
                // the UI thread without blocking that worker during shutdown.
                if Thread.isMainThread {
                    self?.cache = Cache()
                } else {
                    DispatchQueue.main.async { [weak self] in self?.cache = Cache() }
                }
            }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    var refreshInterval: TimeInterval {
        get {
            if cacheEnabled, let cached = cache.refreshInterval { return cached }
            let storedValue = defaults.double(forKey: DefaultsKey.refreshInterval)
            let resolved = storedValue > 0 ? storedValue : 5
            if cacheEnabled { cache.refreshInterval = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.refreshInterval)
            if cacheEnabled { cache.refreshInterval = newValue > 0 ? newValue : 5 }
        }
    }

    var showActiveApps: Bool {
        get {
            if cacheEnabled, let cached = cache.showActiveApps { return cached }
            let resolved = defaults.object(forKey: DefaultsKey.showActiveApps) as? Bool ?? true
            if cacheEnabled { cache.showActiveApps = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.showActiveApps)
            if cacheEnabled { cache.showActiveApps = newValue }
        }
    }

    var showMenuBarLabel: Bool {
        get {
            if cacheEnabled, let cached = cache.showMenuBarLabel { return cached }
            let resolved = defaults.bool(forKey: DefaultsKey.showMenuBarLabel)
            if cacheEnabled { cache.showMenuBarLabel = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.showMenuBarLabel)
            if cacheEnabled { cache.showMenuBarLabel = newValue }
        }
    }

    var compactMenuBar: Bool {
        get {
            if cacheEnabled, let cached = cache.compactMenuBar { return cached }
            let resolved = defaults.bool(forKey: DefaultsKey.compactMenuBar)
            if cacheEnabled { cache.compactMenuBar = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.compactMenuBar)
            if cacheEnabled { cache.compactMenuBar = newValue }
        }
    }

    // Keep the last compact choice when a left-click expands the readout.
    var compactStyle: CompactStyle {
        get {
            if cacheEnabled, let cached = cache.compactStyle { return cached }
            let raw = defaults.object(forKey: DefaultsKey.compactStyle) as? String
            let resolved = raw.flatMap(CompactStyle.init(rawValue:)) ?? .dial
            if cacheEnabled { cache.compactStyle = resolved }
            return resolved
        }
        set {
            defaults.set(newValue.rawValue, forKey: DefaultsKey.compactStyle)
            if cacheEnabled { cache.compactStyle = newValue }
        }
    }

    var showChargingRate: Bool {
        get {
            if cacheEnabled, let cached = cache.showChargingRate { return cached }
            let resolved = defaults.bool(forKey: DefaultsKey.showChargingRate)
            if cacheEnabled { cache.showChargingRate = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.showChargingRate)
            if cacheEnabled { cache.showChargingRate = newValue }
        }
    }

    var showNetworkSpeeds: Bool {
        get {
            if cacheEnabled, let cached = cache.showNetworkSpeeds { return cached }
            let resolved = defaults.bool(forKey: DefaultsKey.showNetworkSpeeds)
            if cacheEnabled { cache.showNetworkSpeeds = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.showNetworkSpeeds)
            if cacheEnabled { cache.showNetworkSpeeds = newValue }
        }
    }

    var trackEnergyUsage: Bool {
        get {
            if cacheEnabled, let cached = cache.trackEnergyUsage { return cached }
            let resolved = defaults.bool(forKey: DefaultsKey.trackEnergyUsage)
            if cacheEnabled { cache.trackEnergyUsage = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.trackEnergyUsage)
            if cacheEnabled { cache.trackEnergyUsage = newValue }
        }
    }

    var southAfricaTariff: Double {
        get {
            if cacheEnabled, let cached = cache.southAfricaTariff { return cached }
            let resolved: Double
            if defaults.object(forKey: DefaultsKey.southAfricaTariff) == nil {
                resolved = DefaultTariff.southAfricaRandPerKWh
            } else {
                let value = defaults.double(forKey: DefaultsKey.southAfricaTariff)
                resolved = value.isFinite && value > 0 ? value : DefaultTariff.southAfricaRandPerKWh
            }
            if cacheEnabled { cache.southAfricaTariff = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.southAfricaTariff)
            if cacheEnabled { cache.southAfricaTariff = newValue.isFinite && newValue > 0 ? newValue : DefaultTariff.southAfricaRandPerKWh }
        }
    }

    var unitedKingdomTariff: Double {
        get {
            if cacheEnabled, let cached = cache.unitedKingdomTariff { return cached }
            let resolved: Double
            if defaults.object(forKey: DefaultsKey.unitedKingdomTariff) == nil {
                resolved = DefaultTariff.unitedKingdomPoundsPerKWh
            } else {
                let value = defaults.double(forKey: DefaultsKey.unitedKingdomTariff)
                resolved = value.isFinite && value > 0 ? value : DefaultTariff.unitedKingdomPoundsPerKWh
            }
            if cacheEnabled { cache.unitedKingdomTariff = resolved }
            return resolved
        }
        set {
            defaults.set(newValue, forKey: DefaultsKey.unitedKingdomTariff)
            if cacheEnabled { cache.unitedKingdomTariff = newValue.isFinite && newValue > 0 ? newValue : DefaultTariff.unitedKingdomPoundsPerKWh }
        }
    }

    /// The stored choice; use resolved(hasBattery:) for what is actually drawn.
    var graphMetric: GraphMetric {
        get {
            if cacheEnabled, let cached = cache.graphMetric { return cached }
            let resolved = (defaults.object(forKey: DefaultsKey.menuBarGraph) as? String).flatMap(GraphMetric.init) ?? .systemDraw
            if cacheEnabled { cache.graphMetric = resolved }
            return resolved
        }
        set {
            defaults.set(newValue.rawValue, forKey: DefaultsKey.menuBarGraph)
            if cacheEnabled { cache.graphMetric = newValue }
        }
    }

    var graphStyle: GraphStyle {
        get {
            if cacheEnabled, let cached = cache.graphStyle { return cached }
            let resolved = (defaults.object(forKey: DefaultsKey.menuBarGraphStyle) as? String).flatMap(GraphStyle.init) ?? .line
            if cacheEnabled { cache.graphStyle = resolved }
            return resolved
        }
        set {
            defaults.set(newValue.rawValue, forKey: DefaultsKey.menuBarGraphStyle)
            if cacheEnabled { cache.graphStyle = newValue }
        }
    }

    /// Highest value seen per graph metric, kept across launches for the bar scale.
    var graphPeaks: [GraphMetric: Double] {
        get {
            guard let stored = defaults.object(forKey: DefaultsKey.menuBarGraphPeaks) as? [String: Any] else { return [:] }
            var peaks: [GraphMetric: Double] = [:]
            for (key, value) in stored {
                if let metric = GraphMetric(rawValue: key), let peak = doubleValue(value), peak.isFinite, peak > 0 {
                    peaks[metric] = peak
                }
            }
            return peaks
        }
        set {
            let stored = Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) })
            defaults.set(stored, forKey: DefaultsKey.menuBarGraphPeaks)
        }
    }
}
