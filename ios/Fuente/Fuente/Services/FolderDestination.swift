//
//  FolderDestination.swift
//  Fuente
//
//  Writes synced changes as JSON Lines files into a folder the user picked
//  (iCloud Drive, On My iPhone, or another Files provider):
//
//    <folder>/Fuente/
//      manifest.json             format version, last write, types present
//      README.md                 how to read the files
//      <Type>/<YYYY-MM>.jsonl    one record per line, by UTC month of start
//      _deletions/<YYYY-MM>.jsonl  one deletion per line, by month synced
//      profile.json              latest profile snapshot, replaced on change
//
//  Files are append-only: a sync never rewrites earlier lines, so a reader
//  takes the last line per uuid and drops uuids listed in _deletions.
//

import Foundation
import SwiftProtobuf

enum FolderDestinationError: LocalizedError, Equatable {
    case noFolder
    case folderUnavailable

    var errorDescription: String? {
        switch self {
        case .noFolder:
            return "Choose an export folder in Settings."
        case .folderUnavailable:
            return "Can't open the export folder. Choose it again in Settings."
        }
    }
}

struct FolderDestination: SyncDestination {
    // Resolves the chosen folder; throws FolderDestinationError when there
    // isn't one or it can't be reached.
    let folder: () throws -> URL

    func prepare() throws {
        _ = try folder()
    }

    func deliver(_ batch: SyncBatch) async throws {
        let root = try folder()
        // File I/O stays off the main actor.
        try await Task.detached(priority: .userInitiated) {
            let accessing = root.startAccessingSecurityScopedResource()
            defer { if accessing { root.stopAccessingSecurityScopedResource() } }
            try FolderExportWriter(root: root).write(batch)
        }.value
    }
}

