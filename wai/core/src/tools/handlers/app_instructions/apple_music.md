## Apple Music (音乐)

**Playback control / now-playing / volume / library playback → use the `computer` tool, NOT osascript.** Observe the Music accessibility tree, locate controls or library rows semantically, perform the action, then read the UI once to verify the resulting playback state or value. `osascript tell application "Music"` is blocked for the background helper.

**Catalog search → use the URL scheme, NOT the in-app search field.** To search the Apple Music catalog, run in the shell (no TCC needed, opens in the background):

```
open -g "music://music.apple.com/cn/search?term=<percent-encoded query>"
```

e.g. `open -g "music://music.apple.com/cn/search?term=%E8%B7%A8%E6%97%B6%E4%BB%A3%20%E5%91%A8%E6%9D%B0%E4%BC%A6"` for 「跨时代 周杰伦」. Music navigates straight to the results page (proven 2026-06-12). Percent-encode the query (spaces → `%20`); keep `cn` (the store follows the account anyway).

**Why not the search field:** driving the in-app search box from the background is unreliable — `set_value` echoes the text back fine, `press_key "Return"` reports success via AXConfirm, the 搜索 button AXPresses fine, **and yet the search never commits** (the field just defocuses; results never load). If you find yourself re-clicking the search field or the 搜索 button a second time, STOP — switch to the URL scheme above.

**Then pick and play the song from the results page:**

1. `get_app_state app="Music"` and **wait for results to load** (network-backed — the first one or two reads may still be spinning; repeated `get_app_state` here is fine). Find the **歌曲 / Songs** section (a row whose subtitle is the artist), or the song tile under **最佳结果 / Top Result**.
2. **Double-click that song row to play it**: `click` it with `click_count: 2` by `element_index`. (If the row exposes AXOpen this is delivered semantically; otherwise as a real mouse double-click.)
3. `get_app_state` to confirm: the transport reads **暂停 / Pause** and the now-playing area shows the track → **done, STOP.** If playback did NOT start after one retry, fall back to: single `click` the row (selects it), then `press_key "Return"` (plays the selection).

Budget ~10 `computer` calls; don't `get_app_state` after every micro-action. If playback hasn't started, re-check which row is the song and double-click it again (the row, not an album/artist/playlist). **Only if you genuinely can't make progress** — results never load, or two solid double-click attempts on the right row don't start playback — stop and tell the user what you see (offer: open the song page and they tap play). **Do NOT switch to a browser / YouTube / any other app to play it** — that is not what was asked; the user wants it in Music. Don't fall back to osascript catalog tricks (there are none). Confirm success from the AX tree: transport = 暂停/Pause and the now-playing area is populated.

Notes: queue instead of play via the row's ⋯ / right-click. The `filterField` only filters the current view — it does not search the catalog.
