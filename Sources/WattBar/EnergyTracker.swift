import Foundation

final class EnergyTracker {
    private let defaults: UserDefaults
    private let asyncPersistence: Bool
    private let persistQueue = DispatchQueue(label: "WattBar.energy-persist", qos: .utility)
    private var lastPersistence: TimeInterval?
    private var lastPersistedWh: Double
    private var lastPersistedSeconds: TimeInterval
    private(set) var accumulator: EnergyAccumulator

    init(defaults: UserDefaults, asyncPersistence: Bool = false) {
        self.defaults = defaults
        self.asyncPersistence = asyncPersistence
        let initialWh = defaults.double(forKey: DefaultsKey.accumulatedEnergyWh)
        let initialSeconds = defaults.double(forKey: DefaultsKey.accumulatedTrackingSeconds)
        accumulator = EnergyAccumulator(
            wattHours: initialWh,
            activeSeconds: initialSeconds
        )
        lastPersistedWh = accumulator.wattHours
        lastPersistedSeconds = accumulator.activeSeconds
    }

    func add(_ reading: PowerReading, enabled: Bool, refreshInterval: TimeInterval) {
        guard enabled else {
            accumulator.pause()
            return
        }
        let uptime = reading.sampleUptime
        accumulator.addSample(watts: reading.systemWatts, at: uptime,
            maximumInterval: max(5, refreshInterval * 2.5))
        if lastPersistence.map({ uptime - $0 >= 30 }) ?? true {
            persist(at: uptime, synchronous: !asyncPersistence)
        }
    }

    func pause() { accumulator.pause() }
    func reset() { accumulator.reset() }

    func persist(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime, synchronous: Bool = true) {
        let wattHours = accumulator.wattHours
        let activeSeconds = accumulator.activeSeconds
        lastPersistence = uptime
        guard synchronous || wattHours != lastPersistedWh || activeSeconds != lastPersistedSeconds else {
            return
        }
        lastPersistedWh = wattHours
        lastPersistedSeconds = activeSeconds
        let defaults = self.defaults
        if synchronous {
            persistQueue.sync {
                defaults.set(wattHours, forKey: DefaultsKey.accumulatedEnergyWh)
                defaults.set(activeSeconds, forKey: DefaultsKey.accumulatedTrackingSeconds)
            }
        } else {
            // Avoid blocking the main thread on synchronous cfprefsd XPC during periodic batch saves.
            persistQueue.async {
                defaults.set(wattHours, forKey: DefaultsKey.accumulatedEnergyWh)
                defaults.set(activeSeconds, forKey: DefaultsKey.accumulatedTrackingSeconds)
            }
        }
    }
}
