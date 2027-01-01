import SwiftUI
import AVFAudio
import Combine

extension SkyPhoneSession {
    var status: String {
        if starting { return "正在准备" }
        if testingMic { return "麦克风测试" }
        if picking { return "等待共享授权" }
        if state != .running { return state.rawValue }
        let mode = self.mode.rawValue
        let action = speaking ? "播报中" : working ? "处理中" : listening ? "正在听取" : realtime ? "实时连接中" : "等待指令"
        return mode + " · " + action
    }
}

struct SkyPhoneOverlay: View {
    @ObservedObject var app: Session
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var route = SkyPresentation.shared
    @StateObject private var owner = SkyOverlayOwner()

    private var interruptions: AnyPublisher<Notification,Never> {
        let center = NotificationCenter.default
        #if canImport(AVFAudio, _version: 794)
        if #available(iOS 27, *) {
            return center.publisher(for:AVAudioSession.didBecomeInactiveNotification).filter { note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                // Ignore the app's own intentional deactivation on stop.
                return context?.source != .app
            }.eraseToAnyPublisher()
        } else {
            return legacyInterruptions
        }
        #else
        return legacyInterruptions
        #endif
    }

    @available(iOS, deprecated:27)
    private var legacyInterruptions: AnyPublisher<Notification,Never> {
        NotificationCenter.default.publisher(for:AVAudioSession.interruptionNotification).filter { note in
            (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
        }.eraseToAnyPublisher()
    }

    private var scope: [String] {
        [app.chatEndpoint,app.chatProfileModel,app.composerModel,app.currentID ?? "",app.currentBot?.id ?? "",
         app.activeProjectID ?? "",app.isSecondary ? "right" : "left",app.relayStorage.revision]
    }

    var body: some View {
        SkyWindowAnchor(owner:owner)
            .allowsHitTesting(false)
            .onChange(of:scope,initial:true) { _,_ in owner.focus(app,scope:scope) }
            .onChange(of:ObjectIdentifier(app)) { _,_ in owner.focus(app,scope:scope) }
            .onChange(of:phase,initial:true) { _,value in owner.phase(value) }
            .onChange(of:route.openRequested,initial:true) { _,_ in owner.openShortcut() }
            .onReceive(interruptions.receive(on:RunLoop.main)) { _ in
                if owner.phone.busy { owner.phone.audioInterrupted() }
            }
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                owner.phone.protectedDataLost()
            }
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didDisconnectNotification)) { note in
                if let scene = note.object as? UIWindowScene, scene === owner.phone.scene { owner.disconnect() }
            }
    }
}

private struct SkyWindowAnchor: UIViewRepresentable {
    let owner: SkyOverlayOwner
    final class Anchor: UIView {
        weak var owner: SkyOverlayOwner?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { owner?.attach(window) }
        }
    }
    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.owner = owner
        return anchor
    }
    func updateUIView(_ view: Anchor,context: Context) {
        if let window = view.window { owner.attach(window) }
    }
    static func dismantleUIView(_ view: Anchor,coordinator: ()) { view.owner?.disconnect() }
}

/// Presenting a document picker can also make the sheet disappear. Only
/// release the scene's overlay suppression when the sheet itself is dismissed.
private final class SkySettingsHost: UIHostingController<SkyPhoneView> {
    var dismissed: (() -> Void)?
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { dismissed?() }
    }
}

@MainActor private final class SkyOverlayOwner: NSObject, ObservableObject, UIAdaptivePresentationControllerDelegate {
    let phone = SkyPhoneSession()
    private weak var content: UIWindow?
    private weak var focused: Session?
    private var binding: [String]?
    private var overlay: SkyFloatingWindow?
    private weak var panel: SkySettingsHost?
    private weak var consentAlert: UIAlertController?
    private weak var replyAlert: UIAlertController?
    private var decision: CheckedContinuation<Bool,Never>?
    private var presentation = SkyPhonePresentationGate()
    private var active = false
    private var pendingError: String?

