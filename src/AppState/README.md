# App state core

This Foundation module implements snapshot storage, streaming archives, and
backup/restore coordination. Shadow Manager's middle archive tab calls the
installed privileged cleaner helper. Its native `SHDWAppStateBackend` adapter
resolves the selected application, controls its processes, and delegates scoped
credential and fingerprint operations to mobile-context workers. The archive
module itself has no UIKit or device-service dependency.

## Manager search index

Manager uses the helper's `queryCatalog` action for bounded pages, title/note/business-note
substring search and the [shared catalogue expression format](../../sdk/AppState/README.md#indexed-list-and-detail).
The index validates fields, operators and argument types before binding the values.
Bundle, search and expression constraints apply to both the count and the page.
For a Manager page or environment query, the helper validates the installed
application and reads its registration and current IDFV from one mobile
preferences snapshot. It skips full container resolution and the identity
worker. A missing or empty stored IDFV leaves the Manager list visible with no
active row. An explicit lookup still requires a valid UUID. Writes keep their
full target validation. When the current or recovery row appears on a page,
the reply reuses it. Only missing context rows need a separate lookup.

`environmentState` looks up the active and recovery rows and an optional selected
`idfv` under the same lock. It skips pagination, counts and the fingerprint BLOB.
A requested but absent selection yields an empty `selectedSnapshot`. Both actions
return `currentSnapshot` and `restorePending` independently of filtered page items.
While a restore or reset is pending, `recoverySnapshot` supplies the recovery
target independently of search and pagination. An active directory slot whose
data has been consumed is projected as `activeWithoutBackup` so Manager can
display the active environment and retain its editable metadata.

The database is `.index/backup-index.sqlite` under the backup root.
It contains one table, `backup_entries`, keyed by `(bundleID, idfv)`. Names and
meanings follow the existing catalog: `title`, `note`, `date`, `version`, `build`,
`digest`, `owner`, and `size`. `version`/`build` describe the app; `digest` is the
saved Shadow display fingerprint. `Fingerprint_Data` is a binary plist BLOB;
`Fingerprint_Config` is JSON TEXT with its original keys and nesting, including
`Localization.Region`. `status` records the saved environment's workflow state;
its shared constants live in `BackupStatus.h`. Reads map the historical
`reset_completed` status to `backed_up` without a bulk database update. `deleteLocked` is a boolean
projection of the authoritative manifest field, defaulting to false when absent.
It is retained for compatibility and no longer controls deletion; index rebuilds
restore the projection from each manifest. Deletion requires SQLite
`businessStatus` to be `dead`, in addition to the ownership and pending-operation checks.

`businessStatus`, nullable `orderedAt`, `businessNote`, and nullable
`businessUpdatedAt` are local business metadata stored only in SQLite. They are
independent of the backup workflow `status`, snapshot `date`, and snapshot `note`.
Order and edit dates are Unix seconds in SQLite and `NSDate` values in indexed
catalog responses. The `editBusiness` action updates the business fields together;
omitting `orderedAt` clears it. Backup upserts and reconciliation preserve these
fields on surviving `(bundleID, idfv)` rows. They are not written to manifests or
transferred by snapshot export/import. Deleting a snapshot deletes its business
metadata; rebuilding a missing or corrupt database cannot recover it from archives.
Additive column upgrades are independent of the existing 0/1 consistency marker.

An upgrade migration imports existing snapshots across all apps in one transaction.
The database version is committed only when that migration completes, so an
interruption can be retried. New snapshots write their in-memory identity values
directly. Searches, pages and ordinary refreshes do not decode state archives;
source-file presence is checked for returned entries. Manager skips the full
SQLite integrity check on ordinary pages. If SQLite reports corruption,
Manager asks before requesting verification and a possible rebuild. Rebuilding
imports the existing backups again and can lose business fields held only in
the index. Busy, inaccessible and newer databases are preserved and reported. Writers acquire the index
gate before the application lock and mark the index incomplete before source
changes. Successful source and index updates restore the completed version;
interruption or failed cache updates require the same unified recovery migration.
Index contention is rejected before source changes, and a failed cache update
cannot turn an already completed backup into a failed backup operation.
Unfinished recovery remains governed by `pending.plist`, and restore/delete/
ownership operations continue to validate original snapshot authority.

## Backup overview

`externalBackupOverview` accepts no options and returns `ShadowBackupOverview1`:
`bundle_id`, `backup_count`, `phone_count`, `rv_count`, `total_size_bytes`, and
`latest_backup_at`. One SQL aggregate reads existing `backup_entries` rows for
that bundle. A missing or dirty index first runs the same migration as the paged
catalog. With a current index, the overview uses indexed sizes directly without
scanning snapshots, reading state payloads, or querying current identity. Counts and totals are zero for
an empty result. The latest date is UTC RFC3339, or an empty plist string mapped
to JSON null by the network adapter. No requester or ownership claim is needed.

## Storage and identity

```text
/private/var/mobile/Library/ShadowBackups/<BundleID>/
  .lock
  pending.plist                  # an incomplete environment switch, reset, or state import
  snapshots/<canonical-IDFV>/
    manifest.plist
    data/                        # new local backups
    state.tar.zst
```

The storage reader distinguishes directory data and legacy `data.tar.zst` by
checking the actual entries. A slot with both is invalid. No SQLite format
column is required. The helper expands a legacy data archive in staging before
switching into it. Extraction verifies the compressed stream as it reads it
and reuses the extracted entry metadata. Legacy archives contain no external
Cookie data.

After stopping the app and its extensions, a switch exchanges the entries of
authorized app, extension, and App Group containers. It also exchanges the
app-specific WebKit, HTTPStorages, Cookies, Caches and Saved Application State
entries in shared storage. Container roots, registration files and the main
container's `StoreKit`, `SystemData` and `Library/SplashBoard` stay in place.
Restoration accepts changed container UUID paths for matching container IDs and
relocates scoped absolute links to the current paths. If `Library/SplashBoard` is
present, the surrounding `Library` directory stays in place and the helper
exchanges its eligible children.

Directory manifests omit mutable `.binarycookies` files from entry metadata and
logical byte totals. New directory captures use `fileChecksums=none` and do not
hash regular file contents. Directory verification checks paths, types, ordinary
permission safety, file sizes and link relationships. Stored timestamps, exact
UID/GID/mode matches and older per-file hashes are outside directory verification.
Metadata remains available for capture, link relocation and legacy conversion. These files remain in the data tree and participate in
normal capture and directory exchange. Older Cookie entry records are ignored
during directory verification and removed when an inventory is next published.
Cookie file sizes, timestamps and hashes remain outside directory verification.
Compressed PAX archives retain whole-archive checksum verification, extraction
metadata restoration and their original verification rules.

Each exchange is atomic on the same filesystem. The pending file records both
IDFVs, pinned entries and progress so a retry can continue after an
interruption. The switch parks the original live file inodes under the outgoing
IDFV when saving it and consumes the incoming data directory. It restores the
incoming logical state and verifies it before clearing the pending file. The
fingerprint and IDFV are committed last. Standalone backup captures a directory
copy because it leaves the active environment in place.

Routine switching checks the planned entries and does not reread their file
contents. Saving the outgoing environment records file metadata and sizes once,
then updates the affected parent directories after the moves. Explicit recheck
validates that inventory and checks contents where the manifest records hashes.

The manifest format is `ShadowAppState2`. Previous single-archive snapshots are
not accepted. It records Bundle ID, IDFV, title, note,
app version/build, backup date, container identities, and separate verification metadata for each archive. `data.tar.zst` contains
only application/group container trees. `state.tar.zst` contains bounded logical
exports: `keychain/records.plist`, `identity/state.plist`, and
`preferences/records.plist`. The identity payload contains complete fingerprint
data and configuration dictionaries without applying the current runtime configuration
schema; unknown fields and preference values are preserved. Container preference files remain in their
original paths in the data archive; the preferences payload also records scoped
iOS preference values for cache-coherent import and external preference domains. Restore locks the fingerprint through the backend.

This app-preferences-only build does not capture, clear or restore shared system
preferences or TCC authorizations. Optional `system` and `permissions` exports
in newer snapshots are accepted and ignored. Application preferences, Keychain
and fingerprint state continue through the existing restore flow.

A backup with the same IDFV updates that snapshot and retains title/note unless
explicitly supplied. Staged data and state pass verification before publication
together with their manifest. Existing directories are exchanged atomically with Darwin
`renameatx_np(RENAME_SWAP)`; the old snapshot is not deleted before publication.
Per-app file locks reject overlapping operations. Storage directories are private
and links are not accepted as storage nodes. On iOS the private storage
wrappers belong to `mobile:mobile` (UID/GID 501), with directories `0700`
and manifest/archive files `0600`. Expanded app data keeps its native numeric
ownership and permissions inside those wrappers. The privileged
helper retains authority over live app containers and Keychain operations; that
authority does not determine backup ownership. The store accepts explicit storage
UID/GID, while its default initializer uses the current effective UID/GID for host
fixtures. Existing root-owned backup trees are migrated once using descriptor-relative
traversal and per-app operation locks. Symlinks, hard-linked files, unexpected
owners/modes, and filesystem boundaries stop migration. Archive contents and
creation/modification timestamps are preserved. Container archive entries preserve their original numeric UID/GID independently
of backup storage ownership, and cannot carry set-user-ID or set-group-ID bits.
The store checks this before publication and again before accepting a saved
manifest, including manifests supplied by mobile-context sync tools. Unsupported
source ownership/permissions fail backup rather than creating an unusable snapshot.

## Phone and RV ownership

New manifests record `owner` as `phone` or `rv`. Missing owner on an existing
manifest means phone; querying never rewrites old backups. `owner_id` is reserved
and exposed as JSON null by adapters. It is omitted from the plist because the
plist format has no null value. This is cooperative ownership for one RV, not
an authentication boundary; no credential, generation, lease or expiry is used.

`claimBundle` checks the current IDFV and pending restoration under the existing
application lock before setting an inactive snapshot to RV. Claim/release are
idempotent. `ownershipBundle`, catalog, and manifest/state downloads remain available to
either side. Downloads do not require `requester`; legacy `phone` and `rv` values
are accepted without comparing them to the saved owner.
Other saved-snapshot operations require `requester` to match the saved owner;
requester defaults to phone. Active capture and restoration remain phone-only.
An RV-owned snapshot cannot be overwritten by a phone backup or restored before
release. Imports cannot change the owner through a supplied manifest.

RV claims before editing or writing back state, passes requester=rv for those writes,
and releases only after publishing and verifying the final state. Failed writes
never implicitly release ownership. An uncertain ownership write is reported as
unknown so callers query ownership before deciding what to do. An unreadable
manifest cannot establish its owner and therefore cannot be deleted; readable
ownership still permits deleting an otherwise damaged archive.

## Archive and checks

`Archive` writes PAX tar with Zstandard level 3. Regular file contents are read in
128 KiB chunks. Every regular file has SHA-256 verification, including binary
files; each complete compressed archive also has SHA-256 and size verification.
Recheck streams the archive without extracting a temporary copy. Metadata is
proportional to the entry count; small serialized identity/Keychain payloads are
bounded at 16 MiB each. This is not constant total memory for arbitrary inventories.

Capture/restore supports regular files, directories, and symbolic links, with
POSIX mode, UID/GID, modification time, and Darwin creation time. Timestamp
seconds and nanoseconds are retained. Archived times are restored for files and
subdirectories; the system-managed container root does not receive archived
creation/modification times. Container content operations can naturally change
its modification time. An internal PAX annotation preserves creation times that
libarchive's standard creation-time field omits (including equal/later creation
times); it is archive metadata and is never installed as an app extended attribute.
Restored-root verification does not require modification times to match the
archive, for any entry type. It still checks content hashes, sizes, types,
permissions, ownership, creation times and link identities. Archive integrity and
source-capture consistency checks retain their timestamp checks; detecting a
concurrent change while reading is distinct from comparing a restored timestamp
with the archived value. Verification itself does not rewrite timestamps.
The module does **not** preserve extended
attributes, filesystem ACLs, or iOS file protection classes. It is not a complete
filesystem image. Regular-file hard links within captured roots share one archived
content entry and are restored with their original inode relationship. Aliases
outside the captured roots are not enumerated or recreated; an in-scope file
remains a self-contained copy when its other aliases are outside the backup.
Special nodes are rejected. Container-manager metadata is excluded from capture and
preserved at the destination; the main app's `Library/SplashBoard` is excluded.
Internal absolute symbolic links are relocated to the current container roots.
External link text is retained without following it. Traversal, duplicate paths,
and link ancestors are rejected; extraction uses descriptor-relative operations.

