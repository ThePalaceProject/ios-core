---
name: architecture-readme
type: evolving
status: active
created: 2026-04-27
description: Palace iOS Architecture Documentation — index of every decision record
---

# Palace iOS Architecture Documentation

Why the code is shaped the way it is. These record the *reasoning* — the
constraint that is invisible from the source, the alternative that lost, the
failure that produced a rule — because that is the part the code cannot hold.

**Every document in this directory is listed below**, and
`scripts/check-doc-index-complete.py` fails the build if one is not. An
unindexed doc is one nobody finds, which costs every future search while helping
no one. New here? Read [`../README.md`](../README.md) for the wider map and for
where a new document belongs, and [`../guides/`](../guides/README.md) for step-by-step
guides to common changes.

## Doctrine — read before changing shared structure

| Doc | What it covers |
|---|---|
| [`architectural-triad.md`](./architectural-triad.md) | The 3.0.0 plan for dependency injection, the `Store` reducer pattern and the singleton purge, with a status section for what landed and what did not. Read it when you need to know why `AppContainer`, `Store` and the critical-path reducers have their shape. |
| [`domain-model.md`](./domain-model.md) | The domain vocabulary (library, patron, loan, hold, fulfillment) mapped to code names, the main entities, and each state machine with its enum, reducer and test. Read it before changing a state enum or a reducer; its anchors are checked against the code. |
| [`state-management-doctrine.md`](./state-management-doctrine.md) | Accepted rules for where state lives and who may mutate it. Supersedes the ambient convention that preceded it. Read it when you add state, a reducer or a view model. |
| [`release-merge-policy.md`](./release-merge-policy.md) | Why merges into `main` use `--no-ff` and never squash — with the 296-conflict forensic that established the rule, and the recovery recipe. Read it when you merge into `main`, a release branch or a hotfix branch. |
| [`feature-branch-workflow.md`](./feature-branch-workflow.md) | Why multi-PR work lands on a `feature/**` branch, why only its PR into `develop` runs the macOS CI, what a sub-task PR is gated on, and why the feature PR merges with a merge commit. Read it when the work needs more than one PR. |

## Area verification checklists

What to re-verify when you touch an area, and which seams are load-bearing.
Read the one for the area before you change code in it.

| Area | Checklist |
|---|---|
| Accounts | [`areas/accounts/verification-checklist.md`](./areas/accounts/verification-checklist.md) |
| Audiobook | [`areas/audiobook/verification-checklist.md`](./areas/audiobook/verification-checklist.md) |
| Auth | [`areas/auth/verification-checklist.md`](./areas/auth/verification-checklist.md) |
| Holds | [`areas/holds/verification-checklist.md`](./areas/holds/verification-checklist.md) |
| MyBooks | [`areas/mybooks/verification-checklist.md`](./areas/mybooks/verification-checklist.md) |
| Network | [`areas/network/verification-checklist.md`](./areas/network/verification-checklist.md) |
| Reader | [`areas/reader/verification-checklist.md`](./areas/reader/verification-checklist.md) |
| Sign-in modal | [`areas/signin-modal/verification-checklist.md`](./areas/signin-modal/verification-checklist.md) |

## Decomposition and Swift 6

| Doc | What it covers |
|---|---|
| [`god-class-decomposition-plan.md`](./god-class-decomposition-plan.md) | The wave plan for splitting the large classes into `Palace/Packages/*` and smaller types, with a status section per wave. Read it when you change one of those classes or a package boundary, or need to know why a file lives where it does. |
| [`singleton-census.md`](./singleton-census.md) | Captured inventory of `.shared` declarations and reads; feeds the `.shared`-read ratchet. Read it when you add or remove a `.shared` declaration or read. |
| [`wave3-coupling-map.md`](./wave3-coupling-map.md) | Write-ahead characterization scouting for the decomposition — which seams are genuinely coupled versus incidentally adjacent. Read it when you move code between packages. |
| [`swift-concurrency-doctrine.md`](./swift-concurrency-doctrine.md) | How to resolve a concurrency diagnostic: fix by isolation, never `nonisolated(unsafe)`; map shared types before fixing sites. Lifted from the six Swift 6 migration plans when the migration finished at #1199 (`SWIFT_VERSION 6.0` + `complete` on every config, so a violation is now a compile error). Those plans are in git history. Read it when the compiler reports a concurrency diagnostic. |

