import Foundation

extension DiagnosticLogStore {
    /// Resolve errors only for types visited by this scan. A cancelled retry
    /// must leave the previous recovery actions available.
    public func recordLibrarySync(_ report: LibrarySyncReport) {
        for type in report.completedTypes + report.failedTypes {
            clearSyncErrors(for: SyncDiagnosticItemType(rawValue: type.rawValue) ?? .unknown)
        }
        for failure in report.failures where failure.code != .cancelled {
            let item = SyncDiagnosticItemType(rawValue: failure.itemType.rawValue) ?? .unknown
            // The first incomplete page immediately follows the committed pages.
            // SyncDiagnosticError converts this zero-based index for display.
            let page = report.typeStates[failure.itemType]?.pagesCompleted
            // Never forward the original message, scope, library metadata or URLs.
            if case let .httpStatus(status) = failure.code {
                recordSyncFailure(JellyfinClientError.httpError(status), itemType: item,
                                  pageIndex: page, timestamp: failure.occurredAt)
            } else {
                let kind: SyncDiagnosticErrorKind
                switch failure.code {
                case .unauthorized: kind = .unauthorized
                case .endpointNotFound: kind = .endpointNotFound
                case .networkUnavailable: kind = .serverUnreachable
                case .inconsistentPagination, .invalidResponse: kind = .invalidResponse
                case .storageError: kind = .storageFailure
                case .cancelled, .httpStatus: continue
                }
                recordSyncError(SyncDiagnosticError(timestamp: failure.occurredAt, kind: kind,
                                                    itemType: item, pageIndex: page))
            }
        }
        let code: DiagnosticEventCode = switch report.outcome {
        case .succeeded: .syncCompleted
        case .cancelled: .syncCancelled
        case .partialFailure, .failed: .syncFailed
        }
        record(level: report.failures.isEmpty ? .info : .warning, category: .sync, code: code,
               fields: [.itemCount(report.countsAfterSync.tracks)], timestamp: report.finishedAt)
    }
}
