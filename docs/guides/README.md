---
purpose: Index of the task guides, step-by-step help for changes that come up often.
read_when: Your change matches a common task (a book state, a sign-in method, a reducer action).
related: [../README.md, ../architecture/domain-model.md]
---

# Task guides

Step-by-step guides for changes that come up often. Each names the real types,
files and tests to change, and ends with how the docs check keeps
[`domain-model.md`](../architecture/domain-model.md) in step with the code.
A guide is short: read its summary, follow the steps, and use the anchors block
at the end to jump to the code.

`scripts/check-doc-index-complete.py` fails if a guide in this directory is not
listed below.

| Guide | Read it when |
|---|---|
| [`add-a-book-state.md`](./add-a-book-state.md) | You add, rename or remove a `TPPBookState` case, or add a legal move between two book states. |
| [`add-a-sign-in-method.md`](./add-a-sign-in-method.md) | A library offers a sign-in type the app does not know, or you change how a sign-in method is chosen or refreshed. |
| [`add-a-reducer-action.md`](./add-a-reducer-action.md) | You add an event or user action to a feature that runs on a reducer (Holds, book detail, sign-in, borrow, download, return). |

A new guide earns its place when the same change has been made more than once
and its steps are not obvious from the code. Add it to this table in the same
PR.
