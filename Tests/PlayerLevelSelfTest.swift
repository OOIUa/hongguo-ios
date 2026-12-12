// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main
struct PlayerLevelSelfTest {
    static func main() {
        for open in [false, true] {
            var press = PlayerLevelPress(level: 0.5, wasOpen: open)
            press.move(to: -8)
            precondition(!press.dragged && press.level == 0.5)
            precondition(press.keepOpenOnRelease == !open)
            press.hold()
            press.move(to: 4)
            precondition(!press.dragged && press.keepOpenOnRelease == !open)
            press.move(to: -39)
            precondition(press.dragged && press.level == 0.75 && !press.keepOpenOnRelease)
            press.move(to: 31)
            precondition(press.level == 0.25)
        }

        // Dragging immediately can cross either limit. Reversing must respond on the first point.
        var drag = PlayerLevelPress(level: 0.5, wasOpen: false)
        drag.move(to: -78)
        precondition(drag.dragged && !drag.held && !drag.keepOpenOnRelease && drag.level == 1)
        drag.move(to: -340)
        precondition(drag.level == 1 && drag.offset > -4 && drag.offset < 0)
        drag.move(to: -339)
        precondition(drag.level < 1 && drag.offset == 0)
        drag.move(to: 300)
        precondition(drag.level == 0 && drag.offset > 0 && drag.offset < 4)
        drag.move(to: 299)
        precondition(drag.level > 0 && drag.offset == 0)

        precondition(PlayerLevelPress.trackLevel(at: -5, height: 100) == 1)
        precondition(PlayerLevelPress.trackLevel(at: 25, height: 100) == 0.75)
        precondition(PlayerLevelPress.trackLevel(at: 105, height: 100) == 0)
        precondition(PlayerLevelPress.trackLevel(at: 1, height: 0) == 0)
        print("Player level controls passed")
    }
}
