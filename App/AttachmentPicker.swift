import SwiftUI
import CoreTransferable
import ImageIO
import PDFKit
import PhotosUI
import UniformTypeIdentifiers

enum AttachmentImport {
    static func read(_ url: URL, photo: Bool = false) throws -> ChatAttachment {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let name = photo ? "照片-" + UUID().uuidString.prefix(6) + ".jpg" : url.lastPathComponent
        try ChatAttachment.checkName(name)
        guard !url.pathComponents.contains(where: {
            [".git",".ssh",".aws",".gnupg",".kube",".docker"].contains($0.lowercased())
        }) else { throw Failure("不允许添加内部配置或凭据目录中的文件") }
        let attrs = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentTypeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else {
            throw Failure("请选择普通文件")
        }
        let image = photo || (attrs.contentType?.conforms(to:.image) == true && url.pathExtension.lowercased() != "svg")
        let limit = image ? 24 * 1024 * 1024 : ChatAttachment.maxSize
        guard (attrs.fileSize ?? 0) <= limit else { throw Failure("原图最多 24 MiB，普通文件最多 4 MiB") }
        let reader = try FileHandle(forReadingFrom:url)
        defer { try? reader.close() }
        guard let bytes = try reader.read(upToCount:limit + 1), bytes.count <= limit,
              bytes.count == attrs.fileSize else { throw Failure("无法完整读取附件") }
        if url.pathExtension.lowercased() == "pdf" && !photo {
            guard let provider = CGDataProvider(data:bytes as CFData),
                  let pdf = CGPDFDocument(provider), !pdf.isEncrypted else {
                throw Failure("请选择可读取且未加密的 PDF")
            }
            return try ChatAttachment(name:name,data:bytes,kind:.pdf,pages:pdf.numberOfPages)
        }
        if image {
            // Re-encode only the first frame, applying orientation and removing GPS/EXIF.
            let options: [CFString:Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:2048
            ]
            let compressed = NSMutableData()
            guard let source = CGImageSourceCreateWithData(bytes as CFData,nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary),
                  let target = CGImageDestinationCreateWithData(compressed,UTType.jpeg.identifier as CFString,1,nil)
            else { throw Failure("无法读取图片，请换用 JPG 或 PNG") }
            let output: [CFString:Any] = [kCGImageDestinationLossyCompressionQuality:0.88,
                                        kCGImageDestinationBackgroundColor:CGColor(gray:1,alpha:1)]
            CGImageDestinationAddImage(target,thumbnail,output as CFDictionary)
            guard CGImageDestinationFinalize(target) else { throw Failure("图片转换失败") }
            return try ChatAttachment(name:name,data:compressed as Data,kind:.image)
        }
        return try ChatAttachment(name:name,data:bytes,kind:.text)
    }
}

struct ImportedPhoto: Transferable {
    let value: ChatAttachment
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType:.image) { transfer in
            ImportedPhoto(value:try AttachmentImport.read(transfer.file,photo:true))
        }
    }
}

@MainActor
struct AttachmentPicker: View {
    @EnvironmentObject private var session: Session
    @Binding var attachments: [ChatAttachment]
    var settings: (() -> Void)? = nil
    @State private var showFiles = false
    @State private var showChatSkills = false
    @State private var showPhotos = false
    @State private var photos = [PhotosPickerItem]()
    @State private var importing = false
    @State private var problem: String?
    @State private var target: ChatAttachment.ImportTarget?
    @State private var job: Task<Void,Never>?

