import CloudKit
import Foundation

/// The latest reading, kept as one record in the user's private iCloud database, its content encrypted.
enum CloudSnapshot {
    /// The iCloud container this build is signed for; nil in a build without iCloud. CloudKit must not be touched then:
    /// making a container without the entitlement crashes the app.
    static let containerID: String? = {
        let id = Bundle.main.object(forInfoDictionaryKey: "HangarICloudContainer") as? String ?? ""
        guard id.hasPrefix("iCloud.") else { return nil }
        #if os(macOS)
        // The name alone is not enough: a build that names a container but is signed without the entitlement (an ad-hoc
        // or test build) crashed here on 22 Dec 2026. Ask the signature itself.
        guard let task = SecTaskCreateFromSelf(nil),
              let held = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              held.contains(id) else { return nil }
        #endif
        return id
    }()

    private static let recordType = "Snapshot"
    private static let recordID = CKRecord.ID(recordName: "latest")
    private static let field = "snapshot"

    private static func database() throws -> CKDatabase {
        guard let containerID else { throw CloudError.notBuiltForICloud }
        return CKContainer(identifier: containerID).privateCloudDatabase
    }

    static func save(_ snapshot: PhoneSnapshot) async throws {
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record.encryptedValues[field] = try snapshot.encoded()
        // Overwrites whatever is there: only the newest reading matters.
        let result = try await database().modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
        for saved in result.saveResults.values { _ = try saved.get() }
    }

    /// nil when no Mac has shared a reading yet.
    static func fetch() async throws -> PhoneSnapshot? {
        do {
            let record = try await database().record(for: recordID)
            guard let data = record.encryptedValues[field] as? Data else { return nil }
            return try PhoneSnapshot.decode(data)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    static func wasCancelled(_ error: Error) -> Bool {
        error is CancellationError || (error as? CKError)?.code == .operationCancelled
    }

    enum CloudError: Error, LocalizedError {
        case notBuiltForICloud
        var errorDescription: String? { "This build has no iCloud container (see Local.xcconfig.example)." }
    }
}
