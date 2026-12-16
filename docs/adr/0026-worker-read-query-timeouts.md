# ADR 0026: Scope query deadlines to worker reads

Date: 2026-12-15
Status: Accepted

## Context

The UI, plugins and API clients share worker endpoints. Built-in queries
such as Cards and Today can also be expensive on a large graph. The same
DataScript helpers serve edits, migrations and sync replay.

In a three-client simulation, an edit committed locally before a property
lookup timed out while deriving upload operations. The post-commit listener
reported the error and the edit returned success. The other clients never
received the edit, even after a later edit synced successfully.

## Decision

The worker owns a single five-second budget for each explicitly registered
synchronous read query. The caller and the author of the query do not affect
this policy. Nested queries and pulls share the earliest deadline, including
any shorter explicit DataScript `:timeout`.

Register query-bearing render resources, including built-in reads, with
the same policy. A timeout belongs to that resource so the page and sibling
results can still render. A request for several independent resources
can take longer than five seconds.

Shared database helpers have no default deadline. Keep writes, post-commit
listeners, sync, migrations and maintenance outside the timed scope. For
an asynchronous handler, enter the scope where the synchronous read runs.
Never carry a read deadline across a write or an asynchronous wait.

Capture slow operations and their graph destination while the connection
is open. Defer formatting, appending and daily retention until the outer
read has exited so filesystem latency cannot consume the query budget.

## Consequences

New query endpoints must opt in at registration. Verify that a timed-out
read reports failure and a subsequent read succeeds. Exercise edits that
derive upload operations and check the pending record and peer state.

Checks are cooperative. An uninterrupted computation may overrun the
budget before the next check. The deadline provides neither preemption
nor a guarantee of atomic persistence after unrelated storage failures.
