import Foundation
import Darwin
import IOKit

struct ExternalPowerSample {
    let watts: Double
    let ageSeconds: TimeInterval
}

final class ExternalPowerReader {
    let inputURL: URL
    private let cPath: [CChar]

    init() {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let url = appSupport
            .appendingPathComponent("WattBar", isDirectory: true)
            .appendingPathComponent("external-power-watts.txt")
        self.inputURL = url
        self.cPath = Array(url.path.utf8CString)
    }

    func read(maximumAge: TimeInterval, now: Date) -> ExternalPowerSample? {
        var info = stat()
        let status = cPath.withUnsafeBufferPointer { pointer -> Int32 in
            guard let base = pointer.baseAddress else { return -1 }
            return lstat(base, &info)
        }
        guard status == 0 else { return nil }

        let modifiedEpoch = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        let age = max(0, now.timeIntervalSince1970 - modifiedEpoch)
        guard age <= maximumAge,
              let contents = try? String(contentsOf: inputURL, encoding: .utf8),
              let watts = Double(contents.trimmingCharacters(in: .whitespacesAndNewlines)),
              watts.isFinite,
              watts >= 0,
              watts <= 100_000 else {
            return nil
        }

        return ExternalPowerSample(watts: watts, ageSeconds: age)
    }
}

final class SystemPowerReader {
    private let externalPowerReader = ExternalPowerReader()
    private var batteryService: io_service_t = IO_OBJECT_NULL
    private var batteryLookupDone = false
    private var lastDetails = "No battery details available"

    private static let keyTelemetry = "PowerTelemetryData" as CFString
    private static let keyExternalConnected = "ExternalConnected" as CFString
    private static let keyRawExternalConnected = "AppleRawExternalConnected" as CFString
    private static let keyIsCharging = "IsCharging" as CFString
    private static let keyFullyCharged = "FullyCharged" as CFString

    deinit {
        if batteryService != IO_OBJECT_NULL {
            IOObjectRelease(batteryService)
        }
    }

    func read(maximumExternalAge: TimeInterval, includeDetails: Bool = true) -> PowerReading {
        let updatedAt = Date()
        let sampleUptime = ProcessInfo.processInfo.systemUptime
        let externalSample = externalPowerReader.read(
            maximumAge: maximumExternalAge,
            now: updatedAt
        )

        guard let service = resolvedBatteryService() else {
            return desktopReading(externalSample: externalSample, updatedAt: updatedAt, sampleUptime: sampleUptime)
        }

        // Fast path when menu is closed: fetch only the few IORegistry keys needed
        // for power readings and state instead of copying & bridging all ~50 properties.
        if !includeDetails,
           let fast = readFastBattery(service: service, externalSample: externalSample,
                                      updatedAt: updatedAt, sampleUptime: sampleUptime) {
            return fast
        }

        guard let properties = batteryProperties(service: service) else {
            releaseBatteryService()
            if let retryService = resolvedBatteryService(forceLookup: true),
               let retryProps = batteryProperties(service: retryService) {
                return buildBatteryReading(properties: retryProps, externalSample: externalSample,
                                           updatedAt: updatedAt, sampleUptime: sampleUptime)
            }
            return desktopReading(externalSample: externalSample, updatedAt: updatedAt, sampleUptime: sampleUptime)
        }

        return buildBatteryReading(properties: properties, externalSample: externalSample,
                                   updatedAt: updatedAt, sampleUptime: sampleUptime)
    }

    private func desktopReading(externalSample: ExternalPowerSample?, updatedAt: Date,
                                sampleUptime: TimeInterval) -> PowerReading {
        if let externalSample {
            return PowerReading(
                systemWatts: externalSample.watts,
                adapterInputWatts: nil,
                powerState: PowerReading.desktopState,
                batteryFlowWatts: nil,
                source: "External whole-device meter",
                details: String(format: "Fresh local meter sample (%.1f s old)", externalSample.ageSeconds),
                updatedAt: updatedAt,
                sampleUptime: sampleUptime
            )
        }
        return PowerReading(
            systemWatts: nil,
            adapterInputWatts: nil,
            powerState: PowerReading.desktopState,
            batteryFlowWatts: nil,
            source: "Whole-device telemetry not exposed by macOS",
            details: "External meter input inactive (see README)",
            updatedAt: updatedAt,
            sampleUptime: sampleUptime
        )
    }

