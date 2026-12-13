## Clock

Tasks you can do here: add/remove World Clock cities · start, pause, resume, cancel a timer · start, stop, lap, reset a stopwatch · add, edit, remove, enable, disable alarms.
Switch sections with the toolbar tabs: "World Clock", "Timer", "Stopwatch", "Alarm". Always land on the right tab first.

### Timer
1. Read the current timer state before anything else. If it is **Running** or **Paused**, do NOT overwrite it — tell the user a timer is already going and offer to cancel it first.
2. Convert the requested duration into hours / minutes / seconds, each in range (h 0–23, m 0–59, s 0–59): "90 seconds" → 0:1:30, "3600 seconds" → 1:0:0.
3. **Reject anything over 23:59:59** — the app cannot express it. Say so instead of clamping.
4. Find the container with identifier `TimePicker`; its three slider children are hours, minutes, seconds, in that order.
5. For each field: `click` it to focus, then enter the digits with `press_key`, **one keypress per digit** (`"1"`, then `"3"`, then `"0"`). `Up` / `Down` step the value by one.
6. **Never `type_text` or `set_value` on a TimePicker slider.** Its AXValue is a localized string ("0小时"), so both verbs append to that string and still report success — a measured run left the field reading “0小时1” and needed a dozen extra calls to recover.
7. `click` the "Start" button, then `get_app_state` to confirm it is counting down.

### Stopwatch
- The StartStopButton's own label IS the state: "Start" = stopped, "Stop" = running.
- Asked to start one that is already running → say so and offer to reset or stop; don't blind-click.

### World Clock
1. Determine the existing clocks from the container elements that have a single text child. **Ignore anything listed under the "world map" heading** — it does not update when a clock is removed, so it will make you believe a city is still there.
2. Not present yet → `click` the "Add a clock" menu button in the toolbar.
3. In the sheet: `set_value` the search field, then `click` the city's text row — that adds it and closes the sheet.

### Alarm
1. `click` the "Add an alarm" menu button in the toolbar.
2. In the sheet: `set_value` the date-time area **matching its current value's format**. Ignore the AM/PM radio buttons — setting the date-time area updates them.
3. Repeat days are seven toggle buttons labelled S M T W T F S (Sunday first); on = repeats that day. Label, sound and snooze have their own elements.
4. `click` "Save". Nothing exists until Save.

### Anti-patterns
- `type_text` / `set_value` on a TimePicker field — the single most expensive mistake here.
- Feeding one field more than 2 digits.
- Trusting the "world map" list for what clocks exist.
- Acting on a timer/stopwatch without reading its state first.
