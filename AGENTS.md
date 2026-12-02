# AGENTS.md

The starting point for a coding agent, or a person, opening this repository for
the first time. It is short on purpose: it tells you where the rules and the
docs are, in the order to read them. [`CLAUDE.md`](./CLAUDE.md) holds the
binding rules; where this file and `CLAUDE.md` disagree, `CLAUDE.md` is correct.

## What this is

Palace is the iOS reading app of The Palace Project. Patrons sign in to a
library, borrow and return books, place holds, and read EPUB and PDF books or
listen to audiobooks, protected by several DRM systems (Adobe, LCP, bearer
tokens). The app is Swift with some legacy Objective-C (OPDS parsing), SwiftUI
for new screens and UIKit for older ones. Targets: `Palace` (full DRM) and
`Palace-noDRM` (open source).

## Build and test

Use the project, not the workspace. These are the commands in `CLAUDE.md`:

```bash
xcodebuild -project Palace.xcodeproj -scheme Palace \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' build

xcodebuild -project Palace.xcodeproj -scheme Palace \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' test

# One class: a spot check only, never "the suite".
xcodebuild -project Palace.xcodeproj -scheme Palace \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
  -only-testing:PalaceTests/MyTestClass test
```

Before you call a change verified, run what CI runs:
`scripts/xcode-test-optimized.sh` or `scripts/verify-pr.sh --quick`.
`CLAUDE.md` ("Build & Test") says how to read the result.

## Read in this order

1. [`CLAUDE.md`](./CLAUDE.md): contribution flow, build and test, CI rules,
   writing conventions, architecture, test rules.
2. [`docs/README.md`](./docs/README.md): the docs map and its "Start here" list.
3. [`docs/architecture/domain-model.md`](./docs/architecture/domain-model.md):
   the domain words (library, patron, loan, hold, fulfillment), the type that
   holds each one, and every state machine with its enum, reducer and tests.
4. The area checklist for the code you change:
   `docs/architecture/areas/<area>/verification-checklist.md`.
5. [`docs/guides/`](./docs/guides/README.md): step-by-step guides for common
   changes (add a book state, a sign-in method, a reducer action).
6. The decision record for the area, from the
   [architecture index](./docs/architecture/README.md), then the code.

## How a doc is laid out

Docs disclose detail in levels, so you can stop reading early:

- **L0**: the doc's row in its index says what it is and when to read it.
- **L1**: a 3-5 line summary under the title.
- **L2**: the body.
- **L3**: an `<!-- anchors -->` block at the end that lists the types, members,
  enum cases and test classes the doc names. A check verifies each one
  against the code. Front matter (`purpose`, `read_when`, `related`) at the top
  is for tools; you can skip it.

## Rules you must follow

All of these are in `CLAUDE.md`; this is the short list.

- **Tests first.** Write the failing test, then the code. Every production
  change has a test that tests behaviour, with a real Act step. Critical paths
  (sign-in, borrow, download, DRM fulfillment, payment) test every branch and
  error path, and the tests must kill mutants (`scripts/palace_mutate.py`).
- **Branch from `develop`**, open the PR back to `develop`. Never `main`.
- **New source files** go into the Xcode project through
  `scripts/pbxproj_add_swift.rb`, not by editing the project file by hand.
- **Docs point at the code by name.** Name the type or member, never a
  `File.swift:123` line number. If you change a state enum, a reducer or a
  modelled flow, update the doc that anchors it in the same PR.
  `python3 scripts/check-doc-references-resolve.py` checks the anchors and
  names; `--fix` rewrites enum case lists and checked state diagrams from the
  code (it never writes prose).
- **Docs checks**: `scripts/check-doc-hygiene.sh`,
  `scripts/check-doc-references-resolve.py` and
  `scripts/check-doc-index-complete.py`. A new doc goes in its directory's index.
- **Writing.** PR titles and commit subjects are imperative and at most 72
  characters. PR bodies use the template (What, Why, How verified). Source
  comments explain why, not what. Checked by `scripts/check-pr-hygiene.py` and
  `scripts/check-comment-hygiene.py`.
- **Secrets and signing.** Never commit `APIKeys.swift`, `TPPSecrets.swift`,
  `GoogleService-Info.plist` or `.env` files, or a signing team.

## Decisions that belong to a person

Merges into `main`, release and hotfix branches, App Store and TestFlight
uploads, and production configuration are a maintainer's call. How releases
work: [`RELEASING.md`](./RELEASING.md). How merges into `main` are made:
`CLAUDE.md` ("Release & hotfix merge policy").
