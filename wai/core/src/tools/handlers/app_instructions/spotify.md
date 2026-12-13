## Spotify
- **Search**: focus the search field first (click it), then `set_value` (or `type_text`) the query and `press_key "Return"`. Pressing Return without the search field focused can affect playback instead.
- **Playback is async**: after a play/pause `click`, Spotify may not update immediately. Don't act again right away — call `get_app_state` once more to confirm; it usually took effect.
- Spotify is partly network-backed: search may briefly show "no results". Re-run `get_app_state` before changing course.
