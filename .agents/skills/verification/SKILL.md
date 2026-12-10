---
name: verification
description: Use Lean 4 and Veil to find and verify implementation bugs in stateful protocols, replication, concurrency, and crash recovery. Apply when correctness depends on sequences of events, durable state, or convergence across replicas.
---

# Verification with Lean 4 and Veil

Use the smallest executable model that can reproduce a suspected failure. Use the repository's pinned toolchain and existing formal models where available.

## Model the implementation

- State what the user should observe. Check convergence and the intended result independently. A replica can reach the advertised cursor with missing writes, and all replicas can converge to the same wrong merge.
- Write down the relevant persisted and in-memory state, then map each action to the actual code path and transaction boundary. Model separate durable commits as separate actions. Include crashes, reconnects, message reordering, retries, concurrent edits, or configuration modes when the implementation permits them and they affect the property.
- Keep valid edge cases in the model. For example, an empty transaction can cover a journal position. A missing journal position leaves a gap. An encrypted graph and a plaintext graph can have different checksum projections.

## Find a counterexample and prove the invariant

1. Start with the current behavior. Use Veil's concrete model checker on a small instance to get a trace, or write a concrete Lean counterexample when the sequence is already known. Exercise a successful execution as well so that action guards cannot satisfy the property by preventing useful work.
2. Turn the shortest relevant trace into a failing runtime regression. If no runtime starting state or legal operation can produce the trace, revisit the model before calling it an implementation bug.
3. Change the implementation and model together. For an inductive proof in Lean, show that the initial state satisfies the invariant and that each legal action preserves it. If the property is not inductive, inspect Veil's counterexamples to induction and strengthen the invariant with facts the implementation maintains.
4. Replay the same trace through the actual runtime after the fix. Check observable behavior and durable state, including reopen or retry where the trace crosses a persistence boundary. Apply the same properties to any proposed simplification.

Use `lake env lean <file>` in the configured Lake project. For Veil commands and examples of concrete or symbolic checking, invariant discovery, and proof, follow the [FloodSet walkthrough](https://github.com/verse-lab/veil/blob/main/Examples/Tutorial/FloodSet.lean).

## Report the evidence

Record the discovery source when a bug is confirmed. In the PR or audit log, link the first failing evidence, the runtime regression, and the fix commit. Use **Veil first** when a model-check trace surfaced the bug before runtime reproduction, **Lean first** when a checked Lean counterexample did, and **implementation first** when code inspection or runtime reproduction surfaced it first. Record any later formal checks separately. Use **unknown** when the order cannot be verified.

Report the failing schedule, the fix, the passing runtime regression, and the property each formal check establishes. Give the model-check bounds and relevant assumptions. A Lean proof covers the modeled transitions. Coverage of the implementation depends on the action mapping and runtime evidence.

For replication work, useful properties include exact journal prefix coverage, delete-versus-offline-edit semantics, and checksum parity at the same applied cursor. Check each supported mode and distinguish logical checksum parity from byte-for-byte equality where appropriate.
