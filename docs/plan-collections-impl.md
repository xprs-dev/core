# Plan: implementing collections as one library (2026-11-30)

How `plan-collections.md` is built. There is one library, in the core, which
the server edition (Linux, no screen), the desktop app and the phone app all
run unchanged. Each host adds only its own way in: a config file and CLI on the
server, a wapp screen in the app. Read with architecture.md §2a and §3 and
performance.md §8.5, §8.6, §8.9 and §8.31.

## 1. Where each piece goes (architecture.md §3)

| Piece | Layer | Why there |
|---|---|---|
| Reading, writing and sealing a collection; serving its files; answering followers, following, fetching tails; answering with metadata | **core**, `lib/src/services/collections/` | it moves bytes, uses the profile's key and owns a store (§3 rules 1 and 2) |
| Async ranged reads on the Reticulum lane | **reticulum-dart**, `files/file_transfer.dart` | the transfer engine is there (§2 below) |
| Which folders and collections a server keeps, plus authoring from a shell | **server**, `lib/config`, `lib/cli` | host configuration only, with no logic of its own |
| Browse, follow, keep, create from a folder, suggest | **wapp** `apps/collections` | a screen (§3 rule 4). It calls one narrow `hal_collection_*` family |
| Picking a folder, opening a file in the system viewer | **app**, through the existing `CoreHost.openFolder` / `openFile` seams | plugin-bound |

Nothing in the core names the wapp. The wapp declares what it needs in its
manifest, as Devices does.

## 2. Step 0: let a source answer later (reticulum-dart + core)

Every lane reads through a synchronous call today:
- `RangedFileSource.readRange` on Reticulum;
- `readFileRange(path…)`, a seek and read, for Bluetooth bulk and HTTP;
- `XprsHeldFile` with either a disk `path` or a media `archiveToken`.

A zx entry is read by decoding blocks, and that belongs in a worker. The
change, in one place per lane:

- **reticulum-dart.** `AsyncRangedFileSource` with
  `Future<Uint8List?> readRangeAsync(...)` and `pieceMask`.
  `FileTransferNode` awaits it when the source is one. Sync sources are
  unchanged.
- **core.** `XprsHeldFile` gains a third form, `reader:
  Future<Uint8List?> Function(int off, int len)`, beside `path` and
  `archiveToken`:
  - `MeshBulkSpool` reads its window through it;
  - `WebChatApi.openFile` passes it as the `WebChatFile` reader, which is
    already a function of offset and length;
  - `RnsService`'s live source forwards async sources.

Test: a fake async source serves a 64 MB file over every lane in the
existing tests.

This step stands on its own value: any future source that is not a plain
file uses it.

## 3. The library: `core/lib/src/services/collections/`

### 3.1 `collection.dart`: the model (pure Dart, compiles for web)
- `XprsCollection`: `id` (the `file:` ref of version 1's bytes), `admin` and
  `maintainers` (npubs), `generation`, `ref` (`file:<sha>.zx`), `size` and
  `name`.
- `CollectionEntry`: `path`, `ref`, `size`, `pieceListRef` and `meta`
  (`arca-manifest/1` fields: title, description, tags, language, mime). It
  also has `companions`, the paths of its subtitles, screenshots and cover,
  matched Arca's way: `Name.<lang>.srt`, `Name.arca.json`, and the same stem.
- `CollectionDiff`: added, removed and changed entries between two
  generations.

### 3.2 `collection_book_io.dart`: writing (server and desktop; phones too)
Over `ZxApi`:
- `create(path, name, signer)`: generation 1, sealing activated with the
  profile's key, which becomes the admin.
- `addFiles(sources)` streams files in from disk as `ZxSource`s, never
  whole on the heap (performance.md §8.9). While each file streams, it
  hashes the SHA-256 and the piece list together (64 KiB reads, off the UI
  isolate) and writes the `files` row and the metadata rows in the same
  update.
- `remove`, `rename` and `setMeta`.
- `sign`: every edit ends signed, by the admin or by a maintainer when the
  write rule allows it.
- `roles`: add and remove maintainers, hand over the admin role (zx
  `sign(addMaintainers:, newAdmin:)`).
- Arca sidecars: `.arca.json` beside a file is imported into the metadata
  tables (zxdb `.import-arca`).

The key never leaves the core: the profile's nsec goes from the keyring to
the zx call inside the worker, as `openStoreDbWithSecret` does today.

### 3.3 `collection_worker_io.dart`: one long-lived reader
- One isolate per process keeps the open collections (`ZxArchiveReader`)
  and answers range reads from a bounded queue (performance.md §8.5: never
  `Isolate.run` per item). This avoids paying `ZxApi.readRange`'s
  open-per-call on every 64 KiB piece.
- `perf: collections reads= bytes= open= queue=` on the minute pass.
- A collection unused for 10 minutes is closed. A one-shot timer is armed
  only while something is open (performance.md §8.31 shape 7).

### 3.4 `collection_index_io.dart`: which collection holds a hash
- `collections.zx` is one store per owner (architecture.md "Storage"):
  `sha → (collection, path, size)` and `root → current ref, generation`.
- Keyed lookups only. It is rebuilt for one collection after each new
  generation, from that generation's `files` table, never by a scan of the
  bytes.
- It registers once with `XprsFileServer.addResolver` and as an async source
  with `RnsService`. Every lane then serves collection files by hash, and a
  file's answer looks the same wherever the bytes live (plan-collections
  §2a).

