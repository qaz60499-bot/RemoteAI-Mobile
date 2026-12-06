import Foundation

// A phone-side delivery receipt, separate from the authoritative CLI transcript.
// Queue acceptance never certifies that the original CLI has consumed a message.
struct CLISendRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let sessionId: String
    let text: String
    let createdAt: Date
    let nativeQueue: Bool
    var state: CommandState
    var nativeReceipt: CLINativeReceipt? = nil
    var nativeInputMode: String? = nil

    static func pendingNativeLabel(runtimeId: String) -> String {
        runtimeId == "runtime.cloudcode"
            ? "已投递到原 CLI，尚未确认接收；若原终端提示审批，请在原终端确认。请勿重复发送。"
            : "原 CLI 队列已接收，尚未确认对话接收；请勿重复发送。"
    }

    mutating func applyNativeReceipt(_ value: [String: JSONValue]) throws {
        guard nativeQueue, state == .completed,
              value["sessionId"]?.stringValue == sessionId,
              value["commandId"]?.stringValue.flatMap(UUID.init(uuidString:)) == id,
              let receipt = try value["nativeReceipt"]?.decode(CLINativeReceipt.self),
              receipt.commandId == id,
              receipt.queueId.uuidString.lowercased() == value["nativeQueueItemId"]?.stringValue?.lowercased(),
              receipt.nativeThreadId.uuidString.lowercased() == value["providerSessionId"]?.stringValue?.lowercased(),
              receipt.deliveryCursor >= 0 else { return }
        if let known = nativeReceipt {
            guard known.queueId == receipt.queueId, known.nativeThreadId == receipt.nativeThreadId,
                  known.deliveryCursor == receipt.deliveryCursor, !known.isConsumed else { return }
        }
        nativeReceipt = receipt
    }

    var label: String {
        switch state {
        case .completed where nativeQueue && nativeReceipt?.isConsumed == true:
            return "原 CLI 已消费 · 已同步到对话"
        case .completed where nativeQueue && (nativeInputMode == "native-inbox" || nativeReceipt?.delivery == "native-inbox-dispatched"):
            return "已投递 · 待原 CLI 接收或确认"
        case .completed where nativeQueue:
            return "原 CLI 队列已接收 · 尚未确认对话接收"
        case .queued:
            return "已加入队列 · 等待 CLI 处理"
        case .completed:
            return "Windows 已接收 · 回复见对话"
        case .failed:
            return "发送失败 · 查看错误详情"
        case .executing:
            return "正在发送 · 等待投递回执"
        default:
            return "投递结果待核对 · 请勿重复发送"
        }
    }
}

struct CLINativeReceipt: Codable, Equatable {
    let version: Int
    let commandId: UUID
    let queueId: UUID
    let nativeThreadId: UUID
    let deliveryCursor: Int64
    let delivery: String
    var nativeClientId: UUID?
    var queuedAtMs: Int64?
    var consumedAt: String?
    var nativeMessageId: UUID?
    var consumptionEventOffset: Int64?
    var proofKind: String?
    var deliveryCursorKind: String?

    var isConsumed: Bool {
        guard version == 1, delivery == "conversation-consumed",
              nativeClientId != nil, nativeMessageId != nil,
              (proofKind == "native-user-message-client-id-v1"
                || (proofKind == "native-peer-message-id-v1" && nativeClientId == queueId)),
              let offset = consumptionEventOffset, offset >= deliveryCursor,
              let queuedAtMs, let consumedAt, let date = RemoteAIDate.parse(consumedAt) else { return false }
        return date.timeIntervalSince1970 * 1000 >= Double(queuedAtMs)
    }
}