// The file format itself. Pure file I/O, no security scope, so tests can
// point it at a temporary directory.
nonisolated struct FolderExportWriter {
    static let formatVersion = 1
    static let directoryName = "Fuente"
    static let deletionsDirectoryName = "_deletions"

    let root: URL
    var now: () -> Date = Date.init
    // Used for record times when the sample carries no HKTimeZone metadata.
    var timeZone: TimeZone = .current

    var baseURL: URL { root.appending(path: Self.directoryName, directoryHint: .isDirectory) }

    static let profileFileName = "profile.json"

    func write(_ batch: SyncBatch) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var formatters = DateFormatters(fallback: timeZone)

        if batch.typeIdentifier == HealthRecordDetail.profileType {
            if let record = batch.records.last {
                try writeProfile(record, encoder: encoder, formatters: &formatters)
            } else if !batch.deletedUUIDs.isEmpty {
                try removeProfile()
            }
            return
        }

        let typeName = Self.typeName(for: batch.typeIdentifier)

        if !batch.records.isEmpty {
            let byMonth = Dictionary(grouping: batch.records) { Self.monthKey(Self.startDate(of: $0)) }
            let typeDir = baseURL.appending(path: typeName, directoryHint: .isDirectory)
            for month in byMonth.keys.sorted() {
                var lines = Data()
                for record in byMonth[month]! {
                    let exported = try ExportedRecord(record, typeName: typeName, formatters: &formatters)
                    lines.append(try encoder.encode(exported))
                    lines.append(0x0A)
                }
                try Self.append(lines, to: typeDir.appending(path: "\(month).jsonl"))
            }
        }

        if !batch.deletedUUIDs.isEmpty {
            let date = now()
            let deletedAt = formatters.string(from: date, zone: timeZone)
            var lines = Data()
            for uuid in batch.deletedUUIDs {
                lines.append(try encoder.encode(ExportedDeletion(uuid: uuid, type: typeName, deletedAt: deletedAt)))
                lines.append(0x0A)
            }
            let dir = baseURL.appending(path: Self.deletionsDirectoryName, directoryHint: .isDirectory)
            try Self.append(lines, to: dir.appending(path: "\(Self.monthKey(date)).jsonl"))
        }

        try writeReadmeIfMissing()
        try updateManifest(adding: typeName, encoder: encoder, formatters: &formatters)
    }

    // The profile has no history, so its file is replaced rather than
    // appended to.
    private func writeProfile(_ record: Health_HealthRecord, encoder: JSONEncoder, formatters: inout DateFormatters) throws {
        guard record.detail.profile != Health_Profile() else { return try removeProfile() }
        let snapshot = ExportedProfile(
            updatedAt: formatters.string(from: record.timestamp.date, zone: timeZone),
            profile: try JSONValue(message: record.detail.profile)
        )
        var data = try encoder.encode(snapshot)
        data.append(0x0A)
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
        try Self.coordinateWrite(at: baseURL.appending(path: Self.profileFileName)) { url in
            try data.write(to: url, options: .atomic)
        }
        try writeReadmeIfMissing()
        try updateManifest(adding: nil, encoder: encoder, formatters: &formatters)
    }

    // Every profile value was removed, so the stale snapshot goes too.
    private func removeProfile() throws {
        let url = baseURL.appending(path: Self.profileFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try Self.coordinateWrite(at: url, options: .forDeleting) { url in
            try FileManager.default.removeItem(at: url)
        }
    }

    // "HKQuantityTypeIdentifierHeartRate" -> "HeartRate". Used for folder
    // names and the "type" field, so it must stay stable across versions.
    static func typeName(for identifier: String) -> String {
        switch identifier {
        case "HKWorkoutTypeIdentifier": return "Workout"
        case "HKWorkoutRouteTypeIdentifier": return "WorkoutRoute"
        case "HKMedicationDoseEventTypeIdentifierMedicationDoseEvent": return "MedicationDose"
        default: break
        }
        var name = identifier
        for prefix in [
            "HKQuantityTypeIdentifier", "HKCategoryTypeIdentifier", "HKCorrelationTypeIdentifier",
            "HKDataTypeIdentifier", "HKDataType"
        ] where name.hasPrefix(prefix) {
            name.removeFirst(prefix.count)
            break
        }
        let safe = name.map { "/:\\".contains($0) ? "_" : $0 }
        return safe.isEmpty ? "Unknown" : String(safe)
    }

    static func monthKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }

    static func startDate(of record: Health_HealthRecord) -> Date {
        record.hasStartDate ? record.startDate.date : record.timestamp.date
    }

    // Appends whole lines and flushes them to storage before returning, so
    // the anchor is only saved once the data is durable. If an earlier write
    // was cut off mid-line, start on a fresh line so the partial one stays
    // the only bad line.
    static func append(_ lines: Data, to url: URL) throws {
        try coordinateWrite(at: url) { url in
            let fm = FileManager.default
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) {
                guard fm.createFile(atPath: url.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
                }
            }
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            var out = Data()
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([0x0A]) { out.append(0x0A) }
                try handle.seekToEnd()
            }
            out.append(lines)
            try handle.write(contentsOf: out)
            try handle.synchronize()
        }
    }

    // Folders from other apps' file providers (iCloud Drive and the like)
    // expect coordinated access, so their sync doesn't read a half-written
    // file.
    private static func coordinateWrite(
        at url: URL,
        options: NSFileCoordinator.WritingOptions = .forMerging,
        _ body: (URL) throws -> Void
    ) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { url in
            do { try body(url) } catch { bodyError = error }
        }
        if let error = coordinationError ?? bodyError { throw error }
    }

    private func writeReadmeIfMissing() throws {
        let url = baseURL.appending(path: "README.md")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try Self.coordinateWrite(at: url) { url in
            try Data(Self.readme.utf8).write(to: url, options: .atomic)
        }
    }

    private func updateManifest(adding typeName: String?, encoder: JSONEncoder, formatters: inout DateFormatters) throws {
        let url = baseURL.appending(path: "manifest.json")
        var types: Set<String> = typeName.map { [$0] } ?? []
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode(Manifest.self, from: data) {
            types.formUnion(existing.types)
        }
        let manifest = Manifest(
            formatVersion: Self.formatVersion,
            updatedAt: formatters.string(from: now(), zone: timeZone),
            types: types.sorted()
        )
        let pretty = JSONEncoder()
        pretty.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = try pretty.encode(manifest)
        try Self.coordinateWrite(at: url) { url in
            try data.write(to: url, options: .atomic)
        }
    }

    static let readme = """
    # Fuente export

    Apple Health data exported by Fuente. Each sync adds only what changed.

    ## Layout

    - `<Type>/<YYYY-MM>.jsonl`: samples of one type, one JSON object per
      line, filed by the UTC month of the sample's start time.
    - `_deletions/<YYYY-MM>.jsonl`: samples deleted from Apple Health, one
      `{"uuid", "type", "deletedAt"}` object per line, filed by the month
      the deletion was synced.
    - `manifest.json`: format version, time of the last write, and the
      types present.
    - `profile.json`: birth date, biological sex, blood type, skin type,
      wheelchair use and move mode, as far as they're set and shared.
      These have no history, so the file holds only the latest values.

    ## Reading the data

    Files are only ever appended to. The same sample can appear more than
    once if a sync was interrupted, and deleted samples stay in their
    original file. To get the current data:

    1. Read every line. Skip any line that isn't valid JSON (a write cut
       off part way).
    2. Keep the last line for each `uuid`.
    3. Drop every `uuid` listed in `_deletions`.

    Times are ISO 8601 with the UTC offset where the sample was recorded.
    Values are in the unit given by `unit`. For category types (such as
    sleep) `value` is the HealthKit category value and `unit` is `state`.
    For workouts `value` is the duration in seconds.

    Blood pressure, Electrocardiogram, Audiogram and StateOfMind records
    have a `detail` object with their readings: systolic and diastolic
    values (the two samples also appear under BloodPressureSystolic and
    BloodPressureDiastolic), ECG classification and voltages in
    microvolts, hearing levels per frequency, or mood labels. Their
    `value` is 0.

    WorkoutRoute records hold the GPS points of a workout and the uuid of
    the workout they belong to. MedicationDose records hold one logged
    dose: the medication's name, whether it was taken or skipped, and the
    amount. The name is empty if the medication is no longer shared with
    Fuente. Both keep that data in `detail` too.
    """
}

