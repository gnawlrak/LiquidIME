import AppKit

struct RimeKey {
    let keyCode: Int32
    let mask: Int32
}

enum RimeKeyMapper {
    static func key(for event: NSEvent) -> RimeKey? {
        var mask: Int32 = 0
        if event.modifierFlags.contains(.shift) { mask |= 1 }

        switch event.keyCode {
        case 36, 76: return RimeKey(keyCode: 0xFF0D, mask: mask)
        case 48: return RimeKey(keyCode: 0xFF09, mask: mask)
        case 49: return RimeKey(keyCode: 0x20, mask: mask)
        case 51: return RimeKey(keyCode: 0xFF08, mask: mask)
        case 53: return RimeKey(keyCode: 0xFF1B, mask: mask)
        case 117: return RimeKey(keyCode: 0xFFFF, mask: mask)
        case 123: return RimeKey(keyCode: 0xFF51, mask: mask)
        case 124: return RimeKey(keyCode: 0xFF53, mask: mask)
        case 125: return RimeKey(keyCode: 0xFF54, mask: mask)
        case 126: return RimeKey(keyCode: 0xFF52, mask: mask)
        case 116: return RimeKey(keyCode: 0xFF55, mask: mask)
        case 121: return RimeKey(keyCode: 0xFF56, mask: mask)
        default: break
        }

        guard let characters = event.characters, !characters.isEmpty,
              let scalar = characters.unicodeScalars.first,
              scalar.value < 0x80 else { return nil }

        var value = scalar.value
        if !event.modifierFlags.contains(.shift), value >= 0x41, value <= 0x5A {
            value += 0x20
        }
        return RimeKey(keyCode: Int32(value), mask: 0)
    }
}
