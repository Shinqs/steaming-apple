enum AcceleratedDisplayMode: String, CaseIterable, Sendable {
    case standard
    case sharp
    case qhd
    case uhd

    private var dimensions: (width: Int, height: Int) {
        switch self {
        case .standard: (1280, 800)
        case .sharp: (1920, 1200)
        case .qhd: (2560, 1440)
        case .uhd: (3840, 2160)
        }
    }

    var width: Int { dimensions.width }
    var height: Int { dimensions.height }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .sharp: "Scharf"
        case .qhd: "QHD"
        case .uhd: "4K"
        }
    }

    var resolution: String { "\(width) × \(height)" }
}
