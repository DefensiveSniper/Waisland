## Web Browser (Safari / Chrome / Edge / Arc / Firefox)
- **Just opening a URL**: don't drive the address bar — use the shell instead: `open -g -a "<Browser>" "https://…"` (opens in the background without stealing focus). Driving the UI is only for interacting with page content.
- **Address bar**: click the address/URL field, `set_value` (or `type_text`) the URL, then `press_key "Return"`. `super+l` focuses the address bar in most browsers.
- **Page content**: the accessibility tree includes links, buttons, and fields — act by `element_index`. After navigating, call `get_app_state` again (page content loads async).
- **Scroll** the page with `scroll` (direction + pages, or an element_index).
- New tab: `super+t`; close tab: `super+w`; find: `super+f`.
