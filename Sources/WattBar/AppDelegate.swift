import Cocoa
import ServiceManagement

/// A nil schedule stops the sensor timer entirely.
struct PollSchedule: Equatable {
    let interval: TimeInterval
    let leeway: TimeInterval
    let energyOnly: Bool

    init?(refreshInterval: TimeInterval, menuIsOpen: Bool, lowPower: Bool,
          sleeping: Bool, displayUnavailable: Bool, trackEnergy: Bool) {
        guard !sleeping, !displayUnavailable || trackEnergy else { return nil }
        energyOnly = displayUnavailable
        let reducePolling = energyOnly || (lowPower && !menuIsOpen)
        interval = reducePolling ? max(10, refreshInterval) : refreshInterval
        leeway = menuIsOpen && !energyOnly ? 0.05 : interval * 0.25
    }
}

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
        var menuIsOpen: Bool
        var schedule: PollSchedule?
    }

    private struct PollResult {
        let reading: PowerReading
        let schedule: PollSchedule
        let gpuWatts: SensorUpdate<Double?>
        let temperature: SensorUpdate<Double?>
        let fanRPM: SensorUpdate<Double?>
        let networkSpeed: SensorUpdate<NetworkSpeedReading?>
        let cpuUsage: SensorUpdate<Double?>
        let memoryPressure: SensorUpdate<MemoryPressureReading?>
    }

    private static let hiddenMetricInterval: TimeInterval = 14.5

    private let sensorQueue = DispatchQueue(label: "WattBar.sensors", qos: .utility)
    private let reader = SystemPowerReader()
    private let gpuReader = GPUReader()
    private let cpuTemperatureReader = CPUTemperatureReader()
    private let fanSpeedReader = FanSpeedReader()
    private let networkSpeedReader = NetworkSpeedReader()
    private let cpuUsageReader = CPUUsageReader()
    private let memoryPressureReader = MemoryPressureReader()
    private let activeAppLoader = ActiveAppLoader()
    private let settings: AppSettings
    private lazy var energyTracker = EnergyTracker(defaults: settings.defaults, asyncPersistence: true)
    private var displayController: StatusDisplayController?

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var pollTimer: DispatchSourceTimer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isSleeping = false
    private var powerObserver: NSObjectProtocol?
    private var screensAsleep = false
    private var sessionActive = true
    private var displayUnavailable: Bool { screensAsleep || !sessionActive }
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
    private(set) var readingsPanel: ReadingsPanel?

    // Accessed strictly on sensorQueue.
    private var workerConfig = PollConfig(
        refreshInterval: 5, compactMenuBar: false, showNetworkSpeeds: false,
        graphMetric: .systemDraw, menuIsOpen: false, schedule: nil
    )
    private var workerGeneration = 0
    private var lastBackgroundPollUptime: TimeInterval?
    private var initialFanChecked = false

    init(settings: AppSettings = AppSettings()) {
        self.settings = settings
        super.init()
    }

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
        // Left-click changes the inline detail level. Right-click opens the dashboard.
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
                self?.updateDisplayState(screensAsleep: true)
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.updateDisplayState(screensAsleep: false)
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.updateDisplayState(sessionActive: false)
            },
            workspaceNotifications.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.updateDisplayState(screensAsleep: Self.allScreensAsleep, sessionActive: true)
            },
        ]
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in self?.syncWorkerConfig() }

        // A launch with the display already off produces no sleep notification.
        screensAsleep = Self.allScreensAsleep
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        sessionActive = session?[kCGSessionOnConsoleKey as String] as? Bool ?? true
        updateStatusTitle()
        syncWorkerConfig(pollNow: true)
    }

    private static var allScreensAsleep: Bool {
        let screens = NSScreen.screens
        return !screens.isEmpty && screens.allSatisfy { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsAsleep(id.uint32Value) != 0
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        sensorQueue.sync {
            pollTimer?.cancel()
            pollTimer = nil
        }
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { workspaceNotifications.removeObserver($0) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
        if instanceLock != nil { energyTracker.persist(synchronous: true) }
    }

    private func pauseForSleep() {
        isSleeping = true
        readingsPanel?.dismiss(animated: false)
        energyTracker.pause()
        energyTracker.persist(synchronous: true)
        syncWorkerConfig()
    }

    private func resumeAfterWake() {
        energyTracker.pause()
        sensorGeneration += 1
        isSleeping = false
        screensAsleep = Self.allScreensAsleep
        syncWorkerConfig(pollNow: true, resetSensors: true)
    }

    private func updateDisplayState(screensAsleep: Bool? = nil, sessionActive: Bool? = nil) {
        let wasUnavailable = displayUnavailable
        if let screensAsleep { self.screensAsleep = screensAsleep }
        if let sessionActive { self.sessionActive = sessionActive }
        guard wasUnavailable != displayUnavailable, !isSleeping else { return }
        if displayUnavailable {
            readingsPanel?.dismiss(animated: false)
            energyTracker.persist(synchronous: false)
        }
        syncWorkerConfig(pollNow: !displayUnavailable)
    }

    private func currentPollConfig() -> PollConfig {
        let showingReadings = menuIsOpen || readingsPanel != nil
        return PollConfig(
            refreshInterval: settings.refreshInterval,
            compactMenuBar: settings.compactMenuBar,
            showNetworkSpeeds: settings.showNetworkSpeeds,
            graphMetric: settings.graphMetric,
            menuIsOpen: showingReadings,
            schedule: PollSchedule(refreshInterval: settings.refreshInterval, menuIsOpen: showingReadings,
                                   lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                   sleeping: isSleeping, displayUnavailable: displayUnavailable,
                                   trackEnergy: settings.trackEnergyUsage)
        )
    }

    private func syncWorkerConfig(pollNow: Bool = false, resetSensors: Bool = false) {
        let config = currentPollConfig()
        let generation = sensorGeneration
        sensorQueue.async { [weak self] in
            guard let self else { return }
            let reschedule = self.workerConfig.schedule != config.schedule
            self.workerConfig = config
            self.workerGeneration = generation
            if resetSensors {
                self.lastBackgroundPollUptime = nil
                self.networkSpeedReader.reset()
                self.cpuUsageReader.reset()
                self.gpuReader.reset()
            }
            if reschedule { self.rescheduleTimerOnSensorQueue() }
            if pollNow { self.executePollOnSensorQueue(forceAll: true) }
        }
    }

    private func rescheduleTimerOnSensorQueue() {
        pollTimer?.cancel()
        pollTimer = nil
        guard let schedule = workerConfig.schedule else { return }

        let timer = DispatchSource.makeTimerSource(queue: sensorQueue)
        timer.schedule(
            deadline: .now() + schedule.interval,
            repeating: schedule.interval,
            leeway: .milliseconds(Int((schedule.leeway * 1_000).rounded()))
        )
        timer.setEventHandler { [weak self] in
            self?.executePollOnSensorQueue(forceAll: false)
        }
        timer.resume()
        pollTimer = timer
    }

    private func executePollOnSensorQueue(forceAll: Bool) {
        let config = workerConfig
        guard let schedule = config.schedule else { return }
        let generation = workerGeneration
        let maximumExternalAge = max(15, config.refreshInterval * 2.5)
        if schedule.energyOnly {
            let reading = reader.read(maximumExternalAge: maximumExternalAge, includeDetails: false)
            let result = PollResult(
                reading: reading, schedule: schedule,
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

        let reading = reader.read(maximumExternalAge: maximumExternalAge, includeDetails: includeDetails)
        let temperature = cpuTemperatureReader.read()
        let memoryPressure = memoryPressureReader.read()
        let gpuWatts: SensorUpdate<Double?> = needGPU ? .updated(gpuReader.read()) : .unchanged
        let fanRPM: SensorUpdate<Double?> = needFan ? .updated(fanSpeedReader.read()) : .unchanged
        let networkSpeed: SensorUpdate<NetworkSpeedReading?> = needNetwork ? .updated(networkSpeedReader.read()) : .unchanged
        let cpuUsage: SensorUpdate<Double?> = needCPU ? .updated(cpuUsageReader.read()) : .unchanged

        let result = PollResult(
            reading: reading, schedule: schedule,
            gpuWatts: gpuWatts, temperature: .updated(temperature), fanRPM: fanRPM,
            networkSpeed: networkSpeed, cpuUsage: cpuUsage, memoryPressure: .updated(memoryPressure)
        )
        deliverPollResult(result, generation: generation)
    }

    private func deliverPollResult(_ result: PollResult, generation: Int) {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            guard let self, !self.isSleeping, self.sensorGeneration == generation else { return }
            self.applyPollResult(result)
        }
    }

    @objc func refresh() {
        syncWorkerConfig(pollNow: true)
    }

    private func applyPollResult(_ result: PollResult) {
        let reading = result.reading
        energyTracker.add(reading, enabled: settings.trackEnergyUsage, refreshInterval: result.schedule.interval)
        guard !result.schedule.energyOnly, !displayUnavailable else { return }
        latestReading = reading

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
        readingsPanel?.readings.update(menuSnapshot())
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }

    @objc func setRefreshInterval(_ sender: NSMenuItem) {
        guard let interval = sender.representedObject as? TimeInterval else { return }
        settings.refreshInterval = interval
        syncWorkerConfig()
    }

    @objc func toggleActiveApps() {
        settings.showActiveApps.toggle()
        activeAppLoader.setEnabled(settings.showActiveApps, prefetch: menuIsOpen)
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
            readingsPanel?.dismiss(animated: false)
            openStatusMenu()
        } else if NSApp.currentEvent?.modifierFlags.contains(.option) != true {
            readingsPanel?.dismiss(animated: false)
            let compact = !settings.compactMenuBar
            if let displayController {
                displayController.transitionLayout { self.setCompactMenuBar(compact) }
            } else {
                setCompactMenuBar(compact)
            }
        } else if let readingsPanel {
            readingsPanel.dismiss()
        } else if let button = statusItem?.button, button.window != nil {
            let builder = StatusMenuBuilder(settings: settings, snapshot: menuSnapshot(), actions: self)
            let panel = ReadingsPanel(readings: builder.quickReadings())
            panel.onDismiss = { [weak self] in
                self?.readingsPanel = nil
                self?.syncWorkerConfig()
            }
            readingsPanel = panel
            panel.present(below: button)
            syncWorkerConfig(pollNow: true)
        }
    }

    /// Attach only for the click so AppKit positions and highlights it natively.
    private func openStatusMenu() {
        guard !menuIsOpen, let menu = statusMenu, let statusItem else { return }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    @objc func setMenuBarLayout(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject else {
            setCompactMenuBar(false)
            return
        }
        guard let raw = selection as? String, let style = CompactStyle(rawValue: raw) else { return }
        settings.compactStyle = style
        setCompactMenuBar(true)
    }

    private func setCompactMenuBar(_ compact: Bool) {
        settings.compactMenuBar = compact
        updateStatusTitle()
        syncWorkerConfig(pollNow: !compact)
    }

    @objc func toggleChargingRate() {
        settings.showChargingRate.toggle()
        updateStatusTitle()
    }

    @objc func setGraphMetric(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let metric = GraphMetric(rawValue: raw) else { return }
        settings.graphMetric = metric
        syncWorkerConfig()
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
        updateStatusTitle()
        syncWorkerConfig(pollNow: settings.showNetworkSpeeds && !settings.compactMenuBar)
    }

    @objc func toggleEnergyUsage() {
        settings.trackEnergyUsage.toggle()
        if !settings.trackEnergyUsage {
            energyTracker.pause()
            energyTracker.persist(synchronous: true)
        }
        syncWorkerConfig(pollNow: settings.trackEnergyUsage)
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
        syncWorkerConfig(pollNow: true)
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
        syncWorkerConfig(pollNow: true)
        livePanel?.startTracking()
        displayController?.isMenuTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        statusItem?.menu = nil
        menuIsOpen = false
        livePanel = nil
        syncWorkerConfig()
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