    func focus(_ app: Session, scope: [String]) {
        guard app !== focused || binding != scope else { return }
        if binding != nil {
            pendingError = nil
            (overlay?.rootViewController as? SkyFloatingController)?.clearNotice()
            let interrupted = phone.busy
            phone.invalidateScope()
            if interrupted { phone.reportError?(SkyIssue.changed.localizedDescription) }
        }
        focused = app
        binding = scope
        phone.setFocus { [weak self] in self?.focused }
        openShortcut()
    }

    func attach(_ base: UIWindow) {
        guard let scene = base.windowScene, base !== content || overlay == nil else { return }
        if overlay != nil { disconnect() }
        content = base
        phone.scene = scene
        phone.reportError = { [weak self] text in
            guard let self else { return }
            if !active || overlay?.isHidden != false {
                // Keep one local diagnostic only. Never queue arbitrary OS,
                // model or device text for a different foreground context.
                pendingError = SkyVoiceStop(rawValue:text)?.rawValue ?? SkyIssue.safeBackgroundMessage(text)
                return
            }
            (overlay?.rootViewController as? SkyFloatingController)?.feedback(text)
        }
        phone.askConsent = { [weak self] permission,text in await self?.confirm(permission,text) ?? false }
        phone.cancelConsent = { [weak self] in
            self?.resolve(false)
            self?.replyAlert?.dismiss(animated:false)
            self?.replyAlert = nil
        }
        phone.showReply = { [weak self] reply in self?.showReply(reply) }
        let window = SkyFloatingWindow(windowScene:scene)
        let controller = SkyFloatingController(phone:phone,scene:scene)
        controller.settings = { [weak self] in self?.openSettings() }
        controller.tap = { [weak self, weak controller] in
            guard let self, let focused, phone.foreground else { return }
            if let other = SkyPresentation.shared.active, other !== phone, other.busy {
                other.stop()
                (overlay?.rootViewController as? SkyFloatingController)?.feedback("已停止另一窗口中的手机助手")
                return
            }
            controller?.clearNotice()
            phone.toggle(focused)
        }
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        window.rootViewController = controller
        overlay = window
        refreshVisibility()
        Task { @MainActor [weak self] in self?.openShortcut() }
    }

    func disconnect() {
        pendingError = nil
        phone.revoke()
        phone.scene = nil
        phone.reportError = nil
        phone.askConsent = nil
        phone.cancelConsent = nil
        phone.showReply = nil
        if let ticket = presentation.current { SkyPresentation.shared.closed(ticket) }
        panel?.dismiss(animated:false)
        panel = nil
        presentation = SkyPhonePresentationGate()
        overlay?.isHidden = true
        overlay?.rootViewController = nil
        overlay?.windowScene = nil
        overlay = nil
        content = nil
    }

    func phase(_ value: ScenePhase) {
        active = value == .active
        refreshVisibility()
        if value == .background { phone.enteredBackground() }
        guard active else { return }
        openShortcut()
        if phone.banners {
            let revision = SkyNoticeSettings.shared.revision
            Task { [weak self] in
                if !(await SkyPhoneAlerts.shared.permissionStillActive()), revision == SkyNoticeSettings.shared.revision {
                    self?.phone.disableBanners()
                }
            }
        }
    }

    func openShortcut() {
        let route = SkyPresentation.shared
        guard route.openRequested, active, phone.foreground, focused != nil, content?.isKeyWindow == true else { return }
        route.openRequested = false
        openSettings()
    }

    private func refreshVisibility() {
        let show = active && presentation.showsOverlay && decision == nil
        overlay?.isUserInteractionEnabled = show
        overlay?.isHidden = !show
        (overlay?.rootViewController as? SkyFloatingController)?.setVisible(show)
        if show, let pendingError, let controller = overlay?.rootViewController as? SkyFloatingController {
            self.pendingError = nil
            controller.feedback(pendingError)
        }
    }

    // Always anchor to this scene's original window, including when the
    // workspace already has an ordinary app sheet presented.
    private var presenter: UIViewController? {
        guard let content, content.windowScene === phone.scene,
              var top = content.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        guard top.viewIfLoaded?.window === content, !top.isBeingDismissed, !top.isBeingPresented,
              !(top is UIAlertController), !(top is UIDocumentPickerViewController) else { return nil }
        return top
    }

