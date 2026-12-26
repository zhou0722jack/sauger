import Foundation
import XCTest
@testable import SaugerCore

final class ModelCatalogTests: XCTestCase {
    func testComposerEffortOverridesAreIsolatedAndValidated() throws {
        let name = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:name))
        defer { prefs.removePersistentDomain(forName:name) }
        var options = ModelOptions()
        options.effort = .medium
        func resolved(_ chat:String,_ model:String = "m") -> ReasoningEffort {
            ConversationEffort.resolve(options,chat:chat,model:model,bot:.high,defaults:prefs)
        }
        XCTAssertEqual(resolved("left"),.high)
        ConversationEffort.save(.xhigh,chat:"left",model:"m",defaults:prefs)
        ConversationEffort.save(.low,chat:"right",model:"m",defaults:prefs)
        XCTAssertEqual(resolved("left"),.xhigh)
        XCTAssertEqual(resolved("right"),.low)
        XCTAssertEqual(resolved("left","other"),.high)
        ConversationEffort.save(.automatic,chat:"right",model:"m",defaults:prefs)
        XCTAssertEqual(resolved("right"),.automatic)
        options.supported = [.high,.low]
        XCTAssertEqual(resolved("left"),.automatic)
        XCTAssertEqual(options.choices,[.automatic,.low,.high])
        ConversationEffort.remove(chat:"left",defaults:prefs)
        XCTAssertEqual(resolved("left"),.high)
        XCTAssertEqual(resolved("right"),.automatic)
    }

    func testCompleteListWithPerEndpointCacheAndFallbacks() throws {
        let suite = "Catalog-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { prefs.removePersistentDomain(forName:suite) }
        let address = try Connection.resolve("https://example.org")
        let other = try Connection.resolve("https://example.org/v1/messages")
        let list = (0..<236).map { ModelInfo(id:"demo-\($0)",context:16384,efforts:[.low,.high]) }
        try ModelCatalog.save(list,for:address,defaults:prefs)
        XCTAssertTrue(ModelCatalog.read(other,defaults:prefs).isEmpty)
        let loaded = ModelCatalog.read(address,defaults:prefs)
        XCTAssertEqual(loaded,list)
        let options = ModelCatalog.choices(loaded,current:"demo-1",saved:["manual","demo-10","manual"])
        XCTAssertEqual(options.count,237)
        XCTAssertEqual(options.last?.id,"manual")
        XCTAssertEqual(options[235].id,"demo-235")
        try ModelCatalog.save([],for:address,defaults:prefs)
        XCTAssertEqual(ModelCatalog.read(address,defaults:prefs).count,list.count)
        ModelCatalog.clear(address,defaults:prefs)
        XCTAssertTrue(ModelCatalog.read(address,defaults:prefs).isEmpty)
    }
}
