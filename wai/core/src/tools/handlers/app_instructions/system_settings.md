## System Settings (系统设置)

**First choice: don't open Settings at all.** Many settings have a CLI/osascript fast path (appearance, volume, …) — see the "System apps — verified fast paths" block in your base instructions and prefer it. Use this app only when the setting is a toggle/slider with no scripting path.

**Jump straight to a pane — never click through the sidebar.** Use the shell: `open "x-apple.systempreferences:<id>"`. Verified pane ids on this Mac:
- Bluetooth — `com.apple.BluetoothSettings`
- Wi-Fi / Network — `com.apple.Network-Settings.extension`
- Appearance — `com.apple.Appearance-Settings.extension`
- Displays — `com.apple.Displays-Settings.extension`
- Sound — `com.apple.Sound-Settings.extension`
- Notifications — `com.apple.Notifications-Settings.extension`
- Focus / Do Not Disturb — `com.apple.Focus-Settings.extension`
- Wallpaper — `com.apple.Wallpaper-Settings.extension`
- Accessibility — `com.apple.Accessibility-Settings.extension`
- Privacy & Security — `com.apple.settings.PrivacySecurity.extension`
- (root / search box: `open "x-apple.systempreferences:"`)

**Then act on the pane — only if a toggle/slider must change:**
1. `get_app_state` **once** to see the pane. The pane title and its main switch are at the top-right. (Pane transitions animate and repopulate lazily; get_app_state already waits for the pane to settle before reading, so one call is enough — don't poll.)
2. Flip a switch with `set_value` on it (the switch element), or `click` the control by `element_index`. Sliders: `set_value`. Element ids are stable across turns, so a switch you saw stays addressable by the same id.
3. `get_app_state` once to confirm — it returns a `~ changed` diff line for the toggle/slider whose value moved (or "No change" if the action didn't take). Then **STOP**.

Bluetooth on/off, Wi-Fi on/off, and Focus/Do-Not-Disturb have no clean CLI — jump to the pane (ids above) and toggle the switch here. Budget: opening the pane is one `open` call; changing one toggle is ≤3 computer calls. If a control isn't found after one `get_app_state`, say what you see rather than clicking around.
