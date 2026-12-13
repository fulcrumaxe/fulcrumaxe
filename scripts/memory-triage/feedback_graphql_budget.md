---
name: feedback_graphql_budget
description: "The code host's GraphQL budget is separate from REST"
type: feedback
tier: transferable
---
The code host's GraphQL API has its own hourly budget, separate from REST. Polling loops use REST endpoints, poll no more often than every 60 seconds, and run no more than about six merge loops at once.

**Why:** Parallel merge loops and agents polling PR views used up the whole GraphQL budget, and every PR command failed until the reset.

**How to apply:** Check the remaining budget before a batch. When it is exhausted, agents do local work and wait for the reset time.
