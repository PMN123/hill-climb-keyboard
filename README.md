# Hill Climb Keyboard

I wanted to play the Mac App Store version of Hill Climb Racing without holding down an on-screen pedal with my mouse. This little Swift menu bar app maps **W** to gas and **S** to brake while the game has focus.

The tricky part is releasing the mouse button. The helper tracks key-down and key-up events, ignores repeats, gives the brake priority and returns to gas if W is still held. It releases input when the window changes, the Mac sleeps or the helper quits.

## Build and check

On macOS with Xcode Command Line Tools installed, run the following from the project directory.

```sh
./build.sh
```

The script builds and locally signs the app, then runs its state and mouse-position checks without controlling any application. To use it, move `build/Hill Climb Keyboard.app` to Applications and open it. macOS requires Accessibility permission for key interception and simulated clicks. Review the [source](HillClimbKeyboard.swift) before granting it. You can revoke access in System Settings under Privacy & Security.

Use the W/S menu to pause or quit. The app assumes the default pedal layout and a single pointer. Repositioning the controls in the game can break the mapping. No game files or artwork are included. This is an independent utility.
