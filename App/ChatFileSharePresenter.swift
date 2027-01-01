import SwiftUI
import UIKit

extension Session {
    struct ShareWorkspaceContext {
        let workspace: Workspace
        let stamp: FileShareLink.SessionStamp
    }

    /// Resolves the authorized workspace and immutable session stamp for chat file-share links.
    /// Enforces Bot isolation and broken-binding fail-closed rules, and works in
    /// primary chat, Bot chat, and iPad split chat (`SplitChatPane`).
    func shareWorkspaceContext() throws -> ShareWorkspaceContext {
        if currentBot != nil, let resolution = botWorkspaceResolution, resolution.isBrokenBinding {
            throw Failure(resolution.issueMessage ?? "Bot 绑定的工作空间不可用，请先修复或解除绑定后再分享文件。")
        }
        guard let root = activeWorkspaceRoot else {
            throw Failure("当前没有已授权的项目或工作空间，无法分享文件。")
        }
        let workspace = try Workspace(root, mode: activeWorkspaceMode)
        let scope = activeWorkspaceScopeID ?? FileShareLink.scopeID(for: workspace)
        let token = try FileShareLink.workspaceToken(for: workspace)
        let stamp = FileShareLink.SessionStamp(
            conversationID: currentID,
            botID: currentBot?.id,
            workerRouteID: workerChat?.id,
            scopeID: scope,
            canonicalRootPath: workspace.root.path,
            workspaceToken: token
        )
        return ShareWorkspaceContext(workspace: workspace, stamp: stamp)
    }
}

/// Captures a passive weak reference to the hosting UIView of a `ChatMarkdownView`
/// so iPad share popovers anchor directly to the active chat pane (including split screen)
/// without affecting hit-testing, scrolling, or layout.
struct ChatShareAnchorProbe: UIViewRepresentable {
    final class Anchor: ObservableObject {
        weak var view: UIView?
    }

    let anchor: Anchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        anchor.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        anchor.view = uiView
    }
}

/// Presents the native iOS/iPadOS system share sheet (`UIActivityViewController`) for a
/// verified temporary file snapshot. Passes the real file URL (preserving exact filename
/// and extension), anchors cleanly on iPad / split screen, aborts cleanly if the chat or
/// worktree changes before presentation, and releases state on finish or cancel so links
/// remain re-clickable.
@MainActor
final class ChatFileSharePresenter: NSObject, UIAdaptivePresentationControllerDelegate {
    private static var active: ChatFileSharePresenter?

    private let snapshot: FileShareLink.Snapshot
    private let isStillValid: () -> Bool
    private let onFinish: (String?) -> Void
    private var completed = false

    private init(
        snapshot: FileShareLink.Snapshot,
        isStillValid: @escaping () -> Bool,
        onFinish: @escaping (String?) -> Void
    ) {
        self.snapshot = snapshot
        self.isStillValid = isStillValid
        self.onFinish = onFinish
    }

    static var isPresenting: Bool { active != nil }

    static func present(
        snapshot: FileShareLink.Snapshot,
        anchorView: UIView?,
        isStillValid: @escaping () -> Bool = { true },
        onFinish: @escaping (String?) -> Void
    ) {
        guard isStillValid() else {
            snapshot.cleanup()
            onFinish(nil)
            return
        }
        guard active == nil else {
            snapshot.cleanup()
            onFinish("已有系统分享面板打开，请先完成操作或取消后再试。")
            return
        }
        let session = ChatFileSharePresenter(
            snapshot: snapshot,
            isStillValid: isStillValid,
            onFinish: onFinish
        )
        active = session
        session.presentWithRetry(anchorView: anchorView, attemptsRemaining: 4)
    }

