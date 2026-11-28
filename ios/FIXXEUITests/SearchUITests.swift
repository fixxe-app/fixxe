import XCTest

/// Окно «Добавить валюту» ищет по словарю (CurrencySearch): страна с подсказкой
/// «почему нашлась», неверная раскладка, названия криптовалют. Сам алгоритм —
/// в CurrencySearchTests на общих случаях; здесь — что окно им пользуется.
final class SearchUITests: XCTestCase {

    private func open(_ query: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-screen-currencies", "EUR,USD", "-screen-add", "-screen-query", query]
        app.launch()
        return app
    }
    /// код первой строки списка
    private func firstRow(_ app: XCUIApplication) -> String {
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'add-'")).firstMatch
        _ = row.waitForExistence(timeout: 20)
        return String(row.identifier.dropFirst(4))
    }

    func testCountryWithHint() {
        let app = open("srb")
        XCTAssertEqual(firstRow(app), "RSD")
        XCTAssertTrue(app.staticTexts["Serbia → RSD"].waitForExistence(timeout: 5), "нет подсказки «Serbia → RSD»")
    }

    func testWrongKeyboardLayout() {
        XCTAssertEqual(firstRow(open("кги")), "RUB", "«кги» — это «rub» в русской раскладке")
    }

    func testCryptoName() {
        let app = open("bitcoin")
        XCTAssertEqual(firstRow(app), "BTC")
        XCTAssertTrue(app.staticTexts["Bitcoin"].waitForExistence(timeout: 5), "у BTC нет названия")
    }
}