// Caches one ISO 8601 formatter per time zone for the duration of a batch.
private nonisolated struct DateFormatters {
    let fallback: TimeZone
    private var cache: [String: ISO8601DateFormatter] = [:]

    init(fallback: TimeZone) { self.fallback = fallback }

    mutating func string(from date: Date, zone: TimeZone) -> String {
        if let formatter = cache[zone.identifier] { return formatter.string(from: date) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = zone
        cache[zone.identifier] = formatter
        return formatter.string(from: date)
    }

    // Prefer the zone HealthKit recorded with the sample.
    func zone(for record: Health_HealthRecord) -> TimeZone {
        record.metadata["HKTimeZone"].flatMap(TimeZone.init(identifier:)) ?? fallback
    }
}

private nonisolated struct Manifest: Codable {
    let formatVersion: Int
    let updatedAt: String
    let types: [String]
}

private nonisolated struct ExportedDeletion: Encodable {
    let uuid: String
    let type: String
    let deletedAt: String
}

// One line of a type file. Optional fields are left out when empty.
private nonisolated struct ExportedRecord: Encodable {
    struct Source: Encodable {
        let name: String?
        let bundleId: String?
        let version: String?
        let osVersion: String?
    }

    struct Device: Encodable {
        let name: String?
        let manufacturer: String?
        let model: String?
        let hardwareVersion: String?
        let firmwareVersion: String?
        let softwareVersion: String?
        let localIdentifier: String?
        let udiDeviceIdentifier: String?
    }

    struct Workout: Encodable {
        struct Event: Encodable {
            let type: Int64
            let start: String
            let end: String
        }

        let activityType: UInt64
        let duration: Double
        let totalEnergyBurnedKcal: Double?
        let totalDistanceMeters: Double?
        let totalFlightsClimbed: Double?
        let totalSwimmingStrokeCount: Double?
        let events: [Event]?
    }

    let uuid: String
    let type: String
    let value: Double
    let unit: String?
    let start: String
    let end: String
    let source: Source?
    let device: Device?
    let metadata: [String: String]?
    let count: Int64?
    let workout: Workout?
    let detail: JSONValue?

    init(_ record: Health_HealthRecord, typeName: String, formatters: inout DateFormatters) throws {
        let zone = formatters.zone(for: record)
        let startDate = FolderExportWriter.startDate(of: record)
        let endDate = record.hasEndDate ? record.endDate.date : record.timestamp.date

        uuid = record.uuid
        type = typeName
        value = record.value
        unit = nonEmpty(record.unit)
        start = formatters.string(from: startDate, zone: zone)
        end = formatters.string(from: endDate, zone: zone)

        if record.hasSourceRevision {
            let s = record.sourceRevision
            source = Source(
                name: nonEmpty(s.name),
                bundleId: nonEmpty(s.bundleIdentifier),
                version: nonEmpty(s.version),
                osVersion: nonEmpty(s.operatingSystemVersion)
            )
        } else {
            source = nil
        }

        if record.hasDevice {
            let d = record.device
            device = Device(
                name: nonEmpty(d.name),
                manufacturer: nonEmpty(d.manufacturer),
                model: nonEmpty(d.model),
                hardwareVersion: nonEmpty(d.hardwareVersion),
                firmwareVersion: nonEmpty(d.firmwareVersion),
                softwareVersion: nonEmpty(d.softwareVersion),
                localIdentifier: nonEmpty(d.localIdentifier),
                udiDeviceIdentifier: nonEmpty(d.udiDeviceIdentifier)
            )
        } else {
            device = nil
        }

        metadata = record.metadata.isEmpty ? nil : record.metadata
        count = record.count > 0 ? record.count : nil

        if record.hasWorkout {
            let w = record.workout
            var events: [Workout.Event] = []
            for event in w.events {
                events.append(Workout.Event(
                    type: event.type,
                    start: formatters.string(from: event.startDate.date, zone: zone),
                    end: formatters.string(from: event.endDate.date, zone: zone)
                ))
            }
            workout = Workout(
                activityType: w.activityType,
                duration: w.duration,
                totalEnergyBurnedKcal: nonZero(w.totalEnergyBurned),
                totalDistanceMeters: nonZero(w.totalDistance),
                totalFlightsClimbed: nonZero(w.totalFlightsClimbed),
                totalSwimmingStrokeCount: nonZero(w.totalSwimmingStrokeCount),
                events: events.isEmpty ? nil : events
            )
        } else {
            workout = nil
        }

        // Throws rather than writing the record without its detail.
        detail = record.hasDetail ? try JSONValue(message: record.detail) : nil
    }
}

private nonisolated struct ExportedProfile: Encodable {
    let updatedAt: String
    let profile: JSONValue
}

// A JSON tree, for embedding a protobuf message's JSON form (lowerCamel
// field names, unset fields left out) in a Codable line.
nonisolated enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(message: some SwiftProtobuf.Message) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: message.jsonUTF8Data())
    }

    init(from decoder: Swift.Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Swift.Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

private nonisolated func nonEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }
private nonisolated func nonZero(_ d: Double) -> Double? { d == 0 ? nil : d }
