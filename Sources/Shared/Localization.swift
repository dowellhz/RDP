import Foundation

func localized(_ key: String, _ arguments: String...) -> String {
    let template = Bundle.main.localizedString(forKey: key, value: key, table: nil)
    return arguments.isEmpty ? template : String(format: template, locale: .current, arguments: arguments)
}
