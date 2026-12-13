# WAI rust
This is the Rust directory for the wai kernel.

## Engineering Style
Keep changes small and direct. Most fixes should touch the narrowest code path that explains the bug, performance issue, dtype issue, model-format issue, or user-facing behavior.
Change the least amount of files possible. A change that touches many files is more likely to be a bad change than a good one unless the broader scope is directly required.
Prefer practical fixes over broad architecture work. Add abstractions only when they remove real repeated logic or match an existing pattern.
Prefer fewer dependencies. Do not add new dependencies to repo unless they are absolutely necessary.
Delete obsolete code aggressively when newer infrastructure makes it useless. Remove dead fallbacks, migration paths, unused options, debug prints, and compatibility branches that are no longer needed. Do not leave dead branches, unreachable code, or functions that are never called. If code is not necessary for the current behavior, remove it.
Revert or disable problematic behavior quickly when it breaks users. It is better to remove a broken feature path than keep a complicated partial fix.
Preserve existing APIs, node names, model-loading behavior, file layout, and workflow compatibility unless the change is explicitly about replacing them.
When compatibility is explicitly out of scope, remove compatibility-only aliases, duplicate nodes, legacy entry points, and preset wrappers instead of retaining parallel ways to perform the same operation.
Code must look hand-written for this repository. Changes that read like generic AI-generated code will be rejected automatically: unnecessary helper layers, vague names, boilerplate comments, defensive branches without a real failure mode, broad rewrites, or code that ignores the local style.