import Foundation

/// Recent CPU temperature readings for the menu's history chart. Held in
/// memory only. Wall-clock times are used so time asleep shows as a gap
/// rather than making older readings look recent.
struct TemperatureHistory {
    struct Sample {
        let date: Date
        let celsius: Double
    }

    struct Stats {
        let latest: Double
        let minimum: Double
        let average: Double
        let maximum: Double
    }

    let window: TimeInterval
    private var storage: [Sample] = []
    private var head = 0

    var samples: ArraySlice<Sample> { storage[head...] }

    init(window: TimeInterval = 3_600) {
        self.window = window
    }

    mutating func add(_ celsius: Double?, at date: Date) {
        // A clock set backwards would leave samples "in the future"; start over.
        if let last = samples.last, date < last.date {
            storage.removeAll(keepingCapacity: true)
            head = 0
        }
        if let celsius, celsius.isFinite {
            storage.append(Sample(date: date, celsius: celsius))
        }
        let cutoff = date.addingTimeInterval(-window)
        while head < storage.count && storage[head].date < cutoff {
            head += 1
        }
        if head >= 64 && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }

    var latest: Double? { samples.last?.celsius }

    var stats: Stats? {
        let slice = samples
        guard let first = slice.first else { return nil }
        var low = first.celsius
        var high = first.celsius
        var sum = 0.0
        for sample in slice {
            let value = sample.celsius
            if value < low { low = value }
            if value > high { high = value }
            sum += value
        }
        return Stats(latest: slice.last!.celsius, minimum: low,
                     average: sum / Double(slice.count), maximum: high)
    }

    var minimum: Double? { stats?.minimum }
    var maximum: Double? { stats?.maximum }
    var average: Double? { stats?.average }
}
