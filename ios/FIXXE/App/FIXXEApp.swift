import SwiftUI

@main
struct FIXXEApp: App {
    @StateObject private var vm = ConverterViewModel()
    @State private var showWidgetHelp = false

    init() {
        // язык для съёмки кадров магазина задаётся аргументом запуска
        if !ScreenshotArgs.lang.isEmpty { L10n.chosenLang = ScreenshotArgs.lang }
        // словарь поиска валют — в фоне, к открытию «Добавить валюту»
        DispatchQueue.global(qos: .utility).async { _ = CurrencySearch.shared }

        // iOS 15: очистка фона List (на iOS 16+ это делает compatHideListBackground)
        if #unavailable(iOS 16.0) {
            UITableView.appearance().backgroundColor = .clear
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(vm: vm)
                // nil — оформление как в системе; .light/.dark — выбор пользователя
                .preferredColorScheme(vm.colorScheme)
                .onOpenURL { url in
                    // виджеты — с iOS 17; раньше ссылка просто открывает приложение
                    if #available(iOS 17.0, *), AppLink(url) == .widget { showWidgetHelp = true }
                }
                .alert(L10n.t("widget_config_title"), isPresented: $showWidgetHelp) {
                    Button(L10n.t("close"), role: .cancel) { }
                } message: {
                    Text(L10n.t("widget_howto"))
                }
        }
    }
}
