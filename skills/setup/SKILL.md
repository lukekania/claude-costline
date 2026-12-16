---
description: Install the costline status line into ~/.claude/settings.json. Run once after installing the plugin, and again after a plugin update.
disable-model-invocation: true
argument-hint: "[--ascii] [--force] [--no-backfill]"
---

Run this command exactly once and show the user its output:

```sh
"${CLAUDE_PLUGIN_ROOT}/install.sh" $ARGUMENTS
```

It copies the scripts to `~/.claude/costline`, backs up `~/.claude/settings.json`, then sets
`statusLine` and a `SessionEnd` hook.

If it exits because another status line is already configured, do not retry with `--force`
yourself: tell the user which status line it found and that `/costline:setup --force` replaces it.
