import SwiftUI
import UIKit

@MainActor
struct CodeEditor: View {
    let path: String
    @Binding var text: String
    var projectKey: String? = nil
    var botID: String? = nil

    var body: some View {
        EditorPane(path:path,text:$text,projectKey:projectKey,botID:botID).id(path)
    }
}

@MainActor
private struct EditorPane: View {
    let path: String
    @Binding var text: String
    let projectKey: String?
    let botID: String?
    @StateObject private var editor = EditorController()

    private var resolvedLanguage: SourceSyntax.Resolved {
        SourceSyntax.resolve(path: path, projectKey: projectKey, botID: botID)
    }

    var body: some View {
        VStack(spacing:0) {
            SourceTextView(path:path,text:$text,resolved:resolvedLanguage,editor:editor)
            Divider()
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:2) {
                    Text(editor.limited ? "大文件 · 暂停高亮" : resolvedLanguage.displayName)
                        .foregroundStyle(muted)
                    Text(editor.location).monospacedDigit()
                        .accessibilityIdentifier("editor-location")
                }.font(.caption).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength:0)
                action("减少缩进","decrease.indent","editor-outdent") { editor.indent(removing:true) }
                action("增加缩进","increase.indent","editor-indent") { editor.indent(removing:false) }
                action("收起键盘","keyboard.chevron.compact.down","editor-keyboard") {
                    editor.view?.resignFirstResponder()
                }
            }
            .padding(.horizontal,10)
            .background(surface)
        }.background(ink)
    }

    private func action(_ title: String, _ symbol: String, _ id: String,
                        perform: @escaping () -> Void) -> some View {
        Button(action:perform) {
            Image(systemName:symbol).frame(width:44,height:44).contentShape(Rectangle())
        }.accessibilityLabel(title).accessibilityIdentifier(id)
    }
}

@MainActor
private struct SourceTextView: UIViewRepresentable {
    let path: String
    @Binding var text: String
    let resolved: SourceSyntax.Resolved
    let editor: EditorController

    func makeCoordinator() -> EditorController { editor }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.font = UIFontMetrics(forTextStyle:.callout)
            .scaledFont(for:.monospacedSystemFont(ofSize:15,weight:.regular))
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.tintColor = UIColor(mint)
        view.textContainerInset = UIEdgeInsets(top:12,left:9,bottom:36,right:9)
        view.alwaysBounceVertical = true
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardDismissMode = .interactive
        view.isFindInteractionEnabled = true
        view.accessibilityLabel = "代码编辑器，" + path
        view.accessibilityIdentifier = "code-editor"
        editor.syntax = resolved
        editor.view = view
        view.delegate = editor
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if editor.syntax != resolved {
            editor.syntax = resolved
        }
        editor.update(binding:$text)
    }

    static func dismantleUIView(_ view: UITextView, coordinator: EditorController) {
        coordinator.stop()
        view.delegate = nil
    }
}

@MainActor
private final class EditorController: NSObject, ObservableObject, UITextViewDelegate {
    weak var view: UITextView?
    var syntax: SourceSyntax.Resolved = .builtin(.plain)
    @Published var location = "行 1 · 列 1"
    @Published var limited = false
    private var binding: Binding<String>?
    private var coloring: Task<Void,Never>?
    private var tracking: Task<Void,Never>?
    private var updating = false
    private var replacing = false

    func stop() {
        coloring?.cancel()
        tracking?.cancel()
        binding = nil
    }

    // Only a new file or a deliberate change outside UIKit should replace the
    // document. Replacing it during input erases marked text and the undo stack.
    func update(binding: Binding<String>) {
        self.binding = binding
        guard let view, view.markedTextRange == nil,
              !view.text.utf8.elementsEqual(binding.wrappedValue.utf8) else { return }
        updating = true
        let selection = view.selectedRange
        view.text = binding.wrappedValue
        view.selectedRange = NSRange(location:min(selection.location,view.textStorage.length),length:0)
        updating = false
        refresh(view)
    }

    func textViewDidChange(_ view: UITextView) {
        guard !updating else { return }
        // Keep each tab's own binding current, including Chinese IME composition.
        binding?.wrappedValue = view.text
        refresh(view)
    }

    func textViewDidChangeSelection(_ view: UITextView) {
        guard !updating else { return }
        track(view)
    }

    private func track(_ view: UITextView) {
        tracking?.cancel()
        let offset = view.selectedRange.location
        guard offset <= view.textStorage.length else { return }
        let source = view.text ?? ""
        tracking = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(60)) } catch { return }
            let position = await Task.detached(priority:.userInitiated) {
                SourceCursor.position(in:source,offset:offset)
            }.value
            guard !Task.isCancelled else { return }
            self?.location = "行 \(position.line) · 列 \(position.column)"
        }
    }

    private func refresh(_ view: UITextView) {
        track(view)
        coloring?.cancel()
        guard view.markedTextRange == nil else { return }
        let source = view.text ?? ""
        let language = syntax
        coloring = Task { [weak self, weak view] in
            do { try await Task.sleep(for:.milliseconds(140)) } catch { return }
            let spans = await Task.detached(priority:.userInitiated) {
                language.highlights(source)
            }.value
            guard !Task.isCancelled, let self, let view, view.markedTextRange == nil,
                  view.text.utf8.elementsEqual(source.utf8) else { return }
            self.limited = spans == nil
            self.updating = true
            defer { self.updating = false }
            // Edit color attributes only, leaving selection, scroll and undo intact.
            let storage = view.textStorage
            storage.beginEditing()
            storage.addAttribute(.foregroundColor,value:UIColor.label,
                                 range:NSRange(location:0,length:storage.length))
            for span in spans ?? [] {
                let color: UIColor
                switch span.kind {
                case .keyword: color = .systemPink
                case .comment: color = .secondaryLabel
                case .string: color = UIColor(mint)
                case .number: color = .systemBrown
                case .symbol: color = .systemBlue
                }
                storage.addAttribute(.foregroundColor,value:color,range:span.range)
            }
            storage.endEditing()
        }
    }

    func textView(_ view: UITextView, shouldChangeTextIn range: NSRange,
                  replacementText value: String) -> Bool {
        guard !replacing, !updating, view.markedTextRange == nil, range == view.selectedRange else { return true }
        if value == "\t" {
            indent(removing:false)
            return false
        }
        guard value == "\n", range.length == 0, range.location <= view.textStorage.length else { return true }
        let replacement = SourceCursor.newline(in:view.text as NSString,offset:range.location,syntax:syntax.cursorSyntax)
        guard replacement != value else { return true }
        replacing = true
        defer { replacing = false }
        view.insertText(replacement)
        return false
    }

    func indent(removing: Bool) {
        guard let view, view.markedTextRange == nil,
              let edit = SourceCursor.indent(view.text as NSString,selection:view.selectedRange,removing:removing)
        else { return }
        replacing = true
        defer { replacing = false }
        view.selectedRange = edit.range
        view.insertText(edit.replacement)
        view.selectedRange = edit.selection
        view.scrollRangeToVisible(edit.selection)
    }
}
