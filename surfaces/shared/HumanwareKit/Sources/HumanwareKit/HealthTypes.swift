import Foundation

/// Every kind of Apple Health data the phone asks to read, by the name HealthKit gives it less its
/// `HKQuantityTypeIdentifier` or `HKCategoryTypeIdentifier` prefix. This is data, with no HealthKit in it, so it is
/// tested on macOS; the reader on the phone turns a name back into an identifier with the prefix.
///
/// The list was written from the iOS 27.2 SDK's `HKTypeIdentifiers.h`, and `surfaces/ios/check-health-types.py`
/// (run by `build-simulator.sh` and `build-testflight.sh` against the SDK that build uses) fails when that header
/// defines an identifier this file neither reads nor excludes by name, or this file names one the header lacks.
/// A type the running iOS does not know is skipped when read, so a name newer than the phone is harmless.
///
/// Each quantity type is in exactly one place. Sparse and dedicated types are read as individual samples across
/// all time; every other type is read as one row per local day from HealthKit's own statistics.
public enum HealthTypes {
    /// A quantity type and the unit its numbers are sent in. `%` is HealthKit's fraction of one; the importer makes percent.
    public struct Quantity: Sendable, Equatable {
        public let name: String
        public let unit: String
        init(_ name: String, _ unit: String) { self.name = name; self.unit = unit }
    }

    /// A kind of record that is neither a quantity nor a category: `constant` is HealthKit's identifier, nil where it has none.
    public struct Record: Sendable, Equatable {
        public let name: String
        public let constant: String?
        init(_ name: String, _ constant: String?) { self.name = name; self.constant = constant }
    }

    /// The newest this many samples of each sparse type are read, so a meter that records every five minutes cannot fill a document.
    public static let sparseLimit = 5_000