    private func readFastBattery(service: io_service_t, externalSample: ExternalPowerSample?,
                                 updatedAt: Date, sampleUptime: TimeInterval) -> PowerReading? {
        guard let telemetry = cfProperty(service, Self.keyTelemetry) as? NSDictionary else {
            return nil
        }

        let pluggedIn = boolValue(cfProperty(service, Self.keyExternalConnected))
            ?? boolValue(cfProperty(service, Self.keyRawExternalConnected))
            ?? false
        let telemetryBatteryWatts = doubleValue(telemetry["BatteryPower"]).map { $0 / 1_000 }
        // If BatteryPower is missing from telemetry, fall back to full properties for V*I computation.
        guard telemetryBatteryWatts != nil else { return nil }

        let rawSystemLoad = doubleValue(telemetry["SystemLoad"])
        let nativeSystemWatts = rawSystemLoad.flatMap { $0 > 0 ? $0 / 1_000 : nil }
            ?? (!pluggedIn ? telemetryBatteryWatts.map(abs) : nil)
        let systemWatts = externalSample?.watts ?? nativeSystemWatts
        let adapterInputWatts = doubleValue(telemetry["SystemPowerIn"]).flatMap { $0 > 0 ? $0 / 1_000 : nil }

        let powerState: String
        if !pluggedIn {
            powerState = "On battery"
        } else if let flow = telemetryBatteryWatts, flow >= 0.5 {
            powerState = "Plugged in, charging"
        } else if boolValue(cfProperty(service, Self.keyFullyCharged)) == true {
            powerState = "Plugged in, full"
        } else if boolValue(cfProperty(service, Self.keyIsCharging)) == true {
            powerState = "Plugged in, charging"
        } else {
            powerState = "Plugged in"
        }

        let source: String
        if externalSample != nil {
            source = "External whole-device meter"
        } else if rawSystemLoad != nil {
            source = "macOS system load telemetry"
        } else if !pluggedIn {
            source = "Battery discharge rate (whole-device estimate)"
        } else {
            source = "Whole-device telemetry unavailable"
        }

        return PowerReading(
            systemWatts: systemWatts,
            adapterInputWatts: adapterInputWatts,
            powerState: powerState,
            batteryFlowWatts: telemetryBatteryWatts,
            source: source,
            details: lastDetails,
            updatedAt: updatedAt,
            sampleUptime: sampleUptime
        )
    }

