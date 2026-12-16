---
name: jira-ticket
description: Create or update Palace (PP) Jira issues in the house documentation style — plain, patron-focused language that explains the WHY and the rough scope in words, not code-soup. Use whenever the user says "create a jira story/ticket/epic", "file a PP ticket", "make subtasks", "point this", "assign to me", "put it in the sprint", "move it to In Progress / Code Review / Done", or asks to track work in Jira. Encodes the PP project's field IDs, board + active-sprint lookup, Fibonacci story points, the Story→Sub-task shape, and the In Progress → Code Review → QA/Review → Done workflow so every ticket comes out consistent.
tools: Bash, Read
---

# /jira-ticket — house style + PP conventions for Jira work

Every Palace Jira issue we author reads like a **product person wrote it**: it opens
with the patron-facing problem, explains WHY the work matters, and lists the scope in
plain words. It is NOT a code changelog. A reviewer, a PM, or a librarian should be able
to read the description and understand what's changing and why — without knowing Swift.

This skill captures (1) that writing style and (2) the mechanical PP conventions
(field IDs, board, sprint, transitions) so tickets are consistent every time.

---

## 1. The documentation style (this is the important part)

**Exemplar to match:** the Swift 6 epic stories `PP-4719` … `PP-4725` (epic `PP-4717`).
Read one before writing (`jira_get_issue PP-4722 fields=description`) if you need a refresher.

Rules:

- **Lead with the patron, not the code.** Open with what a person experiences or why it
  matters. "Book covers pop in instead of fading" — not "add `.animation(value:)` to
  `BookImageView`."
- **Explain the WHY.** Every ticket says why the work is worth doing and, where relevant,
  why it's sequenced the way it is (e.g. "this comes first because …").
- **Scope in words, with rough magnitudes.** "About 62 warnings", "the seven internal
  packages", "roughly a hundred call sites", "~200 lines of dead code." Give the reader a
  sense of size without a file manifest.
- **Plain-language bullets.** Break the work into readable bullets. Each bullet is a
  sentence a non-engineer understands. A file path or symbol is fine when it genuinely
  aids a reviewer, but it rides *inside* a plain sentence — it never replaces one.
- **State the boundaries.** Note what's explicitly out of scope, what's gated on other
  work, and what "done" looks like ("Done when: … CI is green").
- **No dumping the audit.** If there's a detailed technical source (a design doc, an
  audit artifact, a scan), link or reference it and keep the ticket readable. Depth lives
  in the linked doc; the ticket carries the story.
- **Active voice, present/future tense, honest about risk.** "This is low-risk, but it
  touches configuration, so a clean build across the full suite is the signal it's safe."

Anti-patterns (do NOT ship these):
- A bare bullet list of `file:line` changes with no narrative.
- Copy-pasting the implementation plan or the diff.
- Jargon a librarian couldn't parse in the first paragraph.
- One-liner descriptions ("Bump iOS target.") with no why/scope/done.
- Internal tooling vocabulary or run IDs (swarm/wave/phase IDs, reviewer roles, `rev_<hex>`,
  changesets). Describe the work, not the process that produced it.

**Structure:** default to a **Story with Sub-tasks**, one sub-task per shippable PR /
stage. Use an **Epic with Stories** only when the effort is large enough that each child
is itself multi-PR (the Swift 6 work is an epic for that reason). Give the Story the
narrative arc; give each sub-task its own self-contained why + scope + done — a sub-task
should read well on its own, because that's the card someone actually works.

---

## 2. PP mechanical conventions (discovered, keep current)

Jira site: `ebce-lyrasis.atlassian.net` · Project key: **PP** ("The Palace Project").

| Thing | Value / how to get it |
|---|---|
| Scrum board | **"PP board"**, id **4** (`jira_get_agile_boards project_key=PP board_type=scrum`) |
| Active sprint | look it up, don't hardcode: `jira_get_sprints_from_board board_id=4 state=active` -> sprint `id` |
| **Story Points field** | **`customfield_10033`** (float). NOT `customfield_10016` (that one is unused here). |
| Point scale | **Fibonacci** "human values": 1, 2, 3, 5, 8, 13, 21. Size honestly; don't invent 4s and 7s. |
| Sub-task type name | **`Sub-task`** (with the hyphen), not `Subtask`. Link via `additional_fields: {"parent": "PP-####"}`. |
| Assignee | by email works — e.g. `<your-jira-account-email>`. |

Workflow **transition IDs** (from `jira_get_transitions`; stable on this board):

| Status | id |
|---|---|
| To Do | 11 |
| **In Progress** | **21** |
| **Code Review** | **51** |
| QA/Review | 61 |
| Design Review | 71 |
| Done | 31 |
| Ready to Deploy | 81 |
| Closed | 41 |

Set points at create time via `additional_fields: {"customfield_10033": <n>}`
(and `"parent"` for sub-tasks). Example create:

```
jira_create_issue
  project_key: PP
  summary: "PR2 · P0 shared motion foundations"
  issue_type: Sub-task
  assignee: <your-jira-account-email>
  description: <house-style markdown>
  additional_fields: {"parent": "PP-4743", "customfield_10033": 8}
```

**Sprint placement:** sub-tasks inherit their parent's sprint — you cannot add a sub-task
to a sprint on its own. Add the **parent Story** to the active sprint:
`jira_add_issues_to_sprint sprint_id=<active> issue_keys="PP-####"`. The Story also
auto-moves to *In Progress* once any sub-task is *In Progress*; that's expected.

### Labels

Labels let the board be filtered by kind of work (bugs, tech debt, docs) and by area.
Set them at create time (`labels` in `additional_fields`) and check them when you pick up a
ticket. When you update labels, send the full list: existing labels plus the new ones.
Add labels; do not remove someone else's.

Every iOS ticket carries:

1. **`iOS`** (the platform), as well as the `iOS` component.
2. **At least one kind label**, lowercase and hyphenated:

   | Label | Use for |
   |---|---|
   | `bug` | a defect a patron can hit, and any ticket of type Bug |
   | `feature` | new behavior a patron can see |
   | `tech-debt` | internal code quality: refactors, cleanup, test debt |
   | `infrastructure` | CI, build, tooling, release automation, dev environment |
   | `documentation` | docs, guides, domain model, PR and ticket conventions |
   | `accessibility` | VoiceOver, text size, contrast, motion, labels |
   | `privacy` | personal data, cookies, data retention |
   | `security` | credentials, sign-in hardening, DRM key handling |
   | `performance` | memory, speed, battery, network cost |
   | `compliance` | App Store and platform requirements (privacy manifest, SDK deadlines) |
   | `testing` | test coverage, flaky tests, QA tooling |

3. **An area label**, only when the ticket clearly sits in one area: `accounts`, `sign-in`,
   `borrow`, `downloads`, `drm`, `audiobooks`, `reader`, `pdf`, `catalog`, `my-books`,
   `carplay`, `mdm`, `settings`.
4. **`user-facing`**, when a patron or a tester can see, hear or tap the change in the app. It
   goes next to the kind label and does not replace it. A crash that closes the app counts. Do
   not add it to CI, docs, refactors, or performance work with no visible effect. When in doubt,
   add it: QA uses this label to choose what to test end to end in a release, so a missing label
   can mean a change that is not tested.

   The test list for a release is
   `project = PP AND component = iOS AND labels = "user-facing" AND fixVersion = "iOS X.Y.Z"`.

Use the existing spellings: `tech-debt`, not `TechDebt`. Labels are case-sensitive, so
`ios` and `iOS` are two different labels. A sub-task carries its story's kind label unless
it is clearly a different kind of work. Version labels (for example `3.5.0`) are added by
release work, not when a ticket is filed.

---

## 3. Four gotchas that will bite you

1. **`jira_create_issue` `description` stores `\n` literally.** Passed as a plain
   parameter, the two-character sequence `\n` is saved verbatim (you get literal `\n` in
   the ticket). Put **real newlines** in the `description` value. If you already created a
   mangled one, fix it with `jira_update_issue` where the `fields` JSON *does* interpret
   `\n` as a newline: `fields: {"description": "line one\nline two"}`.
2. **Transition comments must be Atlassian Document Format.** `jira_transition_issue`'s
   `comment` param rejects markdown ("Operation value must be an Atlassian Document").
   Just omit the comment on the transition; if you want a note, post it separately with
   `jira_add_comment` after the transition.
3. **The create response is NOT what Jira stored — read the issue back and *diff* it.**
   `jira_create_issue` echoes a cleaned-up `description` in its result. That echo is a
   rendering of what you sent, not a read of what the server holds, so it looks like
   verification and is not. One create call on PP-4997 produced **three** independent
   corruptions, none visible in the echo:
   - Markdown headings persisted escaped (`**Heading**` -> `\*\*Heading\*\*`) and render
     as literal asterisks. Use a real Markdown heading (`## Heading`) rather than bolded
     text as a pseudo-heading — but send it as Markdown, never as Jira wiki. See gotcha 4.
   - Every blank line was eaten, gluing headings to their paragraphs.
   - `+` characters were silently dropped: a quoted PR title, "durable downloads +
     registry resilience + offline-safe loans", stored double-spaced where each `+` had
     been — a misquoted citation in a ticket whose argument rested on citing that PR.
     (`+text+` is also Jira wiki underline, so avoid `+` in prose entirely.)

   After creating, call `jira_get_issue ... fields=description` and **compare the stored
   text against what you sent**. Do not skim it for the problem you already suspect: on
   PP-4997 a reviewer did read the issue back and still caught only one of the three,
   because they went looking for the escaped asterisks and read straight past the dropped
   plus signs sitting in the same response. Reading the artifact back is necessary and
   not sufficient — diff, don't scan. Fix what you find with `jira_update_issue`.
