import Foundation
import XCTest
@testable import SaugerCore

final class ModelCatalogTests: XCTestCase {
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