    /// Read as one row a day: a sum for a cumulative type; minimum, average, maximum and most recent for a discrete one.
    /// Everything a watch or a phone writes by itself is here, and so are nutrition and the time and distance counters.
    public static let dailyQuantities: [Quantity] = [
        .init("AppleSleepingWristTemperature", "degC"),
        .init("ElectrodermalActivity", "S"),
        .init("ActiveEnergyBurned", "kcal"),
        .init("AppleExerciseTime", "min"),
        .init("AppleMoveTime", "min"),
        .init("AppleStandTime", "min"),
        .init("BasalEnergyBurned", "kcal"),
        .init("CrossCountrySkiingSpeed", "m/s"),
        .init("CyclingCadence", "count/min"),
        .init("CyclingFunctionalThresholdPower", "W"),
        .init("CyclingPower", "W"),
        .init("CyclingSpeed", "m/s"),
        .init("DistanceCrossCountrySkiing", "m"),
        .init("DistanceCycling", "m"),
        .init("DistanceDownhillSnowSports", "m"),
        .init("DistancePaddleSports", "m"),
        .init("DistanceRowing", "m"),
        .init("DistanceSkatingSports", "m"),
        .init("DistanceSwimming", "m"),
        .init("DistanceWalkingRunning", "m"),
        .init("DistanceWheelchair", "m"),
        .init("EstimatedWorkoutEffortScore", "appleEffortScore"),
        .init("FlightsClimbed", "count"),
        .init("NikeFuel", "count"),
        .init("PaddleSportsSpeed", "m/s"),
        .init("PhysicalEffort", "kcal/(kg*hr)"),
        .init("PushCount", "count"),
        .init("RowingSpeed", "m/s"),
        .init("RunningPower", "W"),
        .init("RunningSpeed", "m/s"),
        .init("StepCount", "count"),
        .init("SwimmingStrokeCount", "count"),
        .init("UnderwaterDepth", "m"),
        .init("WorkoutEffortScore", "appleEffortScore"),
        .init("EnvironmentalAudioExposure", "dBASPL"),
        .init("EnvironmentalSoundReduction", "dBASPL"),
        .init("HeadphoneAudioExposure", "dBASPL"),
        .init("AtrialFibrillationBurden", "%"),
        .init("HeartRate", "count/min"),
        .init("HeartRateRecoveryOneMinute", "count/min"),
        .init("HeartRateVariabilityRMSSD", "ms"),
        .init("HeartRateVariabilitySDNN", "ms"),
        .init("PeripheralPerfusionIndex", "%"),
        .init("RestingHeartRate", "count/min"),
        .init("VO2Max", "mL/(kg*min)"),
        .init("WalkingHeartRateAverage", "count/min"),
        .init("AppleWalkingSteadiness", "%"),
        .init("RunningGroundContactTime", "ms"),
        .init("RunningStrideLength", "m"),
        .init("RunningVerticalOscillation", "cm"),
        .init("SixMinuteWalkTestDistance", "m"),
        .init("StairAscentSpeed", "m/s"),
        .init("StairDescentSpeed", "m/s"),
        .init("WalkingAsymmetryPercentage", "%"),
        .init("WalkingDoubleSupportPercentage", "%"),
        .init("WalkingSpeed", "m/s"),
        .init("WalkingStepLength", "m"),
        .init("DietaryBiotin", "g"),
        .init("DietaryCaffeine", "g"),
        .init("DietaryCalcium", "g"),
        .init("DietaryCarbohydrates", "g"),
        .init("DietaryChloride", "g"),
        .init("DietaryCholesterol", "g"),
        .init("DietaryChromium", "g"),
        .init("DietaryCopper", "g"),
        .init("DietaryEnergyConsumed", "kcal"),
        .init("DietaryFatMonounsaturated", "g"),
        .init("DietaryFatPolyunsaturated", "g"),
        .init("DietaryFatSaturated", "g"),
        .init("DietaryFatTotal", "g"),
        .init("DietaryFiber", "g"),
        .init("DietaryFolate", "g"),
        .init("DietaryIodine", "g"),
        .init("DietaryIron", "g"),
        .init("DietaryMagnesium", "g"),
        .init("DietaryManganese", "g"),
        .init("DietaryMolybdenum", "g"),
        .init("DietaryNiacin", "g"),
        .init("DietaryPantothenicAcid", "g"),
        .init("DietaryPhosphorus", "g"),
        .init("DietaryPotassium", "g"),
        .init("DietaryProtein", "g"),
        .init("DietaryRiboflavin", "g"),
        .init("DietarySelenium", "g"),
        .init("DietarySodium", "g"),
        .init("DietarySugar", "g"),
        .init("DietaryThiamin", "g"),
        .init("DietaryVitaminA", "g"),
        .init("DietaryVitaminB12", "g"),
        .init("DietaryVitaminB6", "g"),
        .init("DietaryVitaminC", "g"),
        .init("DietaryVitaminD", "g"),
        .init("DietaryVitaminE", "g"),
        .init("DietaryVitaminK", "g"),
        .init("DietaryWater", "mL"),
        .init("DietaryZinc", "g"),
        .init("InsulinDelivery", "IU"),
        .init("NumberOfAlcoholicBeverages", "count"),
        .init("NumberOfTimesFallen", "count"),
        .init("TimeInDaylight", "min"),
        .init("UVExposure", "count"),
        .init("WaterTemperature", "degC"),
        .init("AppleSleepingBreathingDisturbances", "count"),
        .init("InhalerUsage", "count"),
        .init("OxygenSaturation", "%"),
        .init("RespiratoryRate", "count/min"),
    ]

    /// Measured on purpose with a device (scale, tape, thermometer, glucose meter, spirometer, breathalyzer) and recorded a
    /// few times a day at most, so each reading is read as its own sample, with the app that wrote it and its UUID.
    public static let sparseQuantities: [Quantity] = [
        .init("BodyMassIndex", "count"),
        .init("Height", "m"),
        .init("LeanBodyMass", "kg"),
        .init("WaistCircumference", "m"),
        .init("BloodAlcoholContent", "%"),
        .init("BasalBodyTemperature", "degC"),
        .init("ForcedExpiratoryVolume1", "L"),
        .init("ForcedVitalCapacity", "L"),
        .init("PeakExpiratoryFlowRate", "L/min"),
        .init("BloodGlucose", "mg/dL"),
        .init("BodyTemperature", "degC"),
    ]

    /// Body mass, body fat and the two blood pressure members have their own arrays in the document, read across all time as samples.
    public static let dedicatedQuantities: [String] = ["BodyMass", "BodyFatPercentage", "BloodPressureSystolic", "BloodPressureDiastolic"]

