// HealthKit exists only on the phone. Nothing here has run on a device: see README.md.
#if os(iOS)
import HealthKit
import HumanwareKit

/// Reads Apple Health, read-only, for `HealthSyncer`, and asks for every type HealthKit lets an ordinary app read
/// (the list is `HealthTypes`, checked against the SDK by `check-health-types.py`):
///
/// - the last two weeks as one row per local day for every quantity type, from HealthKit's own statistics (a sum for a
///   cumulative type; minimum, average, maximum and most recent for a discrete one), which count each moment once however
///   many apps wrote it, and for every category type as how many samples of each value a day held and for how long (the one
///   tally the phone makes, because HealthKit has no statistics for categories);
/// - across all time, as individual samples with the app that wrote each and its UUID, the types a person measures on
///   purpose (weight, body fat, blood pressure, and `HealthTypes.sparseQuantities`), the newest `sparseLimit` of each, and
///   electrocardiograms, states of mind and scored assessments as a few numbers each.
///
/// It does no other arithmetic; `ops/health/apple_health.py` turns the document into events. A type the running iOS does not
/// know is skipped. iOS never says whether the owner allowed a type, so a refused type reads as no samples at all.
final class HealthKitReader: HealthReading, @unchecked Sendable {
    // HKHealthStore is documented as thread safe.
    private let store = HKHealthStore()

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Distances a workout may report, in the order they are tried.
    private static let distances: [HKQuantityTypeIdentifier] = [
        .distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair, .distanceDownhillSnowSports,
    ]

