# Shadow AppState client

This Foundation-only SDK invokes the installed Shadow helper on demand. It does
not start a daemon or access backup files. Shadow Manager and external adapters
compile `SHDWAppStateClient.m` with the headers and `.inc` file in this directory.
The Manager also uses this transport for cleanup. Storage rules remain in Shadow AppState.

Call `invokeAction:bundleIdentifier:request:progress:error:` on a worker queue.
Progress executes on that queue. UI callers dispatch progress/completion to their
UI queue. Resolve the package-owned helper path using the consuming product's
bootstrap path API. The client checks the installed helper's file authority;
missing or incompatible Shadow is an error, without a legacy implementation fallback.

External adapters first request `capabilities` and require API version 1, format
`ShadowAppState2`, and the requested operation in `operations`.

| Action | Request | Result |
| --- | --- | --- |
| capabilities | empty dictionary | apiVersion, format, operations |
| externalActiveFingerprint | empty dictionary | bundle_id, source, available, enabled, locked, current_idfv, fingerprint_config, fingerprint_data |
| externalBackupOverview | empty dictionary | format=ShadowBackupOverview1, bundle_id, backup_count, phone_count, rv_count, total_size_bytes, latest_backup_at |
| externalCatalog | empty dictionary | bundle_id, current_idfv, backups |
| externalQueryCatalog | search/region/offset/limit/dateOrder/businessStatus/orderedFrom/orderedTo/sortBy | bundle_id, current_idfv, backups, total, next_offset, has_more, restore_pending, current_snapshot, recovery_snapshot |
| externalBackupDetail | idfv | bundle_id, backup (including Fingerprint_Data as NSData) |
| externalEdit | idfv, metadata containing title/note | edited |
| backup | optional metadata containing title and/or note | concise snapshot metadata |
| restore | idfv, saveCurrent | restoration result |
| externalDelete | idfv | deleted |
| externalVerify | idfv | verified |
| externalOwnership | idfv | idfv, owner |
| externalClaim | idfv | idfv, owner=rv; inactive only |
| externalRelease | idfv | idfv, owner=phone |
| exportState | idfv, part (manifest/state), stateSHA for state | data (NSData), manifestSHA, stateSHA, dataSHA |
| importState | idfv, manifest/state (NSData), expectedManifestSHA | imported |


### Saved CookieJar

`cookieGet` accepts `idfv`, `url`, and optional `requester`.
`cookieSet` additionally requires `setCookies`, an array of individual response
Set-Cookie headers. Both return `cookies` and `cookieString` for the URL.
Cookie objects contain `key`, `value`, `domain`, `path`, `secure`, `httpOnly`,
`hostOnly`, `session`, and, when available, `expires` (Unix seconds) and `sameSite`.

`cookieJarForBundleIdentifier:idfv:` binds the Objective-C client to a saved Jar.
Its `getCookies:error:`, `getCookieString:error:`, `setCookie:URL:error:` and
`setCookies:URL:error:` methods invoke these actions. Configure the Jar's
`requester` to match backup ownership. Calls run on a worker queue.

The initial implementation supports the main container's existing
`Library/Cookies` directory in `data/` backups. CFNetwork works on a private
temporary copy. Mutable Cookie files are omitted from directory manifest entries
and their logical byte total. Writes use the existing import journal for the Cookie
file alone; an older manifest is normalized once during the first write.
Directory verification ignores recorded Cookie size, dates and checksums from
older backups. Cookie directory modification times may change.
Active environments fail with `active_environment`, pending restoration with
`busy`, legacy archives with `unsupported_operation`, and unsupported storage
with `cookie_store_unavailable`. Session-only writes are rejected because
CFNetwork drops these cookies when reopening the saved file. Persistent-cookie
expiration/deletion is supported. Writes are never automatically replayed after
a transport error with `outcomeUnknown`.

`externalActiveFingerprint` reads the selected Bundle ID's current saved settings,
independently of backup storage and installed application containers. `source` is
`stored_settings`: this is not evidence of the fingerprint loaded in another running
process. It does not refresh, generate, lock or persist a fingerprint. `enabled`
uses the existing application/global enable policy and fingerprint registration;
disabled profiles still expose their saved data. Missing data yields
`available=false` and an empty `current_idfv`. Absent raw data/configuration keys
are omitted from the plist result; HTTP adapters represent them as null. Existing
configuration/data keys are preserved, with dates encoded as Unix seconds and
binary values as base64 strings. Invalid stored data/configuration is an error.

Saved-state import/edit/delete/verify accept optional `requester` (`phone`
or `rv`, default phone). It must match the manifest owner. Manifest/state exports
do not require a requester or matching ownership. This cooperative
single-RV context carries no credentials or generation. Backup/restore always
operate on behalf of the phone. Ownership queries and catalog are unrestricted;
JSON adapters supply reserved `owner_id: null` (omitted in plist transport).

The current_idfv empty string represents absent identity in the property-list
transport. JSON adapters translate it to null. Malformed identity is an error.
Catalog entries retain Shadow's unavailable and recovery flags. A catalog does
not perform full archive verification.

Exports are bounded to 16 MiB for the manifest and 64 MiB for state. Imports are
sent through a private unlinked stdin file rather than process arguments. The
complete import must fit the 96 MiB encoded request bound. Import compares the
original manifest hash under the app lock, protects pending recovery sources,
validates both archives and payloads, then publishes the complete snapshot with
an atomic directory exchange. Application data is copied locally, not uploaded.
No live application state is restored by import.

