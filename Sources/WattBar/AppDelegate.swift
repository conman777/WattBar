import Cocoa
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, WattBarActions {
    private enum SensorUpdate<T> {
        case unchanged
        case updated(T)

        var updatedValue: T? {
            if case .updated(let value) = self { return value }
            return nil
        }
    }

    private struct PollConfig {
        var refreshInterval: TimeInterval
        var compactMenuBar: Bool
        var showNetworkSpeeds: Bool
        var graphMetric: GraphMetric
        var trackEnergyUsage: Bool
        var menuIsOpen: Bool
        var isSleeping: Bool
        var isDisplayAsleep: Bool
    }

    private struct PollResult {
        let reading: PowerReading
        let displayAsleepOnly: Bool
        let gpuWatts: SensorUpdate<Double?>
        let temperature: SensorUpdate<Double?>
        let fanRPM: SensorUpdate<Double?>
        let networkSpeed: SensorUpdate<NetworkSpeedReading?>
        let cpuUsage: SensorUpdate<Double?>
        let memoryPressure: SensorUpdate<MemoryPressureReading?>
    }

    private static let hiddenMetricInterval: TimeInterval = 14.5
    private static let displaySleepEnergyInterval: TimeInterval = 10

    private let sensorQueue = DispatchQueue(label: "WattBar.sensors", qos: .utility)
    private let reader = SystemPowerReader()
    private let gpuReader = GPUReader()
    private let cpuTemperatureReader = CPUTemperatureReader()
    private let fanSpeedReader = FanSpeedReader()
    private let networkSpeedReader = NetworkSpeedReader()
    private let cpuUsageReader = CPUUsageReader()
    private let memoryPressureReader = MemoryPressureReader()
    private let activeAppLoader = ActiveAppLoader()
    private let settings = AppSettings()
    private lazy var energyTracker = EnergyTracker(defaults: settings.defaults, asyncPersistence: true)
    private var displayController: StatusDisplayController?

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var pollTimer: DispatchSourceTimer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSleeping = false
    private var isDisplayAsleep = false
    private var sensorGeneration = 0
    private var instanceLock: InstanceLock?
    private var latestReading: PowerReading?
    private var latestGPUWatts: Double?
    private var latestCPUTemperature: Double?
    private var latestFanRPM: Double?
    private var temperatureHistory = TemperatureHistory()
    private lazy var graphHistory = GraphHistory(peaks: settings.graphPeaks)
    private var latestNetworkSpeed: NetworkSpeedReading?
    private var latestCPUUsage: Double?
    private var latestMemoryPressure: MemoryPressureReading?
    private var menuIsOpen = false
    private var livePanel: LiveMenuPanel?

    // Accessed strictly on sensorQueue.
    private var workerConfig = PollConfig(
        refreshInterval: 5, compactMenuBar: false, showNetworkSpeeds: false,
        graphMetric: .systemDraw, trackEnergyUsage: false, menuIsOpen: false,
        isSleeping: false, isDisplayAsleep: false
    )
    private var workerGeneration = 0
    private var lastBackgroundPollUptime: TimeInterval?
    private var initialFanChecked = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "local.codex.wattbar"
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let duplicate = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .contains { $0.processIdentifier != currentPID && !$0.isTerminated }

        guard !duplicate, let lock = InstanceLock(name: bundleIdentifier) else {
            NSApp.terminate(nil)
            return
        }

        instanceLock = lock
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let statusItem {
            displayController = StatusDisplayController(statusItem: statusItem, settings: settings)
        }
        // Left-click minimizes/expands the bar readout; right-click or Control-click opens the panel.
        let menu = NSMenu(title: "WattBar")
        if let statusItem { configureStatusMenu(item: statusItem, menu: menu) }

        activeAppLoader.onUpdate = { [weak self] in
            guard let self, self.menuIsOpen, self.settings.showActiveApps,
                  let menu = self.statusMenu else { return }
            StatusMenuBuilder.updateActiveApps(in: menu, apps: self.activeAppLoader.apps)
        }
        // Defer spawning /bin/ps until the user actually opens the menu.
        activeAppLoader.setEnabled(settings.showActiveApps, prefetch: false)
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            workspaceNotifications.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.pauseForSleep()
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.resumeAfterWake()
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setDisplayAsleep(true)
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setDisplayAsleep(false)
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setDisplayAsleep(true)
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setDisplayAsleep(false)
            },
        ]
        updateStatusTitle()
        syncWorkerConfig(reschedule: true)
        pollNow(forceAll: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sensorQueue.sync {
            pollTimer?.cancel()
            pollTimer = nil
        }
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspaceNotifications.removeObserver($0) }
        if instanceLock != nil { energyTracker.persist(synchronous: true) }
    }

    private func pauseForSleep() {
        isSleeping = true
        energyTracker.pause()
        energyTracker.persist(synchronous: true)
        syncWorkerConfig(reschedule: true)
    }

    private func resumeAfterWake() {
        energyTracker.pause()
        sensorGeneration += 1
        isSleeping = false
        isDisplayAsleep = false
        let generation = sensorGeneration
        let config = currentPollConfig()
        sensorQueue.async { [weak self] in
            guard let self else { return }
            self.workerGeneration = generation
            self.workerConfig = config
            self.lastBackgroundPollUptime = nil
            self.networkSpeedReader.reset()
            self.cpuUsageReader.reset()
            self.gpuReader.reset()
            self.rescheduleTimerOnSensorQueue()
            self.executePollOnSensorQueue(forceAll: true)
        }
    }

    private func setDisplayAsleep(_ asleep: Bool) {
        guard isDisplayAsleep != asleep else { return }
        isDisplayAsleep = asleep
        if asleep {
            energyTracker.persist(synchronous: false)
        }
        syncWorkerConfig(reschedule: true)
        if !asleep && !isSleeping {
            pollNow(forceAll: false)
        }
    }

    private func currentPollConfig() -> PollConfig {
        PollConfig(
            refreshInterval: settings.refreshInterval,
            compactMenuBar: settings.compactMenuBar,
            showNetworkSpeeds: settings.showNetworkSpeeds,
            graphMetric: settings.graphMetric,
            trackEnergyUsage: settings.trackEnergyUsage,
            menuIsOpen: menuIsOpen,
            isSleeping: isSleeping,
            isDisplayAsleep: isDisplayAsleep
        )
    }

    private func syncWorkerConfig(reschedule: Bool) {
        let config = currentPollConfig()
        let generation = sensorGeneration
        sensorQueue.async { [weak self] in
            guard let self else { return }
            self.workerConfig = config
            self.workerGeneration = generation
            if reschedule {
                self.rescheduleTimerOnSensorQueue()
            }
        }
    }

    private func rescheduleTimerOnSensorQueue() {
        pollTimer?.cancel()
        pollTimer = nil

        guard !workerConfig.isSleeping else { return }
        if workerConfig.isDisplayAsleep && !workerConfig.trackEnergyUsage { return }

        let interval: TimeInterval = workerConfig.isDisplayAsleep
            ? Self.displaySleepEnergyInterval
            : workerConfig.refreshInterval
        let leeway: TimeInterval = workerConfig.menuIsOpen
            ? 0.05
            : workerConfig.isDisplayAsleep ? 2.5 : max(0.5, interval * 0.25)

        let timer = DispatchSource.makeTimerSource(queue: sensorQueue)
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(Int((leeway * 1_000).rounded()))
        )
        timer.setEventHandler { [weak self] in
            self?.executePollOnSensorQueue(forceAll: false)
        }
        timer.resume()
        pollTimer = timer
    }

    private func pollNow(forceAll: Bool) {
        guard !isSleeping else { return }
        let config = currentPollConfig()
        let generation = sensorGeneration
        sensorQueue.async { [weak self] in
            guard let self else { return }
            self.workerConfig = config
            self.workerGeneration = generation
            self.executePollOnSensorQueue(forceAll: forceAll)
        }
    }

    private func executePollOnSensorQueue(forceAll: Bool) {
        let config = workerConfig
        guard !config.isSleeping else { return }
        let generation = workerGeneration

        if config.isDisplayAsleep {
            guard config.trackEnergyUsage else { return }
            let reading = reader.read(
                maximumExternalAge: max(15, Self.displaySleepEnergyInterval * 2.5),
                includeDetails: false
            )
            let result = PollResult(
                reading: reading, displayAsleepOnly: true,
                gpuWatts: .unchanged, temperature: .unchanged, fanRPM: .unchanged,
                networkSpeed: .unchanged, cpuUsage: .unchanged, memoryPressure: .unchanged
            )
            deliverPollResult(result, generation: generation)
            return
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let backgroundDue = forceAll || lastBackgroundPollUptime.map { nowUptime - $0 >= Self.hiddenMetricInterval } ?? true
        if backgroundDue { lastBackgroundPollUptime = nowUptime }

        let includeDetails = forceAll || config.menuIsOpen
        let needGPU = forceAll || config.menuIsOpen || !config.compactMenuBar || backgroundDue
        let needNetwork = forceAll || config.menuIsOpen
            || (!config.compactMenuBar && (config.showNetworkSpeeds || config.graphMetric == .networkDownload))
            || backgroundDue
        let needCPU = forceAll || config.menuIsOpen
            || (!config.compactMenuBar && config.graphMetric == .cpuUsage)
            || backgroundDue
        let needFan = forceAll || config.menuIsOpen || !initialFanChecked
        if needFan { initialFanChecked = true }

        let maximumExternalAge = max(15, config.refreshInterval * 2.5)
        let reading = reader.read(maximumExternalAge: maximumExternalAge, includeDetails: includeDetails)
        let temperature = cpuTemperatureReader.read()
        let memoryPressure = memoryPressureReader.read()
        let gpuWatts: SensorUpdate<Double?> = needGPU ? .updated(gpuReader.read()) : .unchanged
        let fanRPM: SensorUpdate<Double?> = needFan ? .updated(fanSpeedReader.read()) : .unchanged
        let networkSpeed: SensorUpdate<NetworkSpeedReading?> = needNetwork ? .updated(networkSpeedReader.read()) : .unchanged
        let cpuUsage: SensorUpdate<Double?> = needCPU ? .updated(cpuUsageReader.read()) : .unchanged

        let result = PollResult(
            reading: reading, displayAsleepOnly: false,
            gpuWatts: gpuWatts, temperature: .updated(temperature), fanRPM: fanRPM,
            networkSpeed: networkSpeed, cpuUsage: cpuUsage, memoryPressure: .updated(memoryPressure)
        )
        deliverPollResult(result, generation: generation)
    }

    private func deliverPollResult(_ result: PollResult, generation: Int) {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            guard let self, !self.isSleeping else { return }
            guard self.sensorGeneration == generation else {
                self.pollNow(forceAll: true)
                return
            }
            self.applyPollResult(result)
        }
    }

    @objc func refresh() {
        pollNow(forceAll: true)
    }

    private func applyPollResult(_ result: PollResult) {
        let reading = result.reading
        let trackingInterval = result.displayAsleepOnly ? Self.displaySleepEnergyInterval : settings.refreshInterval
        energyTracker.add(reading, enabled: settings.trackEnergyUsage, refreshInterval: trackingInterval)
        latestReading = reading

        if result.displayAsleepOnly { return }

        if case .updated(let value) = result.gpuWatts { latestGPUWatts = value }
        if case .updated(let value) = result.temperature {
            latestCPUTemperature = value
            temperatureHistory.add(value, at: reading.updatedAt)
        }
        if case .updated(let value) = result.fanRPM { latestFanRPM = value }
        if case .updated(let value) = result.networkSpeed { latestNetworkSpeed = value }
        if case .updated(let value) = result.cpuUsage { latestCPUUsage = value }
        if case .updated(let value) = result.memoryPressure { latestMemoryPressure = value }

        // Every sampled metric is recorded so switching the graph shows history at once.
        let peaks = graphHistory.peaks
        graphHistory.add(
            systemDraw: reading.systemWatts,
            cpuTemperature: result.temperature.updatedValue ?? nil,
            cpuUsage: result.cpuUsage.updatedValue ?? nil,
            memoryPressure: (result.memoryPressure.updatedValue ?? nil)?.percentage,
            gpuDraw: result.gpuWatts.updatedValue ?? nil,
            networkDownload: (result.networkSpeed.updatedValue ?? nil)?.downloadBytesPerSecond,
            batteryFlow: reading.batteryFlowWatts,
            at: reading.updatedAt
        )
        if graphHistory.peaks != peaks { settings.graphPeaks = graphHistory.peaks }

        updateStatusTitle()
        if menuIsOpen { livePanel?.update(menuSnapshot()) }
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }

    @objc func setRefreshInterval(_ sender: NSMenuItem) {
        guard let interval = sender.representedObject as? TimeInterval else { return }
        settings.refreshInterval = interval
        syncWorkerConfig(reschedule: true)
    }

    @objc func toggleActiveApps() {
        settings.showActiveApps.toggle()
        activeAppLoader.setEnabled(settings.showActiveApps, prefetch: menuIsOpen)
        pollNow(forceAll: true)
    }

    @objc func toggleMenuBarLabel() {
        settings.showMenuBarLabel.toggle()
        updateStatusTitle()
    }

    func configureStatusMenu(item: NSStatusItem, menu: NSMenu) {
        statusItem = item; statusMenu = menu
        menu.delegate = self
        item.button?.target = self
        item.button?.action = #selector(handleStatusItemClick)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    static func shouldOpenMenu(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.type == .rightMouseUp
            || event.type == .rightMouseDown
            || event.modifierFlags.contains(.control)
    }

    @objc func handleStatusItemClick() {
        if Self.shouldOpenMenu(for: NSApp.currentEvent) {
            openStatusMenu()
        } else {
            toggleCompactMenuBar()
        }
    }

    /// Attach only for the click so AppKit positions and highlights it natively.
    private func openStatusMenu() {
        guard !menuIsOpen, let menu = statusMenu, let statusItem else { return }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    @objc func toggleCompactMenuBar() {
        settings.compactMenuBar.toggle()
        syncWorkerConfig(reschedule: false)
        updateStatusTitle()
        if !settings.compactMenuBar { pollNow(forceAll: true) }
    }

    @objc func toggleChargingRate() {
        settings.showChargingRate.toggle()
        updateStatusTitle()
    }

    @objc func setGraphMetric(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let metric = GraphMetric(rawValue: raw) else { return }
        settings.graphMetric = metric
        syncWorkerConfig(reschedule: false)
        livePanel?.syncSelection()
        updateStatusTitle()
    }

    @objc func setGraphStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = GraphStyle(rawValue: raw) else { return }
        settings.graphStyle = style
        updateStatusTitle()
    }

    @objc func toggleNetworkSpeeds() {
        settings.showNetworkSpeeds.toggle()
        syncWorkerConfig(reschedule: false)
        updateStatusTitle()
        if settings.showNetworkSpeeds { pollNow(forceAll: true) }
    }

    @objc func toggleEnergyUsage() {
        settings.trackEnergyUsage.toggle()
        if !settings.trackEnergyUsage {
            energyTracker.pause()
            energyTracker.persist(synchronous: true)
        }
        syncWorkerConfig(reschedule: true)
        pollNow(forceAll: true)
    }

    @objc func editTariffs() {
        let alert = NSAlert()
        alert.messageText = "Electricity Tariffs"
        alert.informativeText = """
        Enter the unit rates from your electricity bills. Cost totals exclude standing charges.
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let randField = NSTextField(string: formatRate(settings.southAfricaTariff))
        let poundsField = NSTextField(string: formatRate(settings.unitedKingdomTariff))
        randField.placeholderString = "Rand per kWh"
        poundsField.placeholderString = "Pounds per kWh"

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "South Africa (R/kWh):"), randField],
            [NSTextField(labelWithString: "UK (£/kWh):"), poundsField]
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 130
        grid.frame = NSRect(x: 0, y: 0, width: 330, height: 52)
        alert.accessoryView = grid

        while alert.runModal() == .alertFirstButtonReturn {
            guard let randRate = positiveDecimal(from: randField.stringValue),
                  let poundsRate = positiveDecimal(from: poundsField.stringValue) else {
                showAlert(
                    title: "Invalid Tariff",
                    message: "Enter a number greater than zero for both per-kWh rates."
                )
                continue
            }

            settings.southAfricaTariff = randRate
            settings.unitedKingdomTariff = poundsRate

            return
        }
    }

    @objc func resetEnergyUsage() {
        let alert = NSAlert()
        alert.messageText = "Reset tracked usage?"
        alert.informativeText = "This resets tracking time, accumulated watt-hours, and both cost totals to zero."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        energyTracker.reset()
        energyTracker.persist(synchronous: true)
        pollNow(forceAll: true)
    }

    @objc func toggleOpenAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showAlert(title: "Open at Login Unavailable", message: error.localizedDescription)
        }
    }

    private func updateStatusTitle() {
        // Readings redraw while tracking; the controller defers width changes.
        displayController?.update(reading: latestReading, gpuWatts: latestGPUWatts,
            cpuTemperature: latestCPUTemperature, fanRPM: latestFanRPM, network: latestNetworkSpeed,
            uptime: ProcessInfo.processInfo.systemUptime, graph: graphHistory,
            cpuUsage: latestCPUUsage, memoryPressure: latestMemoryPressure)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        guard !menuIsOpen else { return }
        activeAppLoader.refreshIfNeeded()
        livePanel = StatusMenuBuilder(settings: settings, snapshot: menuSnapshot(), actions: self).populate(menu)
    }

    private func menuSnapshot() -> MenuSnapshot {
        MenuSnapshot(reading: latestReading, gpuWatts: latestGPUWatts,
            cpuTemperature: latestCPUTemperature, fanRPM: latestFanRPM, network: latestNetworkSpeed,
            activeApps: activeAppLoader.apps, energy: energyTracker.accumulator,
            uptime: ProcessInfo.processInfo.systemUptime, temperatureHistory: temperatureHistory,
            cpuUsage: latestCPUUsage, memoryPressure: latestMemoryPressure)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        menuIsOpen = true
        syncWorkerConfig(reschedule: true)
        pollNow(forceAll: true)
        livePanel?.startTracking()
        displayController?.isMenuTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        statusItem?.menu = nil
        menuIsOpen = false
        livePanel = nil
        syncWorkerConfig(reschedule: true)
        displayController?.isMenuTracking = false
        updateStatusTitle()
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

