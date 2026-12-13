---
name: feedback_subagent_graphql_inline
description: "Sub-agents read Discussions with inline GraphQL"
type: feedback
tier: transferable
---
Sub-agents read Discussions with the inline GraphQL form (-f query='...'). The sandbox hook treats -F query=@file as a mutation and blocks it.

**Why:** Sub-agents were blocked from reading their own Spec.

**How to apply:** Put the inline form in every brief. If an agent is still blocked, save the Discussion to a file and hand over the path.