## Backend and restore contract

The trusted backend must resolve only the selected installed app and authorized
containers/Keychain groups, reject unsafe shared scopes, stop the app and its
extensions, confirm they remain stopped, and flush their preference writers.
It must validate Keychain payloads before mutation and restore the exact authorized
scope. It must preserve fingerprint data/configuration dictionaries, including unknown
fields, and restore them plus the locked flag atomically. Backup/import checks
serialization and identity association rather than applying runtime configuration
field whitelists. It must not alter system IDFV storage. Backend methods
must report failures through `NSError`; progress callbacks should not mutate
the store or application state.

Restore verifies both complete archives and all payloads before clearing target files.
If the app, its extensions and its owned WebKit processes are already absent,
the native stop operation returns immediately. The store checks the target and
storage paths before proceeding.
Before stopping or mutating the target, restore reads its current IDFV from the
backend. If it equals the selected snapshot's IDFV, restoration is rejected
regardless of `saveCurrent`, including an ordinary pending retry. A matching IDFV denotes
the active environment, whose subsequently generated data must be retained.
This comparison uses IDFV, not the displayed fingerprint digest. Optional saving
of a different current environment runs before restore mutations. If that current
IDFV already has a snapshot, saving is mandatory for a new restoration; requesting
`saveCurrent=NO` returns `backup_required` before stopping or mutating the App.
An existing pending recovery still retries without capturing partial live data.


