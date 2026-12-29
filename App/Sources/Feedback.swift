import SwiftUI
import AppKit
import SwiftData

/// Short confirmations and problems. `toast` answers an action in the window; `announce` is for things
/// that happen while another app is in front, and appears under the notch pill.
@MainActor
@Observable
final class Feedback {
    static let shared = Feedback()

    enum Kind { case success, warning }
    struct Message: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let kind: Kind
        var undo: (() -> Void)?
        static func == (a: Message, b: Message) -> Bool { a.id == b.id }
    }

    private(set) var toast: Message?
    private(set) var announcement: Message?

    func toast(_ text: String, _ kind: Kind = .success, undo: (() -> Void)? = nil) {
        let message = Message(text: text, kind: kind, undo: undo)
        toast = message
        AccessibilityNotification.Announcement(text).post()
        Task {
            try? await Task.sleep(for: .seconds(kind == .success && undo == nil ? 2 : 6))
            if toast == message { toast = nil }
        }
    }

    func announce(_ text: String, _ kind: Kind = .warning) {
        let message = Message(text: text, kind: kind)
        announcement = message
        AccessibilityNotification.Announcement(text).post()
        Task {
            try? await Task.sleep(for: .seconds(kind == .success ? 3 : 7))
            if announcement == message { announcement = nil }
        }
    }

    func dismissToast() { toast = nil }

    /// Copies and says so. Every copy command in the app goes through here.
    func copy(_ text: String, confirmation: String = L10n.text("Copied")) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) { toast(confirmation) }
        else { toast(L10n.text("Couldn't copy to the clipboard"), .warning) }
    }

    /// Runs a file operation and reports either way.
    func perform(success: String, failure: String, _ work: () throws -> Void) {
        do { try work(); toast(success) }
        catch { toast("\(failure) \(error.localizedDescription)", .warning) }
    }
}

private struct ToastOverlay: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let feedback = Feedback.shared

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            ZStack {
                if let toast = feedback.toast {
                    HStack(spacing: 12) {
                        Button { feedback.dismissToast() } label: {
                            Label(toast.text, systemImage: toast.kind == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Theme.primaryText, toast.kind == .success ? Theme.accent : Theme.danger)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        if let undo = toast.undo {
                            Button("Undo") { feedback.dismissToast(); undo() }.buttonStyle(.whisp(.link)).font(.callout)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairlineStrong))
                    .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
                    .frame(maxWidth: 460)
                    .id(toast.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 22)
            .animation(.spring(duration: 0.3), value: feedback.toast)
        }
    }
}

extension View {
    func toastOverlay() -> some View { modifier(ToastOverlay()) }
}

extension ModelContext {
    /// Saves, and says so when it didn't work: a silent failure would lose the change at the next launch.
    @MainActor func saveOrWarn() {
        do { try save() }
        catch { Feedback.shared.toast(L10n.text("Couldn't save the change. Check free disk space."), .warning) }
    }
}

extension [String] {
    /// Whether any of the texts contains what was typed into a search field.
    func match(_ search: String) -> Bool {
        contains { $0.range(of: search, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil }
    }
}
