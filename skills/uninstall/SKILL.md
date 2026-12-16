---
description: Remove the costline status line and SessionEnd hook from ~/.claude/settings.json. Run before uninstalling the plugin.
disable-model-invocation: true
---

Run this command exactly once and show the user its output:

```sh
"${CLAUDE_PLUGIN_ROOT}/uninstall.sh"
```

It backs up `~/.claude/settings.json`, removes costline's `statusLine` and `SessionEnd` hook, and
deletes `~/.claude/costline`. The cost history in `~/.claude/costs` is kept.