    private func buildBatteryReading(properties: NSDictionary, externalSample: ExternalPowerSample?,
                                     updatedAt: Date, sampleUptime: TimeInterval) -> PowerReading {
        let telemetry = properties["PowerTelemetryData"] as? NSDictionary
        let pluggedIn = boolValue(properties["ExternalConnected"])
            ?? boolValue(properties["AppleRawExternalConnected"])
            ?? false
        let telemetryBatteryWatts = telemetry.flatMap { dictionary in
            doubleValue(dictionary["BatteryPower"]).map { $0 / 1_000 }
        }
        let nativeSystemWatts = telemetry.flatMap { dictionary in
            doubleValue(dictionary["SystemLoad"]).flatMap { $0 > 0 ? $0 / 1_000 : nil }
        } ?? (!pluggedIn ? telemetryBatteryWatts.map(abs) : nil)
        let systemWatts = externalSample?.watts ?? nativeSystemWatts
        let adapterInputWatts = telemetry.flatMap { dictionary in
            doubleValue(dictionary["SystemPowerIn"]).flatMap { $0 > 0 ? $0 / 1_000 : nil }
        }

        let voltage = doubleValue(properties["AppleRawBatteryVoltage"]) ?? doubleValue(properties["Voltage"])
        let amperage = doubleValue(properties["InstantAmperage"]) ?? doubleValue(properties["Amperage"])
        let batteryFlowWatts = telemetryBatteryWatts ?? voltage.flatMap { volts in
            amperage.map { amps in (volts * amps) / 1_000_000 }
        }

        let percent = batteryPercent(from: properties)
        let charging = boolValue(properties["IsCharging"]) ?? false
        let full = boolValue(properties["FullyCharged"]) ?? false
        let adapterWatts = adapterWatts(from: properties)

        let powerState: String
        if pluggedIn && full {
            powerState = "Plugged in, full"
        } else if pluggedIn && charging {
            powerState = "Plugged in, charging"
        } else if pluggedIn {
            powerState = "Plugged in"
        } else {
            powerState = "On battery"
        }

        var detailParts: [String] = []
        if let percent {
            detailParts.append("Battery \(percent)%")
        }
        if let adapterWatts {
            detailParts.append("Adapter \(formatWholeWatts(adapterWatts))")
        }
        if let voltage {
            detailParts.append(String(format: "Battery %.2f V", voltage / 1_000))
        }
        if let externalSample {
            detailParts.append(
                String(format: "External meter %.1f s old", externalSample.ageSeconds)
            )
        }
        let details = detailParts.isEmpty ? "No battery details available" : detailParts.joined(separator: " | ")
        lastDetails = details

        let source: String
        if externalSample != nil {
            source = "External whole-device meter"
        } else if telemetry?["SystemLoad"] != nil {
            source = "macOS system load telemetry"
        } else if !pluggedIn, telemetryBatteryWatts != nil {
            source = "Battery discharge rate (whole-device estimate)"
        } else {
            source = "Whole-device telemetry unavailable"
        }

        return PowerReading(
            systemWatts: systemWatts,
            adapterInputWatts: adapterInputWatts,
            powerState: powerState,
            batteryFlowWatts: batteryFlowWatts,
            source: source,
            details: details,
            updatedAt: updatedAt,
            sampleUptime: sampleUptime
        )
    }

    private func resolvedBatteryService(forceLookup: Bool = false) -> io_service_t? {
        if batteryService != IO_OBJECT_NULL { return batteryService }
        if batteryLookupDone && !forceLookup { return nil }
        batteryLookupDone = true

        guard let matching = IOServiceMatching("AppleSmartBattery") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        let service = IOIteratorNext(iterator)
        guard service != IO_OBJECT_NULL else { return nil }
        batteryService = service
        return service
    }

    private func releaseBatteryService() {
        if batteryService != IO_OBJECT_NULL {
            IOObjectRelease(batteryService)
            batteryService = IO_OBJECT_NULL
        }
        batteryLookupDone = false
    }

    private func cfProperty(_ service: io_service_t, _ key: CFString) -> AnyObject? {
        IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private func batteryProperties(service: io_service_t) -> NSDictionary? {
        var unmanagedProperties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanagedProperties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = unmanagedProperties?.takeRetainedValue() else {
            return nil
        }
        return properties as NSDictionary
    }

    private func adapterWatts(from properties: NSDictionary) -> Double? {
        if let details = properties["AdapterDetails"] as? NSDictionary,
           let watts = doubleValue(details["Watts"]) {
            return watts
        }

        if let details = properties["AppleRawAdapterDetails"] as? NSArray,
           let first = details.firstObject as? NSDictionary,
           let watts = doubleValue(first["Watts"]) {
            return watts
        }

        return nil
    }

    private func batteryPercent(from properties: NSDictionary) -> Int? {
        if let currentCapacity = doubleValue(properties["CurrentCapacity"]), currentCapacity >= 0, currentCapacity <= 100 {
            return Int(currentCapacity.rounded())
        }

        guard let current = doubleValue(properties["AppleRawCurrentCapacity"]),
              let maximum = doubleValue(properties["AppleRawMaxCapacity"]),
              maximum > 0 else {
            return nil
        }

        return Int(((current / maximum) * 100).rounded())
    }
}

