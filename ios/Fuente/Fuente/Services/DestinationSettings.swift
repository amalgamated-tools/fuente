//
//  DestinationSettings.swift
//  Fuente
//
//  Which destination syncs go to: the Fuente server or a folder the user
//  picked. One destination is active at a time, since the saved anchors
//  record what that one destination has received.
//

import Combine
import Foundation

enum DestinationKind: String, CaseIterable, Identifiable {
    case server
    case folder

    var id: String { rawValue }
}

final class DestinationSettings: ObservableObject {
    private static let kindKey = "destinationKind"
    private static let folderBookmarkKey = "exportFolderBookmark"

    @Published private(set) var kind: DestinationKind
    @Published private(set) var folderName: String?

    private let defaults: UserDefaults
    private(set) var folderBookmark: Data?

    convenience init() {
        self.init(defaults: .standard)
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        self.kind = defaults.string(forKey: Self.kindKey).flatMap(DestinationKind.init(rawValue:)) ?? .server
        self.folderBookmark = defaults.data(forKey: Self.folderBookmarkKey)
        self.folderName = folderBookmark.flatMap { (try? Self.resolve($0).url).map(Self.displayName(for:)) }
    }

    // Saves the destination. A nil bookmark keeps the saved folder.
    func save(kind: DestinationKind, folderBookmark: Data?) {
        if let folderBookmark {
            defaults.set(folderBookmark, forKey: Self.folderBookmarkKey)
            self.folderBookmark = folderBookmark
            self.folderName = (try? Self.resolve(folderBookmark).url).map(Self.displayName(for:))
        }
        defaults.set(kind.rawValue, forKey: Self.kindKey)
        self.kind = kind
    }

    // The saved folder. Refreshes the bookmark when the system says it's
    // stale (for example, the folder was moved), so it keeps resolving.
    func resolveFolder() throws -> URL {
        guard let bookmark = folderBookmark else { throw FolderDestinationError.noFolder }
        let resolved: (url: URL, isStale: Bool)
        do {
            resolved = try Self.resolve(bookmark)
        } catch {
            throw FolderDestinationError.folderUnavailable
        }
        if resolved.isStale, let fresh = try? Self.bookmark(for: resolved.url) {
            defaults.set(fresh, forKey: Self.folderBookmarkKey)
            folderBookmark = fresh
        }
        return resolved.url
    }

    // The name Files shows for a folder. The raw path component can be an
    // internal name, such as "File Provider Storage" for On My iPhone.
    static func displayName(for url: URL) -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let name = (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName
        return name?.isEmpty == false ? name! : url.lastPathComponent
    }

    // Makes a bookmark for a folder from the folder picker. Must be called
    // while the picker's URL is still valid.
    static func bookmark(for url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    // Whether two bookmarks point at the same folder.
    static func sameFolder(_ a: Data?, _ b: Data?) -> Bool {
        guard let a, let b else { return a == b }
        if a == b { return true }
        guard let urlA = try? resolve(a).url, let urlB = try? resolve(b).url else { return false }
        return urlA.standardizedFileURL.path == urlB.standardizedFileURL.path
    }

    private static func resolve(_ bookmark: Data) throws -> (url: URL, isStale: Bool) {
        var isStale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale)
        return (url, isStale)
    }
}

// Forwards to whichever destination is selected in DestinationSettings.
// Settings can't change mid-sync (the Settings button is disabled), so a
// sync always delivers to one destination.
struct SelectedDestination: SyncDestination {
    let settings: DestinationSettings
    let server: any SyncDestination
    let folder: any SyncDestination

    private var current: any SyncDestination {
        settings.kind == .folder ? folder : server
    }

    var adaptsBatchSize: Bool { current.adaptsBatchSize }

    func prepare() throws {
        try current.prepare()
    }

    func deliver(_ batch: SyncBatch) async throws {
        try await current.deliver(batch)
    }

    func deliver(_ batch: SyncBatch, onRetry: @escaping (RetryNotice) -> Void) async throws {
        try await current.deliver(batch, onRetry: onRetry)
    }
}
