---
name: managed-library-launch
purpose: How an MDM library pre-selection is applied at launch behind its Remote Config flag, including the first launch of a new install.
read_when: You change the first-run library picker, ManagedLibraryLaunchCoordinator, the managed_library_configuration_enabled flag, or the restriction to configured libraries.
related: [domain-model.md, areas/accounts/verification-checklist.md]
type: evolving
status: active
created: 2026-12-08
description: Managed library pre-selection at launch
---

# Managed library pre-selection at launch

A school's MDM writes a Managed App Configuration naming a library. With the
`managed_library_configuration_enabled` flag on, the app selects that library
instead of showing the first-run picker. `ManagedLibraryLaunchCoordinator` owns
every place this is applied and checks the flag at each one. This page gives
the states and events it handles and why a first launch waits for Remote Config.

## Why the first launch waits

Remote Config is fetched asynchronously at launch. On a fresh install nothing
has been activated yet, so the flag reads its built-in default (off) until the
first fetch ends. Without a wait, a new managed install would show the picker
and apply its configuration only at the second launch.

The coordinator reads the flag in three values (`ManagedLibraryFlagReading`):
`on`, `off`, and `unknown`. `unknown` means it reads off only because nothing
has said otherwise yet: no local override, no value Remote Config delivered on
this install (`RemoteFeatureFlags.isManagedLibraryConfigurationValueSettled`),
and this launch's fetch has not ended. A fetch that ends, by success, error or
timeout, posts `remoteConfigFetchDidFinish` (`FirebaseManager.runExclusiveFetch`;
a call skipped because a fetch is in flight posts nothing); after it a default reads as `off`.

The wait applies only while the flag is `unknown` **and** a configuration is
present (`com.apple.configuration.managed` exists). An unmanaged install never
waits. The wait shares `ManagedLibraryPreconfigurator.registryWaitLimit` (15 s)
with the wait for the registry, and the fetch itself times out at 10 s.

## States and events

Rows are the flag reading, the configuration, and whether this launch's fetch
has ended. `unknown` cannot exist after the fetch ends, so those cells are
unreachable. Each cell is a test in `ManagedLibraryLaunchCoordinatorTests`.

| Flag | Configuration | Fetch | Launch step (catalog loaded) | Fetch ends |
|---|---|---|---|---|
| unknown | absent | pending | Picker at once, nothing applied | Flag on: watcher installed, no rerun. Off: nothing |
| unknown | present | pending | Hold the picker (`waitForRegistry`), nothing applied; picker at the limit | On: rerun the first-run flow, which applies. Off: rerun, picker shows |
| off | absent | pending or done | Picker, nothing applied | Still off: nothing |
| off | present | pending or done | Picker, nothing applied, no diagnostics | Turned on: apply now, dismiss the picker |
| on | absent | pending or done | Picker (no configuration) | Nothing new |
| on | present | pending or done | Library selected, once per configuration fingerprint | Nothing new; no second apply |

Before the catalog loads the step says nothing, and a fetch that turns the flag
on then leaves the apply to the launch step. Later events, each checked against
the flag at the moment it fires:

- **Configuration changes** (`ManagedLibraryConfigurationWatcher`): installed
  only while the flag is on, and it reads the flag again before each apply, so
  a flag turned off mid-session applies nothing.
- **Registry changes** (the retry armed when the wait expired with the library
  not yet in the registry): armed only from paths that run with the flag on,
  re-checks the flag on each change, and is disarmed when the patron picks a
  library.
- **The flag turns on mid-session** (a later fetch, for example on returning to
  the foreground): a device with a configuration not yet applied switches to
  the configured library at once, not at the next launch.

A fetch that times out may still activate later without a second post; the
next fetch (scene activation) or the next launch then picks the value up. The
Remote Config hold and the registry wait share one clock per configuration, so
a slow fetch leaves the registry wait only the time that is left.
- **Developer Apply** on the Testing screen
  (`ManagedLibraryDebugOverride.applyReport`): stores the value and applies
  nothing while the flag is off, and says so.

## The restriction to configured libraries

With `restrictToConfiguredLibraries` true, the picker and the Add Library list
offer only the configured libraries (`ManagedLibraryAllowlist`). The first-run
picker cannot be closed without a choice, so a restriction that matches no
library in the registry (a wrong identifier, or a library not yet in it) would
leave the patron with no way into the app. `ManagedLibraryAllowlist.applied(to:)`
lifts such a restriction and shows the full list. The restriction stays when a
permitted library exists but is already added: that list is the Add Library
sheet, which can be closed. The selection failure is still reported by
`ManagedLibraryDiagnostics` (App Store builds only).

Not chosen: an empty picker with a message, because it still leaves the patron
stuck; keeping the picker closable, because the first-run flow has no
library to fall back on.

<!-- anchors
type: ManagedLibraryLaunchCoordinator ManagedLibraryFeatureFlag ManagedLibraryConfigurationWatcher ManagedLibraryPreconfigurator ManagedLibraryAllowlist ManagedLibraryDiagnostics ManagedLibraryDebugOverride RemoteFeatureFlags
member: FirebaseManager.runExclusiveFetch ManagedLibraryAllowlist.applied ManagedLibraryDebugOverride.applyReport ManagedLibraryPreconfigurator.registryWaitLimit RemoteFeatureFlags.isManagedLibraryConfigurationValueSettled ManagedLibraryLaunchCoordinator.launchStep ManagedLibraryLaunchCoordinator.remoteConfigFetchDidFinish
cases: ManagedLibraryFlagReading = on off unknown
test: ManagedLibraryLaunchCoordinatorTests ManagedLibraryFeatureFlagTests TPPAccountListDataSourceTests.testAddLibraryList_WhenRestrictionMatchesNoLibrary_ShowsTheFullList
-->