### 3.5 `collection_answers_changes.dart`: the holder answers, and nothing else
- **The holder never publishes.** It answers "what changed under
  `only:` since `since:`" for a collection it holds (plan-collections §3.1).
- **The answer comes from the database, not from the Index.** Each file
  edit also updates a zxdb table, `changes(generation, time, path, ref,
  size, op)`, indexed by path prefix and generation, in the same update
  (§7.3). A question about `Music/Jazz/` since last Tuesday is one indexed
  range query, whether the collection holds a thousand files or 8 million.
- **The answer is paged.** Pages fit one packet, sent as `206`s and a final
  `200`, the way the station API pages. It carries the Seals since the
  follower's version, so the follower can check the chain.
- **Rate.** The holder answers each asker at most once a minute per
  collection, and silence means nothing new (§6.2 answers strangers the same
  way).

### 3.6 `collection_follow.dart`: following and keeping (the follower's side)
- **What is followed** is kept in `collections.zx`: `(collection id, path
  prefix) → newest Seal accepted, time seen, auto-download (off, Wi-Fi only,
  any network)`. A person follows a folder or a single file, not
  necessarily a whole collection.
- **When the follower asks:**
  - the holder comes into reach (`uplinkUps`, `relayPeerFound`, heard on
    Bluetooth);
  - the person opens the collection;
  - the follower's own slow pass (default 6 h, never under a minute) on
    `CoreHost.keepAlive`.
  Nothing else asks.
- **What happens with the news** is the follower's switch:
  - with auto-download, the changed files are fetched by hash, on Wi-Fi
    only if so set;
  - with "only tell me", the wapp shows them and the person decides.
- **A keeper fetches the tail** with the resumable piece fetcher
  (plan-file-sharing §2.2) from `off:` its current size, into its `.part`.
  It then checks:
  - the new Seals chain to the last trusted root (`ZxApi.seals()`);
  - the new bytes' pieces match the piece list the holder gives.

  It then renames the file into place and reindexes it (§3.4).
- **A reader fetches only the catalog part.** That is the Footer, then the
  newest Index, read by range (§7.4). For followed folders it compares entries
  under the prefixes being followed (§7.5).
- **Retries listen for a holder.** They retry on `RnsService.uplinkUps` and
  `relayPeerFound`. The `CoreHost.keepAlive` minute pass only retries
  fetches that are pending, and does nothing when none are.
- **Budget.** It uses the archiver's pinned class (§12.11.1), with one
  budget per keeper. A version over budget is refused and the log says so.

### 3.7 Answers that carry metadata (done 2026-11-30, in `collection_served_io.dart`)
A question about one file, `cmd:history file:<its hash>`, that a served
collection lists is answered by the same history branch as a follower's
ask:
- the file's `t:file`: `name:`, `tag:` (the collection's tags as labels),
  and in `m:` its title and description (XPRS.md 7.7.1), or its path when
  nobody described it;
