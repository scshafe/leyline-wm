import Foundation
import LeylineModel

/// @canonical input_preferences -- translate physical keys into the same
/// immutable routes used by the FSM. A tap reads one consistent word per event.
struct InputPreferences: Equatable, Sendable {
    static let roles = ["Left", "Down", "Up", "Right", "Toggle Space", "Move", "Resize", "Swap", "Drop", "Rotate", "Restart"]
    static let defaults = Array("hjklamrsdcr").map(String.init)
    static let alphabet = Array("abcdefghijklmnopqrstuvwxyz").map(String.init)
    static let codes = [0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6]
    static let modifiers: [KeyDecode.Flags] = [[.ctrl,.alt,.shift,.cmd], [.ctrl,.alt,.shift], [.ctrl,.alt,.cmd], [.ctrl,.shift,.cmd]]
    static let names = ["⌃⌥⇧⌘", "⌃⌥⇧", "⌃⌥⌘", "⌃⇧⌘"]
    var keys = defaults
    var modifier = 0
    var tile = true
    var learn = true

    init() {}
    init?(_ object: JSONObject) {
        if let value = object["keys"] {
            guard let array = value.arrayValue, array.count == Self.roles.count else { return nil }
            keys = array.compactMap(\.stringValue)
        }
        if let value = object["modifier"] {
            guard let index = value.intValue, Self.modifiers.indices.contains(Int(index)) else { return nil }
            modifier = Int(index)
        }
        if let value = object["tile"] { guard let flag = value.boolValue else { return nil }; tile = flag }
        if let value = object["learn"] { guard let flag = value.boolValue else { return nil }; learn = flag }
        guard valid else { return nil }
    }

    var valid: Bool {
        keys.count == Self.roles.count && keys.allSatisfy(Self.alphabet.contains)
            && Set(keys.dropLast()).count == keys.count - 1 && Self.modifiers.indices.contains(modifier)
    }
    var fields: JSONObject {
        ["keys": .array(keys.map(JSONValue.string)), "modifier": .int(Int64(modifier)),
         "tile": .bool(tile), "learn": .bool(learn)]
    }

    // Eleven 5-bit US letter indices, two modifier bits and two behavior flags.
    static let tileMask: UInt64 = 1 << 57
    static let learnMask: UInt64 = 1 << 58
    var packed: UInt64 {
        precondition(valid)
        var word = UInt64(modifier) << 55
        for (i, key) in keys.enumerated() { word |= UInt64(Self.alphabet.firstIndex(of: key)!) << (5 * i) }
        if tile { word |= Self.tileMask }
        if learn { word |= Self.learnMask }
        return word
    }
    static func chord(_ word: UInt64, decode: KeyDecode, code: Int, flags: KeyDecode.Flags) -> String? {
        let selected = modifiers[Int(word >> 55 & 3)]
        let restart = flags == [.ctrl,.alt]
        if !restart && flags != selected {
            if flags == modifiers[0] && codes.contains(code) { return nil }
            return decode.chord(keyCode: code, flags: flags)
        }
        guard let letter = codes.firstIndex(of: code) else { return decode.chord(keyCode: code, flags: flags) }
        let slots = restart ? 10..<11 : 0..<10
        guard let index = slots.first(where: { Int(word >> (5 * $0) & 31) == letter }) else { return nil }
        return (restart ? "ctrl + alt - " : "cmd + ctrl + alt + shift - ") + defaults[index]
    }

    static func snapshot(_ path: String, _ generation: UInt64) -> ResidentSettingsSnapshot {
        let document = PreferenceFile.read(path)
        let valid = document.flatMap { Self($0) } != nil
        return ResidentSettingsSnapshot(spacesEnabled: [:], desiredRunning: true, present: document != nil,
            errorCode: valid ? nil : "PREFERENCES.INVALID", generation: generation,
            configuration: document.map(JSONValue.object))
    }
}

enum PreferenceFile {
    static func read(_ path: String) -> JSONObject? {
        let result = ResidentSettingsStore.loadObject(path: path, maximumBytes: 65536, codes: ("stat","read","invalid"))
        return result.errorCode == nil ? result.object ?? [:] : nil
    }

    static func save(_ fields: JSONObject, over prior: JSONObject, at path: String) throws {
        let bytes = Data((JSONValue.object(fields).canonical() + "\n").utf8)
        guard bytes.count <= 65536, read(path) == prior else { throw CocoaError(.fileWriteFileExists) }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".preferences-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: staging.path, contents: bytes, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: staging) }
        guard read(path) == prior, rename(staging.path, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
