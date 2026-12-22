// HealthKit exists only on the phone. Nothing here has run on a device: see README.md.
#if os(iOS)
import HealthKit
import HumanwareKit

/// Reads Apple Health, read-only, for `HealthSyncer`: the last two weeks of daily sums and samples,
/// as HealthKit gives them. It does no arithmetic of its own beyond HealthKit's own de-duplicated sums;
/// `ops/health/apple_health.py` turns the document into events.
///
/// iOS never says whether the owner allowed a type, so a refused type reads as no samples at all.
final class HealthKitReader: HealthReading, @unchecked Sendable {
    // HKHealthStore is documented as thread safe.
    private let store = HKHealthStore()

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Distances a workout may report, in the order they are tried.
    private static let distances: [HKQuantityTypeIdentifier] = [
        .distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair, .distanceDownhillSnowSports,
    ]

    /// Every type read. The blood pressure correlation cannot be requested itself, only its two members.
    private static var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = [
            HKQuantityType(.activeEnergyBurned), HKQuantityType(.basalEnergyBurned), HKQuantityType(.stepCount),
            HKQuantityType(.bodyMass), HKQuantityType(.bodyFatPercentage),
            HKQuantityType(.bloodPressureSystolic), HKQuantityType(.bloodPressureDiastolic),
            HKCategoryType(.sleepAnalysis), HKObjectType.workoutType(),
        ]
        for id in distances { types.insert(HKQuantityType(id)) }
        return types
    }

    func requestAccess() async throws {
        guard isAvailable else { throw HealthSyncError.unavailable }
        try await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    func read(window: HealthWindow) async throws -> AppleHealthDocument {
        guard isAvailable else { throw HealthSyncError.unavailable }
        let active = try await dailySums(.activeEnergyBurned, unit: .kilocalorie(), window: window)
        let resting = try await dailySums(.basalEnergyBurned, unit: .kilocalorie(), window: window)
        let steps = try await dailySums(.stepCount, unit: .count(), window: window)
        let days = Set(active.keys).union(resting.keys).union(steps.keys).sorted().map {
            AppleHealthDocument.Day(day: $0, activeKcal: active[$0], restingKcal: resting[$0], steps: steps[$0])
        }
        return window.document(
            days: days,
            weights: try await weights(window),
            bodyFat: try await bodyFat(window),
            bloodPressure: try await bloodPressure(window),
            sleep: try await sleep(window),
            workouts: try await workouts(window))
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

    private func weights(_ window: HealthWindow) async throws -> [AppleHealthDocument.Weight] {
        let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: HKQuantityType(.bodyMass), predicate: overlapping(window.start, window))],
                                            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await query.result(for: store).map {
            .init(id: $0.uuid.uuidString, at: AppleHealthDocument.timestamp($0.startDate),
                  kg: $0.quantity.doubleValue(for: .gramUnit(with: .kilo)), via: $0.sourceRevision.source.name)
        }
    }

    private func bodyFat(_ window: HealthWindow) async throws -> [AppleHealthDocument.BodyFat] {
        let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: HKQuantityType(.bodyFatPercentage), predicate: overlapping(window.start, window))],
                                            sortDescriptors: [SortDescriptor(\.startDate)])
        // `.percent()` is a fraction of one in HealthKit.
        return try await query.result(for: store).map {
            .init(id: $0.uuid.uuidString, at: AppleHealthDocument.timestamp($0.startDate),
                  fraction: $0.quantity.doubleValue(for: .percent()), via: $0.sourceRevision.source.name)
        }
    }

    /// A reading is a correlation of one systolic and one diastolic sample; its own UUID keys it.
    private func bloodPressure(_ window: HealthWindow) async throws -> [AppleHealthDocument.BloodPressure] {
        let query = HKSampleQueryDescriptor<HKSample>(
            predicates: [.sample(type: HKCorrelationType(.bloodPressure), predicate: overlapping(window.start, window))],
            sortDescriptors: [SortDescriptor(\.startDate)])
        let unit = HKUnit.millimeterOfMercury()
        return try await query.result(for: store).compactMap { sample in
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

    private func workouts(_ window: HealthWindow) async throws -> [AppleHealthDocument.Workout] {
        let query = HKSampleQueryDescriptor(predicates: [.workout(overlapping(window.start, window))], sortDescriptors: [SortDescriptor(\.startDate)])
        return try await query.result(for: store).map { workout in
            let energy = workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: .kilocalorie())
            let meters = Self.distances.lazy
                .compactMap { workout.statistics(for: HKQuantityType($0))?.sumQuantity()?.doubleValue(for: .meter()) }.first
            return .init(id: workout.uuid.uuidString, at: AppleHealthDocument.timestamp(workout.startDate),
                         activity: Self.name(workout.workoutActivityType), durationSeconds: workout.duration,
                         activeKcal: energy, meters: meters, via: workout.sourceRevision.source.name)
        }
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
