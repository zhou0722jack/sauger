import SwiftUI
import PhotosUI
import PDFKit
import UniformTypeIdentifiers

struct BotItemComment: View {
    @Binding var item: BotItem
    @Binding var issue: String
    @State private var comment = ""
    @State private var drafts = [BotItemAttachment.Draft]()
    @State private var selected = BotItemAttachment.Kind.file
    @State private var shared = false
    @State private var choosing = false
    @State private var photos = false
    @State private var photo: PhotosPickerItem?
    @State private var importing = false
    @State private var preview: ChatAttachment?

    var body: some View {
        Section {
            TextField("添加评论",text:$comment,axis:.vertical)
                .lineLimit(2...8).accessibilityIdentifier("bot-item-comment")
            Menu("添加本机附件",systemImage:"paperclip") {
                Button("截图或照片",systemImage:"photo") { photos = true }
                Button("文件",systemImage:"doc") { choose(.file) }
                Button("报告",systemImage:"doc.richtext") { choose(.report) }
                Button("脱敏日志",systemImage:"text.alignleft") { choose(.log) }
            }.disabled(importing || drafts.count >= ChatAttachment.maxCount)
                .accessibilityIdentifier("bot-item-attach")
            if importing { ProgressView() }
            ForEach(drafts) { draft in
                HStack {
                    Button { preview = draft.file } label: { Text(verbatim:draft.kind.title + " · " + draft.file.name) }
                    Spacer()
                    Button("移除",systemImage:"xmark.circle") { drafts.removeAll { $0.id == draft.id } }
                        .labelStyle(.iconOnly)
                }.buttonStyle(.borderless)
            }
            if !drafts.isEmpty {
                Toggle("转交时允许接手 Bot 的模型读取这些附件",isOn:$shared)
                Text("点附件预览。日志自动遮盖常见凭据，请核对剩余敏感信息。关闭时原文仅供本机查看。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("保存评论") {
                do {
                    item = try BotItems.comment(item,text:comment,attachments:drafts,shareOnHandoff:shared)
                    drafts = []
                    comment = ""
                    shared = false
                } catch { issue = error.localizedDescription }
            }.disabled(importing || (drafts.isEmpty && comment.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty))
            .accessibilityIdentifier("bot-item-post")
        } footer: {
            Text("支持截图、图片、UTF-8 文本和 PDF，每条评论最多 4 项，共 8 MiB。")
        }
        .sheet(item:$preview) { BotAttachmentPreview(file:$0) }
        .photosPicker(isPresented:$photos,selection:$photo,matching:.images)
        .onChange(of:photo) { _,value in
            guard let value else { return }
            photo = nil
            add(.screenshot) {
                guard let image = try await value.loadTransferable(type:ImportedPhoto.self) else { throw Failure("无法读取照片") }
                return image.value
            }
        }
        .fileImporter(isPresented:$choosing,allowedContentTypes:[.data]) { result in
            add(selected) {
                let url = try result.get()
                return try await Task.detached { try AttachmentImport.read(url) }.value
            }
        }
    }

    private func choose(_ kind: BotItemAttachment.Kind) {
        selected = kind
        choosing = true
    }

    private func add(_ kind: BotItemAttachment.Kind, fetch: @escaping () async throws -> ChatAttachment) {
        let original = item.id
        importing = true
        Task {
            defer { importing = false }
            do {
                let file = try await fetch()
                let pages = file.kind == .pdf ? PDFDocument(data:file.data)?.pageCount ?? 0 : 0
                let draft = try BotItemAttachment.Draft(file,as:kind,pages:pages)
                try ChatAttachment.validate(drafts.map(\.file) + [draft.file])
                guard original == item.id else { throw Failure("待办已切换，请重新选择") }
                drafts.append(draft)
                shared = false
            } catch is CancellationError {} catch { issue = error.localizedDescription }
        }
    }
}

struct BotItemFiles: View {
    let itemID: String
    let attachments: [BotItemAttachment]
    @State private var preview: ChatAttachment?
    @State private var error = ""

    var body: some View {
        ForEach(attachments) { ref in
            Button {
                do { preview = try ref.load(itemID:itemID); error = "" }
                catch { self.error = error.localizedDescription }
            } label: {
                Label(ref.kind.title + " · " + ref.name + (ref.shareOnHandoff ? " · 可转交模型" : " · 仅本机"),
                      systemImage:"paperclip")
            }.buttonStyle(.borderless)
        }
        .sheet(item:$preview) { BotAttachmentPreview(file:$0) }
        if !error.isEmpty { Text(verbatim:error).foregroundStyle(.orange) }
    }
}

private struct BotAttachmentPreview: View {
    let file: ChatAttachment
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                switch file.kind {
                case .image:
                    if let image = UIImage(data:file.data) { Image(uiImage:image).resizable().scaledToFit() }
                case .pdf: PDFThumbnailPreview(data:file.data)
                case .text:
                    ScrollView {
                        Text(verbatim:String(decoding:file.data,as:UTF8.self))
                            .font(.body.monospaced()).textSelection(.enabled).padding()
                    }
                }
            }.navigationTitle(file.name).navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { dismiss() } }
        }
    }
}
