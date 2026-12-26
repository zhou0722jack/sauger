import SwiftUI

struct GitDiffView: View {
    let report: String
    var initialFile: String? = nil
    var initialStaged = false
    @Environment(\.dismiss) private var dismiss
    @State private var diff: SideBySideDiff?
    @State private var selection = 0
    @State private var split = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let diff {
                    if diff.truncated {
                        Label("Git 输出已截断，仅显示部分变更", systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.orange)
                            .padding(10).frame(maxWidth:.infinity).background(Color.orange.opacity(0.09))
                    }
                    if diff.files.indices.contains(selection) {
                        let file = diff.files[selection]
                        filePicker(diff.files, file)
                        headings(file)
                        Divider()
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                if diff.untracked > 0 {
                                    note("另有 \(diff.untracked) 个未跟踪文件，暂存后可对照。", icon: "doc.badge.plus")
                                }
                                ForEach(file.metadata.indices, id: \.self) { index in
                                    note(file.metadata[index], icon: "info.circle")
                                }
                                if file.binary {
                                    note("二进制文件或文件过大，无法逐行对照。", icon: "doc")
                                } else if file.rows.isEmpty && file.metadata.isEmpty {
                                    note("此文件没有可显示的文本差异。", icon: "doc")
                                }
                                ForEach(file.rows.indices, id: \.self) { index in
                                    DiffRow(row: file.rows[index], split: split)
                                }
                            }
                            .textSelection(.enabled)
                        }
                        .id(selection)
                        .accessibilityIdentifier("git-diff-content")
                    } else {
                        ScrollView {
                            ContentUnavailableView {
                                Label("暂无可对照的文本", systemImage: "doc.on.doc")
                            } description: {
                                Text(diff.untracked > 0 ? "未跟踪文件需要先暂存，才能查看新增内容。" : "请确认工作区或暂存区有修改。")
                            }
                            Text(verbatim: diff.status).font(.callout.monospaced()).textSelection(.enabled)
                                .padding().frame(maxWidth:.infinity, alignment:.leading)
                        }
                    }
                } else {
                    ProgressView("正在整理差异…").frame(maxWidth:.infinity, maxHeight:.infinity)
                }
            }
            .background(ink)
            .navigationTitle("Git 差异").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("git-diff-close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(split ? "切换到单栏" : "左右对照",
                           systemImage: split ? "rectangle" : "rectangle.split.2x1") { split.toggle() }
                        .labelStyle(.iconOnly).accessibilityIdentifier("git-diff-layout")
                        .disabled(diff?.files.isEmpty != false)
                }
            }
            .task(id: report) {
                let data = await Task.detached(priority: .userInitiated) { [report] in
                    SideBySideDiff(report: report)
                }.value
                guard !Task.isCancelled else { return }
                selection = data.files.firstIndex { $0.path == initialFile && ($0.stage == .staged) == initialStaged } ?? 0
                diff = data
            }
        }
    }

    private func filePicker(_ files: [SideBySideDiff.File], _ file: SideBySideDiff.File) -> some View {
        HStack(spacing: 6) {
            Menu {
                stageMenu(files, .unstaged)
                stageMenu(files, .staged)
            } label: {
                HStack {
                    VStack(alignment:.leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Text(file.stage.rawValue).foregroundStyle(muted)
                            Text("+\(file.additions)").foregroundStyle(mint)
                            Text("−\(file.deletions)").foregroundStyle(.red)
                        }.font(.caption.monospacedDigit())
                        Text(verbatim: file.path).lineLimit(1).truncationMode(.middle)
                            .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                    }
                    Image(systemName: "chevron.down").font(.caption)
                }
            }.accessibilityIdentifier("git-diff-file")
            Spacer(minLength: 0)
            Button("上一文件", systemImage: "chevron.left") { selection -= 1 }
                .disabled(selection == 0).frame(minWidth: 32,minHeight: 44)
            Text("\(selection + 1)/\(files.count)").font(.caption.monospacedDigit()).foregroundStyle(muted)
            Button("下一文件", systemImage: "chevron.right") { selection += 1 }
                .disabled(selection + 1 == files.count).frame(minWidth: 32,minHeight: 44)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 14).padding(.vertical, 6)
    }

    @ViewBuilder
    private func stageMenu(_ files: [SideBySideDiff.File], _ stage: SideBySideDiff.Stage) -> some View {
        let group = files.filter { $0.stage == stage }
        if !group.isEmpty {
            Section(stage.rawValue) {
                ForEach(group) { file in
                    Button {
                        selection = file.id
                    } label: {
                        if selection == file.id { Label(file.path, systemImage: "checkmark") }
                        else { Text(verbatim: file.path) }
                    }
                }
            }
        }
    }

    private func headings(_ file: SideBySideDiff.File) -> some View {
        let left = file.stage == .staged ? "上次提交" : "暂存区"
        let right = file.stage == .staged ? "暂存区" : "工作区"
        return HStack(spacing: 0) {
            if split {
                Text("−  " + left).frame(maxWidth:.infinity)
                Text("+  " + right).frame(maxWidth:.infinity)
            } else {
                Text(left + "  →  " + right).frame(maxWidth:.infinity)
            }
        }.font(.caption.weight(.medium)).padding(.vertical, 8).background(surface)
    }

    private func note(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.footnote).foregroundStyle(muted).padding(12)
    }
}