- each companion as a `t:file` of its own: the files beside it whose names
  start with its stem and are subtitles, pictures or notes, or start with
  its whole name (Arca's `<base>.<lang>.srt`; `collectionCompanionsOf`).
  `r:` already names the command on every line, so the grouping is the
  answer itself: the line whose `file:` is the hash asked is the file, the
  others are its companions.

A plain byte request (`cmd:file`, a Range read) and `q:have` get bytes and
`have:` only, exactly as from a disk folder.

### 3.8 Search (decided 2026-11-30)
XPRS.md 12.9.6 rules out a query by words on the wire ("an archiver is
asked for records, never asked to search"), and no word is added. So:
- **finding a collection**: its holder announces it, once per new version,
  with one signed `t:file file:<id>.zx size: count: tag:collection
  m:<name: description>`, aired and left with the archivers like a shared
  folder's description. Archivers replay it for `cmd:history kind:file`,
  and the device filters by words (as for names, 12.9.6);
- **finding inside a collection**: on the device, over what it holds:
  `XprsCollectionBook.search` on a kept copy (zx's full-text index on
  titles, descriptions, tags and subtitles; then file names), and the
  follows' news for a followed folder.

## 4. The hosts

### 4.1 Server edition
- **Config.** A `collections:` list in the config: paths of `.zx` files to
  serve and keep, beside today's `share_folders:` (`/srv/maps`). The list of
  roots to follow is kept in `collections.zx`.
- **CLI** (`server/lib/cli`): `xprs-server collection create|add|rm|meta|sign|maintainers|publish|follow|list`.
  The owner authors on the machine that holds the disks. All of it is calls
  into §3.2 and §3.6.
- **The first collection.** `/srv/maps` stays a shared folder, served as
  it is. `maps_monthly.sh` also writes `maps.zx` (each month a generation,
  sealed with the server's key), so other archivers can follow it.
- **Remote owner.** The Devices wapp's station page shows "collections
  kept" from `cmd:zstore`. That is an API addition outside the spec
  (architecture.md, "What an owner asks a station is an API").

### 4.2 Desktop and phone app
- **Wapp `apps/collections`** (C + geoui, like the others), on desktop and
  phone:
  - a list of followed, kept and own collections;
  - a collection page: a tree, metadata, companions, versions with dates
    (the zx timeline) and a diff;
  - open a file, through `CoreHost.openFile` once fetched;
  - follow, keep with a budget, and suggest (a message with `r:` to the
    collection's id and attachments, as in §7.7.7).
- **Desktop only by capability, never by OS name:**
  - "New collection from a folder" (`CoreHost.openFolder`);
  - "Add files" (drag and drop);
  - maintainers.

  The wapp shows these when `hal_collection_caps` says the host can write
  large files. The host decides, from free disk and the platform's file
  access.
- **HALs** form one narrow family, each a call into the library: `list`,
  `open`, `diff`, `follow`, `keep`, `create`, `add`, `meta`, `sign`, `caps`.
  Changes reach the wapp as `system.collections` events from the library's
  change stream. The wapp does not poll.
- **Shown as Torrents** (2026-12-09, wapp 0.6.0; the id stays
  `tools.xprs.collections` and the core keeps its names): a torrent wears
  its own glyph (a swarm, or an icon and colour its reader picks, kept in
  the wapp's kv), every folder says what it holds and weighs (`xprs_dirs`),
  a file's owner says what it is (`describe_as`: title, description, tags in
  a signed version), a statistics screen shows what is shared, sent and
  received (`stats`, `CollectionStats`), and a torrent, folder or file has a
  link: `https://xprs.dev/in/<X6>#at=<holder>&p=<path>`, copied, shown as a
  code or sent in a private message, and read by Follow.
- It replaces the retired Files and Torrents wapps (app `89780fb`). Their
  HALs (`hal_folder_*`, `hal_share_ctl`, `hal_media_infohash`) are removed in
  step 7.

### 4.3 The station's web page
It is read-only, later: `/api/collections` (list, tree, metadata) for the
portal's JS, following the rule that the API is generic and the logic lives
in JS. It is not needed for the first release.

## 5. Steps, each one shippable and tested

| # | What | Done when |
|---|---|---|
| 0 | Async sources (§2): **done 2026-11-30** (reticulum-dart caed18d, core 871c34c) | a 64 MB file from a fake async source over Reticulum, Bluetooth bulk and HTTP Range, in core and reticulum-dart tests |
| 1 | Model + writing (§3.1, 3.2): **done 2026-11-30** (core, `XprsCollectionBook`). No `changes` table of ours: zx's `zx_files.since_generation` and `zx_file_history` are the changes. Piece lists move to step 2 (serving), Arca sidecar import to step 5 | `dart test`: create, add 1 GB streamed (heap stays flat), seal, edit by a maintainer, refuse an edit signed by a stranger |
| 2 | Worker + index + serving (§3.3, 3.4): **done 2026-11-30** (zx `ZxRangeReader` 258d195: 2.6 ms a 256 KiB piece kept open against 37 ms reopened; core `XprsServedCollection`). The index is a map per served collection for now; millions of files use zx's sorted SHA-256 table, with the zx performance work | a file inside a collection is fetched by hash on every lane, with the same answer as from a disk folder. `perf:` line present |
| 3 | Server config and CLI (§4.1); `maps.zx`: **done 2026-11-30** on the test station X3QKHH (server edea048, core 1901654): `maps.zx` with world-z6 and world-z8 as two versions sealed by the station (563 MB for 607 MB of maps, dedup), served by hash, ranges equal to the originals, the page draws world-z8 from it on the C61 with no map borrowed. The live X3PTZM and `maps_monthly.sh` wait for the faster first write (z10 would take over an hour, the planet days) | the Pi serves `maps.zx`. The portal draws world-z8 from inside it |
| 4 | Holder answers + follow + tail fetch (§3.5, 3.6): **done 2026-11-30**; holder side (`cmd:history file: only: since:` answered from the collection; the collection held under its id, ranges from the newest version). Follower side done the same day (`XprsCollectionFollows`: follows per folder, asks on reach/cadence/when looked at, news, the notify/Wi-Fi/any switch, pages on from the newest change seen). The admin's chain is checked too (zx `zxCheckSealsRemote` bd5c698: Header, Footers, Seals and new Indexes by range, never the data, from the last trusted seal on); a version not signed by the admin or a maintainer stops automatic fetching. Keepers too (`keep(id, holder, path)`, `keepNow`: the tail past the copy's end fetched into `<copy>.tail`, resumed after a break, checked with its data from the last trusted seal off the UI isolate (zx `zxCheckSealsAt` 9cbf336), then appended; a copy taken from nothing checks the collection's id). Asks about a collection have their own meter (one a minute per asker, file and folder; trusted peers exempt), not the stranger budget of two an hour (core 21dc820). A holder that is still opening its collections waits before answering instead of saying 404 (`XprsServedCollection.startAll`, core 7ebdfdb). **Two stations, 2026-11-30**: keeper X3XFKD (`keep_collections`, server c78023a) brought its copy of `talks.zx` from version 3 to version 4 from holder X3QKHH: one ask, the signed `t:file` line, the tail fetched and checked, appended; the copy is byte-identical to the holder's (7348430 bytes) and served at version 4 | two server processes: B follows A's `maps.zx`. A adds a generation. B fetches only the tail, verifies the seal chain and serves it. Killed halfway, it resumes |
| 5 | Answers with metadata + search (§3.7, 3.8): **done 2026-11-30** (core: `XprsCollectionBook.describe`, `search`, `name`; the holder answers a question about one file with it and its companions; `collectionAnnouncement`, sent once per new version, state in `collections-announced.json`) | asking about a film returns its subtitle and cover as `t:file` records. A word search returns the collection |
| 6 | Wapp `collections` (§4.2): **desktop done 2026-12-01** (apps Collections 0.1.5, app `hal_collections` + `collections.share`, core `XprsCollectionShelf`): made from a folder, browsed, searched, a file opened from the archive, followed by id and holder. Open: a followed collection's answers did not reach a fresh desktop identity over the hubs (the holder answered; the ask's id matched); the C61 run waits for a CI APK | on the Linux desktop: create from a folder, publish. On the C61: follow, browse, open a file. Screenshots of both |
| 7 | Clean-up (plan-collections §6) | the retired HALs removed. TorrentService out of the default path. §37 rows updated. arch_guard clean |

Each step:
- arch_guard is clean;
- core `dart analyze` and `dart test` pass, one file per run on the Pi;
- the app's tests that touch it pass;
- `docs/reusable.md` gains the new pieces (`AsyncRangedFileSource`, the
  `XprsHeldFile.reader`, the collection worker, the changes table).

## 6. Measured on the Pi (2026-11-30, zx at HEAD, 512 MiB of random bytes)

| What | Result | What it means |
|---|---|---|
| Edit 1 MiB in place, then add the file again | archive +1.25 MiB | zx keeps only the changed chunks (content-defined, about 64 KiB, dedup on by default). A large file needs no sections of its own |
| Insert 100 B at one third (everything after shifts) | archive +39 KiB | the chunk cuts follow the content, so a shift costs one chunk, not the rest of the file |
| Re-adding the edited 512 MiB file | 73 s (7 MiB/s) | the whole file is read and chunked again to find what changed |
| First write of 512 MiB | 580 s (0.9 MiB/s), the same as `.mp4`, at level 1 and with dedup off | a cost in the zx writer outside compression and dedup. To find in zx before collections ship (§7.1) |
| `sign` after an edit | generation 3, then 4 | an edit and its signature are two versions today (§7.2) |
| `ZxArchive.readRange`, 256 KiB | 12 to 17 a second, 3 to 4 MiB/s | about 70 ms per call is reopening the archive in a worker |
| The same, 16 MiB per call | 182 ms, 88 MiB/s | the decoding itself is fast. The fixed cost is the opening |
| A plain file, 256 KiB at random | 552 a second | what a disk folder serves today |

So the long-lived reader of §3.3, which opens once, is required, not optional. The
C61 is not measured: the zx library runs there only inside the app, so the
same reads are measured from the app in step 2.

## 7. Open items

1. **The slow first write (zx): deferred (owner, 2026-11-30).** Measured at
   0.9 MiB/s. It is to be tackled after collections work.
2. **An edit and its signature in one generation (zx): done (zx 16ef4a0).**
   `create` and `add` already sealed in the same update through
   `ZxOptions(signKey:)`. The benchmark had called `sign` separately.
   `delete`, `rename` and `createFolder` now take `signKey:` too. Every edit
   is one sealed generation, with no pending one in between (test: "every
   edit is signed in its own generation").
3. **One writer, many readers: a queue in the core.** A zx update is atomic,
   because a version exists only once its Footer is written (zx-format §9.1).
   Edits to one collection queue in the collection worker (§3.3) and run one
   after another. Readers keep reading the last complete version meanwhile.
   Database commits (zxdb) and file edits go through the same queue, so a
   collection can later hold messages as well.
4. **The catalog without the files, over the network.** For keepers and
   small collections, it is already possible:
   - the last 40 bytes are the Footer, which gives the Index's offset and
     size;
   - one ranged read fetches that Index;
   - each entry carries `0x76`, the generation that last wrote it.

   A reader therefore learns what changed, and where, from the Index alone.
   It costs entries, not bytes. Collections are expected to reach 4 to 8
   million files, so this is not the follower's path (§3.5). Measuring a
   catalog of millions of entries is deferred to dedicated zx performance
   work (owner, 2026-11-30).
5. **Following one folder of a collection.** A person follows a path inside a
   collection, for example `Music/Jazz/`, not the whole collection:
   - The library keeps `root → path prefixes → generation seen`.
   - When a new version is announced, it fetches only the Index (item 4) and
     compares the `0x76` of the entries under those prefixes.
   - If something changed, the wapp gets a `system.collections` event ("3 new
     in Jazz"). The person updates when they choose, which fetches those
     files' pieces only.
   - No other bytes are fetched, and nothing is kept that was not asked for.

## 8. Before step 4: questions for the owner (2026-11-30)

1. **`only:` with a path.** XPRS.md 11.2 defines `only:` as "one callsign or
   one group". `cmd:history file:<collection> only:Music/Jazz/ since:` gives
   it a third meaning: a folder inside a collection, named by the `file:`
   beside it.
2. **How a follower checks the answer.** The admin's signatures are zx
   Seals (binary, about 200 bytes each), not XPRS packets. The proposal:
   - the answer's `t:file` records are signed by the holder station, as
     every answer is;
   - the follower checks the admin's chain when it reads the catalog part
     (Footer, Index, Seal) by range.
   No Seal travels inside a packet.
3. **Reading the newest version by the collection's id.** The id is the hash
   of version 1, and every later version has a new hash. The proposal: a
   holder also answers range reads for the id ref, against the newest
   version of that file. Bytes past version 1 are checked by the Seal
   chain, not by the hash. Keepers fetch tails the same way.

## 9. Owner's answers (2026-11-30)

- **Hundreds of collections, few open.** A station may serve 500
  collections. Readers are pooled per process (`CollectionReaderPool`: at
  most 8 open, least recently used closed first, all closed after 10 idle
  minutes), and a served collection keeps no archive or database open.
- **A signature on every change: kept for now.** A seal is about 200 bytes
  and a few milliseconds of Schnorr per version, chained to the one before
  (1,000 edits: about 200 KB and a few seconds). To look at again if it
  shows in practice: zx can leave versions pending and sign the newest,
  covering them (`sealEveryMicros` for database commits).
- **§8's three proposals: go ahead** (only: with a path, the follower checks
  the admin's chain from the catalog it reads, and range reads under the
  collection's id answer from its newest version).

