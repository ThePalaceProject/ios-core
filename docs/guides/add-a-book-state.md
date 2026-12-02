---
purpose: Steps to add a case to the book lifecycle (TPPBookState), with the files and tests that must change with it.
read_when: You add, rename or remove a book state, or add a legal move between two states.
related: [../architecture/domain-model.md, ../architecture/state-management-doctrine.md, ../architecture/per-book-registry-storage.md]
---

# Add a book state

A book's place in its lifecycle (on hold, needs download, downloading, ready,
returning) is one `TPPBookState` value, stored per book in `TPPBookRegistry`.
A new state touches four things: the enum and the string it is saved as, the
table of legal moves, every exhaustive `switch` that maps a state to the screen
or to load-time repair, and the domain model doc. The compiler finds most of
the switches; the tests below catch the rest.

## Steps

1. **Add the case.** In `TPPBookState` (package `PalaceBookModel`, file
   `TPPBookState.swift`), add the case, a new string key constant, and an arm
   in `init(_:)` and in `TPPBookState.stringValue`. The string is what the
   registry writes to disk for each record, so use a new key and never reuse
   or rename an old one: saved shelves on patrons' devices hold the old keys.
   Test: extend `TPPBookStateInitializationTests` so the new key round-trips.
2. **Declare the legal moves.** Add each `(from, to)` pair the code really
   performs to `TPPBookState.allowedTransitions`, with a short comment naming
   the caller when the move is not obvious. `TPPBookRegistry.setState`
   consults `TPPBookState.canTransition` on every write: an unlisted move
   asserts in debug builds and is logged in release builds, but is still
   applied. Test: add the new pairs to `TPPBookRegistryMutationContractTests`
   (the legal-pairs and illegal-pairs tests).
3. **Decide every switch.** Build. The compiler stops at each exhaustive
   `switch` on `TPPBookState`. The three that decide behaviour:
   - `BookButtonMapper.map`: which button the patron sees. Test:
     `BookButtonMapperTests`.
   - `BookRegistrySync.armDecision`: what load-time reconciliation does with a
     record in this state, for each content-on-disk case. Test:
     `BookRegistryReconciliationTableTests`, which asserts the whole table and
     that reconciliation settles.
   - `BorrowReducer.reduce`: how the book detail screen reacts when the
     registry reports the state. Test: `BorrowReducerTests`.
   Then search for `switch` statements on a book state that end in
   `default:`; the compiler does not stop at those, so check each one by hand.
4. **Test the states-by-events table.** `CLAUDE.md` asks for a states × events
   table when a state enum is changed by more than one method. Say in the PR
   what the new state does in every existing cell.
5. **Update the domain model.** See the next section.

## Keeping the docs in step

[`domain-model.md`](../architecture/domain-model.md) lists the book states in
its anchors block (`cases: TPPBookState = ...`) and draws the transition table
as a checked state diagram (`%% transitions: TPPBookState.allowedTransitions`).
After the code change, `python3 scripts/check-doc-references-resolve.py` fails
until both match the code. Run it with `--fix` to rewrite the case list and the
diagram, then add a glossary line by hand if the state is something a patron
sees. Book state is on the borrow and download critical path: run mutation
testing on the changed lines (`scripts/palace_mutate.py`).

<!-- anchors
type: TPPBookState TPPBookRegistry BookButtonMapper BookRegistrySync BorrowReducer
member: TPPBookState.allowedTransitions TPPBookState.canTransition TPPBookState.stringValue TPPBookRegistry.setState
member: BookButtonMapper.map BookRegistrySync.armDecision BorrowReducer.reduce
test: TPPBookStateInitializationTests TPPBookRegistryMutationContractTests BookButtonMapperTests BookRegistryReconciliationTableTests BorrowReducerTests
-->