The storage transition barrier is independent of UI progress pacing. Native
directory switching, archive restore and backup use a two-second quiet window
after the last related process exits. During that window the helper checks
processes and container authority; a return of the target resets the quiet window.
Legacy restore retains the additional waits around its own write boundaries.
Backup-and-reset also waits one second between verified backup and reset.
After clearing all containers, restore synchronizes their directory trees, waits
one second, and verifies that no application data reappeared before extraction.
After extraction, it synchronizes all current roots and waits another second
before the unchanged complete content/metadata verification. Any interrupted
wait, restarted target, changed container, or late data stops the operation;
mutation retains the pinned pending recovery source. Waiting never substitutes
for checksum verification or retries a destructive step.

Legacy tar restoration maps archived container identities to the currently
authorized containers and can relocate absolute links to changed container UUID
paths. Directory rotation requires the saved container and external path mapping
to match the current installation, since it moves the subtrees without rewriting
their contents. Every archived container must have an authorized destination;
missing destinations fail before mutation. Credential
records are validated against current authorization rather than requiring the
archived and current group lists to match. The live installation remains pinned
throughout the operation. All current containers are cleared, including newly
added owned containers absent from the snapshot. Only archived roots receive
archived data; additional containers must pass a final check containing only
preserved registration metadata, empty standard directory scaffolding, and
validated empty preference dictionaries materialized by native preference APIs.

