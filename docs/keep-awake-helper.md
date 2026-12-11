# Keep Mac awake: helper updates and leftover recovery

Design note, 2026-12-11. Covers the root side of keep-awake. The app side (the switch
turning off on failure, and the **Restore sleep** button) is 0.3.4, on branch
`claude/great-mayer-aa0f6f`, which is not merged yet.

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

Recovery runs when keep-awake is next turned on. Nothing runs at boot: the broker stays
on demand (no `RunAtLoad`), so after a shutdown with keep-awake on, sleep stays
disabled until the next keep-awake start, or until **Restore sleep** is used.
Leftovers from helpers before protocol 2 have no marker and still need
**Restore sleep**.

Open decision: a stale marker over someone else's setting. When sleep is restored
outside Dial (`pmset`, or 0.3.4's **Restore sleep**, which runs `pmset` only), the
marker stays. If another tool then disables sleep before Dial's next keep-awake start,
that start restores sleep and so changes a setting Dial did not make. It needs: a
leftover, then a restore outside Dial, then another writer, then turning on keep-awake.
Rarer sources: a crash between writing the marker and the first enable, or a failed
marker removal. The main source closes if **Restore sleep** also removes the marker.

Interaction with 0.3.4: that app blocks the switch and shows only **Restore sleep**
whenever `--check` reports sleep disabled. With both merged, a leftover is cleared by
**Restore sleep** (one administrator prompt), and the helper's own recovery runs only
when the setting reads as persisted-on with the kernel reset (`--check` reports
unknown). Letting the switch through when the leftover is Dial's (the marker exists:
`/var/db` is world-readable, so the app can see the file without reading it) would
recover without a prompt.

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
     Setup runs only when the app has no session. What launchd does to a helper
     still running at bootout (SIGTERM, SIGKILL or orphaned) is unverified. A killed
     version 1 helper leaves no marker, so its leftover needs **Restore sleep**.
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
