import AppKit
import ImageIO
import UniformTypeIdentifiers

enum CLIInput {
    private static let invalid = CLIError(code: "invalid_arguments", message: "Invalid remote input arguments. Run rdp --help.")
    private static let buttons: [String: UInt8] = ["left": 1, "middle": 2, "right": 4]
    private static let modifiers: [String: UInt32] = [
        "shift": 0xffe1, "control": 0xffe3, "command": 0xffe7, "option": 0xffe9
    ]
    private static let keys: [String: UInt32] = [
        "return": 0xff0d, "enter": 0xff0d, "tab": 0xff09, "backspace": 0xff08,
        "escape": 0xff1b, "space": 0x20, "delete": 0xffff, "home": 0xff50,
        "end": 0xff57, "pageup": 0xff55, "pagedown": 0xff56,
        "left": 0xff51, "up": 0xff52, "right": 0xff53, "down": 0xff54
    ]

    static func packet(for request: CLIRequest, frame: DesktopFrame) throws -> Data {
        switch request.command {
        case .click, .scroll:
            guard let x = request.x, let y = request.y, Int(x) < frame.width, Int(y) < frame.height else {
                throw CLIError(code: "outside_frame", message: "Use pixel coordinates within the current frame.")
            }
            if request.command == .click {
                guard let mask = buttons[request.value ?? "left"] else { throw invalid }
                return pointerMessage(mask, x: x, y: y) + pointerMessage(0, x: x, y: y)
            }
            guard let count = request.steps, (-32...32).contains(count), count != 0 else { throw invalid }
            let step = pointerMessage(count > 0 ? 8 : 16, x: x, y: y) + pointerMessage(0, x: x, y: y)
            var packet = Data()
            for _ in 0..<abs(count) { packet.append(step) }
            return packet
        case .text:
            guard let text = request.value, !text.isEmpty, text.utf8.count <= CLIInbox.textLimit,
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw CLIError(code: "invalid_arguments", message: "Provide printable UTF-8 text. Send Return or Tab separately with rdp key.")
            }
            let symbols = RemoteDisplay.textSymbols(text)
            var packet = Data()
            for symbol in symbols {
                packet.append(keyMessage(symbol, down: true))
                packet.append(keyMessage(symbol, down: false))
            }
            guard !packet.isEmpty else { throw invalid }
            return packet
        case .key:
            guard let key = request.value, let symbol = keysym(key) else { throw invalid }
            let names = request.modifiers ?? []
            let held = names.compactMap { modifiers[$0.lowercased()] }
            guard held.count == names.count, Set(held).count == held.count else { throw invalid }
            var packet = Data()
            for code in held { packet.append(keyMessage(code, down: true)) }
            packet.append(keyMessage(symbol, down: true))
            packet.append(keyMessage(symbol, down: false))
            for code in held.reversed() { packet.append(keyMessage(code, down: false)) }
            return packet
        default: throw invalid
        }
    }

    private static func keysym(_ name: String) -> UInt32? {
        let lower = name.lowercased()
        if let key = keys[lower] { return key }
        if lower.hasPrefix("f"), let number = UInt32(lower.dropFirst()), (1...12).contains(number) {
            return 0xffbd + number
        }
        return name.unicodeScalars.count == 1 ? RemoteDisplay.textSymbols(name).first : nil
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CLIError(code: "screenshot_unavailable", message: "Could not create a PNG image.")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), data.length <= 32 * 1024 * 1024 else {
            throw CLIError(code: "screenshot_unavailable", message: "Could not encode the frame within the 32 MiB PNG limit.")
        }
        return data as Data
    }
}
