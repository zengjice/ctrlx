import CoreGraphics
import Testing
@testable import CtrlxFeature

@Suite("Quick action overlay pull-down dismissal")
struct TerminalQuickActionDismissPolicyTests {
    @Test("Horizontal or diagonal drags never lock downward and never dismiss the overlay")
    func rejectsHorizontalAndDiagonalDrags() {
        #expect(TerminalQuickActionDismissPolicy.classifyAxis(translation: CGSize(width: 200, height: 100), isEditing: false) == .rejected)
        #expect(TerminalQuickActionDismissPolicy.classifyAxis(translation: CGSize(width: -40, height: 10), isEditing: false) == .rejected)
        #expect(!TerminalQuickActionDismissPolicy.shouldCommit(
            wasLockedDownward: false,
            isEditing: false,
            translation: CGSize(width: 200, height: 100),
            velocity: CGSize(width: 400, height: 300)
        ))
        #expect(!TerminalQuickActionDismissPolicy.shouldCommit(
            wasLockedDownward: true,
            isEditing: false,
            translation: CGSize(width: 200, height: 100),
            velocity: CGSize(width: 0, height: 400)
        ))
    }

    @Test("Inline editing disables pull-down dismissal to protect drafts")
    func blocksDismissWhileEditing() {
        #expect(TerminalQuickActionDismissPolicy.classifyAxis(translation: CGSize(width: 0, height: 40), isEditing: true) == .rejected)
        #expect(!TerminalQuickActionDismissPolicy.shouldCommit(
            wasLockedDownward: true,
            isEditing: true,
            translation: CGSize(width: 0, height: 140),
            velocity: CGSize(width: 0, height: 800)
        ))
    }

    @Test("Locked downward drags commit past threshold or quick flick and cancel when reversed upward")
    func downwardCommitAndReversal() {
        #expect(TerminalQuickActionDismissPolicy.classifyAxis(translation: CGSize(width: 2, height: 24), isEditing: false) == .downward)
        #expect(TerminalQuickActionDismissPolicy.shouldCommit(
            wasLockedDownward: true,
            isEditing: false,
            translation: CGSize(width: 4, height: 100),
            velocity: .zero
        ))
        #expect(TerminalQuickActionDismissPolicy.shouldCommit(
            wasLockedDownward: true,
            isEditing: false,
            translation: CGSize(width: 2, height: 40),
            velocity: CGSize(width: 0, height: 700)
        ))
        #expect(!TerminalQuickActionDismissPolicy.shouldCommit(
            wasLockedDownward: true,
            isEditing: false,
            translation: CGSize(width: 2, height: 100),
            velocity: CGSize(width: 0, height: -900)
        ))
    }
}
