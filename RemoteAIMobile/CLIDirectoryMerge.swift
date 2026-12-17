import Foundation

// Directory membership and message progress have independent lifetimes. A list
// can add new rows while a newer status or stream observation remains authoritative.
enum CLIDirectoryMerge {
    static let historyLimit = 500

    static func observationDate(_ metadata: [String: JSONValue]) -> Date {
        ["lastObservedAt", "lastProgressAt"].compactMap {
            metadata[$0]?.stringValue.flatMap(RemoteAIDate.parse)
        }.max() ?? .distantPast
    }

    static func rows(_ remote: [SessionDescriptor], current: [SessionDescriptor],
                     statuses: [String: [String: JSONValue]], tombstones: Set<String>,
                     changedDuringRequest: Set<String>, liveOnly: Bool = false) -> [SessionDescriptor] {
        let known = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var result: [String: SessionDescriptor] = [:]
        for source in remote where !tombstones.contains(source.id) {
            var row = source
            let cached = statuses[row.id] ?? known[row.id]?.cliMetadata ?? [:]
            if observationDate(cached) > observationDate(row.cliMetadata ?? [:]) {
                row.cliMetadata = cached
                row.modelId = cached["effectiveModel"]?.stringValue ?? cached["model"]?.stringValue ?? row.modelId
                switch cached["cliState"]?.stringValue {
                case "running", "calling_tool", "initializing": row.state = .busy
                case "waiting_approval", "waiting_user": row.state = .waiting
                case "failed", "rate_limited": row.state = .error
                case "unknown": row.state = .unknown
                default: row.state = .idle
                }
            }
            if let previous = known[row.id] {
                row.lastActivityAt = [previous.lastActivityAt, row.lastActivityAt].compactMap { $0 }.max()
                if previous.updatedAt > row.updatedAt {
                    row.updatedAt = previous.updatedAt
                }
                if let status = previous.backgroundTaskStatus,
                   status.observedAt >= (row.backgroundTaskStatus?.observedAt ?? .distantPast) {
                    row.backgroundTaskStatus = status
                    row.backgroundTaskStatusReceivedAt = previous.backgroundTaskStatusReceivedAt
                }
            }
            result[row.id] = row
        }
        for row in current where result[row.id] == nil && !tombstones.contains(row.id) {
            let meta = statuses[row.id] ?? row.cliMetadata ?? [:]
            // A live-only response is not an authoritative history page. Keep
            // history, but remove obsolete live aliases once identity resolves.
            let preserveHistory = liveOnly && meta["processAlive"]?.boolValue != true
            if changedDuringRequest.contains(row.id) || preserveHistory { result[row.id] = row }
        }
        let resolved = result.values.filter { $0.threadId != nil && $0.cliMetadata?["sessionScope"]?.stringValue == "current" }
        let rows = result.values.filter { row in
            guard row.threadId == nil, let meta = row.cliMetadata,
                  meta["processAlive"]?.boolValue == true,
                  let pid = meta["pid"]?.intValue, let started = meta["processStartedAt"]?.stringValue else { return true }
            return !resolved.contains { $0.instanceId == row.instanceId && $0.cliMetadata?["pid"]?.intValue == pid
                && $0.cliMetadata?["processStartedAt"]?.stringValue == started }
        }
        return rows.sorted {
            $0.orderingDate == $1.orderingDate ? $0.id < $1.id : $0.orderingDate > $1.orderingDate
        }
    }
}

struct CLIWindowGroup: Identifiable {
    let id: String
    let processId: Int64?
    let processStartedAt: String?
    let sessions: [SessionDescriptor]

    var primarySession: SessionDescriptor { sessions[0] }
    var latestActivity: Date { sessions.map(\.orderingDate).max() ?? .distantPast }

    static func make(_ sessions: [SessionDescriptor], metadata: (SessionDescriptor) -> [String: JSONValue]) -> [CLIWindowGroup] {
        var grouped: [String: [SessionDescriptor]] = [:]
        var processIdentities: [String: (Int64, String)] = [:]
        for session in sessions {
            let sessionMetadata = metadata(session)
            let windowId: String
            if let processId = sessionMetadata["pid"]?.intValue, processId > 0,
               let processStartedAt = sessionMetadata["processStartedAt"]?.stringValue,
               RemoteAIDate.parse(processStartedAt) != nil {
                windowId = "process:\(processId):\(processStartedAt)"
                processIdentities[windowId] = (processId, processStartedAt)
            } else {
                windowId = "session:\(session.instanceId):\(session.id)"
            }
            grouped[windowId, default: []].append(session)
        }

        return grouped.map { windowId, rows in
            let ordered = rows.sorted { first, second in
                let firstIsPrimary = metadata(first)["sessionScope"]?.stringValue == "current"
                let secondIsPrimary = metadata(second)["sessionScope"]?.stringValue == "current"
                if firstIsPrimary != secondIsPrimary { return firstIsPrimary }
                if first.orderingDate != second.orderingDate { return first.orderingDate > second.orderingDate }
                return first.id < second.id
            }
            let identity = processIdentities[windowId]
            return CLIWindowGroup(id: windowId, processId: identity?.0,
                processStartedAt: identity?.1, sessions: ordered)
        }.sorted {
            $0.latestActivity == $1.latestActivity ? $0.id < $1.id : $0.latestActivity > $1.latestActivity
        }
    }

    static func matching(id: String, in sessions: [SessionDescriptor],
                         metadata: (SessionDescriptor) -> [String: JSONValue]) -> CLIWindowGroup? {
        make(sessions, metadata: metadata).first { $0.id == id }
    }
}
