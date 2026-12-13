## Slack
- **Slack routes typed text into the message composer whenever no text field is focused.** Before `type_text` — and above all before `press_key "Return"` — confirm from the tree which field actually has focus. A stray Return posts a real message to real people; it cannot be taken back.
- Sending a message counts as an irreversible action: say what you are about to post and to which channel, and only proceed once the user agrees.
- If Slack's AX text looks stale or contradictory (Electron app), trust the **screenshot** as the source of truth and re-run `get_app_state` before acting.
