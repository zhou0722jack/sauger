import ActivityKit
import Foundation

struct SkyPhoneAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let voice: Bool
        let control: Bool
        let status: String
        let note: String?
        let preview: String?
        let unread: Bool
        let help: Bool
        let link: URL?
    }
}
