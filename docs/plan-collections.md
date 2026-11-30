# Plan: collections, one organized way to share files (2026-11-30)

The goal: people share files as **collections**, curated trees of files that
change over time, the way Arca's circles build them. Archivers keep them, and
anyone reads them over whatever lane reaches a holder. This plan sits on top of
`plan-file-sharing.md`, which moves the bytes of one large file. This plan is
about how files are grouped, versioned, described, found and kept.

## 0. Decisions (owner, 2026-11-30)

- **Versioned snapshots.** A collection is a series of immutable versions. The
  NOSTR op-log folders (`folders/`, `ntorrent1…` links) are not the model for
  sharing. They stay only as long as something still uses them.
- **zx is the collection container.** One sealed `.zx` file holds the versions,
  the signatures, the catalog, the metadata and the search index, all
  compressed.
- **Marca (Proof of Keeping) comes later.** §7 lists what this plan keeps
  ready for it. Nothing is built for it now.
- **BitTorrent is an optional bridge, not built.** `ih:` and magnets stay in
  the spec (§7.7.5). Nothing new is wired. TorrentService is not on any default
  path (§6).
- **I2P is dropped for now.** No collection work targets I2P.

## 1. What each project brings

| Need | XPRS today | Arca | zx | Taken from |
|---|---|---|---|---|
| File identity | `file:<sha256>.ext` (§7.7) | sha256 (+sha1) | sha256 per entry | XPRS, unchanged |
| Moving bytes | piece lists (§7.7.2), resumable fetcher (plan-file-sharing §2.2), `cmd:file`, HTTP Range | 24 KiB I2P chunks | — | XPRS |
| Who holds what | §12.9.2 holder records, DHT providers | `providers[]` in the head | — | XPRS (§4) |
| Versions | XFL1 snapshot, flat, never read back | head kind 30780 + changes 4782 | **generations**: append-only, every earlier state readable, per-file timeline (zx-format §9.1) | zx |
| Who may change it | — (op-log keyset in folders/) | admin + moderators | **Seals**: NOSTR admin + maintainers, BIP-340, role changes signed (zx-format §17) | zx (same model as Arca) |
| Proposals from anyone | — | suggestions 4781, accept/reject | — | Arca's idea, XPRS words (§3.3) |
| Description, search | `name:`, `tag:` on `t:file` | sidecars `arca-manifest/1`, comments, likes | **zxdb** metadata tables (Arca-compatible, `.import-arca`), BM25 full text, TLSH similarity | zx tables, Arca format |
| Compression, dedup | — | — | per-block codecs, dedup across generations | zx |

Aurora (github.com/geograms/aurora, archived) is the project XPRS's folders
and torrents came from. Its docs are already in XPRS in newer versions
(`app/docs/torrents.md`, `folders.md`). It adds nothing this plan lacks.

## 2. A collection is a sealed zx catalog

```
music-archive.zx
├─ generation 1 … N        each one is a version of the collection
│   ├─ Index               the tree: path → entry
│   └─ Seal                signed by the admin or a maintainer, chained to N-1
├─ zxdb tables
│   ├─ files               path, file ref (sha256.ext), size, piece-list ref
│   ├─ zx_meta / layers    title, description, tags, language… (arca-manifest/1)
│   └─ full-text index     search inside the collection with no network
└─ small entries           covers, subtitles, sidecars, the README: the bytes themselves
```

- **Large files are references, not contents.** The rule in performance.md §8.9
  stays: a large file gets a path on disk and is moved by
  plan-file-sharing §2.2. The catalog names it by `file:` ref, size and
  piece-list ref. Small things (below a threshold to measure, for example
  256 KiB) live inside the zx, so a catalog is useful with no other fetch.
- **A "full" collection is the same format with every file inside.** That is the
  form for a USB stick or an offline handover. It is still one file, sealed and
  compressed. A reader treats an entry that is inside as already held.
- **Versions come free.** "The collection as of 2026-09-01" and "every version
  of this file" are zx operations (`-mversion=`, `-mtimeline=`).
- **Roles come free.** The admin and maintainers of a collection are the zx
  Seal's admin and maintainers. Adding a moderator, handing the collection over
  and switching sealing off are already specified (zx-format §17.3).
- **Forking is copying.** Anyone may keep the file and start a new seal under
  their own key. That makes a different collection, told apart by its npub
  (zx-format §17.4), which is Arca's fork.

## 3. On the wire: existing XPRS words only

### 3.1 Announcing a version
The admin (or a maintainer) publishes the catalog as a file, with
`t:file kind:collection file:<sha256 of the catalog>.zx size: count: name:`.
`kind:` takes a new value, not a new word, as `kind:folder` did
(§7.7.3). This signed record is also the outside record that
zx-format §17.4 asks for against rollback: a reader that saw version N's ref
refuses an older catalog offered as the newest.

### 3.2 Fetching a newer version cheaply
A zx file only grows. A holder of version N already has every byte of
version N+1 up to N's end. It asks for the tail with `cmd:file off:` (§11.2),
or with an HTTP `Range:`, and then checks the result:
- the new Seal chains to the one it already trusted;
- the whole catalog's sha256 matches the announced `file:`.

On the common edit (a few files added) that is kilobytes, even for a large
collection, so a catalog update can cross Bluetooth.

