import SwiftUI
import UIKit
import BackgroundTasks

/// One controller per manual Runner. Work is started by the foreground
/// button only. No delayed request can replay a command or write files.
@MainActor
final class BackgroundRun: ObservableObject {
    @Published var enabled = false
    @Published private(set) var state = BackgroundRunState()
    private var assertion: UIBackgroundTaskIdentifier = .invalid
    private var cancel: (() -> Void)?
    private var pending: String?
    private var processing: BGTask?

    func begin(tests: Bool, cancel: @escaping () -> Void) {
        guard state.id == nil else { return }
        guard enabled else { state = BackgroundRunState(); return }
        self.cancel = cancel
        let title = tests ? "Sauger · 运行测试" : "Sauger · 运行程序"
        // Acquire the short assertion before starting work. Release it as
        // soon as the longer iOS 26 assertion arrives, or when work ends.
        var next = BackgroundRunState()
        let key = next.begin(shortLease:true)
        assertion = UIApplication.shared.beginBackgroundTask(withName:title) { [weak self] in
            self?.expired(key, source:.limited)
        }
        if assertion == .invalid {
            _ = next.begin(shortLease:false)
        }
        state = next
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let active = next.id {
            requestContinuation(active, title:title)
        }
        #endif
    }

    func didEnterBackground() {
        state.didEnterBackground()
    }

    func update(waiting: Bool, outputBytes: Int) {
        var next = state
        guard next.update(waiting:waiting, outputBytes:outputBytes) else { return }
        state = next
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = processing as? BGContinuedProcessingTask {
            report(task)
        }
        #endif
    }

    func finish(success: Bool) {
        guard state.id != nil else { return }
        state.finish(success:success)
        release(success:success)
    }

    private func expired(_ key: UUID, source: BackgroundRunState.Mode) {
        guard state.expire(key, mode:source) else { return }
        cancel?()
        release(success:false)
    }

    private func endAssertion() {
        guard assertion != .invalid else { return }
        let old = assertion
        assertion = .invalid
        UIApplication.shared.endBackgroundTask(old)
    }

    private func release(success: Bool) {
        cancel = nil
        endAssertion()
        if let identifier = pending {
            pending = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:identifier)
        }
        if let task = processing {
            processing = nil
            task.expirationHandler = nil
            #if compiler(>=6.2)
            if #available(iOS 26.0, *), let long = task as? BGContinuedProcessingTask, success {
                long.progress.completedUnitCount = state.progress
                long.updateTitle(long.title,subtitle:"已完成")
            }
            #endif
            task.setTaskCompleted(success:success)
        }
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func requestContinuation(_ key: UUID, title: String) {
        guard UIApplication.shared.applicationState == .active,
              let bundle = Bundle.main.bundleIdentifier,
              let allowed = Bundle.main.object(forInfoDictionaryKey:"BGTaskSchedulerPermittedIdentifiers") as? [String],
              allowed.contains(bundle + ".run.*") else { return }
        let identifier = bundle + ".run." + key.uuidString
        let scheduler = BGTaskScheduler.shared
        // Unlike a scheduled refresh, ContinuedProcessing registers a
        // concrete job identifier in response to an explicit user action.
        guard scheduler.register(forTaskWithIdentifier:identifier, using:.main, launchHandler:{ [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let long = task as? BGContinuedProcessingTask,
                      self.pending == identifier, self.state.grant(key) else {
                    task.setTaskCompleted(success:false)
                    return
                }
                self.pending = nil
                self.processing = long
                long.expirationHandler = { @Sendable [weak self] in
                    Task { @MainActor in self?.expired(key,source:.continued) }
                }
                long.progress.totalUnitCount = 3
                self.report(long)
                self.endAssertion()
            }
        }) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier:identifier, title:title, subtitle:"正在启动")
        request.strategy = .fail
        pending = identifier
        do { try scheduler.submit(request) }
        catch { pending = nil } // Keep the original UIKit assertion if available.
    }

    @available(iOS 26.0, *)
    private func report(_ task: BGContinuedProcessingTask) {
        task.progress.completedUnitCount = state.progress
        // No user paths, prompts, command output or input on the lock screen.
        let subtitle = state.waiting ? "请返回应用输入内容" : state.sawOutput ? "正在处理输出" : "正在执行"
        task.updateTitle(task.title,subtitle:subtitle)
    }
    #endif
}

struct BackgroundRunControl: View {
    @ObservedObject var run: BackgroundRun
    let running: Bool
    @Environment(\.scenePhase) private var scene

    var body: some View {
        Section {
            Toggle("允许切到后台后继续",isOn:$run.enabled)
                .disabled(running)
                .accessibilityIdentifier("runner-background")
            if run.enabled && !run.state.message.isEmpty {
                Text(run.state.message)
                    .font(.footnote)
                    .foregroundStyle(run.state.outcome == .expired ? Color.orange : Color.secondary)
                    .accessibilityIdentifier("runner-background-status")
            }
        } footer: {
            if run.enabled {
                Text("仅对手动运行和测试生效。iOS 26 及以上可申请持续处理，其他情况尝试短时续跑。时长由系统决定，程序超时限制仍有效。输入和保存需返回应用，强制退出会中断任务。")
            }
        }
        .onChange(of:scene) { _, value in
            if value == .background { run.didEnterBackground() }
        }
    }
}