    private static func quantityType(_ name: String) -> HKQuantityType? {
        HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + name))
    }

    private static func categoryType(_ name: String) -> HKCategoryType? {
        HKObjectType.categoryType(forIdentifier: HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifier" + name))
    }

    /// Every type read. The blood pressure correlation cannot be requested itself, only its two members, which are
    /// among the dedicated quantities. A name this iOS does not know is left out.
    private static var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = [HKCategoryType(.sleepAnalysis), HKObjectType.workoutType(), HKObjectType.electrocardiogramType(),
                                        HKObjectType.stateOfMindType()]
        let quantities = HealthTypes.dailyQuantities.map(\.name) + HealthTypes.sparseQuantities.map(\.name) + HealthTypes.dedicatedQuantities
        for type in quantities.compactMap(quantityType) { types.insert(type) }
        for type in HealthTypes.categories.compactMap(categoryType) { types.insert(type) }
        types.insert(HKScoredAssessmentType(.GAD7))
        types.insert(HKScoredAssessmentType(.PHQ9))
        return types
    }

    func requestAccess() async throws {
        guard isAvailable else { throw HealthSyncError.unavailable }
        try await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// HealthKit says the sheet is due when any type in the set has never been asked about, as after an update that reads more.
    func needsAccessRequest() async -> Bool {
        guard isAvailable else { return false }
        return (try? await store.statusForAuthorizationRequest(toShare: [], read: Self.readTypes)) == .shouldRequest
    }

    /// One row for each local day of the window that has active energy, resting energy or steps.
    private func days(_ window: HealthWindow) async throws -> [AppleHealthDocument.Day] {
        let active = try await dailySums(.activeEnergyBurned, unit: .kilocalorie(), window: window)
        let resting = try await dailySums(.basalEnergyBurned, unit: .kilocalorie(), window: window)
        let steps = try await dailySums(.stepCount, unit: .count(), window: window)
        return Set(active.keys).union(resting.keys).union(steps.keys).sorted().map {
            AppleHealthDocument.Day(day: $0, activeKcal: active[$0], restingKcal: resting[$0], steps: steps[$0])
        }
    }

    /// Daily measurements and workouts for one history window.
    func readHistory(window: HealthWindow) async throws -> AppleHealthDocument {
        guard isAvailable else { throw HealthSyncError.unavailable }
        return window.document(days: try await days(window), workouts: try await workouts(window),
                               metrics: try await metrics(window), categories: try await categories(window))
    }

    /// The oldest daily measurement or workout, which is where the history begins.
    func earliestSampleDate() async throws -> Date? {
        guard isAvailable else { throw HealthSyncError.unavailable }
        var earliest: Date?
        let types: [HKSampleType] = HealthTypes.dailyQuantities.compactMap { Self.quantityType($0.name) } + HealthTypes.categories.compactMap(Self.categoryType)
        for type in types + [HKObjectType.workoutType()] {
            let query = HKSampleQueryDescriptor(predicates: [.sample(type: type)], sortDescriptors: [SortDescriptor(\.startDate)], limit: 1)
            if let first = try await query.result(for: store).first?.startDate, first < (earliest ?? .distantFuture) { earliest = first }
        }
        return earliest
    }

    func read(window: HealthWindow) async throws -> AppleHealthDocument {
        guard isAvailable else { throw HealthSyncError.unavailable }
        return window.document(
            days: try await days(window),
            weights: try await weights(),
            bodyFat: try await bodyFat(),
            bloodPressure: try await bloodPressure(),
            sleep: try await sleep(window),
            workouts: try await workouts(window),
            metrics: try await metrics(window),
            samples: try await sparseSamples(),
            categories: try await categories(window),
            records: try await records())
    }

    // MARK: - Daily sums

    /// One sum per local day, from HealthKit's statistics, which counts each moment once however many apps wrote it.
    private func dailySums(_ id: HKQuantityTypeIdentifier, unit: HKUnit, window: HealthWindow) async throws -> [String: Double] {
        let query = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: HKQuantityType(id), predicate: HKQuery.predicateForSamples(withStart: window.start, end: window.now)),
            options: .cumulativeSum, anchorDate: window.start, intervalComponents: DateComponents(day: 1))
        let collection = try await query.result(for: store)
        var sums: [String: Double] = [:]
        collection.enumerateStatistics(from: window.start, to: window.now) { statistics, _ in
            if let sum = statistics.sumQuantity() { sums[window.day(statistics.startDate)] = sum.doubleValue(for: unit) }
        }
        return sums
    }

    // MARK: - Samples

    private func overlapping(_ from: Date, _ window: HealthWindow) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: from, end: window.now)
    }

    /// The newest `sparseLimit` samples of one quantity type across all time, oldest first.
    private func allTime(_ id: HKQuantityTypeIdentifier) -> HKSampleQueryDescriptor<HKQuantitySample> {
        HKSampleQueryDescriptor(predicates: [.quantitySample(type: HKQuantityType(id))],
                                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: HealthTypes.sparseLimit)
    }

    private func weights() async throws -> [AppleHealthDocument.Weight] {
        return try await allTime(.bodyMass).result(for: store).reversed().map {
            .init(id: $0.uuid.uuidString, at: AppleHealthDocument.timestamp($0.startDate),
                  kg: $0.quantity.doubleValue(for: .gramUnit(with: .kilo)), via: $0.sourceRevision.source.name)
        }
    }

    private func bodyFat() async throws -> [AppleHealthDocument.BodyFat] {
        // `.percent()` is a fraction of one in HealthKit.
        return try await allTime(.bodyFatPercentage).result(for: store).reversed().map {
            .init(id: $0.uuid.uuidString, at: AppleHealthDocument.timestamp($0.startDate),
                  fraction: $0.quantity.doubleValue(for: .percent()), via: $0.sourceRevision.source.name)
        }
    }

    /// A reading is a correlation of one systolic and one diastolic sample; its own UUID keys it.
    private func bloodPressure() async throws -> [AppleHealthDocument.BloodPressure] {
        let query = HKSampleQueryDescriptor<HKSample>(
            predicates: [.sample(type: HKCorrelationType(.bloodPressure))],
            sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: HealthTypes.sparseLimit)
        let unit = HKUnit.millimeterOfMercury()
        return try await query.result(for: store).reversed().compactMap { sample in
            guard let reading = sample as? HKCorrelation,
                  let systolic = (reading.objects(for: HKQuantityType(.bloodPressureSystolic)).first as? HKQuantitySample)?.quantity.doubleValue(for: unit),
                  let diastolic = (reading.objects(for: HKQuantityType(.bloodPressureDiastolic)).first as? HKQuantitySample)?.quantity.doubleValue(for: unit)
            else { return nil }
            return .init(id: reading.uuid.uuidString, at: AppleHealthDocument.timestamp(reading.startDate),
                         systolic: systolic, diastolic: diastolic, via: reading.sourceRevision.source.name)
        }
    }

    private func sleep(_ window: HealthWindow) async throws -> [AppleHealthDocument.SleepSample] {
        let query = HKSampleQueryDescriptor(predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: overlapping(window.sleepStart, window))],
                                            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await query.result(for: store).compactMap { sample in
            let stage: AppleHealthDocument.SleepSample.Stage? = switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
            case .inBed: .inBed
            case .awake: .awake
            case .asleepUnspecified: .asleep
            case .asleepCore: .core
            case .asleepDeep: .deep
            case .asleepREM: .rem
            default: nil
            }
            return stage.map {
                .init(start: AppleHealthDocument.timestamp(sample.startDate), end: AppleHealthDocument.timestamp(sample.endDate),
                      stage: $0, via: sample.sourceRevision.source.name)
            }
        }
    }

    // MARK: - Every other quantity and category type

    /// One row per local day for each quantity type that is not read as samples. HealthKit says by the type's aggregation
    /// style whether its statistics are a sum or a minimum, average, maximum and most recent.
    private func metrics(_ window: HealthWindow) async throws -> [AppleHealthDocument.MetricDay] {
        var rows: [AppleHealthDocument.MetricDay] = []
        for quantity in HealthTypes.dailyQuantities {
            let unit = HKUnit(from: quantity.unit)
            guard let type = Self.quantityType(quantity.name), type.is(compatibleWith: unit) else { continue }
            let cumulative = type.aggregationStyle == .cumulative
            let query = HKStatisticsCollectionQueryDescriptor(
                predicate: .quantitySample(type: type, predicate: HKQuery.predicateForSamples(withStart: window.start, end: window.now)),
                options: cumulative ? [.cumulativeSum] : [.discreteAverage, .discreteMin, .discreteMax, .mostRecent],
                anchorDate: window.start, intervalComponents: DateComponents(day: 1))
            let collection = try await query.result(for: store)
            collection.enumerateStatistics(from: window.start, to: window.now) { statistics, _ in
                func number(_ quantity: HKQuantity?) -> Double? { quantity?.doubleValue(for: unit) }
                let row = cumulative
                    ? AppleHealthDocument.MetricDay(type: quantity.name, day: window.day(statistics.startDate), unit: quantity.unit,
                                                    sum: number(statistics.sumQuantity()))
                    : AppleHealthDocument.MetricDay(type: quantity.name, day: window.day(statistics.startDate), unit: quantity.unit,
                                                    min: number(statistics.minimumQuantity()), avg: number(statistics.averageQuantity()),
                                                    max: number(statistics.maximumQuantity()), last: number(statistics.mostRecentQuantity()))
                if row.sum != nil || row.min != nil || row.avg != nil || row.max != nil || row.last != nil { rows.append(row) }
            }
        }
        return rows
    }

    /// The newest `sparseLimit` readings of each sparse type across all time, oldest first.
    private func sparseSamples() async throws -> [AppleHealthDocument.Sample] {
        var rows: [AppleHealthDocument.Sample] = []
        for quantity in HealthTypes.sparseQuantities {
            let unit = HKUnit(from: quantity.unit)
            guard let type = Self.quantityType(quantity.name), type.is(compatibleWith: unit) else { continue }
            let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type)],
                                                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: HealthTypes.sparseLimit)
            rows += try await query.result(for: store).reversed().map {
                .init(type: quantity.name, id: $0.uuid.uuidString, at: AppleHealthDocument.timestamp($0.startDate),
                      unit: quantity.unit, value: $0.quantity.doubleValue(for: unit), via: $0.sourceRevision.source.name)
            }
        }
        return rows
    }

    /// How many samples of each value a local day held, and for how long, for every category type. A sample is counted on the day it began.
    private func categories(_ window: HealthWindow) async throws -> [AppleHealthDocument.CategoryDay] {
        var rows: [AppleHealthDocument.CategoryDay] = []
        for name in HealthTypes.categories {
            guard let type = Self.categoryType(name) else { continue }
            let query = HKSampleQueryDescriptor(predicates: [.categorySample(type: type, predicate: overlapping(window.start, window))],
                                                sortDescriptors: [SortDescriptor(\.startDate)])
            var tally: [String: (day: String, value: Int, count: Int, seconds: Double)] = [:]
            for sample in try await query.result(for: store) where sample.startDate >= window.start {
                let day = window.day(sample.startDate)
                var held = tally["\(day)/\(sample.value)"] ?? (day, sample.value, 0, 0)
                held.count += 1
                held.seconds += sample.endDate.timeIntervalSince(sample.startDate)
                tally["\(day)/\(sample.value)"] = held
            }
            rows += tally.values.sorted { ($0.day, $0.value) < ($1.day, $1.value) }
                .map { .init(type: name, day: $0.day, value: $0.value, count: $0.count, seconds: $0.seconds.rounded()) }
        }
        return rows
    }

    /// Electrocardiograms (classification, average heart rate, symptoms), states of mind (kind, valence) and
    /// scored assessments (score, risk), across all time, as the numbers HealthKit holds. No waveforms, labels or answers.
    private func records() async throws -> [AppleHealthDocument.Record] {
        func recent<S: HKSample>(_ predicate: HKSamplePredicate<S>) -> HKSampleQueryDescriptor<S> {
            HKSampleQueryDescriptor(predicates: [predicate], sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: HealthTypes.sparseLimit)
        }
        func record(_ type: String, _ sample: HKSample, _ numbers: [String: Double]) -> AppleHealthDocument.Record {
            .init(type: type, id: sample.uuid.uuidString, at: AppleHealthDocument.timestamp(sample.startDate), numbers: numbers,
                  via: sample.sourceRevision.source.name)
        }
        var rows: [AppleHealthDocument.Record] = []
        let beats = HKUnit.count().unitDivided(by: .minute())
        let ecgs = try await recent(HKSamplePredicate<HKSample>.sample(type: HKObjectType.electrocardiogramType())).result(for: store)
        for case let ecg as HKElectrocardiogram in ecgs {
            var numbers = ["classification": Double(ecg.classification.rawValue), "symptomsStatus": Double(ecg.symptomsStatus.rawValue)]
            if let rate = ecg.averageHeartRate?.doubleValue(for: beats) { numbers["averageHeartRate"] = rate }
            rows.append(record("Electrocardiogram", ecg, numbers))
        }
        for mind in try await recent(.stateOfMind()).result(for: store) {
            rows.append(record("StateOfMind", mind, ["kind": Double(mind.kind.rawValue), "valence": mind.valence,
                                                     "valenceClassification": Double(mind.valenceClassification.rawValue)]))
        }
        for assessment in try await recent(.gad7Assessment()).result(for: store) {
            rows.append(record("GAD7Assessment", assessment, ["score": Double(assessment.score), "risk": Double(assessment.risk.rawValue)]))
        }
        for assessment in try await recent(.phq9Assessment()).result(for: store) {
            rows.append(record("PHQ9Assessment", assessment, ["score": Double(assessment.score), "risk": Double(assessment.risk.rawValue)]))
        }
        return rows.reversed()
    }

    private func workouts(_ window: HealthWindow) async throws -> [AppleHealthDocument.Workout] {
        let query = HKSampleQueryDescriptor(predicates: [.workout(overlapping(window.start, window))], sortDescriptors: [SortDescriptor(\.startDate)])
        var rows: [AppleHealthDocument.Workout] = []
        for workout in try await query.result(for: store) {
            let energy = workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: .kilocalorie())
            let preferred: [HKQuantityTypeIdentifier] = switch workout.workoutActivityType {
            case .swimming: [.distanceSwimming]
            case .cycling: [.distanceCycling]
            case .rowing: [.distanceRowing]
            default: []
            }
            let distance = (preferred + Self.distances + [.distanceRowing, .distancePaddleSports,
                .distanceSkatingSports, .distanceCrossCountrySkiing]).lazy.compactMap { id -> (HKQuantityType, Double)? in
                let type = HKQuantityType(id)
                guard let meters = workout.statistics(for: type)?.sumQuantity()?.doubleValue(for: .meter()), meters > 0 else { return nil }
                return (type, meters)
            }.first
            var row = AppleHealthDocument.Workout(id: workout.uuid.uuidString, at: AppleHealthDocument.timestamp(workout.startDate),
                activity: Self.name(workout.workoutActivityType), durationSeconds: workout.duration,
                activeKcal: energy, meters: distance?.1, via: workout.sourceRevision.source.name)
            row.elapsedSeconds = workout.endDate.timeIntervalSince(workout.startDate)
            row.averageBpm = workout.statistics(for: HKQuantityType(.heartRate))?.averageQuantity()?.doubleValue(for: Self.bpm)
            let rates = try await heartRates(workout)
            row.heartRates = rates.isEmpty ? nil : rates.map { [$0.date.timeIntervalSince(workout.startDate), $0.bpm] }
            if let distance {
                row.track = try await track(workout, distance.0, rates)
            }
            rows.append(row)
        }
        return rows
    }

    private static var bpm: HKUnit { HKUnit.count().unitDivided(by: .minute()) }

    private typealias Rate = (date: Date, bpm: Double)

    /// Expand condensed series. Some workouts have no linked HR objects, so use the workout
    /// window, not a source filter. Exclude readings outside it even if their series overlaps.
    private func heartRates(_ workout: HKWorkout) async throws -> [Rate] {
        let window = HKQuery.predicateForSamples(withStart: workout.startDate, end: workout.endDate)
        let query = HKQuantitySeriesSampleQueryDescriptor(predicate: .quantitySample(type: HKQuantityType(.heartRate), predicate: window))
        var rates: [Rate] = []
        for try await reading in query.results(for: store) {
            let date = reading.dateInterval.start
            guard date >= workout.startDate, date <= workout.endDate else { continue }
            rates.append((date, reading.quantity.doubleValue(for: Self.bpm)))
        }
        return rates.sorted { $0.date == $1.date ? $0.bpm < $1.bpm : $0.date < $1.date }
    }

    /// Distance stays linked to the workout. Interval colors never substitute for the raw series.
    private func track(_ workout: HKWorkout, _ distance: HKQuantityType, _ rates: [Rate]) async throws -> [[Double]]? {
        let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: distance, predicate: HKQuery.predicateForObjects(from: workout))],
                                            sortDescriptors: [SortDescriptor(\.endDate)])
        let lengths = try await query.result(for: store)
        guard lengths.count > 1 else { return nil }
        var index = 0, points: [[Double]] = []
        var meters = 0.0
        var previous = workout.startDate
        for length in lengths where length.endDate > workout.startDate && length.endDate <= workout.endDate {
            let start = max(previous, length.startDate)
            var sum = 0.0, count = 0
            while index < rates.count && rates[index].date <= length.endDate {
                if rates[index].date >= start {
                    sum += rates[index].bpm
                    count += 1
                }
                index += 1
            }
            if start > previous && start < length.endDate {
                points.append([start.timeIntervalSince(workout.startDate), meters])
            }
            meters += length.quantity.doubleValue(for: .meter())
            let end = length.endDate.timeIntervalSince(workout.startDate)
            if points.last?.first == end { points.removeLast() }
            var point = [end, meters]
            if count > 0 { point.append((sum / Double(count)).rounded()) }
            points.append(point)
            previous = length.endDate
        }
        return points.count > 1 ? points : nil
    }

    /// The activities the owner is likely to log, by name; anything else is `other`.
    private static func name(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: "running"
        case .walking: "walking"
        case .hiking: "hiking"
        case .cycling: "cycling"
        case .swimming: "swimming"
        case .rowing: "rowing"
        case .paddleSports: "paddling"
        case .skatingSports: "skating"
        case .crossCountrySkiing: "cross-country skiing"
        case .downhillSkiing: "downhill skiing"
        case .snowboarding: "snowboarding"
        case .wheelchairWalkPace, .wheelchairRunPace: "wheelchair"
        case .elliptical: "elliptical"
        case .stairClimbing: "stair climbing"
        case .yoga: "yoga"
        case .pilates: "pilates"
        case .functionalStrengthTraining: "functional strength training"
        case .traditionalStrengthTraining: "strength training"
        case .highIntensityIntervalTraining: "high intensity interval training"
        case .coreTraining: "core training"
        case .crossTraining: "cross training"
        case .mixedCardio: "mixed cardio"
        case .dance, .cardioDance, .socialDance: "dance"
        case .tennis: "tennis"
        case .golf: "golf"
        case .soccer: "soccer"
        case .basketball: "basketball"
        case .boxing: "boxing"
        case .kickboxing: "kickboxing"
        case .martialArts: "martial arts"
        case .climbing: "climbing"
        case .cooldown: "cooldown"
        case .flexibility: "flexibility"
        default: "other"
        }
    }
}
#endif
