// SPDX-License-Identifier: GPL-3.0-or-later

import CloudKit
import CoreData
import SwiftData

/// Where the chats are kept: one SwiftData store, mirrored to the user's private iCloud database,
/// so any iPhone, iPad or Mac signed in to it continues any chat with its own model (a chat stores
/// only "this device or the Mac"; each reply records the model that wrote it). The store is the
/// one each platform always used (iOS's default store; the Mac's `Chats.store`, the old Mac app's
/// too), so the chats already in it are uploaded the first time it syncs. Saved model states
/// stay in Caches, on each device.
///
/// Without an iCloud account the same store works on its own and syncs once one is signed in;
/// Settings says so, quietly. A build without the iCloud entitlement keeps it local.
enum ChatStore {
    static let cloudContainer = "iCloud.com.merimerimeri.Lantern"

    /// Whether the store is mirrored to iCloud (it opened with CloudKit).
    private(set) static var syncs = false

    static let container: ModelContainer = {
        let schema = Schema([Conversation.self])
        func configuration(_ cloud: ModelConfiguration.CloudKitDatabase) -> ModelConfiguration {
            #if targetEnvironment(macCatalyst)
            // The Mac app isn't sandboxed: its own folder, not the default store every
            // unsandboxed app would share.
            ModelConfiguration(schema: schema, url: Folders.chats, cloudKitDatabase: cloud)
            #else
            ModelConfiguration(schema: schema, cloudKitDatabase: cloud)
            #endif
        }
        #if DEBUG
        initializeCloudSchema()  // -initCloudSchema
        #endif
        #if DEBUG
        // `-noBridge` (only the window, to look at): nothing goes to iCloud, sample chats included,
        // and a build signed without the entitlement, which CloudKit stops, still opens.
        if DebugLaunch.arguments.contains("-noBridge"), let local = try? ModelContainer(for: schema, configurations: configuration(.none)) {
            return local
        }
        #endif
        do {
            SyncStatus.shared.watch()
            let container = try ModelContainer(for: schema, configurations: configuration(.private(cloudContainer)))
            syncs = true
            return container
        } catch {
            print("Lantern: the chats don't sync with iCloud: \(error)")
        }
        do {
            return try ModelContainer(for: schema, configurations: configuration(.none))
        } catch { fatalError("Couldn't open the chats: \(error)") }
    }()

    #if DEBUG
    /// `-initCloudSchema`: writes every record type and field the chats can use, the large-message
    /// asset field included, to the container's Development environment (a Debug build's), from a
    /// throwaway store, then quits. Run it before deploying the schema to Production in the CloudKit
    /// Console (Deploy Schema Changes), and again after adding a stored property: TestFlight and
    /// Developer ID builds use Production, where nothing is created on the fly and every upload
    /// fails without the type ("Cannot create new type CD_Conversation in production schema").
    private static func initializeCloudSchema() {
        guard DebugLaunch.arguments.contains("-initCloudSchema") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard let model = NSManagedObjectModel.makeManagedObjectModel(for: [Conversation.self]) else {
            print("SCHEMA FAIL: no model"); exit(1)
        }
        let url = URL.temporaryDirectory.appending(path: "LanternSchema-\(UUID().uuidString).store")
        let description = NSPersistentStoreDescription(url: url)
        description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: cloudContainer)
        description.shouldAddStoreAsynchronously = false
        let container = NSPersistentCloudKitContainer(name: "LanternSchema", managedObjectModel: model)
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { print("SCHEMA FAIL: \(loadError)"); exit(1) }
        do {
            try container.initializeCloudKitSchema(options: [])
            print("SCHEMA PASS: \(model.entities.map { "CD_\($0.name ?? "")" }.joined(separator: ", ")) in Development")
            exit(0)
        } catch {
            print("SCHEMA FAIL: \(error)"); exit(1)
        }
    }
    #endif

    /// Whether this device is signed in to iCloud (nil while it can't tell, or the store doesn't
    /// sync). Without an account the chats stay on this device.
    static func signedIn() async -> Bool? {
        guard syncs else { return nil }
        switch try? await CKContainer(identifier: cloudContainer).accountStatus() {
        case .available: return true
        case .noAccount, .restricted: return false
        default: return nil
        }
    }
}

