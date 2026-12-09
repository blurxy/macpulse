import MacPulseCore

extension CleanCategory {
    var symbol: String {
        switch self {
        case .aiModels: return "cpu"
        case .developer: return "chevron.left.forwardslash.chevron.right"
        case .appLeftovers: return "square.stack.3d.up"
        case .systemData: return "gearshape.2"
        }
    }
}