A pending record pins both archive hashes and is persisted before restore mutations.
Files, Keychain and scoped iOS preferences are restored and verified before the
fingerprint is committed. Identity commit has durable pending/committed stages.
If an interrupted operation already has the source IDFV active, only verification
and finalization are allowed: that path never clears or restores application
files, credentials, preferences, or fingerprint values. Changed live data fails
verification and is not overwritten. Ordinary same-IDFV restore stays forbidden.
A failed restore may leave partial live data; it does not claim rollback. Pending
state blocks backing up that partial environment and protects the source from
editing/deletion while permitting the appropriate retry. The core never launches
an app automatically.

Snapshot deletion atomically renames the selected directory outside the published
catalog before removing its contents. Interrupted physical deletion is retried on
a later backup/delete operation. The index marks snapshots with unreadable
manifests during migration. A warm query checks the presence and ownership of
the required files. Full verification checks the archive contents. Deletion
requires a readable manifest and protects pending recovery sources.

The coordinator stops the target before work and checks its state at phase
boundaries. Streaming progress only forwards progress events; it does not scan
processes for every file or data block. Final combined verification remains
mandatory.

The device adapter currently exports generic/internet password records; nonempty
certificate, private-key, or identity classes are rejected before restore writes.
Shared/unverifiable container or Keychain ownership is rejected. Ambiguous success
with a NULL export result is an error; item-not-found and typed empty arrays are
valid empty results. Fingerprint writes run as mobile, preserve unrelated app
fields, and save data/configuration/lock in one app-dictionary write. The helper
retains its caller's real UID so the manager can stop its process group on timeout.

