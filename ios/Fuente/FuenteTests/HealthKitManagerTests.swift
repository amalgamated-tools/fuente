//
//  HealthKitManagerTests.swift
//  FuenteTests
//
//  Covers the pure-configuration and initial-state behaviour of
//  HealthKitManager that can be exercised without a live HealthKit store or
//  granted authorization (queries against the store are not tested here).
//

import Foundation
import HealthKit
import Testing
@testable import Fuente

@MainActor
struct HealthKitManagerTests {

    // A freshly created manager should advertise the "Ready" idle state.
    @Test func initialPublishedStateIsIdle() {
        let manager = HealthKitManager()

        #expect(manager.isAuthorized == false)
        #expect(manager.isExporting == false)
        #expect(manager.exportProgress == 0.0)
        #expect(manager.statusMessage == "Ready")
    }

    // DEBUG builds cap samples for fast iteration; Release builds have no cap.
    @Test func debugSampleLimitIsCapped() {
        let manager = HealthKitManager()

#if DEBUG
        #expect(manager.sampleLimit == 10)
#else
        #expect(manager.sampleLimit == nil)
#endif
    }

    // The configured type lists should be non-empty and free of duplicates so
    // authorization and export request exactly one entry per data type.
    @Test func configuredTypeListsHaveNoDuplicates() {
        let manager = HealthKitManager()

        #expect(!manager.fullQuantityTypes.isEmpty)
        #expect(!manager.fullCategoryTypes.isEmpty)
        #expect(Set(manager.fullQuantityTypes).count == manager.fullQuantityTypes.count)
        #expect(Set(manager.fullCategoryTypes).count == manager.fullCategoryTypes.count)
    }

    // typesToRead must resolve every configured identifier plus the workout
    // type, so we request permission for exactly what export later queries.
    @Test func typesToReadCoversQuantityCategoryAndWorkout() {
        let manager = HealthKitManager()
        let types = manager.typesToRead

        let expectedQuantity = manager.fullQuantityTypes.compactMap {
            HKQuantityType.quantityType(forIdentifier: $0)
        }
        let expectedCategory = manager.fullCategoryTypes.compactMap {
            HKCategoryType.categoryType(forIdentifier: $0)
        }

        // Workout type is always added alongside the resolvable quantity and
        // category types, with no overlap between the groups.
        #expect(types.contains(HKObjectType.workoutType()))
        #expect(types.count == expectedQuantity.count + expectedCategory.count + 1)

        for type in expectedQuantity {
            #expect(types.contains(type))
        }
        for type in expectedCategory {
            #expect(types.contains(type))
        }
    }

    // Spot-check a few representative identifiers that the app depends on.
    @Test func typesToReadContainsKeyIdentifiers() throws {
        let manager = HealthKitManager()
        let types = manager.typesToRead

        let heartRate = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let stepCount = try #require(HKQuantityType.quantityType(forIdentifier: .stepCount))
        let sleep = try #require(HKCategoryType.categoryType(forIdentifier: .sleepAnalysis))

        #expect(types.contains(heartRate))
        #expect(types.contains(stepCount))
        #expect(types.contains(sleep))
    }
}
