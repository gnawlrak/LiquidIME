import CoreGraphics
import Foundation

let keys: [CGKeyCode] = [45, 34, 4, 0, 31] // n i h a o

func tap(_ key: CGKeyCode) {
    CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)?.post(tap: .cghidEventTap)
    usleep(60_000)
    CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)?.post(tap: .cghidEventTap)
    usleep(60_000)
}

for key in keys {
    tap(key)
}
usleep(250_000)
tap(49) // space