Manager allows concurrent metadata reads. Backups, restoration, cleanup and
manual fingerprint refresh share a write gate. An existing backup with the same
IDFV is updated in place. Cleanup of a saved environment requires a backup first.
A failed status check offers another read. An uncertain or partial cleanup
requires inspection before another attempt. A fresh restore defaults to saving
the live environment. Pending recovery uses the designated source and skips
saving incomplete state. A change to the current IDFV invalidates the previous
choice in the restore sheet.

## Build and verification

Host checks use real archive/filesystem code and isolated doubles for device
authority, process control, Keychain, and fingerprint preferences:

```sh
make -C tests verify-app-state
make -C tests verify-backups
```

They require macOS, Xcode command-line tools, and libarchive with Zstandard support
(for example, Homebrew `libarchive` and `zstd`). `ARCHIVE_PREFIX` and `ZSTD_PREFIX`
override dependency locations. Functional checks use ASan/UBSan; a separate
unsanitized workload checks many small files and streaming memory/progress.

Optional iOS cross-compilation uses the existing lane definitions and Theos SDK
selection. One modern lane is built at a time:

```sh
scripts/build-app-state-deps.sh rootless
scripts/build-app-state-core.sh rootless
```

Set `THEOS` as for other repository builds. `PREBUILT_ROOT` and `SDKROOT` may
override dependency storage and the SDK. Dependency sources are checksum-pinned
and built outside the source tree; core outputs go under ignored `build/app-state`.
The compile/link check force-loads the core against static libarchive/Zstandard
and the system SQLite library;
it does not package or install an app. Normal modern-lane dependency provisioning
also builds these libraries; packaged builds link them into the cleaner helper.
Host and compile/link checks do not verify live iOS permissions, Keychain
entitlement behavior, file protection, UIKit rendering, or app compatibility after
restore. Those require device verification before release.

Directory restore checks the stored files, exchanges them with the live
environment, then restores and verifies preferences and Keychain records. It
synchronizes file changes before committing the fingerprint. The older archive
recovery path verifies extracted files against `data.tar.zst` when resuming an
interrupted restore from an earlier version.

## External helper API

The installed helper advertises public operations through `capabilities`.
`externalEnvironmentState` reads the current and recovery summaries.
`externalQueryCatalog` always returns one indexed page, including for an empty
query. Each operation uses the
`state <bundle> <action> <request>` entry point. External requests may use `-`
for a bounded binary property list on standard input (96 MiB maximum). Existing
Manager commands and scoped-worker limits are unchanged. Responses retain the
existing NDJSON envelope containing a base64 binary property-list result.

