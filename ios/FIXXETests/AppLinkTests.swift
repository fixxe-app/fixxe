import XCTest
@testable import FIXXE

final class AppLinkTests: XCTestCase {
    func testWidgetLink() {
        XCTAssertEqual(AppLink(URL(string: "fixxe://widget")!), .widget)
        XCTAssertEqual(AppLink(URL(string: "FIXXE://Widget/")!), .widget)
        XCTAssertNil(AppLink(URL(string: "fixxe://other")!))
        XCTAssertNil(AppLink(URL(string: "https://widget")!))
    }

    /// Ссылка события в App Store ведёт в приложение, только пока схема объявлена в Info.plist
    func testSchemeIsRegistered() {
        let types = Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        XCTAssertTrue(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.contains("fixxe"))
    }

    func testHelpTextInEveryLanguage() {
        let was = L10n.override; defer { L10n.override = was }
        for (tag, _) in CurrencyData.languages {
            L10n.override = tag
            XCTAssertTrue(L10n.t("widget_howto").contains("FIXXE"), tag)
        }
    }
}
