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
- **zx is the collection container.** One sealed `.zx` file holds every file,
  large ones included, plus the versions, the signatures, the catalog, the
  metadata and the search index, all compressed.
- **No new XPRS words.** §3 shows how the existing words cover every need.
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
├─ entries                 every file, large ones included, compressed and deduplicated
├─ zxdb tables
│   ├─ files               path → file ref (sha256.ext), size, piece list (.xpl)
│   ├─ zx_meta / layers    title, description, tags, language… (arca-manifest/1)
│   └─ full-text index     search inside the collection with no network
```

- **Every file is inside the zx by default, large ones included** (owner,
  2026-11-30). zx was built for this:
  - it streams;
  - `ZxApi.readRange` decodes only the blocks a range needs (ask in chunks
    of a few MiB, because each call opens the archive in a worker isolate);
  - dedup works across generations;
  - multi-volume sets split a collection over several disks.

  performance.md §8.9 is not broken by this. That rule forbids putting a whole
  file on the heap or into a database row. A zx entry is neither: it is read in
  ranges, block by block.
- **Each file keeps its own identity.** A file inside a collection is still
  `file:<sha256>.ext`, with its piece list stored in the catalog. A reader
  who wants one film out of a 2 TB collection fetches that file's pieces,
  ranged and verified, without the rest. A holder serves it with
  `readRange` on its copy of the collection.
- **Two ways to hold a collection:**
  - **Keepers** hold the collection file itself, byte for byte the
    admin's. They follow its versions by fetching the tail (§3.2) and serve
    any file in it.
  - **Readers** hold only the files they opened, in their own store (which
    is zx as well).
- **One file for a USB stick.** The collection already is one file, sealed
  and compressed. Handing it over offline is copying it.
- **Versions come free.** "The collection as of 2026-09-01" and "every version
  of this file" are zx operations (`-mversion=`, `-mtimeline=`).
- **Roles come free.** The admin and maintainers of a collection are the zx
  Seal's admin and maintainers. Adding a moderator, handing the collection over
  and switching sealing off are already specified (zx-format §17.3).
- **Forking is copying.** Anyone may keep the file and start a new seal under
  their own key. That makes a different collection, told apart by its npub
  (zx-format §17.4), which is Arca's fork.

## 2a. Where the bytes live is invisible (owner, 2026-11-30)

zx is the default because it keeps things tidy. An archiver also serves files
that are not in any zx, for example from a folder on disk (the maps in
`/srv/maps`) or from its media store. From the outside:

- **People ask for a hash and get the bytes.** The answer is the same
  whether the file sits in a collection's zx, in the media store or in a disk
  folder. Nothing on the wire says which, and nothing should: no source
  field, no path, no collection name in a plain file answer.
- **One seam in code.** Every place bytes can come from is a
  `RangedFileSource` (reticulum-dart) behind `RnsService`'s live source and
  `XprsFileServer`'s resolvers. `DiskFolderSource` is one already. A zx
  collection becomes one more, answering `readRange` and `pieceMask` by
  file hash. `cmd:file`, HTTP `Range:`, the Reticulum link ops and the piece
  swarm all read through it unchanged.
- **The exception: richer answers when a collection knows more.** When
  someone asks about a file (what it is, who has it) and a collection the
  archiver keeps lists that file, the answer may carry what the collection
  knows about it:
  - its description, title and tags (`name:`, `tag:`, `m:` on the `t:file`
    record, §7.7.1);
  - its companions: subtitles, screenshots, a cover, each one an ordinary
    `t:file` record of its own, with `r:` naming the main file's record.

  The reader fetches companions by hash like any file. A file served from a
  bare disk folder gets the plain answer: hash, size and holders.

## 3. On the wire: existing XPRS words only

No new word and no new value is needed (owner, 2026-11-30). Each need below
is met by words §7.7 and §4 already define.

### 3.1 Nothing is announced: followers ask (owner, 2026-11-30)
The admin and the archivers that host a collection do nothing when it
changes. They don't publish, push or notify. They only answer people who ask.
Following is passive on the holder's side: it costs the holder one answer per
question, and nothing when nobody follows.

- **A collection's id stays the same across versions.** zx never changes a
  byte it wrote, so the bytes of version 1 (up to its Footer) are fixed
  forever. The id is their `file:` ref, `file:<sha256 of version 1>.zx`. It
  is a ref like any other, so no new word is needed.
- **It is a collection** because it is a `.zx` file whose Seal names an
  admin. A map is a file with the `pmtiles` extension in the same way.
- **The follower asks "what changed".** The candidate is the existing
  history question, `cmd:history` with `file:` (the collection's id),
  `only:` (the folder followed, for example `Music/Jazz/`) and `since:` (the
  time of the version the follower last saw). These are the words §11
  already gives a "what is new since" question. Step 1 checks the spec
  allows `file:` there. If it does not, it picks the nearest existing
  question.
- **The holder answers from its database, not from the files.**
  - It sends a `t:file` record for each file added or changed under that
    folder since then (with `name:`, `size:` and the description), the
    removed paths, and the Seals from that version to the newest.
  - A Seal is about 200 bytes. The follower checks that the chain is signed
    by the admin or a maintainer, and remembers the newest Seal.
  - If nothing changed, it answers the "nothing" code, or stays silent, as
    §6.2 answers strangers.
- **Against rollback.** The follower remembers the newest Seal it accepted.
  It refuses an answer whose chain does not continue from that Seal.

### 3.1a Where a new word could be argued, and why it is not needed
- **A stable collection id:** the ref of version 1's bytes (above).
- **A file inside a collection.** "Who can serve file X" is answered by the
  holders of any collection that lists X. A follower learns that from the
  answers it already has.
- **"What changed under this folder since then":** the history question,
  if step 1 confirms `file:` may go with it.

### 3.2 Keeping a whole copy (keepers)
A keeper holds the collection file itself. A zx file only grows, so a keeper
of version N has every byte of version N+1 up to N's end. It asks for the
tail with `cmd:file off:` (§11.2), or with an HTTP `Range:`, and then checks
that the new Seals chain to the one it trusted. Adding a few files costs
their bytes plus a small Index, not the collection again.

### 3.3 Suggestions
Anyone may propose an addition, removal or edit by sending the collection's
admin a message that refers to the collection and attaches the files or a
small patch catalog. That is an ordinary message: its `file:` names the
collection's id, and the files are attached as in §7.7.7. A maintainer
accepts by writing it into the next generation. Refusing needs no wire at
all.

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
  - A keeper fetches the new tail (§3.2), which carries the new and changed
    files themselves. It checks the Seal and is up to date.
  - A reader fetches only the catalog part and sees what changed (a zx diff
    of two generations).
  - Files removed in a new version stay readable in the older generations.
    Compaction (zx-format §9.2) reclaims them when the keeper decides.
- **XFL1 stays as an export.** Writing a flat XFL1 listing from a catalog keeps
  §7.7.3 readers working. The listing is no longer the thing that syncs.

## 5. Archivers keep collections

- **Store classes.** An archiver's file store already has three classes:
  cached, deposited and declared/pinned (§12.11.1). "Keep this collection"
  pins the collection file, within the budget the owner set. That matches Arca's "keeper".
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

1. **Spec text only, no new words.**
   - A `.zx` file with a Seal is a collection.
   - Versions chain through `root:` and `r:`.
   - The tail fetch (§3.2).
   - One holder-record system with expiry (§4).
   - The catalog's `files` table (in zx's docs, not in XPRS).
2. **Core: write and read catalogs.** The collection is a `RangedFileSource`
   beside `DiskFolderSource` (§2a), so every lane serves its files unchanged.
   - An `XprsCollection` over zx: create, add/remove/edit as a new generation,
     seal, list, diff two generations, and export XFL1.
   - Tests on the Pi through `xbuild`.
3. **Core: answer, follow, tail-fetch.**
   - Holders answer "what changed" (§3.1). Followers ask and check the Seals.
     Keepers fetch the tail (§3.2) within a budget (§4).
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
| Answer "what changed" (holder) | core (`services/collections`) | a question arriving. It never acts on its own |
| Ask "what changed", tail fetch (follower) | core (`services/collections`) | the collection's holder coming into reach (`uplinkUps`, `relayPeerFound`, heard on Bluetooth), the person opening the collection, and a slow pass at the follower's own cadence (hours, never under a minute) on `CoreHost.keepAlive` |
| Keep / budget / eviction | core (archiver file store) | `fileKept` / eviction events that already exist (`station_host.dart`) |
| Search across archivers | core API, answered by each archiver | a request; no index is pushed |
| Collections page | screen (app), or a wapp through HALs | the core's change notifier for followed collections |

The holder does nothing on its own. A follower asks when it has a reason to
think something may have changed: the holder is in reach again, the person is
looking, or its own slow cadence. That is a minute-or-slower pass over what
changes only with time (performance.md §8.31 shape 4), and it is the
follower's choice. A follower's switch decides what happens to the news:
- **Download automatically:** on any network, or only on Wi-Fi.
- **Only tell me:** the person downloads when they choose.

## 9. Open questions

- How fast `readRange` serves pieces from a large collection on the C61 and
  the Pi, given that each call opens the archive in a worker. If it is too
  slow, keep the archive open in one worker per collection.
- Whether a collection's catalog can be encrypted for private collections
  (zx §7 encryption plus the §11.2 audience rule) in the first version, or
  later.
- Which existing words carry a suggestion (§3.3).