    /// Category types, read as one row per local day and value: how many samples and for how many seconds.
    public static let categories: [String] = [
        "AppleStandHour", "EnvironmentalAudioExposureEvent", "HeadphoneAudioExposureEvent", "HighHeartRateEvent",
        "HypertensionEvent", "IrregularHeartRhythmEvent", "LowCardioFitnessEvent", "LowHeartRateEvent",
        "MindfulSession", "AppleWalkingSteadinessEvent", "HandwashingEvent", "ToothbrushingEvent",
        "BleedingAfterMenopause", "BleedingAfterPregnancy", "BleedingDuringPregnancy", "CervicalMucusQuality",
        "Contraceptive", "InfrequentMenstrualCycles", "IntermenstrualBleeding", "IrregularMenstrualCycles",
        "Lactation", "MenopausalState", "MenstrualFlow", "OvulationTestResult",
        "PersistentIntermenstrualBleeding", "Pregnancy", "PregnancyTestResult", "ProgesteroneTestResult",
        "ProlongedMenstrualPeriods", "SexualActivity", "SleepApneaEvent", "AbdominalCramps",
        "Acne", "AppetiteChanges", "BladderIncontinence", "Bloating",
        "BreastPain", "ChestTightnessOrPain", "Chills", "Constipation",
        "Coughing", "Diarrhea", "Dizziness", "DrySkin",
        "Fainting", "Fatigue", "Fever", "GeneralizedBodyAche",
        "HairLoss", "Headache", "Heartburn", "HotFlashes",
        "LossOfSmell", "LossOfTaste", "LowerBackPain", "MemoryLapse",
        "MoodChanges", "Nausea", "NightSweats", "PelvicPain",
        "RapidPoundingOrFlutteringHeartbeat", "RunnyNose", "ShortnessOfBreath", "SinusCongestion",
        "SkippedHeartbeat", "SleepChanges", "SoreThroat", "VaginalDryness",
        "Vomiting", "Wheezing",
    ]

    /// Read as individual records, all time, each as a few numbers.
    public static let records: [Record] = [
        .init("Electrocardiogram", nil),
        .init("StateOfMind", "HKDataTypeIdentifierStateOfMind"),
        .init("GAD7Assessment", "HKScoredAssessmentTypeIdentifierGAD7"),
        .init("PHQ9Assessment", "HKScoredAssessmentTypeIdentifierPHQ9"),
    ]

    /// Read by a path of their own (the workout list, the sleep intervals), not as rows of this kind.
    public static let carried: [Record] = [
        .init("Workout", "HKWorkoutTypeIdentifier"),
        .init("SleepAnalysis", "HKCategoryTypeIdentifierSleepAnalysis"),
        .init("BloodPressure", "HKCorrelationTypeIdentifierBloodPressure"),
    ]

    /// Left out on purpose, by HealthKit's own identifier, each with the reason (README.md of the iOS app lists the same).
    public static let excluded: [(constant: String, reason: String)] = [
        ("HKCategoryTypeIdentifierAudioExposureEvent", "deprecated alias of EnvironmentalAudioExposureEvent"),
        ("HKCorrelationTypeIdentifierFood", "its members are the dietary quantities, which are read"),
        ("HKCharacteristicTypeIdentifierActivityMoveMode", "characteristic, not a measurement"),
        ("HKCharacteristicTypeIdentifierBiologicalSex", "characteristic, not a measurement"),
        ("HKCharacteristicTypeIdentifierBloodType", "characteristic, not a measurement"),
        ("HKCharacteristicTypeIdentifierDateOfBirth", "characteristic, not a measurement"),
        ("HKCharacteristicTypeIdentifierFitzpatrickSkinType", "characteristic, not a measurement"),
        ("HKCharacteristicTypeIdentifierWheelchairUse", "characteristic, not a measurement"),
        ("HKDocumentTypeIdentifierCDA", "clinical document: needs the health records entitlement and Apple's review"),
        ("HKWorkoutRouteTypeIdentifier", "GPS tracks of workouts"),
        ("HKDataTypeIdentifierHeartbeatSeries", "beat-to-beat series: a raw stream"),
        ("HKVisionPrescriptionTypeIdentifier", "needs a per-prescription authorization sheet"),
        ("HKMedicationDoseEventTypeIdentifierMedicationDoseEvent", "needs a per-medication authorization sheet"),
        ("HKDataTypeIdentifierUserAnnotatedMedicationConcept", "needs a per-medication authorization sheet"),
    ]

    /// Object types HealthKit has no identifier constant for, and which are left out: audiograms, clinical and
    /// verifiable records, and the activity rings summary, whose numbers restate energy, exercise and stand time.
    public static let excludedWithoutConstant: [String] = ["Audiogram", "ClinicalRecord", "VerifiableClinicalRecord", "ActivitySummary"]
}
