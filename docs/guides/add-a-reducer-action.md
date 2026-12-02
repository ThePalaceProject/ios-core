---
purpose: Steps to add an action to a reducer-driven feature, using the Holds screen as the worked example, with the tests each step needs.
read_when: You add an event or a user action to a feature that runs on a reducer (Holds, book detail, sign-in, borrow, download, return).
related: [../architecture/state-management-doctrine.md, ../architecture/domain-model.md, ../architecture/areas/holds/verification-checklist.md]
---

# Add a reducer action

A reducer is a pure function: it takes the state and an action, changes the
state, and returns an `Effect` for any async work. `Store` runs it for a view
model and feeds the effect's result back in as the next action. Adding an
action means: a case on the action enum, an arm in `reduce`, any new state or
environment field, the call that sends it, and a test of each. The Holds
screen (`HoldsReducer`, run by `HoldsViewModel`) is the example below; the
other reducers follow the same shape.

## Steps

1. **Add the case.** Add it to the action enum (`HoldsAction`). Name it after
   what happened (`syncFailed`, `searchQueryChanged`), not after what the
   reducer should do. Add a one-line doc comment when the payload is not
   obvious.
2. **Handle it in `reduce`.** Add the arm to `HoldsReducer.reduce`. Change the
   state synchronously, then return one of:
   - `.none` when nothing else happens;
   - `.send(action)` to follow up with another action;
   - `.task { env in ... }` for async work. Do I/O only through the
     environment (`HoldsEnvironment`), never through a `.shared` object, and
     return the next action (or `nil`).
   The switch has no `default:`, so the compiler shows you this arm.
3. **Add state or environment fields** if the action needs them. Give a new
   `HoldsState` field a default in its initializer so existing callers and
   tests still build. A new `HoldsEnvironment` closure must be `@Sendable`.
4. **Send it.** In the view model, call `store.send(.yourAction)`, or
   `await store.sendAwait(.yourAction)` when the caller must wait for the
   effect chain to finish.
5. **Test the reducer.** In `HoldsReducerTests`: build a `HoldsState`, call
   `HoldsReducer.reduce` with the action, and assert the new state. For an
   effect, run it with a test environment (`await effect.run(env)`) and assert
   the action it returns. Cover the edge cases: empty lists, a failed effect,
   the action arriving twice.
6. **Test the wiring.** In `HoldsViewModelTests`, drive the event that should
   send the action and assert what the screen shows, so a missing `send` call
   fails a test.

## Other reducers

`BorrowReducer` (book detail) and `AuthReducer` (sign-in) have the same
shape; `AuthReducer` uses the `PalaceAuth` package's own copy of `Effect`. The
decision cores `BorrowReducerCore`, `DownloadStartReducer` and `ReturnReducer`
run on the borrow, download and return critical paths. Each declares a nested
`Effect` enum for the plan it returns, which its runner (`BorrowOperation`,
`DownloadStartDispatcher`, `BookReturnService`) carries out, so a new input
there usually means a new plan case and a new arm in the runner. For these:

- Lock the order of the calls they plan with a contract snapshot in
  `PalaceTests/Contract/` (for example `BorrowReducerCoreContractTests`).
  Re-record on purpose with `CONTRACT_SNAPSHOT_RECORD=1` and review the JSON
  diff.
- Write the states-by-events table when the action changes a state machine,
  and run mutation testing on the changed lines (`scripts/palace_mutate.py`).

Which features use a reducer and which use a plain view model:
[`state-management-doctrine.md`](../architecture/state-management-doctrine.md).

## Keeping the docs in step

[`domain-model.md`](../architecture/domain-model.md) names each reducer, its
state and its tests. A new action rarely changes that page. Update it in the
same PR when the action adds a state, adds a reducer, or changes which test
pins the behaviour; `python3 scripts/check-doc-references-resolve.py` fails if
a named type, member or test no longer exists.

<!-- anchors
type: Store HoldsReducer HoldsAction HoldsState HoldsEnvironment HoldsViewModel
type: BorrowReducer AuthReducer BorrowReducerCore DownloadStartReducer ReturnReducer BorrowOperation DownloadStartDispatcher BookReturnService
member: HoldsReducer.reduce Store.send Store.sendAwait
test: HoldsReducerTests HoldsViewModelTests BorrowReducerCoreContractTests
-->