### 3.3 Suggestions
Anyone may propose an addition, removal or edit by sending the collection's
admin a message that refers to the collection and attaches the files or a
small patch catalog. A maintainer accepts by writing it into the next
generation. Refusing needs no wire at all. Which existing words carry the
proposal is settled in step 4, and no new word is added (memory: no new wire
words).

## 4. Finding collections and their files

- **One kind of holder record, in the spec.** §12.9.2's `t:file f:<holder>`
  records and the DHT `ProviderRecord`s say the same thing. Step 1 picks one
  as the source of truth and writes the other as a cache of it. Records expire
  when the file is evicted (§12.11.1). Today they never do.
- **Archivers are asked, not the heard table** (the rule that discovery goes
  through archivers). An archiver answers "which collections match these
  words" from the catalogs it keeps, using each catalog's full-text index. It
  adds no service of its own.
- **Following a collection** replaces plan-file-sharing §2.3's XFL1 following:
  - fetch the catalog;
  - diff it against the version held, as a zx diff of two generations;
  - fetch the missing files newest first, within a budget.
  - A file dropped from the newest version is dropped after a grace period.
- **XFL1 stays as an export.** Writing a flat XFL1 listing from a catalog keeps
  §7.7.3 readers working. The listing is no longer the thing that syncs.

## 5. Archivers keep collections

- **Store classes.** An archiver's file store already has three classes:
  cached, deposited and declared/pinned (§12.11.1). "Keep this collection"
  marks every file of its current version as pinned, within the budget the
  owner set. That matches Arca's "keeper".
- **Partial holders seed as they fill** (§7.7.2, and plan-file-sharing step 2
  asks `q:have`).
- **Phones keep catalogs and the files they open.** A phone keeps whole
  collections only if its owner chose to. This is the same rule as Arca's
  light clients.

## 6. Clean-up this plan implies

- **Four ways of moving bytes become one.** The resumable piece fetcher stays.
  The ntorrent piece engine is folded into it, and so is the I2P swarm
  (`i2p/i2p_swarm.dart`) or it is left unused. TorrentService:
  - stays out of the default fetch order;
  - its hidden seeding inside `hal_media_infohash` and `seedAll` stops;
  - its copy of every seeded file into `share/` goes.
- **Piece lists:** the code uses the spec's binary `.xpl` (plan-file-sharing
  step 5). The spec's summary line that says "`sha size` per line" is fixed.
- **Size limits:** one table in the spec (896 B, 32 KiB, 2 MiB stranger HTTP,
  16 MiB chat, 256 MiB `cmd:file`, staff), each with its reason.
- **§37 status rows:** updated, including "Deterministic torrents: implemented".

## 7. Ready for the marca later (nothing built)

- **Proof of Keeping** needs a stable, Merkle-hashed unit of storage. zx blocks
  already have digests chained into each Seal's `data_hash` (zx-format §17.1),
  and the files have piece lists. A future proof samples either one.
- **The replication curve** (rewards up to 10 copies) needs a count of holders
  per file. The holder records of §4 are that count.
- **Circles' reward pools** pay keepers, contributors and moderators. In this
  model those are the archivers that keep a collection, the people whose
  suggestions were accepted, and the Seal's maintainers.

## 8. Steps

1. **Spec first.**
   - `kind:collection` (§7.7.3).
   - The catalog format: zx with sealing, the `files` table, and the threshold
     for small entries.
   - The tail fetch (§3.2).
   - One holder-record system with expiry (§4).
   - Words for suggestions (§3.3).
2. **Core: write and read catalogs.**
   - An `XprsCollection` over zx: create, add/remove/edit as a new generation,
     seal, list, diff two generations, and export XFL1.
   - Tests on the Pi through `xbuild`.
3. **Core: publish, follow, tail-fetch.**
   - Announce (§3.1), fetch the tail and check the seal (§3.2), follow within a
     budget (§4).
   - Test: two server processes. The Pi's `/srv/maps` becomes the first
     collection, and a second server follows it.
4. **Suggestions and search across archivers.**
5. **The app:**
   - a Collections page: browse, follow, keep, suggest;
   - Arca sidecars imported into zxdb metadata;
   - search through the archivers.
   It replaces the retired Files/Torrents wapps, so there is a single entry
   point.
6. **Clean-up** (§6).

## 8a. Layers and events (architecture.md §3)

| Piece | Layer | Learns of change by |
|---|---|---|
| `XprsCollection` (catalog read/write over zx) | core | the store's own write (no watcher) |
| Announce, tail fetch, follow | core (`services/xprs`, beside `xprs_folder.dart`) | a received `t:file kind:collection` in ingest. The follow pass rides `CoreHost.keepAlive` ticks, at most once per minute |
| Keep / budget / eviction | core (archiver file store) | `fileKept` / eviction events that already exist (`station_host.dart`) |
| Search across archivers | core API, answered by each archiver | a request; no index is pushed |
| Collections page | screen (app), or a wapp through HALs | the core's change notifier for followed collections |

Nothing polls: a following archiver learns of a new version from the
announcement. The minute tick only retries fetches that are pending.

## 9. Open questions

- The size threshold for files kept inside the catalog (measure on the C61).
- Whether a collection's catalog can be encrypted for private collections
  (zx §7 encryption plus the §11.2 audience rule) in the first version, or
  later.
- Which existing words carry a suggestion (§3.3).
