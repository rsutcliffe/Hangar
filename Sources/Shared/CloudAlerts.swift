import CloudKit
import Foundation

/// Alerts for the iPhone and iPad: the Mac writes a record, and the phone's subscription turns it into a notification.
/// Each kind has its own zone, so a subscription needs no queryable field and can carry its own fixed text. The text is
/// general on purpose; names stay in the reading, which is encrypted.
enum AlertKind: String, CaseIterable, Sendable {
    case failed, stalled

    var body: String { self == .failed ? "A job failed. Open Hangar for details." : "A runner stalled. Open Hangar for details." }
    var zoneName: String { "alerts-\(rawValue)" }
}

extension CloudSnapshot {
    private static func zoneID(_ kind: AlertKind) -> CKRecordZone.ID { CKRecordZone.ID(zoneName: kind.zoneName) }

    private static func makeZones(in db: CKDatabase, _ kinds: [AlertKind]) async throws {
        let result = try await db.modifyRecordZones(saving: kinds.map { CKRecordZone(zoneID: zoneID($0)) }, deleting: [])
        for saved in result.saveResults.values { _ = try saved.get() }
    }

    /// One record per job and event, so the same one is not announced twice.
    static func post(_ kind: AlertKind, id: String) async throws {
        let db = try database()
        try await makeZones(in: db, [kind])
        let record = CKRecord(recordType: "Alert", recordID: CKRecord.ID(recordName: id, zoneID: zoneID(kind)))
        record["at"] = Date()
        record["kind"] = kind.rawValue
        // shortcut: old alert records are never deleted; a few a day is nothing to iCloud. Delete by age if that changes.
        let result = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
        for saved in result.saveResults.values { _ = try saved.get() }
    }

    /// Switches this device's alerts on or off.
    static func subscribe(_ on: Bool) async throws {
        let db = try database()
        if on { try await makeZones(in: db, AlertKind.allCases) }
        let wanted: [CKSubscription] = on ? AlertKind.allCases.map { kind in
            let s = CKRecordZoneSubscription(zoneID: zoneID(kind), subscriptionID: kind.zoneName)
            let info = CKSubscription.NotificationInfo()
            info.alertBody = kind.body
            info.soundName = "default"
            s.notificationInfo = info
            return s
        } : []
        let result = try await db.modifySubscriptions(saving: wanted, deleting: on ? [] : AlertKind.allCases.map(\.zoneName))
        for saved in result.saveResults.values { _ = try saved.get() }
    }
}
