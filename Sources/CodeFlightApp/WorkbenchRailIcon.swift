import SwiftUI

/// Native Xcode-inspired SF Symbol rail icons with unified optical size and crisp weight.
struct WorkbenchRailIcon: View {
    enum Kind {
        case files, commit, run, services, terminal, history, settings

        init(_ tool: BottomTool) {
            switch tool {
            case .processes: self = .run
            case .services: self = .services
            case .console: self = .terminal
            case .gitTree: self = .history
            }
        }

        var symbolName: String {
            switch self {
            case .files: return "folder"
            case .commit: return "checkmark.square"
            case .run: return "play"
            case .services: return "server.rack"
            case .terminal: return "terminal"
            case .history: return "arrow.triangle.branch"
            case .settings: return "gearshape"
            }
        }
    }

    let kind: Kind

    var body: some View {
        Image(systemName: kind.symbolName)
            .font(.system(size: 14.5, weight: .regular))
            .symbolRenderingMode(.monochrome)
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }
}
