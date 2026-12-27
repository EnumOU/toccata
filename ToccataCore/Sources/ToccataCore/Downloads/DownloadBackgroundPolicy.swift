import Foundation

/// One finite execution request for an uninterrupted batch outside the foreground.
/// The OS can deny the request or expire it before the download completes.
public struct DownloadBackgroundPolicy: Sendable {
    public enum Action: Equatable, Sendable {
        case begin(UUID)
        case end
        case pause
        case resume
    }

    private var request: UUID?
    private var owner: AccountScope?
    private var expired = false

    public init() {}

    public mutating func update(isForeground: Bool, activeScope: AccountScope?, audioPlaying: Bool = false) -> [Action] {
        let canRun = isForeground || audioPlaying
        var actions: [Action] = []
        if request != nil, canRun || activeScope != owner {
            request = nil
            owner = nil
            actions.append(.end)
        }
        if canRun {
            if expired {
                expired = false
                actions.append(.resume)
            }
        } else if let activeScope, !expired, request == nil {
            let id = UUID()
            owner = activeScope
            request = id
            actions.append(.begin(id))
        }
        return actions
    }

    public mutating func expire(_ id: UUID) -> [Action] {
        guard id == request else { return [] }
        request = nil
        owner = nil
        expired = true
        return [.end, .pause]
    }
}