private struct DiffRow: View {
    let row: SideBySideDiff.Row
    let split: Bool
    typealias Line = SideBySideDiff.Line

    @ViewBuilder var body: some View {
        switch row {
        case .hunk(let header):
            Text(verbatim:header).font(.caption.monospaced()).foregroundStyle(.cyan)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .frame(maxWidth:.infinity, alignment:.leading).background(Color.cyan.opacity(0.08))
        case .context(let left, let right):
            if split { pair(left, right, changed:false) }
            else { code(right, sign:" ", tint:.secondary, preceding:left.number) }
        case .change(let left, let right):
            if split { pair(left, right, changed:true) }
            else {
                if let left { code(left, sign:"−", tint:.red).background(Color.red.opacity(0.13)) }
                if let right { code(right, sign:"+", tint:mint).background(mint.opacity(0.13)) }
            }
        }
    }

    // Both cells share a single vertical scroll position. Wrapping either
    // cell increases the height of the whole row, keeping line pairs aligned.
    private func pair(_ left: Line?, _ right: Line?, changed: Bool) -> some View {
        HStack(alignment:.top, spacing:0) {
            code(left, sign:changed ? "−" : " ", tint:changed ? .red : .secondary)
            code(right, sign:changed ? "+" : " ", tint:changed ? mint : .secondary)
        }.background {
            HStack(spacing:0) {
                changed && left != nil ? Color.red.opacity(0.13) : Color.clear
                changed && right != nil ? mint.opacity(0.13) : Color.clear
            }
        }.overlay { Rectangle().fill(diffDivider).frame(width:1) }
    }

    private func code(_ line: Line?, sign: String, tint: Color, preceding: Int? = nil) -> some View {
        HStack(alignment:.firstTextBaseline, spacing:3) {
            if let line {
                let numbers = preceding.map { "\($0)  \(line.number)" } ?? String(line.number)
                Text(numbers).font(.caption2.monospacedDigit()).foregroundStyle(muted)
                    .lineLimit(1).frame(minWidth:22,alignment:.trailing).layoutPriority(1)
                Text(sign).foregroundStyle(tint)
                VStack(alignment:.leading, spacing:2) {
                    Text(verbatim: line.text.isEmpty ? " " : line.text)
                        .fixedSize(horizontal:false, vertical:true)
                    if line.noNewline {
                        Text("文件末尾无换行").font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
        }
        .font(.caption.monospaced())
        .padding(.horizontal,5).padding(.vertical,3)
        .frame(minWidth:0,maxWidth:.infinity,alignment:.leading)
    }
}