    var body: some View {
        Menu {
            if let settings {
                Button("会话设置",systemImage:"slider.horizontal.3",action:settings)
                    .accessibilityIdentifier("chat-controls")
                Divider()
            }
            Button("照片图库",systemImage:"photo") { prepare(); showPhotos = true }.disabled(cannotAttach)
            Button("浏览文件",systemImage:"folder") { prepare(); showFiles = true }.disabled(cannotAttach)
            if session.outbox != nil {
                Button("选择技能",systemImage:"wand.and.stars") { showChatSkills = true }
                Text("普通聊天的草稿和待发送附件暂存于本机，完成或移除后清除。")
            }
            Text("附件本轮可能多次发送，请移除敏感内容。最多 4 项、合计 8 MiB。支持图片、256 KiB 以内的 UTF-8 文本和最多 20 页的 PDF。")
        } label: {
            Group {
                if importing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName:"plus").font(.system(size:16,weight:.medium))
                        .frame(width:34,height:34).background(surface,in:Circle())
                }
            }
            .frame(width:44,height:44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("添加附件").accessibilityIdentifier("attach-file")
        .disabled(importing)
        .sheet(isPresented:$showChatSkills) { ChatSkillPicker().environmentObject(session) }
        .photosPicker(isPresented:$showPhotos,selection:$photos,
                      maxSelectionCount:max(1,ChatAttachment.maxCount - attachments.count),
                      selectionBehavior:.ordered,matching:.images)
        .onChange(of:photos) { _,items in
            guard !items.isEmpty else { return }
            photos = []
            load {
                var files = [ChatAttachment]()
                for item in items {
                    try Task.checkCancellation()
                    guard let photo = try await item.loadTransferable(type:ImportedPhoto.self) else {
                        throw Failure("无法导入照片")
                    }
                    files.append(photo.value)
                }
                return files
            }
        }
        .fileImporter(isPresented:$showFiles,allowedContentTypes:[.data],allowsMultipleSelection:true) { result in
            load {
                let urls = try result.get()
                guard urls.count <= ChatAttachment.maxCount else { throw Failure("每次最多选择 4 个附件") }
                return try await Task.detached(priority:.userInitiated) {
                    try urls.map { try AttachmentImport.read($0) }
                }.value
            }
        }
        .onDisappear { job?.cancel() }
        .alert("添加附件失败",isPresented:Binding(get:{ problem != nil },set:{ if !$0 { problem = nil } })) {
            Button("知道了") { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private var cannotAttach: Bool {
        (session.busy && session.outbox == nil) || session.currentID == nil || session.endpoint.isEmpty || session.model.isEmpty ||
            attachments.count >= ChatAttachment.maxCount
    }

    private var currentTarget: ChatAttachment.ImportTarget {
        .init(scope:session.scope,conversation:session.currentID,draftID:session.attachmentDraftID)
    }

    private func prepare() { target = currentTarget }

    private func load(_ fetch: @escaping () async throws -> [ChatAttachment]) {
        guard !importing, let target else { return }
        importing = true
        job = Task {
            defer { importing = false; job = nil }
            do {
                let files = try await fetch()
                try Task.checkCancellation()
                guard !session.busy || session.outbox != nil else {
                    throw Failure("对话状态已变化，请重新选择文件")
                }
                attachments = try target.append(files,to:attachments,current:currentTarget)
            } catch is CancellationError { }
            catch { problem = (error as? Failure)?.errorDescription ?? "读取失败，请检查格式、大小和文件权限" }
        }
    }
}

struct AttachedFiles: View {
    @Binding var attachments: [ChatAttachment]
    @State private var preview: ChatAttachment?

    var body: some View {
        if !attachments.isEmpty {
            VStack(alignment:.leading,spacing:4) {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack {
                        ForEach(attachments) { file in
                            HStack(spacing:6) {
                                Button { preview = file } label: {
                                    Group {
                                        if file.kind == .image, let picture = UIImage(data:file.data) {
                                            Image(uiImage:picture).resizable().scaledToFill()
                                                .frame(width:56,height:52).clipShape(RoundedRectangle(cornerRadius:10))
                                                .accessibilityLabel(file.name)
                                        } else {
                                            HStack(spacing:6) {
                                                Image(systemName:file.kind == .image ? "photo" : file.kind == .pdf ? "doc.richtext" : "doc.text")
                                                    .foregroundStyle(mint)
                                                VStack(alignment:.leading,spacing:2) {
                                                    Text(verbatim:file.name).font(.caption).lineLimit(1).truncationMode(.middle)
                                                    Text(ByteCountFormatter.string(fromByteCount:Int64(file.size),countStyle:.file))
                                                        .font(.caption2).foregroundStyle(.secondary)
                                                }.frame(maxWidth:135,alignment:.leading)
                                            }
                                            .frame(minHeight:44)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                Button { attachments.removeAll { $0.id == file.id } } label: {
                                    Image(systemName:"xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(width:38,height:44)
                                        .contentShape(Rectangle())
                                }.accessibilityLabel("移除 " + file.name)
                            }.padding(.leading,9).padding(.trailing,3).padding(.vertical,4)
                                .background(surface,in:RoundedRectangle(cornerRadius:10))
                        }
                    }.buttonStyle(.plain)
                }
                .frame(height:61)
            }
            .sheet(item:$preview) { file in
                NavigationStack {
                    Group {
                        switch file.kind {
                        case .image:
                            if let image = UIImage(data:file.data) {
                                Image(uiImage:image).resizable().scaledToFit()
                            }
                        case .text:
                            ScrollView {
                                Text(verbatim:String(decoding:file.data,as:UTF8.self)).font(.body.monospaced())
                                    .textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding()
                            }
                        case .pdf:
                            PDFThumbnailPreview(data:file.data)
                        }
                    }
                    .navigationTitle(file.name).navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { preview = nil } }
                }
            }
        }
    }
}

struct PDFThumbnailPreview: View {
    let data: Data
    var body: some View {
        ScrollView {
            if let document = PDFDocument(data:data) {
                LazyVStack {
                    ForEach(0..<min(20,document.pageCount),id:\.self) { index in
                        if let page = document.page(at:index) {
                            Image(uiImage:page.thumbnail(of:CGSize(width:1000,height:1400),for:.mediaBox))
                                .resizable().scaledToFit()
                        }
                    }
                }
            }
        }
    }
}
