---
name: feedback_briefs_quoted_heredocs
description: "Write briefs with quoted heredocs"
type: feedback
tier: transferable
---
Write brief and prompt files with a quoted heredoc (<<'EOF') or a file-write tool. Fill in variables afterwards with a placeholder and sed.

**Why:** Unquoted heredocs expanded dollar amounts into wrong figures and ran backticked commands in the main checkout, repeatedly.

**How to apply:** Never use an unquoted heredoc for a brief, even for one variable. Check the written file for a known phrase before using it.
