import SwiftUI

/// A folder contains references, never the identities or their conversations.
struct BotHubCatalog: Codable, Equatable {
    struct Group: Identifiable {
        let id: String
        let title: String
        let bots: [BotIdentity]
    }

    var names = [String]()
    var assignment = [String:String]()
    var pinned = Set<String>()
    private static let key = "hub-folders"

    static func load(store:BotStore = .shared) throws -> Self {
        try store.load(key,as:Self.self) ?? Self()
    }

    func save(store:BotStore = .shared) throws {
        try store.save(self,for:Self.key)
    }

    func sections(_ bots:[BotIdentity]) -> [Group] {
        var groups = [Group]()
        let favorites = bots.filter { pinned.contains($0.id) }
        if !favorites.isEmpty {
            groups.append(Group(id:"pinned",title:"已置顶",bots:favorites))
        }
        let byFolder = Dictionary(grouping:bots.filter { !pinned.contains($0.id) }) { bot in
            assignment[bot.id].flatMap { names.contains($0) ? $0 : nil } ?? ""
        }
        for folder in names + [""] {
            if let rows = byFolder[folder] {
                groups.append(Group(id:"folder-" + folder,title:folder.isEmpty ? "我的 Bot" : folder,bots:rows))
            }
        }
        return groups
    }

    mutating func forget(_ id:String) {
        assignment[id] = nil
        pinned.remove(id)
    }

    mutating func togglePin(_ id:String) {
        if pinned.contains(id) { pinned.remove(id) } else { pinned.insert(id) }
    }

    mutating func setName(_ raw:String, replacing old:String?) throws {
        let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 48,
              value.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw Failure("请输入 1 至 48 个字符的文件夹名称。")
        }
        guard !names.contains(where:{ $0 != old && $0.localizedCaseInsensitiveCompare(value) == .orderedSame }) else {
            throw Failure("同名文件夹已存在。")
        }
        if let old, let i = names.firstIndex(of:old) {
            names[i] = value
            assignment = assignment.mapValues { $0 == old ? value : $0 }
        } else {
            names.append(value)
        }
    }

    mutating func removeFolder(_ name:String) {
        names.removeAll { $0 == name }
        assignment = assignment.filter { $0.value != name }
    }
}

@MainActor
struct BotFolderSettings: View {
    @Binding var catalog: BotHubCatalog
    @State private var editing: String?
    @State private var name = ""
    @State private var naming = false
    @State private var deleting: String?
    @State private var issue = ""

    var body: some View {
        List {
            Section {
                Button("新建文件夹",systemImage:"folder.badge.plus") {
                    editing = nil
                    name = ""
                    naming = true
                }.accessibilityIdentifier("bot-folder-add")
                ForEach(catalog.names,id:\.self) { folder in
                    HStack {
                        Label(folder,systemImage:"folder")
                        Spacer()
                        Text(String(catalog.assignment.values.filter { $0 == folder }.count))
                            .foregroundStyle(.secondary).monospacedDigit()
                        Menu {
                            Button("重命名",systemImage:"pencil") {
                                editing = folder
                                name = folder
                                naming = true
                            }
                            Button("删除文件夹",systemImage:"trash",role:.destructive) { deleting = folder }
                        } label: {
                            Image(systemName:"ellipsis").frame(width:44,height:44)
                        }.accessibilityLabel("管理 " + folder)
                    }
                }
            } footer: {
                Text("在 Bot 列表中长按头像或名称来移动。删除文件夹会将成员移回列表，保留所有会话。")
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red) }
        }
        .navigationTitle("管理文件夹")
        .navigationBarTitleDisplayMode(.inline)
        .alert(editing == nil ? "新建文件夹" : "重命名文件夹",isPresented:$naming) {
            TextField("文件夹名称",text:$name)
            Button("取消",role:.cancel) {}
            Button("保存") { update { try $0.setName(name,replacing:editing) } }
        }
        .alert("删除文件夹？",isPresented:Binding(get:{ deleting != nil },set:{ if !$0 { deleting = nil } }),
               presenting:deleting) { folder in
            Button("取消",role:.cancel) {}
            Button("删除文件夹",role:.destructive) { update { $0.removeFolder(folder) } }
        } message: { folder in
            Text("将移除“\(folder)”的分组，保留 Bot 和会话。")
        }
    }

    private func update(_ change:(inout BotHubCatalog) throws -> Void) {
        do {
            var next = catalog
            try change(&next)
            try next.save()
            catalog = next
            issue = ""
        } catch { issue = error.localizedDescription }
    }
}
