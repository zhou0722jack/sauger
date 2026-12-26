import XCTest
@testable import SaugerCore

final class BotTemplatesTests: XCTestCase {
    func testCatalogIsCompleteAndValid() throws {
        let all = BotTemplates.all
        XCTAssertEqual(all.count,24)
        XCTAssertEqual(Set(all.map(\.id)).count,24)
        XCTAssertEqual(Set(all.map(\.name)).count,24)
        XCTAssertEqual(BotTemplates.Category.allCases.map { category in
            all.filter { $0.category == category }.count
        },[6,4,4,4,2,4])
        for template in all {
            let bot = try template.draft().validated()
            XCTAssertEqual(bot.name,template.name)
            XCTAssertEqual(bot.avatar,template.avatar)
            XCTAssertEqual(bot.model,"")
            XCTAssertEqual(bot.effort,.automatic)
            XCTAssertTrue(bot.purpose.contains(template.purpose))
            XCTAssertTrue(bot.purpose.contains(template.needs))
            XCTAssertFalse(template.example.isEmpty)
            XCTAssertFalse(template.purpose.isEmpty)
            XCTAssertFalse(template.needs.isEmpty)
        }
    }

    func testReuseProducesIndependentDraftsWithoutNameCollisions() throws {
        let template = try XCTUnwrap(BotTemplates.all.first)
        let one = template.draft()
        let two = template.draft(existing:[one])
        let three = try template.draft(existing:[one,two]).validated(among:[one,two])
        XCTAssertEqual(Set([one.id,two.id,three.id]).count,3)
        XCTAssertEqual(three.name,template.name + " 3")
        XCTAssertEqual(one.name,template.name)
    }

    func testSearchIncludesSourcesAndUseCases() {
        XCTAssertEqual(BotTemplates.all.filter { $0.matches("  github    ci 失败  ") }.map(\.id),["ci-failures"])
        XCTAssertTrue(BotTemplates.all.allSatisfy { $0.matches(" ") })
        XCTAssertTrue(BotTemplates.all.contains { $0.matches("工作区 清理") })
        XCTAssertFalse(BotTemplates.all.contains { $0.matches("no-such-template") })
    }
}