    private func openSettings() {
        guard phone.foreground, let top = presenter, decision == nil,
              let ticket = presentation.begin() else { return }
        // Do not capture the picker, the pairing code or the user's speech
        // while the stop target is hidden. No automatic resume on dismissal.
        SkyPresentation.shared.opened(ticket)
        if phone.busy { phone.stop() }
        if let other = SkyPresentation.shared.active, other !== phone, other.busy { other.stop() }
        refreshVisibility()
        let root = SkyPhoneView(phone:phone,onPicking:{ [weak self] picking in
            guard let self, self.presentation.current == ticket else { return }
            self.presentation.picker(picking,ticket:ticket)
            self.panel?.isModalInPresentation = self.presentation.picking
        },close:{ [weak self] in
            guard let self, self.presentation.current == ticket, let panel = self.panel,
                  panel.presentedViewController == nil else { return }
            panel.dismiss(animated:true) { [weak self] in self?.finishSettings(ticket) }
        })
        let host = SkySettingsHost(rootView:root)
        host.modalPresentationStyle = .formSheet
        host.preferredContentSize = CGSize(width:410,height:390)
        host.sheetPresentationController?.prefersGrabberVisible = true
        host.presentationController?.delegate = self
        host.dismissed = { [weak self] in self?.finishSettings(ticket) }
        panel = host
        top.present(host,animated:true)
        if host.presentingViewController == nil { finishSettings(ticket) }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        if let host = presentationController.presentedViewController as? SkySettingsHost { host.dismissed?() }
    }

    private func finishSettings(_ ticket: UUID) {
        guard presentation.current == ticket else { return }
        presentation.dismiss(ticket)
        SkyPresentation.shared.closed(ticket)
        panel = nil
        #if SAUGER_CELLUSE
        // A preparation-only stream does not outlive the sheet.
        if !phone.busy { phone.device.close(); phone.device.clearError() }
        #endif
        refreshVisibility()
    }

    private func confirm(_ permission: SkyPhonePermission, _ prompt: String) async -> Bool {
        guard phone.foreground, decision == nil, presentation.showsOverlay, let top = presenter else { return false }
        return await withCheckedContinuation { continuation in
            let title = permission == .voice ? phone.mode.rawValue + " · 语音与整屏共享" : "允许模型操控本人设备？"
            let alert = UIAlertController(title:title,message:prompt,preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:"取消",style:.cancel) { [weak self, weak alert] _ in
                guard let self, let alert, self.consentAlert === alert else { return }
                self.resolve(false)
            })
            alert.addAction(UIAlertAction(title:permission.action,style:.default) { [weak self, weak alert] _ in
                guard let self, let alert, self.consentAlert === alert else { return }
                self.resolve(true)
            })
            decision = continuation
            consentAlert = alert
            refreshVisibility()
            top.present(alert,animated:true)
            if alert.presentingViewController == nil { resolve(false) }
        }
    }

    private func resolve(_ allowed: Bool) {
        guard let pending = decision else { return }
        decision = nil
        let alert = consentAlert
        consentAlert = nil
        // Wait until the voice alert leaves its presenter before asking for
        // touch or presenting the system picker. A stopped ticket stays dead.
        let finish = { [weak self] in
            self?.refreshVisibility()
            pending.resume(returning:allowed)
        }
        if let alert, alert.presentingViewController != nil {
            alert.dismiss(animated:false,completion:finish)
        } else { finish() }
    }

    private func showReply(_ reply: SkyReply) {
        guard phone.foreground, presentation.showsOverlay, let top = presenter else { return }
        let alert = UIAlertController(title:nil,message:reply.text,preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:"关闭",style:.cancel))
        replyAlert = alert
        top.present(alert,animated:true)
    }
}

