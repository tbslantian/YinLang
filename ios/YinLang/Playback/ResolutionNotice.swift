import Foundation

struct ResolutionNotice: Identifiable {
    enum Phase { case resolving, validating, success, cached, failure }
    let id = UUID()
    let phase: Phase
    let detail: String
    var isPreparse = false
    var isSuccess: Bool { phase == .success || phase == .cached }
    var title: String {
        switch phase {
        case .resolving: return "正在解析"
        case .validating: return "正在验证音源"
        case .success: return isPreparse ? "预解析成功" : "解析成功"
        case .cached: return "离线缓存 · 已可离线播放"
        case .failure: return "解析失败"
        }
    }
}
