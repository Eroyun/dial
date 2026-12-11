# Keep Mac awake: helper updates and leftover recovery

Design note, 2026-12-11. Covers the root side of keep-awake; the app side (the switch
turning off on failure and the **Restore sleep** button) shipped in 0.3.4.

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
- **Recovered** when a new session starts. While holding the session lock (so a live
  session can never be mistaken for a leftover) and before `ready`:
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

Recovery runs when keep-awake is next turned on. Nothing runs at boot: the broker stays
on demand (no `RunAtLoad`), so after a shutdown with keep-awake on, sleep stays
disabled until the next keep-awake start, or until **Restore sleep** is used.
Leftovers from helpers before protocol 2 have no marker and still need
**Restore sleep**.

Accepted risk: if sleep was restored by hand (`pmset` or **Restore sleep**) and later
disabled again by the user, the stale marker makes the next Dial session restore it.
That needs a manual restore, then a manual disable, then turning on Dial's keep-awake,
which disables sleep anyway for as long as it runs.

## Updating installed helpers

`DialAwakeBrokerInfo.protocolVersion` is the payload version: installed helpers are
replaced only when it changes. It is now 2.

- The app checks the broker's version. A mismatch runs setup again, which costs one
  administrator prompt per bump.
- Setup reads the installed launch configuration. Only configurations Dial installed
  are recognized (`AwakeBrokerPolicy.installedVersion`: exact shape for that version,
  numeric version 1…current). A newer version (downgrade) or an altered file is refused
  and never replaced.
- An older version is upgraded in this order:
  1. The installed `app.requirement` must accept the new app, so only the signer that
     installed the helper can replace it. The old directory must hold exactly the
     three payload files.
  2. The new payload is staged and signature-checked next to the live directory.
  3. The service is booted out, and launchd's `print` must confirm it is gone. A
     running helper gets SIGTERM and restores sleep.
  4. The payload directory is swapped atomically (`renamex_np RENAME_SWAP`), and the
     old one is deleted.
  5. Last, the launch configuration is swapped atomically.
  6. The normal setup checks run, and the service is bootstrapped.

  A crash at any step leaves an older configuration, which the next setup upgrades
  again. A current configuration therefore always comes with a current payload.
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
- **Not tested on a real Mac:** the root upgrade itself (administrator prompt, bootout,
  swaps, bootstrap) and the marker under `/var/db` with real `pmset`. Both need a
  Developer ID-signed build and an administrator password.
