import AppIntents
import AppCore
import UIKit

// 仅查询审批状态时无需打开应用。

struct ComputerEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Computer"
    static let defaultQuery = ComputerQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct ComputerQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [ComputerEntity] {
        PhoneModel.shared.machines
            .filter { identifiers.contains($0.machineId) }
            .map { ComputerEntity(id: $0.machineId, name: $0.machineName) }
    }

    @MainActor
    func suggestedEntities() async throws -> [ComputerEntity] {
        PhoneModel.shared.machines.map { ComputerEntity(id: $0.machineId, name: $0.machineName) }
    }
}

struct UnlockComputerIntent: AppIntent {
    static let title: LocalizedStringResource = "Unlock Computer"
    static let description = IntentDescription("Unlocks a paired computer after Face ID or Touch ID. Leave Computer empty to unlock the one that's locked; requests such as sudo open in the app for you to approve.")
    static let openAppWhenRun = true

    @Parameter(title: "Computer")
    var computer: ComputerEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Unlock \(\.$computer)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = await PhoneModel.shared.perform(.unlock, onMachineWithId: computer?.id)
        return .result(dialog: "\(result.message)")
    }
}

struct LockComputerIntent: AppIntent {
    static let title: LocalizedStringResource = "Lock Computer"
    static let description = IntentDescription("Locks a paired computer after Face ID or Touch ID. Leave Computer empty to use the first one.")
    static let openAppWhenRun = true

    @Parameter(title: "Computer")
    var computer: ComputerEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Lock \(\.$computer)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = await PhoneModel.shared.perform(.lock, onMachineWithId: computer?.id)
        return .result(dialog: "\(result.message)")
    }
}

struct IsApprovalRequiredIntent: AppIntent {
    static let title: LocalizedStringResource = "Is Approval Required"
    static let description = IntentDescription("Checks whether a paired computer has any pending requests without opening the app.")
    static let openAppWhenRun = false

    @Parameter(title: "Computer")
    var computer: ComputerEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Is approval required on \(\.$computer)?")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let pending = try await PhoneModel.shared.checkApprovals(onMachineWithId: computer.id, showInApp: false)
        return .result(value: !pending.isEmpty)
    }
}

struct ApproveActionIntent: ForegroundContinuableIntent {
    static let title: LocalizedStringResource = "Approve Action"
    static let description = IntentDescription("If one request is waiting, confirm it with Face ID or Touch ID. If several are waiting, choose one in the app. Returns Approve or Deny once the computer confirms your choice.")
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Computer")
    var computer: ComputerEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Approve a request on \(\.$computer)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        AlertTiming.mark("shortcut")
        let decision = try await PhoneModel.shared.approveAction(onMachineWithId: computer.id) {
            if #available(iOS 26.0, *) {
                if systemContext.currentMode == .foreground { return }
                guard systemContext.currentMode.canContinueInForeground else {
                    throw ForegroundRequired()
                }
                try await continueInForeground(alwaysConfirm: false)
            } else {
                try await requestToContinueInForeground()
            }
        }
        return .result(value: decision.rawValue)
    }
}

struct ForegroundRequired: LocalizedError {
    var errorDescription: String? { "Unlock your iPhone and tap the approval notification to continue." }
}

struct PhoneShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: UnlockComputerIntent(), phrases: ["Unlock my computer with \(.applicationName)"],
                    shortTitle: "Unlock Computer", systemImageName: "lock.open")
        AppShortcut(intent: LockComputerIntent(), phrases: ["Lock my computer with \(.applicationName)"],
                    shortTitle: "Lock Computer", systemImageName: "lock")
        AppShortcut(intent: IsApprovalRequiredIntent(), phrases: ["Check for pending requests with \(.applicationName)"],
                    shortTitle: "Is Approval Required", systemImageName: "questionmark.circle")
        AppShortcut(intent: ApproveActionIntent(), phrases: ["Approve a pending request with \(.applicationName)"],
                    shortTitle: "Approve Action", systemImageName: "checkmark.circle")
    }
}
