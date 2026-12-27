import CtrlxCommon
import CtrlxNetworking
import Foundation

/// Browsing quick actions is an overlay, not a terminal focus transition.
/// Only editors need to borrow the keyboard from the terminal.
struct TerminalQuickActionPresentation: Equatable {
    enum Panel: Equatable {
        case commands(AgentCommandContext)
        case models(TerminalAgentModelPresentation)
        /// No agent identity yet. Capture only the terminal target, never guess
        /// a command catalog from a window title or previously focused pane.
        case commandsUnavailable(TerminalPhraseContext)
        case phrases(TerminalPhraseContext)
        case addCustomButton(TerminalPhraseContext)
        case editCustomButton(TerminalCustomButton, TerminalPhraseContext)
    }

    private(set) var panel: Panel?
    var isEditingPhrase = false

    var isPresented: Bool {
        panel != nil
    }

    var suspendsTerminalInput: Bool {
        switch panel {
        case .addCustomButton,
             .editCustomButton:
            return true
        case .phrases:
            return isEditingPhrase
        default:
            return false
        }
    }

    mutating func show(_ panel: Panel) {
        self.panel = panel
        isEditingPhrase = false
    }

    /// The toolbar button controls its panel even if connection availability
    /// changed since it opened. A different button switches panels directly.
    mutating func toggle(_ panel: Panel) {
        switch (self.panel, panel) {
        case (.commands?, .commands),
             (.commandsUnavailable?, .commands),
             (.commands?, .commandsUnavailable),
             (.commandsUnavailable?, .commandsUnavailable),
             (.models?, .models),
             (.phrases?, .phrases),
             (.addCustomButton?, .addCustomButton):
            dismiss()
        case let (.editCustomButton(current, _)?, .editCustomButton(incoming, _)) where current.id == incoming.id:
            dismiss()
        default:
            show(panel)
        }
    }

    mutating func toggleCommands(context: AgentCommandContext?, terminal: TerminalPhraseContext) {
        toggle(context.map(Panel.commands) ?? .commandsUnavailable(terminal))
    }

    mutating func dismiss() {
        panel = nil
        isEditingPhrase = false
    }

    mutating func validate(phraseContext: TerminalPhraseContext, commandContext: AgentCommandContext?, modelPane: WorkspacePaneIdentity? = nil, modelPluginID: String? = nil) {
        switch panel {
        case let .models(captured) where !captured.matches(context: phraseContext, pane: modelPane, pluginID: modelPluginID):
            dismiss()
        case let .commands(captured) where !captured.hasSameInput(as: commandContext):
            dismiss()
        case let .phrases(captured) where !captured.hasSameInput(as: phraseContext):
            dismiss()
        case let .addCustomButton(captured) where !captured.hasSameInput(as: phraseContext):
            dismiss()
        case let .editCustomButton(_, captured) where !captured.hasSameInput(as: phraseContext):
            dismiss()
        case let .commandsUnavailable(captured):
            guard captured.hasSameInput(as: phraseContext) else {
                dismiss()
                return
            }
            // Metadata may arrive after the user opens the explanation. Only
            // promote a catalog for that exact terminal and unchanged input.
            if
                let commandContext,
                commandContext.target.hostID == captured.target.hostID,
                commandContext.target.paneID == captured.target.paneID,
                commandContext.inputRevision == captured.inputRevision {
                show(.commands(commandContext))
            }
        default:
            break
        }
    }
}

/// Keeps asynchronous model reads and changes scoped to one opening of the panel.
struct TerminalAgentModelPresentation: Equatable, Sendable, Identifiable {
    let id = UUID()
    let context: TerminalPhraseContext
    let pluginID: String
    let pane: WorkspacePaneIdentity

    func matches(context: TerminalPhraseContext, pane: WorkspacePaneIdentity?, pluginID: String?) -> Bool {
        self.context.hasSameInput(as: context) && self.pane == pane && self.pluginID == pluginID
    }
}

/// Pure gesture policy for pull-down dismissal of `TerminalQuickActionOverlay`.
/// Locks axis on initial movement so horizontal/diagonal drags never dismiss the
/// sheet, and disables pull-down dismissal while inline editing is active.
enum TerminalQuickActionDismissPolicy {
    static let commitDistance: CGFloat = 90

    enum AxisDecision: Equatable, Sendable {
        case undecided
        case downward
        case rejected
    }

    static func classifyAxis(translation: CGSize, isEditing: Bool) -> AxisDecision {
        guard !isEditing else { return .rejected }
        let dx = abs(translation.width)
        let dy = abs(translation.height)
        guard max(dx, dy) >= 8 else { return .undecided }
        if translation.height > 0, dy > dx * 1.5 {
            return .downward
        }
        return .rejected
    }

    static func shouldCommit(
        wasLockedDownward: Bool,
        isEditing: Bool,
        translation: CGSize,
        velocity: CGSize
    ) -> Bool {
        guard wasLockedDownward, !isEditing else { return false }
        guard translation.height > 0, abs(translation.height) > abs(translation.width) * 1.5 else {
            return false
        }
        let projected = translation.height + FluidPhysics.project(
            velocity: velocity.height,
            decelerationRate: FluidPhysics.snappyDecelerationRate
        )
        return projected > commitDistance
    }
}