4. **Descriptions take Markdown, and only a browser proves the formatting.** Write
   `## Heading` and `- bullet`. The MCP converts Markdown to Jira wiki (`h2.`, `*`) on
   write. Jira wiki markup sent *directly* is NOT converted: `h3. Why this matters` is
   stored as literal text and renders on the page as visible `###` characters.

   **The gotcha-3 diff cannot catch this.** A stored literal `###` and a real heading
   *both* read back as `###`, because the read path renders wiki headings as Markdown —
   and `expand=renderedFields` is stripped by the MCP layer, so there is no API-only way
   to tell structure from characters. The sent-vs-stored diff passes cleanly on a ticket
   that is visibly broken.

   Incident (PP-5070, 2026-09-02): a spike story was created with `h3.` headings on this
   file's own advice, diffed sent-vs-stored, and reported as verified. All 28 paragraphs
   were byte-identical and every heading was junk on the page. The write-up had even
   noted "confirmed through the API round-trip, not by looking at the page" — and then
   treated that inference as a check.

   Gotcha 3 verifies CONTENT. Only opening the issue in a browser verifies FORMATTING.
   Do both.

---

## 4. Workflow: move cards as the work actually moves

When this skill is used alongside real delivery, keep Jira honest in lockstep:

- **Starting a stage** -> transition its sub-task to **In Progress** (id 21).
- **PR opened / up for review** -> **Code Review** (id 51). The PR workflow does this,
  only from To Do or In Progress; a follow-up PR leaves a ticket in QA/Review or Done.
- **PR merged** -> **QA/Review** (id 61). The merge workflow does this.
- **Done** (id 31) is set by QA after the check passes, or by the developer. A tooling
  ticket with nothing for QA to check can go to Done after the merge workflow has run.

A Story with sub-tasks gets a feature branch, `feature/PP-XXXX-<slug>` from `develop`.
Each sub-task PR targets that branch, not `develop`. A sub-task stays in **Code Review**
when its PR merges into the feature branch. When the feature branch merges into `develop`,
the merge workflow moves every key in it to **QA/Review**, as for a single PR; moving a
sub-task to **Done** is QA's step, the same as for a single PR. See
`docs/architecture/feature-branch-workflow.md`.

PR titles, PR bodies and commit messages follow "Writing conventions" in `CLAUDE.md`
(What / Why / How verified, about 20 lines, no AI footer). Put the PP key in the PR title
and commit subject. `jira-pr-opened.yml` keeps one "Ready for QA" comment on the ticket:
"What changed" from the PR's What, "How to check" from the Evidence `Simulator:` line,
and one line per PR. Write those two parts for a tester, not for a developer.

Do the transition at the moment the state changes, not in a batch at the end — the point
of the board is that it reflects reality right now.

---

## 5. Comments

The description is the story; the status shows progress. A comment exists only when a
reader must know or do something that the description and the status do not say.

- **At most two automated comments per ticket**, each edited in place by its one writer:
  - **Ready for QA**, written by the PR workflows: what changed for the patron, how to
    check it in the app, one line per PR, and a Build line.
  - **QA result**, written by the QA agent: one line per acceptance criterion, what is
    still open, one "Earlier runs" line. The QA agent writes nothing on a ticket with no
    patron-facing change (CI or tooling); it only moves the status.
- A writer edits only its own comment. Do not edit either of these by hand, except to
  correct a fact (add "corrected <date>").
- **A new comment by a person or an agent** only for: a question for a named person, a
  recorded decision, or an answer to someone's comment. One topic, 600 characters or fewer.
- Scope found later goes into the description (a dated line under Scope), not a comment.
- Plain words first. Technical facts (build, device, PR numbers) go in a last "Details"
  or "Build" line. No file paths, class or test names, run ids, pixel sizes or hex colors
  above it.
- No first person. Write "QA checked", "the developer confirmed".

---

## Checklist before you call it done

- [ ] Description leads with the patron / the why, scope in plain words, explicit "done when".
- [ ] Reads well to a non-engineer; no diff-dump, no `file:line` soup.
- [ ] Story + Sub-tasks (or Epic + Stories) shape fits the size; each child self-contained.
- [ ] Real newlines in descriptions (not literal backslash-n).
- [ ] Issue read back with `jira_get_issue` and DIFFED against what was sent (the create echo is not the stored text).
- [ ] Description written in Markdown (`##`, `-`) and the rendered page LOOKED AT in a browser — the diff above cannot tell a heading from literal `###`.
- [ ] Labels set: `iOS`, at least one kind label, an area label if the area is clear, and `user-facing` if a patron or a tester can notice the change.
- [ ] Pointed with a Fibonacci value on `customfield_10033`; assigned; parent Story in the active sprint.
- [ ] Statuses reflect reality (In Progress / Code Review set as work moves; QA/Review at merge; Done by QA).
- [ ] No progress comments; any new comment is a question, a decision or an answer.
