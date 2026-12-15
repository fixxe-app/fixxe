import Foundation

/// Ссылки в приложение: fixxe://widget — подсказка, как добавить виджет
/// (её открывает кнопка события в App Store, tools/app-event.py).
enum AppLink: Equatable {
    case widget

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "fixxe", url.host?.lowercased() == "widget" else { return nil }
        self = .widget
    }
}