/// How the iCloud mirror is doing, from Core Data's events (SwiftData's mirror is an
/// `NSPersistentCloudKitContainer`): the problem that stops the chats syncing, if any, for Settings.
/// A failed upload or download is printed in full too, CloudKit's per-record errors included (the
/// system log redacts them): "Cannot create or modify field …" means the schema in the CloudKit
/// Console's Production environment is missing what this build stores.
@Observable
final class SyncStatus {
    static let shared = SyncStatus()

    /// Why the chats don't sync, in a sentence; nil while they do (or nothing has failed yet).
    var problem: String? { problems["setup"] ?? problems["upload"] ?? problems["download"] ?? problems["sync"] }
    /// By what failed: a download that works says nothing about uploads.
    private var problems: [String: String] = [:]

    private var observer: NSObjectProtocol?

    func watch() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: .main
        ) { note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event, event.endDate != nil else { return }
            let succeeded = event.succeeded
            let error = event.error
            let kind = switch event.type {
            case .setup: "setup"
            case .import: "download"
            case .export: "upload"
            @unknown default: "sync"
            }
            MainActor.assumeIsolated { SyncStatus.shared.record(kind, succeeded: succeeded, error: error) }
        }
    }

    private func record(_ kind: String, succeeded: Bool, error: Error?) {
        if succeeded {
            problems[kind] = nil
            if problems["setup"] != nil { problems["setup"] = nil }  // it got past that
            return
        }
        guard let error else { return }
        print("Lantern: iCloud \(kind) failed: \(Self.details(error))")
        // Offline isn't a problem: the chats go up and come down when the network is back.
        if let ck = error as? CKError, [.networkUnavailable, .networkFailure, .serviceUnavailable,
                                        .requestRateLimited, .zoneBusy, .operationCancelled].contains(ck.code) { return }
        problems[kind] = Self.sentence(for: error)
    }

    /// What a user can read: their storage, their account, or iCloud turning the chats down.
    private static func sentence(for error: Error) -> String {
        let ck = error as? CKError
        let codes = [ck?.code].compactMap(\.self) + (ck?.partialErrorsByItemID?.values.compactMap { ($0 as? CKError)?.code } ?? [])
        if codes.contains(.quotaExceeded) { return "Your iCloud storage is full, so new chats aren't uploaded." }
        if codes.contains(.notAuthenticated) { return "Sign in to iCloud in Settings to sync your chats." }
        let reason = firstReason(error)
        // A TestFlight or Developer ID build uses CloudKit's Production environment, which only
        // has the record types deployed to it from Development in the CloudKit Console.
        if reason.contains("production schema") {
            return "iCloud isn't ready for Lantern's chats yet (\(reason)). They're safe on this \(Device.name) and sync once it is."
        }
        return "iCloud didn't accept your chats (\(reason)). They're safe on this \(Device.name)."
    }

    /// The first per-record error's reason ("Cannot create new type … in production schema"),
    /// else the error's own description.
    private static func firstReason(_ error: Error) -> String {
        let ck = error as? CKError
        let inner = ck?.partialErrorsByItemID?.values.first(where: { ($0 as? CKError)?.code != .batchRequestFailed })
        let text = (inner ?? error).localizedDescription
        // "Error saving record <CKRecordID …> to server: <the server's message>"
        guard let server = text.range(of: "to server: ") else { return text }
        return String(text[server.upperBound...])
    }

    /// The error with every per-record error, for the log.
    private static func details(_ error: Error) -> String {
        guard let partial = (error as? CKError)?.partialErrorsByItemID, !partial.isEmpty else { return "\(error)" }
        let items = partial.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n  ")
        return "\(error.localizedDescription)\n  \(items)"
    }
}