Catalog and transfer operations do not resolve installed targets or start scoped
credential workers. Current identity is read separately in the mobile preferences
domain; missing identity is represented as an empty string in the property-list
wire result. The network adapter maps that value to JSON null. Malformed identity
is an error. Export returns raw bytes plus manifest/state/data hashes; state
export requires the expected state hash, but no ownership claim or matching
requester. Downloading never changes ownership. Import receives both complete files and
the expected current manifest hash. It protects pending restoration sources
and immutable snapshot fields. Directory backups retain their existing data
tree while `pending.plist` coordinates replacement of the state archive and
manifest. A subsequent write can finish an interrupted import. Legacy backups
use staged publication of the two archives and manifest. State transfers do
not modify the live application.

## Atomic backup and reset

Manager's **Backup and clean** button uses this action. Before cleanup, the
helper saves logical state and parks the original files in the current IDFV's
directory backup on the same filesystem. The live container roots remain in
place. Standard folders are exchanged for empty folders; the main Library
stays in place only if it contains protected SplashBoard data. If
parking is interrupted, Restore can finish parking and recover the old IDFV,
including when the backup has yet to be published. The combined action retains
installed-bundle receipts and system-managed SplashBoard storage. Standalone
Backup keeps using a directory copy.

`backupAndResetBundle:expectedIDFV:reset:error:` keeps the exclusive snapshot lock
through stop/identity validation, verified backup publication, full native reset,
and verification of a new locked fingerprint. The helper action `backupAndReset`
requires only `idfv`. It clears the captured preference scopes and leaves the app stopped.

Before the first cleanup mutation, the verified source is pinned in the existing
pending record with `resetRecovery` and phase `resetting`. Failure or interruption
retains that source: another backup/reset cannot overwrite good data with partial
state. Explicit restore without save-current can replay a pending reset source
into its same live IDFV, including retry after an interrupted fingerprint write.
The reset-recovery marker survives identity-pending until identity commitment;
ordinary same-IDFV restoration remains prohibited. Catalog exposes `resetPending`
for the Manager's recovery action. Successful verified reset removes pending.

Known reset errors retain `backupIDFV` and `step`; the shared SDK forwards these,
and HTTP maps the saved identity to `backup_id`. Timeouts remain unknown and are
never replayed automatically. Device cleanup permissions and UI behavior still
require separate live validation; host fixture results do not establish those.

## Explicit discard and reset

`discardAndResetBundle:expectedIDFV:reset:error:` is a separate opt-in operation
for discarding the live environment. It shares stop/identity checks, the exclusive
App directory lock, native cleanup callback and final changed/locked fingerprint
verification with backup/reset. It never captures or publishes a snapshot; existing
snapshots stay unchanged. If the current IDFV already has a snapshot, discard is
rejected with `backup_required`; use `backupAndReset` to save current changes first.
Pending restoration and foreign snapshot ownership remain
blocking conditions. With no captured source, no backup recovery record is created.
Failures once reset begins report `stateMayBePartial`; a lost response does not
authorize automatic replay. Success omits `backup_id` and returns `previous_idfv`,
`current_idfv`, `reset=true`, `verified=true`, `backup_created=false`.

## Current saved fingerprint query

The helper action `externalActiveFingerprint` returns only the requested Bundle
ID's current `Fingerprint_Config` and `Fingerprint_Data`, availability, lock state
and effective enable state. It uses a shared application session lock without
opening the snapshot store, resolving application containers or running workers.
It synchronizes the mobile preferences suite and reads one complete persisted
settings domain, using the same domain's global switches. If no persisted domain
exists, a scoped CFPreferences read supplies the selected application and enable
switches. A persisted empty domain does not resurrect a cached deleted profile.
No fingerprints are generated and no settings are written by this query. See the
shared SDK contract for JSON representations and missing/invalid-data behavior.
