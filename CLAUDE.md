# Working in core

This is the XPRS core (`xprs_core`): what the app and the server edition both
run. `../app/docs/architecture.md` governs it (§2a is about this repo) and
`../app/docs/performance.md` governs its cost. Read both before writing code.

## MUST: architecture.md and performance.md, before AND after writing code

These are standing rules for every session in the xprs tree, every time:

1. **Before** planning or writing any code, read `../app/docs/architecture.md` (in full, including
   "Before and after writing code" at its top) and `../app/docs/performance.md` §8 (at least §8.5
   and §8.31). In the plan, name the architecture.md §3 layer of every piece
   (core, wapp, screen) and how it learns of changes (which event it listens
   to). Do not start coding before this read, even for a small fix.
2. **While** writing: no `Timer.periodic` / `Stream.periodic` under a minute
   (also when the interval is passed by a name), no sleep in a loop, no
   one-shot timer re-arming itself while there is nothing pending. Wait for
   the event that says it happened, with a one-shot deadline; if the event
   does not exist, add it in the layer that knows (architecture.md §3,
   "Change arrives as an event"). The host never compares a wapp's name;
   the wapp declares what it needs.
3. **After** writing, before committing: run the guard
   (`cd ../app && xbuild $HOME/flutter/bin/dart tool/arch_guard.dart`) and
   `test/arch_guard_test.dart` in the app; both must pass with no new
   violation. Then re-read the diff against architecture.md's checklist: the
   guard matches spellings, and a shape it misses is still a violation (widen
   the rule and add its sample to `test/arch_guard_test.dart` the same day).
4. A violation is fixed, never `arch-ignore`d and never baselined, even when
   it is outside the current task. When a baselined line is fixed, shrink the
   baseline (`--baseline`) and check the diff only removes lines.

## Rules

1. **No Flutter, no app.** Nothing here imports `package:flutter`, a Flutter
   plugin, or anything from the app. `dart analyze` and `dart test` must pass
   with plain Dart. If the core needs something only a host has, it asks
   `CoreHost` (`lib/src/platform/core_host.dart`); add a seam only when there
   is no other way, keep it to the calls actually made, give it a headless
   default, and wire the app's answer in `../xprs/lib/boot/core_host_app.dart`.
2. **The core does not know a wapp.** No wapp name in code: not a comparison,
   not a storage folder, not a notification source. Raise a notification by
   topic (`core:nostr`) and let the host route it; offer a capability every
   wapp can use.
3. **Screens forward intent; the core decides.** Lanes, retries, custody,
   reachability verdicts and fetching are decided here, behind a method that
   takes the intent (`RnsService.react`, `RnsService.inReach`), never by the
   caller.
4. **The web build compiles this.** `dart:io`, `dart:ffi`, `dart:isolate` and
   FFI go in a `*_io.dart` behind a conditional export (`fs.dart`,
   `os.dart`, `off_thread.dart` are the pattern).
5. **Cost rules apply** (performance.md §8): no sub-minute poll, no whole
   file on the heap, no page fetched to count, nothing unbounded that grows per
   packet or per peer, a `perf:` counter for any worker, never a person's words
   in the log.

## Before committing

From the app repo (it scans this one with the app's rules):

```sh
cd ../xprs && dart tool/arch_guard.dart      # must say clean
```

Here:

```sh
dart analyze && dart test
```

A violation the guard reports is fixed, not baselined. Re-baselining is for
code that MOVED (the same rule and line reappearing under `../core/`), and the
commit says so.

## Moving code here from the app

Keep the app's path under `lib/src/`, leave a one-line export shim at the old
`lib/` path, move the tests that only touch moved files (`flutter_test` becomes
`test`), and check: the app's analyzer reports nothing new, the guard is clean,
both test suites pass. `docs/reusable.md` describes the pattern.

## Reusable code

Keep `docs/reusable.md` current: read it before writing something new, add to
it when you write something others should reuse, and ask when unsure whether
something belongs there.
