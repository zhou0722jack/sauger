import SwiftUI

struct ActionArtifactButton: View {
    let repository: String
    let id: Int
    let name: String
    var digest: String? = nil
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("下载产物", systemImage: "arrow.down.circle")
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $presented) {
            ActionDownloadSheet(repository: repository, source: .artifact(id, name: name, digest: digest))
        }
    }
}

struct ActionLogButton: View {
    let repository: String
    let jobID: Int
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("查看日志", systemImage: "doc.text.magnifyingglass")
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $presented) {
            ActionDownloadSheet(repository: repository, source: .log(jobID))
        }
    }
}

private struct ActionDownloadSheet: View {
    let repository: String
    let source: ActionDownload
    @Environment(\.dismiss) private var dismiss
    @State private var file: URL?
    @State private var log = ""
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label("下载失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("重新下载") { self.failure = nil; attempt += 1 }
                    }
                } else if let file {
                    switch source {
                    case .log:
                        ScrollView {
                            Text(verbatim: log)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .toolbar {
                            ShareLink(item: file) { Label("导出完整日志", systemImage: "square.and.arrow.up") }
                        }
                    case .artifact(_, _, let digest):
                        VStack(spacing: 16) {
                            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
                            Text(verbatim: file.lastPathComponent).font(.headline)
                            Text(digest == nil ? "GitHub 未提供校验值" : "SHA-256 校验通过")
                            ShareLink(item: file) { Label("导出文件", systemImage: "square.and.arrow.up") }
                                .buttonStyle(.borderedProminent)
                            Text("选择“存储到‘文件’”以保留副本。关闭页面后会删除临时文件。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }.padding().multilineTextAlignment(.center)
                    }
                } else {
                    ProgressView("正在下载…")
                }
            }
            .navigationTitle("GitHub Actions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(file == nil && failure == nil ? "取消" : "关闭") { dismiss() }
                }
            }
        }
        .task(id: attempt) {
            do {
                let url = try await source.fetch(repository: repository, token: GitHubAccount.token())
                guard !Task.isCancelled else { cleanUp(url); return }
                if case .log = source {
                    do {
                        let data = try Data(contentsOf: url, options: .mappedIfSafe)
                        let previewSize = 128 * 1024
                        log = (data.count > previewSize ? "仅显示最后 128 KiB，可导出完整日志。\n" : "")
                            + String(decoding: data.suffix(previewSize), as: UTF8.self)
                    } catch {
                        cleanUp(url)
                        throw Failure("无法读取任务日志")
                    }
                }
                file = url
            } catch {
                if !Task.isCancelled { failure = (error as? Failure)?.errorDescription ?? "请检查 GitHub 登录状态" }
            }
        }
        .onDisappear {
            if let file { cleanUp(file); self.file = nil }
        }
    }

    private func cleanUp(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