/// Explicit targets work even when UIKit returns a full-screen hosting view
/// during a second hit test. The rest of the scene keeps all ordinary touches.
private final class SkyFloatingWindow: UIWindow {
    override var canBecomeKey: Bool { false }
    override func point(inside point: CGPoint,with event: UIEvent?) -> Bool {
        hitTest(point,with:event) != nil
    }
    override func hitTest(_ point: CGPoint,with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, let host = rootViewController as? SkyFloatingController else { return nil }
        return host.target(host.view.convert(point,from:self))
    }
}

private struct SkyBadge: View {
    @ObservedObject var phone: SkyPhoneSession
    let visible: Bool
    let motion: SkyBloomMotion
    var body: some View {
        // Keep the original orb still while comparing independent screenshots.
        SkydiveBloom(size:52,listening:phone.listening,
                     visible:visible && !(phone.native && (phone.picking || phone.working)),motion:motion)
            .overlay(alignment:.bottomTrailing) {
                if phone.busy || phone.unread != nil || phone.state != .stopped {
                    Image(systemName:phone.unread != nil ? "envelope.fill" : phone.starting || phone.picking ? "hourglass" :
                        phone.speaking ? "speaker.wave.2.fill" : phone.working ? "ellipsis" :
                        phone.listening ? "mic.fill" : phone.busy ? "stop.fill" : "pause.fill")
                        .font(.system(size:10,weight:.bold)).foregroundStyle(.white)
                        .frame(width:20,height:20).background(phone.busy ? Color.red : Color.blue,in:Circle())
                        .overlay(Circle().stroke(.white,lineWidth:1.5))
                }
            }
    }
}

private final class SkyBallTarget: UIView {
    var activate: (() -> Void)?
    override func accessibilityActivate() -> Bool { activate?(); return true }
}

@MainActor private final class SkyFloatingController: UIViewController {
    var tap: (() -> Void)?
    var settings: (() -> Void)?
    private let phone: SkyPhoneSession
    private let motion = SkyBloomMotion()
    private let ball = SkyBallTarget()
    private let notice = UIButton(type:.system)
    private let positionKey: String
    private var position = CGPoint(x:1,y:0.38)
    private var origin = CGPoint.zero
    private var keyboard: CGRect = .null
    private var visible = false
    private var observers = Set<AnyCancellable>()
    private var hideNotice: Task<Void,Never>?
    private lazy var badge = UIHostingController(rootView:SkyBadge(phone:phone,visible:visible,motion:motion))
    private var layout: SkyPhoneOverlayLayout {
        SkyPhoneOverlayLayout(visible:view.safeAreaLayoutGuide.layoutFrame,keyboard:keyboard)
    }

