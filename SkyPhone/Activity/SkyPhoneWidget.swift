import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SkyPhoneWidget: Widget {
    private func badge(_ state: SkyPhoneAttributes.ContentState) -> some View {
        Image(systemName:state.help ? "exclamationmark.bubble.fill" : state.voice ? "mic.fill" : "iphone")
            .foregroundStyle(state.help ? Color.orange : Color.accentColor)
            .overlay(alignment:.topTrailing) {
                if state.unread { Circle().fill(.cyan).frame(width:7,height:7).offset(x:4,y:-3) }
            }
            .accessibilityLabel(state.unread ? "手机助手有未读回复" : "手机助手")
    }

    private func detail(_ context: ActivityViewContext<SkyPhoneAttributes>) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(context.isStale ? "请返回确认状态" : context.state.status).font(.caption)
            if !context.isStale, let title = context.state.note {
                Text((context.state.unread ? "未读 · " : "") + title).font(.subheadline.bold())
                if let preview = context.state.preview {
                    Text(verbatim:preview).font(.subheadline).lineLimit(3).privacySensitive()
                }
            }
        }
    }
    var body: some WidgetConfiguration {
        ActivityConfiguration(for:SkyPhoneAttributes.self) { context in
            HStack {
                badge(context.state)
                detail(context)
                Spacer()
                Text("Sauger").font(.caption)
            }.padding().widgetURL(context.isStale ? nil : context.state.link)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text("手机助手") }
                DynamicIslandExpandedRegion(.trailing) { badge(context.state) }
                DynamicIslandExpandedRegion(.bottom) { detail(context).frame(maxWidth:.infinity,alignment:.leading) }
            } compactLeading: {
                badge(context.state)
            } compactTrailing: {
                Text(verbatim:context.isStale ? "查看" : String((context.state.preview ?? context.state.note ?? context.state.status).prefix(5)))
                    .lineLimit(1).privacySensitive()
            } minimal: { badge(context.state) }
            .widgetURL(context.isStale ? nil : context.state.link)
        }
    }
}
