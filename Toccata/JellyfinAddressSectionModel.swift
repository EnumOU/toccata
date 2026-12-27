import Foundation
import Observation
import ToccataCore

/// Main-actor view model driving `JellyfinAddressSection` across iPhone, iPad, and macOS.
@MainActor @Observable
final class JellyfinAddressSectionModel {
    @ObservationIgnored let manager: JellyfinServerAddressManager

    private(set) var configuration: JellyfinServerAddressConfiguration?
    private(set) var hasValidServerIdentity = false
    private(set) var isSwitching = false
    private(set) var switchingTargetSlot: JellyfinAddressSlot?
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?

    var alternateAddressInput = ""
    var primaryAddressInput = ""

    @ObservationIgnored private var currentSession: JellyfinSession
    @ObservationIgnored private var inFlightSwitchTask: Task<Void, Never>?
    @ObservationIgnored private var switchID: UUID?
    @ObservationIgnored private var committingSession: JellyfinSession?

    init(
        session: JellyfinSession,
        manager: JellyfinServerAddressManager = .shared
    ) {
        self.manager = manager
        currentSession = session
        loadInitialState(for: session)
    }

    var activeSlot: JellyfinAddressSlot {
        configuration?.activeSlot ?? .primary
    }

    var primaryDisplayAddress: String {
        configuration?.primary.displayString ?? ""
    }

    var savedAlternateDisplayAddress: String? {
        configuration?.alternate?.displayString
    }

    var trimmedAlternateInput: String {
        alternateAddressInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasUnsavedAlternateChanges: Bool {
        guard activeSlot == .primary else { return false }
        let saved = savedAlternateDisplayAddress ?? ""
        return !trimmedAlternateInput.isEmpty && trimmedAlternateInput != saved
    }

    var canEditAlternate: Bool {
        hasValidServerIdentity && !isSwitching && activeSlot == .primary
    }

    var canEditPrimary: Bool {
        hasValidServerIdentity && !isSwitching && activeSlot == .alternate
    }

    var hasUnsavedPrimaryChanges: Bool {
        let trimmed = primaryAddressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return activeSlot == .alternate && !trimmed.isEmpty && trimmed != primaryDisplayAddress
    }

    var canSavePrimary: Bool {
        canEditPrimary && hasUnsavedPrimaryChanges
    }

    var canSaveAlternate: Bool {
        canEditAlternate && hasUnsavedAlternateChanges
    }

    var canRemoveAlternate: Bool {
        canEditAlternate && configuration?.alternate != nil
    }

    var canSwitchAddress: Bool {
        guard hasValidServerIdentity, !isSwitching, configuration?.canSwitch == true else {
            return false
        }
        return !hasUnsavedAlternateChanges && !hasUnsavedPrimaryChanges
    }

    var targetSwitchSlot: JellyfinAddressSlot {
        activeSlot.opposite
    }

    /// Reconciles local UI state when the parent's `JellyfinSession` updates.
    func sync(with session: JellyfinSession) {
        if session != currentSession, session != committingSession {
            cancelSwitch()
            finishSwitch()
            statusMessage = nil
            errorMessage = nil
            loadInitialState(for: session)
            return
        }
        currentSession = session
        if session == committingSession { loadInitialState(for: session) }
    }

    func saveAlternateAddress(for session: JellyfinSession) {
        guard session == currentSession, canSaveAlternate else { return }
        statusMessage = nil
        errorMessage = nil

        do {
            let updated = try manager.saveAlternateAddress(alternateAddressInput, for: session)
            configuration = updated
            alternateAddressInput = updated.alternate?.displayString ?? ""
            statusMessage = String(localized: "Alternate address saved.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func savePrimaryAddress(for session: JellyfinSession) {
        guard session == currentSession, canSavePrimary else { return }
        statusMessage = nil
        errorMessage = nil

        do {
            let updated = try manager.savePrimaryAddress(primaryAddressInput, for: session)
            configuration = updated
            primaryAddressInput = updated.primary.displayString
            statusMessage = String(localized: "Primary address saved.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeAlternateAddress(for session: JellyfinSession) {
        guard session == currentSession, canRemoveAlternate else { return }
        statusMessage = nil
        errorMessage = nil

        do {
            let updated = try manager.removeAlternateAddress(for: session)
            configuration = updated
            alternateAddressInput = ""
            statusMessage = String(localized: "Alternate address removed.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func switchAddress(
        to slot: JellyfinAddressSlot,
        session: JellyfinSession,
        client: JellyfinClient,
        onSwitch: @escaping @MainActor (JellyfinSession) async throws -> Void
    ) {
        guard session == currentSession, canSwitchAddress, slot == targetSwitchSlot else { return }
        let id = UUID()
        switchID = id
        isSwitching = true
        switchingTargetSlot = slot
        statusMessage = nil
        errorMessage = nil

        inFlightSwitchTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.switchID == id { self.finishSwitch() } }

            do {
                let result = try await self.manager.switchSession(
                    session,
                    to: slot,
                    using: client,
                    onCommit: { [weak self] newSession in
                        guard let self else { throw CancellationError() }
                        try await self.commit(newSession, from: session, id: id, onSwitch: onSwitch)
                    }
                )
                guard self.switchID == id else { return }
                self.currentSession = result.session
                self.configuration = result.configuration
                self.primaryAddressInput = result.configuration.primary.displayString
                self.alternateAddressInput = result.configuration.alternate?.displayString ?? ""
                self.statusMessage = slot == .primary
                    ? String(localized: "Switched to primary server address.")
                    : String(localized: "Switched to alternate server address.")
                self.errorMessage = nil
            } catch {
                guard self.switchID == id else { return }
                if error is CancellationError || (error as? JellyfinAddressSwitchError) == .cancelled {
                    self.statusMessage = String(localized: "Address switch cancelled.")
                    self.errorMessage = nil
                } else {
                    self.errorMessage = error.localizedDescription
                    self.statusMessage = nil
                }
            }
        }
    }

    func cancelSwitch() {
        inFlightSwitchTask?.cancel()
    }

    private func commit(
        _ session: JellyfinSession,
        from source: JellyfinSession,
        id: UUID,
        onSwitch: @MainActor (JellyfinSession) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard switchID == id, currentSession == source else {
            throw JellyfinAddressSwitchError.staleTransition
        }
        committingSession = session
        try await onSwitch(session)
    }

    private func finishSwitch() {
        isSwitching = false
        switchingTargetSlot = nil
        inFlightSwitchTask = nil
        switchID = nil
        committingSession = nil
    }

    private func loadInitialState(for session: JellyfinSession) {
        currentSession = session
        do {
            let config = try manager.configuration(for: session)
            configuration = config
            hasValidServerIdentity = true
        } catch {
            configuration = nil
            hasValidServerIdentity = false
            errorMessage = error.localizedDescription
        }
        primaryAddressInput = primaryDisplayAddress
        alternateAddressInput = savedAlternateDisplayAddress ?? ""
    }
}