    init(phone: SkyPhoneSession,scene: UIWindowScene) {
        self.phone = phone
        positionKey = "skyphone.position." + scene.session.persistentIdentifier
        super.init(nibName:nil,bundle:nil)
        let defaults = UserDefaults.standard
        if let pair = (defaults.array(forKey:positionKey) ?? defaults.array(forKey:"skyphone.position")) as? [Double],
           pair.count == 2 { position = CGPoint(x:pair[0],y:pair[1]) }
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        addChild(badge)
        badge.safeAreaRegions = []
        badge.view.backgroundColor = .clear
        badge.view.isUserInteractionEnabled = false
        ball.addSubview(badge.view)
        badge.didMove(toParent:self)
        view.addSubview(ball)
        ball.activate = { [weak self] in self?.tapped() }
        ball.accessibilityValue = phone.status
        ball.accessibilityIdentifier = "skyphone-orb"
        ball.isAccessibilityElement = true
        ball.accessibilityTraits = .button
        ball.accessibilityLabel = "手机助手"
        ball.accessibilityHint = "轻点开始语音或停止，长按打开设置，拖动改变位置"
        ball.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name:"打开设置") { [weak self] _ in self?.settings?(); return true }
        ]
        let single = UITapGestureRecognizer(target:self,action:#selector(tapped))
        let hold = UILongPressGestureRecognizer(target:self,action:#selector(held))
        hold.minimumPressDuration = 0.48
        hold.allowableMovement = 9
        let pan = UIPanGestureRecognizer(target:self,action:#selector(dragged))
        pan.maximumNumberOfTouches = 1
        single.require(toFail:hold)
        single.require(toFail:pan)
        pan.require(toFail:hold)
        [single,hold,pan].forEach(ball.addGestureRecognizer)

        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName:"doc.on.doc")
        config.imagePadding = 8
        config.imagePlacement = .trailing
        config.titleLineBreakMode = .byWordWrapping
        config.baseForegroundColor = .label
        config.baseBackgroundColor = .secondarySystemBackground
        config.cornerStyle = .medium
        notice.configuration = config
        notice.accessibilityIdentifier = "skyphone-error"
        notice.accessibilityHint = "轻点复制错误"
        notice.isHidden = true
        notice.addAction(UIAction { [weak self] _ in self?.copyError() },for:.touchUpInside)
        view.addSubview(notice)
        phone.objectWillChange.receive(on:RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            ball.accessibilityValue = phone.status
        }.store(in:&observers)
        for name in [UIResponder.keyboardWillChangeFrameNotification,UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.publisher(for:name).sink { [weak self] note in
                self?.keyboardChanged(note)
            }.store(in:&observers)
        }
    }

    private func keyboardChanged(_ note: Notification) {
        guard let window = view.window, let scene = window.windowScene,
              (note.object as? UIScreen).map({ $0 === scene.screen }) ?? true else { return }
        if note.name == UIResponder.keyboardWillHideNotification {
            keyboard = .null
        } else if let rect = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
            keyboard = window.convert(rect,from:scene.screen.coordinateSpace)
        }
        view.setNeedsLayout()
    }

    func setVisible(_ value: Bool) {
        visible = value
        loadViewIfNeeded()
        badge.rootView = SkyBadge(phone:phone,visible:value,motion:motion)
        if !value { clearNotice() }
        view.isHidden = !value
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let area = layout
        ball.frame = area.ball(position)
        badge.view.frame = ball.bounds
        if !notice.isHidden {
            let width = min(310,area.safe.width)
            let height = notice.sizeThatFits(CGSize(width:max(1,width-18),height:150)).height + 16
            notice.frame = area.panel(near:ball.frame,size:CGSize(width:width,height:height))
        }
    }

    func target(_ point: CGPoint) -> UIView? {
        guard visible else { return nil }
        if SkyPhoneOverlayLayout.hitsBall(point,in:ball.frame) { return ball }
        if !notice.isHidden && notice.frame.contains(point) { return notice }
        return nil
    }

    func clearNotice() {
        hideNotice?.cancel()
        hideNotice = nil
        notice.isHidden = true
        notice.configuration?.title = nil
    }

    private func copyError() {
        guard !notice.isHidden, let text = notice.configuration?.title else { return }
        UIPasteboard.general.setItems([["public.utf8-plain-text":text]],
            options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
        clearNotice()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    func feedback(_ text: String) {
        guard visible, !text.isEmpty else { return }
        clearNotice()
        notice.configuration?.title = text
        notice.isHidden = false
        view.setNeedsLayout()
        UIAccessibility.post(notification:.announcement,argument:text)
        hideNotice = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(9)) } catch { return }
            self?.clearNotice()
        }
    }

    @objc private func tapped() { tap?() }

    @objc private func held(_ recognizer: UILongPressGestureRecognizer) {
        if recognizer.state == .began {
            UIImpactFeedbackGenerator(style:.light).impactOccurred()
            settings?()
        }
    }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        motion.pan(recognizer)
        if recognizer.state == .began {
            origin = ball.center
            clearNotice()
        }
        let delta = recognizer.translation(in:view)
        position = layout.normalized(CGPoint(x:origin.x+delta.x,y:origin.y+delta.y))
        view.setNeedsLayout()
        if recognizer.state == .ended {
            let values = [Double(position.x),Double(position.y)]
            UserDefaults.standard.set(values,forKey:positionKey)
            UserDefaults.standard.set(values,forKey:"skyphone.position")
        }
    }
}