## Subsystem designs

| Doc | What it covers |
|---|---|
| [`account-state-machine.md`](./account-state-machine.md) | Systemic fix for the load-readiness race class: the account state machine, its transition table, and the races it closes. Read it when you change how a library's details load, or code that waits for them. |
| [`audiobook-systemic-overhaul.md`](./audiobook-systemic-overhaul.md) | Three-phase Palace-side refactor of the audiobook stack — vendor adapter extraction, position-writer unification, singleton elimination. Closes six recurring failure patterns including the PP-4407 Marketplace regression class. <!-- audit-verified --> Read it when you change audiobook vendor adapters or how the listening position is saved. |
| [`in-app-navigation-during-playback.md`](./in-app-navigation-during-playback.md) | Design for letting users navigate the app while an audiobook plays or an ebook session is open. Read it when you change navigation while a book is open or playing. |
| [`per-book-registry-storage.md`](./per-book-registry-storage.md) | The shelf as a record file and a position file per book, behind a flag: on-disk layout, when the per-book files are trusted, migration with read-back verification, write order and crash behavior. Read it when you change how the shelf is saved, loaded or migrated. |
| [`sideloading-plan.md`](./sideloading-plan.md) | Sideloaded-content design: registry sync exemption, content-type handling, and the settings surface. Read it when you change books the patron imported from a file. |
| [`ws3-overdrive-refulfill-loader-seam.md`](./ws3-overdrive-refulfill-loader-seam.md) | The loader seam that lets an expired OverDrive URL re-fulfill instead of failing. Accepted. Read it when you change OverDrive audiobook loading or expired-URL recovery. |
| [`ipad-on-mac-exit-static-destructor-bypass.md`](./ipad-on-mac-exit-static-destructor-bypass.md) | Why iPad-on-Mac exits via `_exit(0)` to bypass static destructors, and what that costs. Read it when you change how the app exits on a Mac. |
| [`adobe-drm-connector-linking.md`](./adobe-drm-connector-linking.md) | Where the Adobe DRM connector generation is actually chosen (the CI action's `ref` default, the one shared `adobe-rmsdk` symlink, the `ADEPT_RMSDK` override), why there is no runtime switch, the test that keeps `AdobeConnectorGeneration.current` honest against the linked binaries, and what has to move together to replace a drop. Read it when you change which Adobe DRM connector the build links. |
| [`ws4-mac-validation-runbook.md`](./ws4-mac-validation-runbook.md) | How to validate the Mac/iPad-on-Mac path, including the static-destructor bypass above. Read it when you check a change on a Mac. |

## Triage bot

| Doc | What it covers |
|---|---|
| [`triage-bot-v1-as-built.md`](./triage-bot-v1-as-built.md) | **Read before changing the triage bot.** Behavioral contracts, component architecture, corpus schema — several code comments in the package are stale where this document is correct. |
| [`triage-bot-shared-architecture-proposal.md`](./triage-bot-shared-architecture-proposal.md) | The forward design: a shared triage service across iOS, Android, and the Palace backend. Read it when you work on the triage service shared with the other platforms. |
| [`triage-bot-privacy-review.md`](./triage-bot-privacy-review.md) | The recorded privacy answer — what the bot collects, what leaves the device, and when. Read it when you change what the bot collects or sends. |
| [`triage-bot-telemetry-decision.md`](./triage-bot-telemetry-decision.md) | Where the bot's usage telemetry lands, plus the three metrics and starting thresholds. Read it when you change the bot's usage metrics. |
| [`triage-bot-remedy-delivery.md`](./triage-bot-remedy-delivery.md) | How remedies reach the user: keyword strength tiers, remedy ladders, and their limits. Shipped. Read it when you change which remedy the bot offers. |

## Testing and verification machinery

| Doc | What it covers |
|---|---|
| [`ci-test-selection.md`](./ci-test-selection.md) | How the Unit Tests workflow chooses between the full suite and a selected subset, the switches, and the guards that send every doubt to the full suite. Read it when a pull request ran fewer tests than you expected, or before you change test selection. |
| [`testing-rules-rationale.md`](./testing-rules-rationale.md) | The incidents behind the full-suite, green-board, mutation and detector-admission rules in `CLAUDE.md`. Read it when a testing or CI rule seems wrong, before you change it. |
| [`mutation-testing.md`](./mutation-testing.md) | First-principles rationale for the mutation-testing system (`palace_mutate.py` and friends) — and what a mutation score cannot tell you. Read it when you run mutation testing or read its result. |
| [`critical-path-mutation-coverage.md`](./critical-path-mutation-coverage.md) | The regex methodology for deciding which surfaces are critical-path, with the recorded run that established the baseline. Read it when you need to know whether a file is on a critical path. |
| [`phase-3.5-class-scan.md`](./phase-3.5-class-scan.md) | The class-scan detectors: what each flags and where it runs. Read it when a class-scan detector flags your change. |
| [`runtime-quiescence-gate.md`](./runtime-quiescence-gate.md) | The runtime-quiescence gate: what it asserts and why a timeout is a failure even at zero assertions. Read it when a test times out or the quiescence gate fails. |
| [`runtime-quiescence-gate-backlog.md`](./runtime-quiescence-gate-backlog.md) | Land-ready quiescence designs not blocking the current release. Read it when you pick up quiescence work. |
| [`pr-report-contract.md`](./pr-report-contract.md) | Principles for the CI-generated PR comments. Its authored-body format is superseded by the short PR template and the writing conventions in `CLAUDE.md`. Read it when you change the comments CI posts on a PR. |
| [`readium-money-path-validation.md`](./readium-money-path-validation.md) | One entry per Readium pin, added in the change that moves it. Readium renders and decrypts borrowed content, so a bump can break borrow/fulfillment/playback with no compile error. Read it when you move the Readium pin. |
| [`readium-upgrade-validation.md`](./readium-upgrade-validation.md) | The validation procedure a Readium upgrade must pass before the pin moves. Read it before you move the Readium pin. |
| [`lcp-device-id-migration-validation.md`](./lcp-device-id-migration-validation.md) | Why the LCP device-registration-slot criterion cannot be tested from the app, how Readium's device-ID migration and Palace's license migration interact to create the risk, and the on-device procedure that closes it. Read it when you change LCP device registration or license migration. |

## Process, retrospectives, and reviews

| Doc | What it covers |
|---|---|
| [`parallel-agent-rebase-walkthrough.md`](./parallel-agent-rebase-walkthrough.md) | How five concurrent refactor agents on disjoint file partitions were merged into one linear stack via cherry-pick + rebase. The recipe, the conflict-avoidance strategy, and what we would change. Read it when you combine several branches that change separate files. |
| [`pp4156-retro-2026-05-04.md`](./pp4156-retro-2026-05-04.md) | Retrospective on the PP-4156 audiobook download indicator. Read it when you change the audiobook download indicator. |
| [`reviews/2026-08-remedy-ladder-review.md`](./reviews/2026-08-remedy-ladder-review.md) | The remedy-ladder review, recovered verbatim from the reviewing agent's transcript on 2026-08-14. Kept as the input the remedy design was distilled from. Read it only for the input to the remedy design; the design itself is in the remedy delivery doc. |

## Why these are public

This is an open-source iOS reading app. Architecture decisions of this scope
deserve daylight — they are the context an outside contributor needs to make
sense of the codebase, and they help anyone evaluating modernization patterns for
their own app. The PRs that delivered the triad work are public:
[#866](https://github.com/ThePalaceProject/ios-core/pull/866) and
[#867](https://github.com/ThePalaceProject/ios-core/pull/867).

Governance and planning artifacts — risk-scored changesets, gate evidence, agent
run records, intent files, postmortem write-ups — are **not** architecture and
are not kept in this repository. Their history up to 2026-09-30 is under
`.forgeos/` in the repo history. Config
that CI reads lives in [`config/ci/`](../../config/ci/README.md).
