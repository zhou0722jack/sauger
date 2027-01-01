import SwiftUI

struct ChatWorkflowStrip: View {
    @EnvironmentObject private var app: Session
    let box: ChatOutbox
    @State private var showGoal = false
    @State private var showPlan = false
    @State private var removeGoal = false

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if let goal = box.goal {
                let running = app.busy && box.activeGoal != nil
                let status = goal.stage == .done || running ? "" : goal.blocked ? " · 受阻" : " · 已暂停"
                HStack {
                    Button { showGoal.toggle() } label: {
                        VStack(alignment:.leading,spacing:2) {
                            Label("目标 · " + goal.progress + status,systemImage:"target").bold()
                            Text(verbatim:goal.objective).lineLimit(1)
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.accessibilityIdentifier("chat-goal-expand")
                    if running {
                        Button("暂停") { app.manageWorkflow(.goal,"pause") }
                            .accessibilityIdentifier("chat-goal-pause")
                    } else {
                        if goal.stage != .done {
                            Button("恢复") { app.manageWorkflow(.goal,"resume") }
                                .disabled(app.busy || box.plan?.active == true)
                                .accessibilityIdentifier("chat-goal-resume")
                        }
                        Button("清除",role:.destructive) { removeGoal = true }
                            .disabled(app.busy).accessibilityIdentifier("chat-goal-clear")
                    }
                }
                if showGoal {
                    details([goal.objective,goal.outline,goal.detail == goal.outline ? "" : goal.detail])
                } else if goal.blocked {
                    Text(verbatim:goal.detail).foregroundStyle(.orange).lineLimit(2)
                }
            }
            if let plan = box.plan {
                HStack {
                    Button { showPlan.toggle() } label: {
                        Label(plan.active ? (plan.needsAnswer ? "只读规划 · 待澄清" : "只读规划") : "已保存计划",
                              systemImage:"list.bullet.clipboard")
                            .bold().frame(maxWidth:.infinity,alignment:.leading)
                    }.accessibilityIdentifier("chat-plan-expand")
                    Button(plan.active ? "退出" : "恢复") {
                        app.manageWorkflow(.plan,plan.active ? "exit" : "resume")
                    }.disabled(app.busy).accessibilityIdentifier("chat-plan-toggle")
                    if plan.canStart {
                        Button("开始执行") { app.manageWorkflow(.plan,"start") }
                            .disabled(app.busy).accessibilityIdentifier("chat-plan-start")
                    }
                }
                if showPlan {
                    details([plan.subject,plan.text.isEmpty ? "输入任务后将先调研、澄清并列出计划。规划期间不会修改项目。" : plan.text])
                    Button("清除计划",role:.destructive) { app.manageWorkflow(.plan,"clear") }.disabled(app.busy)
                }
            }
        }
        .font(.caption).buttonStyle(.borderless)
        .padding(.horizontal,12).padding(.vertical,6)
        .background(surface,in:RoundedRectangle(cornerRadius:14))
        .padding(.horizontal,10)
        .confirmationDialog("清除目标及其恢复记录？已有改动和可见历史会保留。",isPresented:$removeGoal,titleVisibility:.visible) {
            Button("清除目标",role:.destructive) { app.manageWorkflow(.goal,"clear") }
        }
    }

    private func details(_ parts: [String]) -> some View {
        ScrollView {
            Text(verbatim:parts.filter { !$0.isEmpty }.joined(separator:"\n\n"))
                .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
        }.frame(maxHeight:145)
    }
}
