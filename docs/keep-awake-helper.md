# Keep Mac awake: helper updates and leftover recovery

Design note, 2026-12-11. Covers the root side of keep-awake. The app side is 0.3.4:
the switch turns off on failure, the card detects sleep left off (with the helper's
unprivileged `--check`), and it offers **Restore sleep** or, for Dial's own
leftover, the switch.

## Problem

Keep Mac awake runs a root helper that sets `pmset -a disablesleep 1` and restores `0`
when the session ends. On 2026-11-23/24 Dial went down with keep-awake on, and sleep
stayed disabled. Two gaps made that permanent:

1. **No recovery.** When the helper itself dies (SIGKILL, crash, shutdown, power loss)
   it cannot restore. Every later session then saw `SleepDisabled` already on, could
   not tell whether Dial or someone else set it, and refused with `error baseline`.
2. **No update path.** Setup reused any existing helper install as it was, and the app
   only checked the broker's protocol version. A helper fix never reached a Mac that
   already had the helper. Bumping the version made setup refuse the old install
   (`incompatible`), so it could not be replaced either.

## Ownership marker (helper, protocol 2)

A root-only file, `/var/db/io.github.eroyun.dial.awake.owned`, proves that disabled
sleep is Dial's own leftover.

- **Written** before the helper first runs `pmset -a disablesleep 1`, with
  `O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600, flushed (`F_FULLFSYNC`) and its directory
  synced. Any disabled state Dial can cause is therefore marked.
- **Removed** only after a restore is verified by reading the setting back. A failed
  restore keeps it.
- **Recovered** when a new session starts. While holding the session lock and before
  `ready`. The lock moved from `/var/run`, which the `daemon` group can write, to
  `/var/db`, where only root can unlink it. A live session therefore cannot be mistaken
  for a leftover by a second helper. A surviving version 1 helper uses the old lock but
  writes no marker, so a version 2 helper refuses its state instead of recovering it.
  - no marker: unchanged rules; disabled sleep is someone else's and is refused,
    never changed;
  - marker and sleep normal: stale marker (crash between restore and removal),
    removed without writing anything;
  - marker and sleep disabled (persisted, or persisted with the kernel reset):
    restore to false, verify, remove the marker, then continue the normal session;
  - marker and the setting unreadable or the restore unverified: refuse, keep the
    marker for the next attempt;
  - marker that is not a root-owned 0600 regular single-link file: refuse, never
    touch it.
- `/var/db`, not `/var/run`: `/var/run` is cleared at boot, while the leftover
  `SleepDisabled` survives a shutdown.

How the app uses the marker (`SleepSetting` in `Sources/Dial/KeepMacAwake.swift`):

- `/var/db` is world-readable, so the app sees whether the marker exists without
  root and without reading it. A test keeps the app's path equal to the helper's.
- Sleep left off and the marker present: the card says an earlier Dial session left
  sleep off and lets the switch through. Turning it on makes the helper recover
  before `ready` (no password). Turning it off then restores normal sleep.
- Sleep left off and no marker: the switch is blocked (the helper would refuse
  too), and **Restore sleep** runs `pmset -a disablesleep 0 && rm -f <marker>` with
  one administrator prompt. Removing the marker there keeps a restore outside the
  helper from leaving a stale marker behind.

- A Dial leftover that the helper fails to recover (its `pmset` or the read-back
  fails, so every start ends in `error baseline`) stops being offered to the switch.
  The card falls back to **Restore sleep** until it sees sleep restored.
- Session failure messages point at the card, never at a bare `pmset`, because a
  restore outside Dial would leave the marker behind.

Stopping the broker (version 2): launchd sends SIGTERM on bootout, upgrade and
shutdown. The broker passes SIGTERM to its running helper and waits up to 10 s for it
to restore sleep and exit (its `pmset` is bounded at 5 s). The launch configuration
sets `ExitTimeOut` to 15 s, because launchd's default is system-defined. The broker
signals only the helper's own process ID. `Process.terminate()` signals the helper's
whole process group (checked with a probe), which would also kill a `pmset` the
helper is running, such as its restore. The XPC cancel path also signals only the
helper now.

Nothing runs at boot: the broker stays on demand (no `RunAtLoad`). After a shutdown
with keep-awake on, sleep stays off until Dial opens again. Unless the user turned the switch off,
Dial then starts a session, which recovers it, and ends that session at once on battery. Leftovers from
helpers before protocol 2 have no marker and need **Restore sleep**.

Remaining stale-marker risk: a marker over normal sleep is cleared, without writing,
by the next session. It is harmful only if another tool disables sleep before then.
It arises from a crash between writing the marker and the first enable, a failed
marker removal, or a manual `pmset -a disablesleep 0` outside Dial. In that case the
next keep-awake start restores sleep, changing a setting Dial did not make.

## Updating installed helpers

`DialAwakeBrokerInfo.protocolVersion` is the payload version: installed helpers are
replaced only when it changes. It is now 2.

- The app checks the broker's version. A mismatch runs setup again, which costs one
  administrator prompt per bump.
- Setup replaces the installed files when the configuration is older, or when a
  complete installed payload's signing hashes differ from this app's. One example is
  version 1 files left without a configuration by an interrupted version 1 setup.
  Otherwise they would be reused under a version 2 configuration, and the old broker
  would refuse to start on every attempt.
- Setup reads the installed launch configuration. Only configurations Dial installed
  are recognized (`AwakeBrokerPolicy.installedVersion`: exact shape for that version,
  numeric version 1…current). A newer version (downgrade) or an altered file is refused
  and never replaced.
- An older version is upgraded in this order:
  1. The installed `app.requirement` must accept the new app, so only the signer that
     installed the helper can replace it. The old directory must hold exactly the
     three payload files.
  2. The new payload is staged and signature-checked next to the live directory.
  3. The service is booted out, and launchd's `print` must confirm it is gone.
     Setup runs only when the app has no session. A version 1 broker ignores the
     helper on bootout. The helper runs in its own process group, so launchd's
     SIGTERM to the broker does not reach it; it may be left running, or killed
     without a marker, and then its leftover needs **Restore sleep**.
  4. The payload directory is swapped atomically (`renamex_np RENAME_SWAP`), and the
     old one is deleted.
  5. Last, the launch configuration is swapped atomically.
  6. The normal setup checks run, and the service is bootstrapped.

  A crash at any step leaves an older or missing configuration, or a payload that
  differs, and the next setup upgrades again. A partial directory under an older
  configuration (only from installs before atomic publishing) is refused rather than
  repaired.
- `Tools/DialAwakePayload.version` records the version with a hash of the helper,
  broker, shared protocol file and launch plist. A test fails when they change, so
  each change needs a decision: bump the version if it must reach existing installs,
  or re-record the hash for a change that need not (comments, for example).

## Verification

- Hardware-free (`./scripts/test-all.sh`, `Tests/DialAwakeHelperTests.py`): marker
  lifecycle, recovery after a SIGKILLed session, the refusal cases, the lock
  protecting a live session, recognition of older and newer configurations, and the
  payload version guard. The new helper tests fail against the previous helper.
- `renamex_np(RENAME_SWAP)` was checked on this Mac's APFS data volume for both
  directories and files, without root.
- An independent review found that a missing configuration could be paired with
  old version 1 files. Setup now handles that case by replacing the files.
- **Not tested on a real Mac:** the root upgrade itself (administrator prompt, bootout,
  swaps, bootstrap) and the marker under `/var/db` with real `pmset`. Both need a
  Developer ID-signed build and an administrator password.