No mutation is automatically retried. `outcomeUnknown` means the caller must
inspect the snapshot before deciding on another explicit operation. HTTP chunk
staging belongs to the network adapter; partial chunks never publish files.

Consumers pin a Shadow revision, compile only this SDK, and call the installed
Shadow execution entry. A pinned SDK revision does not imply the installed helper
supports it; capability negotiation remains required. Public HTTP field names,
authentication, operation IDs, and streaming remain in the consuming product.

Verification: `make -C tests verify-backups` exercises real archive/store code,
SDK process transport, Manager coordination and native adapter doubles. Device
permissions and real application restore behavior require separate device checks.

Stable failures retain the human-readable message while supplying `errorCode`
in `NSError.userInfo`, plus `sourceDomain`, `sourceCode` and optional `posixCode`
for diagnostics. `stateMayBePartial` and `outcomeUnknown` remain independent:
a known failed restore can leave partial live state without losing its outcome.
Clients must not parse localized messages to identify errors. Examples include
`busy`, `invalid_request`, `shadow_unavailable`, `restore_pending`,
`active_environment`, `ownership_conflict`, `snapshot_unavailable`, `invalid_archive`,
`permission_denied`, `operation_failed` and `outcome_unknown`.

Backup and restore execute the same existing helper actions used by Manager.
Omitted backup metadata retains the normal Shadow defaults; individual title
or note updates preserve the other value for the same IDFV. Restoration retains
Shadow's same-IDFV and pending recovery behavior and never launches the app.
If the current IDFV already has a snapshot, a new restore requires `saveCurrent=true`;
otherwise the helper returns `backup_required` before stopping or mutating the App.
The HTTP adapter defaults saveCurrent to true; an explicit pending retry uses
false. External deletion and full verification operate on saved storage without
resolving live application containers or launching device workers.

The `backupAndReset` action accepts only the expected current `idfv`. Shadow
owns mandatory verified backup and full reset in one operation; callers must not
compose independent cleanup commands or retry after transport loss. A helper
capability check must include `backupAndReset` before invoking it. Known failures
retain `backupIDFV` and `step`; interruption remains `outcomeUnknown`.

### Explicit discard/reset

`discardAndReset` accepts only the expected current `idfv`. It stops the selected
App and uses the same full cleanup and changed-identity verification as
`backupAndReset`, but creates no snapshot or backup recovery archive. The caller
must explicitly choose to discard the live environment. Existing snapshots are
retained. An existing snapshot for the current IDFV rejects discard with
`backup_required`; callers must explicitly use `backupAndReset` instead.
Pending restoration and ownership conflicts are rejected. Success is
`{previous_idfv, current_idfv, reset:true, verified:true, backup_created:false}`
without a `backup_id`. Check the helper capabilities for `discardAndReset`;
older installed helpers do not support it. Interrupted mutations are unknown,
and failures after cleanup begins report possible partial live state. Do not
replay the mutation after a lost response.

Catalog queries accept optional `dateOrder: "asc" | "desc"` (default `"desc"`),
`sortBy: "date" | "orderedAt"` (default `"date"`), `businessStatus`, and
`orderedFrom`/`orderedTo` Unix seconds (inclusive start, exclusive end).
Use `businessStatus: "set"` to include all backups with an assigned status.
The current IDFV remains first; missing order dates sort last after that pin,
and equal dates use IDFV ascending. Search also matches `businessNote`.

Manager's `editBusiness` action takes `idfv` and a `business` dictionary containing
`businessStatus`, `businessNote` (at most 1000 characters), and optional positive,
finite Unix seconds `orderedAt`. The edit replaces these business fields together;
omitting `orderedAt` clears it. `businessUpdatedAt` is set by storage. Status codes
are `unset`, `listing`, `listed`, `ordered`, `printed`, `shipped`, `awaiting_inspection`,
`withdrawing`, `completed`, `item_verification`, and `dead`. The result is `{edited: true}`. These local
SQLite fields appear in indexed queries; they do not alter snapshot manifests,
the snapshot note, or the snapshot transfer format.

### Indexed list and detail

`externalCatalog` retains its existing full-list response and accepts no query options.
`externalQueryCatalog` uses the same validated query parameters as Manager, except
that external callers cannot request `refresh` or an index rebuild. The default
page size is 100 and the maximum is 200. Search matches title, note and businessNote;
region matches `Fingerprint_Config.Localization.Region`. Business status `set`
means any status other than `unset`. Order dates use Unix seconds and a half-open
range `[orderedFrom, orderedTo)`. `sortBy` accepts `date` or `orderedAt`;
`dateOrder` accepts `asc` or `desc` (default). Current identity is ordered first
among matching rows, followed by the requested order and IDFV as a stable tie-breaker.
`total` counts matching rows, not all backups. Offset pages are live queries;
changes between calls may shift rows, so clients should restart paging after a mutation.

The paged result includes all non-BLOB SQLite fields and normal availability flags.
`Fingerprint_Config` is a dictionary; `Fingerprint_Data` is omitted from backups,
current_snapshot and recovery_snapshot. The latter two are independent of the page
filters and represented by empty dictionaries when absent in the plist transport.
`externalBackupDetail` looks up one `(bundleID, idfv)` and returns the same metadata
plus the saved Fingerprint_Data binary plist as NSData when present. It does not
read Keychain, apply a fingerprint or restore a snapshot. Both actions read current
identity from saved settings without resolving installed app containers or starting
scoped workers. A missing detail returns `snapshot_unavailable`; old helpers are
rejected through operation capability negotiation.