    private func presentWithRetry(anchorView: UIView?, attemptsRemaining: Int) {
        guard !completed else { return }
        guard isStillValid() else {
            finish(error: nil, presented: false)
            return
        }
        let host: UIViewController?
        if let root = anchorView?.window?.rootViewController {
            host = Self.deepestPresenter(from: root)
        } else {
            host = Self.topViewController()
        }
        guard let presenter = host, let containerView = presenter.view else {
            finish(error: "无法定位当前界面以打开系统分享面板，请稍后重试。", presented: false)
            return
        }
        if presenter is UIActivityViewController || presenter.isBeingPresented || presenter.isBeingDismissed ||
            presenter.presentedViewController != nil ||
            presenter.viewIfLoaded?.window?.windowScene?.activationState != .foregroundActive {
            if attemptsRemaining > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak anchorView] in
                    self?.presentWithRetry(anchorView: anchorView, attemptsRemaining: attemptsRemaining - 1)
                }
                return
            }
            finish(error: "当前有其他弹窗正在切换，请稍后再点击一次。", presented: false)
            return
        }

        guard isStillValid() else {
            finish(error: nil, presented: false)
            return
        }

        // Hand the actual local file URL (never a path string) to iOS/iPadOS sharing.
        let activity = UIActivityViewController(activityItems: [snapshot.url], applicationActivities: nil)
        activity.completionWithItemsHandler = { [weak self] _, _, _, _ in
            Task { @MainActor in
                self?.finish(error: nil, presented: true)
            }
        }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = containerView
            popover.sourceRect = Self.popoverSourceRect(anchorView: anchorView, in: containerView)
            popover.permittedArrowDirections = [.up, .down]
        }
        activity.presentationController?.delegate = self
        presenter.present(activity, animated: true)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self, weak activity] in
            guard let self, !self.completed else { return }
            if activity?.presentingViewController == nil {
                self.finish(error: "系统分享面板未能打开，请稍后重试。", presented: false)
            }
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(error: nil, presented: true)
    }

    private func finish(error: String?, presented: Bool) {
        guard !completed, Self.active === self else { return }
        completed = true
        Self.active = nil
        if presented {
            // Keep the isolated temp copy alive briefly in case a share extension
            // finishes reading asynchronously right as the sheet dismisses; a new tap
            // allocates its own unique temp directory so re-clicking works immediately.
            let retained = snapshot
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                retained.cleanup()
            }
        } else {
            snapshot.cleanup()
        }
        onFinish(error)
    }

    static func popoverSourceRect(anchorView: UIView?, in container: UIView) -> CGRect {
        let bounds = container.bounds
        let fallback = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        guard bounds.width > 1, bounds.height > 1 else { return fallback }
        guard let anchorView,
              anchorView.window === container.window,
              anchorView.bounds.width > 0,
              anchorView.bounds.height > 0 else {
            return fallback
        }
        let converted = anchorView.convert(anchorView.bounds, to: container)
        let clamped = FileShareLink.popoverAnchorRect(
            anchor: .init(
                x: Double(converted.origin.x),
                y: Double(converted.origin.y),
                width: Double(converted.size.width),
                height: Double(converted.size.height)
            ),
            container: .init(
                x: Double(bounds.origin.x),
                y: Double(bounds.origin.y),
                width: Double(bounds.size.width),
                height: Double(bounds.size.height)
            )
        )
        return CGRect(x: clamped.x, y: clamped.y, width: clamped.width, height: clamped.height)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .sorted { scenePriority($0.activationState) > scenePriority($1.activationState) }

        for scene in scenes {
            let windows = scene.windows.sorted { ($0.isKeyWindow ? 1 : 0) > ($1.isKeyWindow ? 1 : 0) }
            for window in windows where !window.isHidden && window.alpha > 0 {
                if let root = window.rootViewController {
                    return deepestPresenter(from: root)
                }
            }
        }
        return nil
    }

    private static func scenePriority(_ state: UIScene.ActivationState) -> Int {
        switch state {
        case .foregroundActive: return 3
        case .foregroundInactive: return 2
        case .background: return 1
        case .unattached: return 0
        @unknown default: return 0
        }
    }

    private static func deepestPresenter(from root: UIViewController) -> UIViewController {
        var current = root
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}
