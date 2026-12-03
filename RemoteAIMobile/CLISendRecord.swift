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

    var label: String {
        switch state {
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
