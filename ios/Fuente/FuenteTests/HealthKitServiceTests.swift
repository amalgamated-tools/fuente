//
//  HealthKitServiceTests.swift
//  FuenteTests
//
//  Covers the pure-configuration behaviour of HealthKitService that can be
//  exercised without a live HealthKit store or granted authorization
//  (queries against the store are not tested here).
//

import Foundation
import HealthKit
import Testing
@testable import Fuente

struct HealthKitServiceTests {

    // The configured type lists should be non-empty and free of duplicates so
    // authorization and export request exactly one entry per data type.
    @Test func configuredTypeListsHaveNoDuplicates() {
        let service = HealthKitService()

        #expect(!service.fullQuantityTypes.isEmpty)
        #expect(!service.fullCategoryTypes.isEmpty)
        #expect(Set(service.fullQuantityTypes).count == service.fullQuantityTypes.count)
        #expect(Set(service.fullCategoryTypes).count == service.fullCategoryTypes.count)
    }

    // typesToRead must resolve every configured identifier plus the workout
    // type, so we request permission for exactly what export later queries.
    @Test func typesToReadCoversQuantityCategoryAndWorkout() {
        let service = HealthKitService()
        let types = service.typesToRead

        let expectedQuantity = service.fullQuantityTypes.compactMap {
            HKQuantityType.quantityType(forIdentifier: $0)
        }
        let expectedCategory = service.fullCategoryTypes.compactMap {
            HKCategoryType.categoryType(forIdentifier: $0)
        }

        // Workouts, routes, ECGs, audiograms and State of Mind are always added
        // alongside the resolvable quantity and category types, with no
        // overlap between the groups.
        let special: [HKSampleType] = [
            HKObjectType.workoutType(), HKObjectType.electrocardiogramType(),
            HKObjectType.audiogramSampleType(), HKObjectType.stateOfMindType(),
            HKSeriesType.workoutRoute()
        ]
        for type in special {
            #expect(types.contains(type))
        }
        let newer = service.newerQuantityTypes.count + service.newerCategoryTypes.count
        #expect(types.count == expectedQuantity.count + expectedCategory.count + newer + special.count)

        for type in expectedQuantity {
            #expect(types.contains(type))
        }
        for type in expectedCategory {
            #expect(types.contains(type))
        }
    }

    // Spot-check a few representative identifiers that the app depends on.
    @Test func typesToReadContainsKeyIdentifiers() throws {
        let service = HealthKitService()
        let types = service.typesToRead

        let heartRate = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let stepCount = try #require(HKQuantityType.quantityType(forIdentifier: .stepCount))
        let sleep = try #require(HKCategoryType.categoryType(forIdentifier: .sleepAnalysis))

        #expect(types.contains(heartRate))
        #expect(types.contains(stepCount))
        #expect(types.contains(sleep))
    }

    // Every configured identifier must exist on this OS. A typo or a type
    // that needs a newer iOS would otherwise be dropped from typesToRead.
    @Test func everyConfiguredTypeResolves() {
        let service = HealthKitService()
        for id in service.fullQuantityTypes + service.newerQuantityTypes {
            #expect(HKQuantityType.quantityType(forIdentifier: id) != nil, "\(id.rawValue)")
        }
        for id in service.fullCategoryTypes + service.newerCategoryTypes {
            #expect(HKCategoryType.categoryType(forIdentifier: id) != nil, "\(id.rawValue)")
        }
    }

    // Every quantity type needs a unit it's compatible with. Otherwise the
    // mapper skips every sample of that type and nothing is exported.
    @Test func everyQuantityTypeHasACompatibleUnit() throws {
        let service = HealthKitService()
        for id in service.fullQuantityTypes + service.newerQuantityTypes {
            let type = try #require(HKQuantityType.quantityType(forIdentifier: id))
            let unit = HealthRecordMapper.preferredUnit(for: type)
            #expect(type.is(compatibleWith: unit), "\(id.rawValue) is not compatible with \(unit.unitString)")
        }
    }

    // The blood pressure correlation can't be requested (doing so crashes),
    // so it's synced but never part of the authorization request.
    // Medication doses are shared per medication, through iOS's picker,
    // so they're synced but not in the main request either.
    @Test func bloodPressureAndMedicationsAreSyncedButNotRequested() {
        let service = HealthKitService()
        let bloodPressure = HKCorrelationType(.bloodPressure)
        let doses = HKObjectType.medicationDoseEventType()

        #expect(!service.typesToRead.contains(bloodPressure))
        #expect(!service.typesToRead.contains(doses))
        #expect(service.typesToRead.contains(HKSeriesType.workoutRoute()))
        #expect(Set(service.typesToSync) == service.typesToRead.union([bloodPressure, doses]))
        #expect(service.typesToSync.map(\.identifier) == service.typesToSync.map(\.identifier).sorted())
    }
}
