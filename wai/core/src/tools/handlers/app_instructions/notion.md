## Notion

A Notion doc is a stack of **blocks**. A block can be *selected* (whole block) or *being edited* (cursor inside). Check which one you are in before typing — that is where most mistakes come from.
- Selected block → `press_key "Return"` to start editing its contents.
- Editing → typing inserts text at the cursor.

### Writing a document
1. New page: the title shows the placeholder "New page". `click` the text element inside the heading, `type_text` the title, then `press_key "Return"` to move into the body.
2. Insert **one line at a time**, `press_key "Return"` between lines. Don't push a whole multi-line document through one `type_text`.
3. Format with Markdown syntax as you type. Two Notion-specific deviations: `>` makes a **toggle**, `|` makes a **block quote**.

### Lists
- `Return` at the end of a list item creates the next item with its bullet already there — type only the content, never re-type the marker.
- `Return` on an empty item ends the list.

### Placeholders
Empty elements show placeholder text: "New page" (title), "List", "To-do", "Write, …". Typing replaces it. **Never select-and-delete a placeholder** — there is nothing there to delete and you will remove the real block.

### Selection and navigation
- `super+a` depends on where the cursor is: inside a non-empty block it selects that block's content; pressing it again (or once inside an empty block) selects every block in the document.
- Jump to a block: `super+a` twice to select the whole document, then `click` the block once.
- Top/bottom: focus the document text area, `super+a` twice, `press_key "Up"` / `"Down"`, then `Return` to edit that block.
- `super+f`, type the term, `Escape` — leaves the cursor on the match.

### Code and quote blocks
`Return` inside a **code** block adds a line within it; `shift+Return` escapes it. Quote blocks are the reverse: `Return` leaves, `shift+Return` stays inside.

### Anti-patterns
- Typing before checking whether the block is selected or being edited.
- Re-typing bullet markers Notion already inserted.
- Deleting placeholder text.
