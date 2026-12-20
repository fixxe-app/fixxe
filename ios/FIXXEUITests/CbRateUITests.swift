import XCTest

/// Курс центробанка в приложении: строка статуса называет банк и дату, строка
/// валюты показывает курс так, как его публикует банк. Сам разбор источников —
/// в CbRatesTests на общих случаях; здесь — что экран им пользуется.
final class CbRateUITests: XCTestCase {

    func testSerbianNationalBankRates() {
        let app = XCUIApplication()
        app.launchArguments += ["-screen-currencies", "RSD,EUR,USD", "-source", "7", "-cb_bank", "nbs"]
        app.launch()
        let status = app.buttons["rates-info"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        let named = NSPredicate(format: "label CONTAINS 'NBS'")
        expectation(for: named, evaluatedWith: status)
        waitForExpectations(timeout: 30)
        // «1 USD = 108.1902 RSD»: к динару, единицами и знаками банка
        let usd = app.descendants(matching: .any)["rate-USD"]
        XCTAssertTrue(usd.waitForExistence(timeout: 10))
        XCTAssertNotNil(usd.label.range(of: #"^1 USD = \d+(\.\d{0,3}[1-9])? RSD$"#, options: .regularExpression),
                        "строка USD: «\(usd.label)»")
    }
}
