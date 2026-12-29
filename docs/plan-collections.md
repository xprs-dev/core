# Plan: collections, one organized way to share files (2026-11-30)

The goal: people share files as **collections**, curated trees of files that
change over time, the way Arca's circles build them. Archives keep them, and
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
- **A collection is an `X6`** (owner, 2026-12-01; §2b). It holds a key of its
  own, like a closed group (`X5`, XPRS.md §10), and reuses the group's
  roster, moderators and succession. Its id is that key, shown as the
  `X6` callsign beside the collection's name, never a hash.
- **Not the Wikipedia model.** Each collection is one archive with an admin
  and moderators. People submit files; a moderator accepts or refuses each
  one. No room for moderators (owner, 2026-12-01). No proposals
  against versions, no merging, no approval counts, no circles.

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

zx is the default because it keeps things tidy. An archive also serves files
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
  archive keeps lists that file, the answer may carry what the collection
  knows about it:
  - its description, title and tags (`name:`, `tag:`, `m:` on the `t:file`
    record, §7.7.1);
  - its companions: subtitles, screenshots, a cover, each one an ordinary
    `t:file` record of its own, with `r:` naming the main file's record.

  The reader fetches companions by hash like any file. A file served from a
  bare disk folder gets the plain answer: hash, size and holders.

## 2b. A collection is an X6 (owner, 2026-12-01)

The first build signed a collection with its creator's own profile key, named
it by the hash of its first version, and let maintainers be set only from the
server's CLI. Nobody could tell from the id where a collection came from
(zx-format §17.4: "a reader learns the admin's key from outside the file"),
the creator could not hand it on without handing over their identity, and
nobody else could contribute. This section replaces that.

### 2b.1 The collection's own key

- Making a collection makes a keypair for it. Its callsign is `X6` plus the
  characters derived from the key (XPRS.md §3, one new class beside `X5`;
  spec change below). **That key belongs to the collection, not to the
  person**, exactly as a group's does (§10.1).
- The `X6` key is the **zx admin** of the archive (zx-format §17): it signs
  the activation and every change of roles. It lives in the creator's key
  store beside group keys (`XprsGroupKeys` takes a second class), encrypted
  with the profile, never the profile's own nsec.
- **The id is the `X6` and its key.** The collection announces itself as a
  group does, with a self-signed `t:identity f:X6… k:npub… nick:Field_days`
  (§7.3, §10.1): `nick:` is the name people read, `k:` the key every seal is
  checked against. What people share is "Field days (X6K3TQ)"; a client
  resolves the full key from the verified identity, never trusts the four
  characters alone (§10.1, "a label").
- **Handing it on is handing over the key** (§10.6): the callsign, the roles
  and every version stay valid. No heir packet, no timer.

### 2b.2 Moderators

- Appointed and removed by the admin with the group words, signed as the
  `X6`: `t:moderate f:X6… d:X6… grant:X1RD89 role:mod`, `revoke:X1RD89`
  (§10.3); the person accepts (`accept:mod`, §10.3.1).
- Moderators **decide, the key holder writes** (built 2026-12-01). The
  archive only grows at its end, so a second writer's copy would fork it. A
  moderator's decision is a `t:moderate` signed with their own key
  (`r:<submission> add:file` to accept, `hide:message` to refuse); the device
  with the `X6` key checks it against the key the moderator was appointed
  with and applies it. Every version is therefore signed by the `X6` key, and
  zx maintainers are not used.
- No members beyond the moderators: reading is open (or closed by the
  reading key, §10.7.1, later), and submitting needs no membership.

### 2b.3 Submissions

- **Anyone submits a file by sending it to the collection**: a `t:file` with
  `d:X6…`, the file's `file:` ref, `size:`, and `m:` saying where it goes and
  why (`m:Videos/Day 2/ the closing talk`). The contributor serves the bytes
  while it waits (§7.7, plan-file-sharing.md); nothing is uploaded.
- It is the same act as asking to join a group (§10.3): an ordinary packet to
  the `X6` from somebody not on its roster. The holders of the collection
  keep it for the moderators, metered as §10.3 meters requests (three a day
  per person and collection). Clients of non-moderators do not show it.
- **Accepting** is a moderator fetching the file by its ref, adding it to
  the archive at that path and signing the new version. The contributor sees
  it in the next answer to anyone following (their `file:` listed).
- **Refusing** is `t:moderate f:<moderator> d:X6… r:<submission> hide:message`
  (§10.3): the submission leaves every moderator's queue. A refusal may carry
  a reason as a reply (below).
- The admin or a moderator chooses who may submit: **anyone** (`state:open`)
  or **only moderators** (`state:closed`), with the act that closes a group
  to new posts: `t:moderate f:X6… d:X6… state:closed` (§10.4.2).

### 2b.5 Following and holding

- A follower follows the `X6`. It asks a holder
  `cmd:history only:X6… since:` (§11.2: `only:` already names a group whose
  traffic is wanted) and gets the collection's changes as `t:file` lines;
  narrowing to one folder of the collection is an open question (§9).
- It checks the archive's seals against the `X6` key from the verified
  `t:identity` and the moderators the seals name. Nothing else is trusted:
  a holder that serves another archive under that `X6` fails at the first
  seal.
- Archives host an `X6` as they host an `X5`: one line in their directory
  (§10.9.1), a byte ceiling per callsign (§10.9.3).
- **The owner is an app; stations keep copies** (owner, 2026-12-01). The
  device with the `X6` key (a phone or a desktop) makes the collection,
  receives submissions and applies moderators' decisions. A station keeps a
  whole copy (`keep_collections`, the keeper of §3.2) and answers followers
  from it; it takes no submissions of its own. A desktop owner serves its
  copy to keepers and followers only with "host this device as a station" on
  (`xprs.hostStation`), which answers visits over Reticulum.

### 2b.6 What changes in XPRS.md

- §3: `X6 = collection (section 10.11)`, and the lists of self-generated
  prefixes (§3, §6.4.1) gain `X6`.
- §10.11 (new, short): a collection is a closed group whose subject is a zx
  archive; what §2b.1 to §2b.5 say, by reference to §10.
- No new field and no new packet type.

### 2b.7 What the first build had that goes

- Collections signed with the profile key, ids `file:<sha256 of version 1>.zx`,
  `collection_cli` maintainers, "Share" lines carrying the hash. The test
  collections made with them are remade, not migrated.

## 2c. Files by reference, not copied (owner, 2026-12-02)

Replaces "every file is inside the zx by default" (§2) for collections made
on a device from its own folders. A phone holding gigabytes on a memory card
has no room for a second copy, and nobody should wait for one.

- **The archive is the catalog.** Its database holds `xprs_refs` (path in
  the collection, size, SHA-256, the version that listed it) beside the
  entries of files inside (still used for files accepted from submissions).
  Every listing (browse, describe, search, count, "what changed since")
  reads both. A collection of 600 MB of films is a 5 KB archive.
- **Where each file is stays on the device.** The shelf keeps, per own
  collection, which folder (or file) each path in it comes from. The archive
  never says; a follower knows files by their hash only.
- **Served from where they are.** The holder serves each listed file from
  its place on disk by its hash (HTTP ranges, Reticulum pieces). A file moved,
  changed or deleted is not served, never with another file's bytes.
- **Followers download the archive** (the catalog) and fetch files by hash
  from whoever holds them. A keeper with room may build a full copy on its
  own side.
- **Making or adding is a job, sized for a card of millions** (a 400 GB
  card of 8 million files took two minutes before its first progress in the
  first build, which listed the folder on the isolate that draws). Now:
  - The collection and its row appear at once (the wapp shows "Getting
    ready" from the tap; the row says "Looking at the folder" with a moving
    bar within a second), its key minted off the UI isolate.
  - One worker per job (`collection_job_io.dart`) walks the folder
    synchronously, a chunk of 500 files at a time, compares each chunk with
    its own store (`collection_files.zx`: every file listed by reference on
    this device, where it is, size, time, hash; what is left to read; how
    far the job got), then reads what is new, a MiB at a time. Nothing of a
    folder's size is held in memory, on either isolate.
  - The catalog grows a batch at a time: at most 5000 files or 30 s per
    version, written by the main isolate (signed) and acknowledged before
    the worker notes them as listed.
  - One job at a time; others wait, shown as waiting, with Stop.
  - Progress on `core.collections` twice a second (`phase` looking or
    reading, files, bytes); the device kept awake (the foreground service
    on a phone, its notification with the same text and bar, a moving bar
    while looking); resumed after a restart where it was; Stop keeps what
    was listed.
  - Serving by hash looks the file up in that store when asked (one keyed
    read); nothing is registered per file.
  - The shelf's own state (made here, jobs, submissions, moderators,
    follows) is one profile store, `collections.zx`, encrypted with the
    profile; the JSON files of the first build are moved in once.
  - Measured (`core/tool/collection_scale.dart`, compiled, Pi 4): 200,000
    files, first progress after 0.28 s, about 2,000 files a second, the
    main isolate never paused 50 ms, memory 70 to 120 MiB throughout.

## 2d. Archives are the index, people are the holders (owner, 2026-12-07)

**The priority above every other line of this plan.** Archives index
content: they know which devices hold which files. They are not responsible
for holding the content of collections, and they never become storage for
other people's files. People share files between people and host their own.
It is the split between a BitTorrent tracker and its seeders: the tracker
holds no torrent, it points at where the pieces can be collected.

This replaces §5 and every line above that has an archive keep a
collection's files (§2, §2b.5 "stations keep copies", §5's pinning).

**Amended (owner, 2026-12-29).** The split stays: archives index, people hold.
What changes is WHICH archives index a collection. An `X6` works like an `X1`:
it names three archives, by default those of the `X1` that made it. Those three
keep its zx (the catalog, a database that answers by name, hash, metadata and
similarity) and compare their versions. Every other large archive keeps only
the record of the `X6`: its key, its name and its three archives. No archive
collects the hashes of all collections, and none is given the files. For the
files a person names devices whose owners agreed. Where the lines below say
that every archive reads the list of a collection announced, they describe what
was replaced on 2026-12-29. `app/docs/plan-three-archives.md` is the plan.

### 2d.1 What an archive keeps

- **Which device holds which file**: rows of (file SHA-256, its exact
  size in bytes, its type, whether it carries metadata (§2d.8), the holder's
  callsign, whether the holder has it whole or in part, when it was last
  confirmed), in a zx store of its own. No bytes of the file, no path.
- **The size is in every row** (owner, 2026-12-07), so without downloading
  anything an archive and a reader know how big a file is, how much a
  device offers (the sum of its rows), how big a collection is, and how
  much of it each holder has.
- Stored compactly from the start (binary hashes, callsigns as small ids,
  one row per hash and holder, duplicates collapsed); zx compresses and
  dedups the rest.
- **Shared between archives.** Each archive passes on what it learned
  about holders, the way the callsign directory and the `t:file` holder
  records already cross (XPRS.md 12.9.2, 12.9.8), so a hash learned at one
  archive resolves at the others. Never on another archive's authority:
  a holder's claim is signed by the holder.
- **Soft state.** A holder that is no longer confirmed ages out; a holder
  that refuses a file it was said to hold is dropped by the asker. Spam is
  bounded per holder (rows per holder, claims per hour), as every other
  stranger budget is (§30).
- What it costs is measured, not assumed: the index for the 200,000-file test
  collection and for a million rows, on the Pi.

### 2d.2 How an archive learns who holds what

- **The holder says so.** A device that holds a collection (its owner, or a
  person who kept a copy, §2d.5) announces it, signed as the holder: the
  existing `t:file f:<holder> file:<collection ref> tag:collection`
  (00d6e8f does this for the owner already). No record per member file is
  aired: a card of millions is one announcement.
- **The archive reads the hashes.** On a new announcement or a newer
  version it reads the collection's list of files from the holder (the
  catalog's hashes with their sizes, types and metadata flags, by range,
  only the versions it has not indexed yet) and notes that holder against
  each hash. It keeps the rows, not the catalog.
- **Partial holders count.** A device that is downloading a file holds the
  pieces it verified and says so (XPRS.md 7.7.2: "nobody has to finish
  before being useful"); the archive notes it as a partial holder.
- **The holder says it again**, like a tracker's announce interval: on a
  new version, a day after the last time, and at once to an archive it
  starts leaning on (it never heard). The archive drops a holder not
  confirmed in a week. An announcement is one unacknowledged copy, so each
  run also says it once to each chosen archive when a path to it is held
  (`XprsServedCollection.tellWhenReachable`, on start, `uplinkUps`,
  `relayPeerFound` and `RnsService.peerLearned`): bench 2026-12-10, the copy
  sent at start left 19 s before the path to S existed and was lost, while
  the state file said "announced".
- **The archive asks again.** A holder that was not reached for its catalog
  (a phone asleep, no path yet) is asked after 1, 5, 30 minutes, then every
  2 hours while the index lists it.
- **Archives tell each other.** The holder's record is handed on at once to
  the other always-on archives (12.9.8) and pulled with `kind:file` as the
  repair, so whichever archive a reader asks knows the holders another one
  heard; each archive reads the catalog from the holder itself.
- **A holder behind another hub** (bench 2026-12-07: T knew X3ADKF holds
  the collection but could not reach it, A being a client of hub S). The
  device states its Reticulum identity (`t:identity idtype:reticulum`,
  6.3.3) and T reaches it by a path request for that hash
  (`RnsService.reachIdentity`). When the holder still cannot be reached, the
  catalog is read from whoever keeps it: the archives in the record's
  `via:`, nearest first, then the known ones; it is checked against its ref,
  and an archive serves the catalogs it keeps by ref as a holder does. A
  reader asking an archive that knows no holder is sent to up to three
  other archives (`404 m:try`), never proxied. Only stations are asked for a
  catalog: a person's callsign in `via:` is skipped, and a visit to a person
  answered by its device's X3 no longer strikes the identity off the
  person's record (bench 2026-12-10: T did that to reader R and then dropped
  R's messages, so R never got the `m:try` naming the holder).
- **Validated** (2026-12-10): holder A behind hub S, archive T whose only
  hub is S, reader R whose only hub is T. On the Pi, S and T each index the
  42 files (3,897,565 bytes) within 42 s of the start, and R asks T for a
  file it never saw, is sent to A (`404 m:try`) and has it 5 s later over
  Reticulum. With T on the n5 (S, A, R on the Pi, joined over the LAN), T
  indexes all 42 files 1 s after S. Open: on that layout R's download does
  not finish, because T's answers to R's LXMF address are held (no path to
  it) although R's asks reach T.
- Loose files keep the record they have: one `t:file f:<holder> file:<ref>`
  per file (12.9.2).
- **One system.** These rows are the only answer to "who holds X". The
  Reticulum DHT provider records leave the file path (§6).

### 2d.3 How a reader finds and fetches

- `q:have file:<ref>` to an archive it uses: the archive answers from the
  index, `code:404 m:try <holders>` (8.1, 12.9.2). Existing words only.
- `MediaFetch.want` (the one door) asks the archives when it knows no
  holder, then fetches as §2d.7 says. The holder the follow names is one
  source among them, not the only one.
- Search for collections goes to the archives (the rule that discovery goes
  through archives): they answer from the collection announcements they
  keep (name, size, count), never from a heard table; and for what is inside
  files, from the archives that offer search (§2d.8).

### 2d.7 Moving the bytes over Reticulum, like a torrent (owner, 2026-12-07)

Reticulum is the equivalent of the internet without its limits, so a file's
bytes between two Reticulum nodes do not travel in XPRS packets. XPRS asks
and answers (who holds it, `q:have`, `cmd:file`); the bytes move on a
Reticulum link with a piece protocol of their own, as BitTorrent's do:

- **Pieces from many holders at once.** A file is fetched by its pieces
  (the `.xpl` piece list, XPRS.md 7.7.2) from every holder at the same time,
  each piece verified on arrival, the whole file by its hash at the end.
- **Each holder says which pieces it has** (a bitfield on the link), and a
  partial holder serves what it has while it downloads the rest: every
  downloader is also a seeder.
- **Nearest and fastest first.** Holders are ranked by what Reticulum knows:
  hops on the path, the interface it goes out on (a LAN or a fast uplink
  before a slow hub), and the throughput measured on each link as pieces
  arrive. More pieces are asked of the faster holders; a slow or stalled one
  is dropped and its pieces asked elsewhere; near the end, the last pieces
  are asked of two holders at once.
- **Resumable, bounded.** The verified pieces and the have-set survive a
  break (performance.md §8.6); a link per holder, a bounded number of links,
  closed when idle.
- **One engine.** reticulum-dart's file transfer (`file_transfer.dart`,
  `partial_store.dart`, `composite_file_source.dart`) is where it is built
  or extended; the ntorrent piece engine and the I2P swarm are folded into
  it or removed (§6). BitTorrent itself stays an optional bridge (§0).
- Other lanes keep theirs: Bluetooth (GATT/MSP) and the packet lane for
  small files stay as they are; the radio is not a torrent.

### 2d.8 Metadata and search across the network (owner, 2026-12-07)

A file often carries text worth searching: a film's subtitles, a song's
tags, a photo's caption and place, a document's title and text.

- **The holder extracts it.** While a collection is listed (the job's
  worker, §2c), what a file carries as text is read out, bounded per file,
  and kept in the catalog as the file's metadata (zxdb tables and the
  full-text index the catalog already has). Separate files beside it
  (subtitles, covers) are companions as §2a says.
- **The index says it exists.** Each holder row carries whether the file has
  metadata (§2d.1), so an archive knows what there is to fetch.
- **Large archives may offer search.** An archive with storage to spare
  may choose to download the metadata (text, never the files) of what its
  index points at, and answer searches about what is found anywhere across
  the Reticulum nodes: the answer names files (hash, size, name, the
  matching words) and the reader fetches them from their holders (§2d.7).
  It announces that it offers this, and readers ask it. Small archives do
  not.
- Bounded like everything else: metadata per file capped, per holder
  capped, and the archive's search store has its own budget.
- Which existing words carry the metadata and the search question is
  settled in step 7, without new ones (the companion `t:file r:` of §2a and
  `cmd:history` with `q:` are the candidates).

### 2d.4 Followers hold the catalog

**And host the files (owner, 2026-12-29).** Following a collection is being
willing to host it: the catalog whole, the files up to the limit of the device,
the pieces the fewest others have first, and the device is listed as a host at
the three archives of the `X6`. The switches of the follower below say on which
network, no longer whether. `app/docs/plan-three-archives.md` §9.

- A follower downloads the collection's catalog, not only the news (today
  at most 500 lines), so browse, describe and search work on the follower's
  device, and open fetches the file by hash as in §2d.3.

### 2d.5 Keeping is a person's copy

- **On the device of somebody else** (owner, 2026-12-29): a person may name
  devices that keep their collection, when the owner of each allowed that
  callsign up to a size. The device then does what "Keep" does here.
- "Keep" makes a real copy: the catalog and every file, downloaded into a
  folder the person chooses (on Wi-Fi by default, resumable, within a
  budget), then served by reference like the owner's (§2c) and announced as
  a holder (§2d.2). Each copy makes the network stronger. Today "keep"
  copies only the archive, which for a collection by reference is the
  catalog: a keeper that holds no files.
- A file a reader opened is in their media store and served from there, as
  any fetched file is.

### 2d.6 The server is the same core

- Making a collection by reference, the job that lists it and serving its
  files from disk move into a piece every host runs (architecture.md, "A
  server and a phone are the same archive"). The server's `collection add`
  lists files where they are instead of copying them into the archive.
- A server archive keeps the holder index like any archive; the phone's
  is the same code.

## 2e. Private collections (owner, 2026-12-09)

A collection is private or public, as a closed group is (XPRS.md 10.7.1),
but its privacy is not a shared reading key. A key handed to the members can
be handed on by any of them, and taking somebody out cannot take it back. A
private collection is gated per person instead, as files already are (XPRS.md
11.2, "the hash is public, the bytes are not"): its holder serves its catalog
and its bytes only to a signed ask from somebody on its roster.

- **Roles.** The owner holds the `X6` key and signs every version; it never
  leaves the owner's device unless the collection is handed on (10.6).
  Moderators decide submissions with their own signatures, the owner's
  device applies them. **Members view**: they read the catalog and fetch the
  files, and nothing they hold makes a version anybody accepts (readers take
  only versions signed by the `X6` key). A public collection is the same with
  everybody as a viewer. Seeing never means changing.
- **Chosen when it is made** ("Who sees it?": only people I share it with,
  or everyone), so a private one is never announced, not even once.
- **The roster** is kept by the owner's device: who it is shared with, and
  who tried to open it and was not let in (the owner lets them in or forgets
  the ask). The owner's own callsign, on any of its devices, is always in.
- **Invisible to everybody else.** Not announced, not left with archives,
  no `cmd:history` answer, no byte held for `cmd:file`, anonymous ranges or
  the web API. An ask about it on those lanes is answered as one about a
  collection that is not there.
- **The invitation** is a private message (sealed, 6.2) with the line the
  collection is followed by, marked `(private)`. A member may pass the line
  on the same way; whoever follows it is let in only once the owner shares it
  with them.
- **The door** (`CollectionDoor`, request path `/xprs/collection` on the
  holder's `xprs/wapp` destination): a member asks over a Reticulum link with
  a signed `t:command cmd:history only:<X6> since:`, or `cmd:file file:<ref>`
  plus a range (the archive by its id, or a file, inside or by reference).
  The holder checks the signature against the key it knows for the asker,
  `ts:` within ten minutes, and the asker against the roster; anybody else
  gets 404. Nothing a member holds lets another person in, and taking a
  member out closes the door at once (what they fetched stays theirs: no
  scheme takes back bytes somebody has).
- **Lanes.** Private bytes and catalog answers travel only on Reticulum links
  for now (end to end encrypted to the member). The door is the one place
  that says so: a LAN or Bluetooth lane joins there once it carries its own
  end-to-end encryption (NOSTR-style sealing).
- **Keeping a copy**: a member may keep one (read through the door, checked
  by its seals); a kept private copy is served to nobody else, since its
  roster is its owner's. Its files open from it, read through the door a
  range (256 KiB) at a time into `.part`, hashed as they come and checked
  before use. A range with no answer is asked again on a fresh link (a link
  the far end lost looks open and answers nothing); three in a row and the
  open stops, and the next one resumes where it left off. A refusal stops it
  at once with "no longer shares it with you".
- **Stopping to follow** a private collection deletes its kept copy and
  stops serving it: without its follow nothing would say it is private.
- **Who asks**: the profile's callsign, not the device's (a person is let
  in), proven by the key the holder knows or the asker's own `t:identity`
  sent with the ask (its callsign derives from its key).
- **Not yet**: moderators of a private collection (a grant is said in the
  open, 10.3; it needs sealed grants), and opening a private collection's
  files without keeping a copy.
- **No new words.** `t:command`, `cmd:history`, `cmd:file`, `only:`,
  `since:`, `file:`, `x:` already say all of it.

## 2f. Many holders, the best one first (owner, 2026-12-09)

A torrent is worth having because its bytes do not depend on one device. A
file of a few gigabytes comes mostly from a station on a fixed line, not from
a phone on battery and a data plan, and keeps coming when either goes away.
This builds §2d.7 for collections. No new words.

**Who holds it (core).** Every copy is a holder: the owner, a person who
kept it (§2d.5), and an archive whose ADMINISTRATOR chose to keep that X6.
An archive never keeps a torrent by itself: keeping one is a manual,
explicit act of its administrator (owner, 2026-12-09), the same "Keep" a
person has. Each holder announces itself as today (§2d.2); a downloader asks
the archives for every holder of the file's hash, and the follow's holder
is one of them.

**What each holder is (core).** A holder deposits its own 13.0.4
observation (`source:` `backup:` `uplink:` `plan:`) beside its holder
announcement. The archive keeps it with the holder rows and names holders
in `m:try` best first (the order already means preference). The one ranking
rule is `xprsCompareArchivers`, widened to any station: survives an outage,
then the uplink (fixed line before mobile), then an unlimited plan. A phone
on `uplink:cellular plan:limited` or on battery stays a holder but ranks
last: it is asked only for pieces nobody else has.

**Pieces from all of them (core).** The listing job computes each file's
piece list (XPRS.md 7.7.2) in the pass that already hashes it, and the
catalog keeps the list's hash, so the X6's signature covers it and a piece
from a stranger is checked on arrival. `FileTransferNode.fetchFilePieces`
runs with the ranked holders: more pieces to the faster links (measured as
pieces arrive), a stalled holder dropped, the endgame asked twice. Verified
pieces survive a restart, and a downloader serves the pieces it has
(GET_HAVE), announced as a partial holder.

**Events.** Re-ask holders on `RnsService.uplinkUps`, `relayPeerFound` and
`MeshService.archiversChanged`; progress on `MediaFetch.events` and
`FileTransferNode.onFetchProgress`; a one-shot stall deadline per link. No
poll.

**Seen in the app (wapp).** The file screen says where the bytes come from
("from 3 devices: X3PTZM fixed line 1.6 GB, X16D8Z phone 120 MB"), read from
the core's events; the wapp decides nothing about lanes.

**Bench.** One public torrent of generated data (never a person's files),
held by the Linux desktop (a fresh test identity), kept by the Pi's station
by its administrator, followed by TANK2. A 1-2 GB file: most bytes come from
the Pi; TANK2 cut off mid-way loses nothing; the Pi stopped, the download
goes on from the desktop.

Steps: (1) the bench as it is today, one holder; (2) every copy a holder,
asked of the archives; (3) holders' observations and the ranking;
(4) piece lists in the catalog and the multi-holder fetch; (5) partial
holders seed; (6) the wapp shows the sources; (7) the bench again.

## 2f. Thumbnails and metadata travel in the catalog (owner, 2026-12-13)

A torrent's .zx catalog is where everything about its files is kept:
titles, descriptions, tags (`zx_meta`) and thumbnails (`zx_media`, kind
`thumbnail`, one 320 px JPEG per picture keyed by its SHA-256). Nothing about
a file lives beside the catalog.

- **Made once, on the job's worker**, after reading: the EXIF thumbnail a
  camera wrote when it is good enough, else the picture decoded and scaled
  (`collection_thumb.dart`). Same battery budget as hashing. A refresh makes
  the missing ones, so older torrents get them too.
- **Signed in a version**, so followers and keepers have them with the
  catalog and draw them without fetching a picture.
- **Screens** get a file path (a cache taken out of the catalog); **browsers**
  get `GET /api/xprs/file/<ref>?thumb=1` under the picture's own access
  check. A grid loads thumbnails; the picture itself only in the viewer.
- **A refresh also removes** what left its source folder (`xprs_gone`, told
  to followers as deleted); a source folder that is not there removes nothing.
- **Making a torrent public keeps its access list**, unused, for when it is
  made private again.

## 2g. A torrent is a torrent (owner, 2026-12-27)

What was built of §2d.7 and §2f, and the rule behind it: a reader starts from
a hash (or the torrent's key), never from a device. XPRS messages carry the
small things (who holds a hash, that a torrent has a new version); every byte
of a file moves over Reticulum. The packet lane's small files are not used by
Torrents.

- **The list** of a torrent's files is read by the torrent's key on the files
  lane, from its holders or an archive that keeps it, and checked by its
  seals. Every open torrent followed has it (§2d.4).
- **Holders** of a file: `q:have` to three archives, `404 m:try`. A holder
  without a known key: `kind:identity only:<it>` to the archive that named it.
- **Piece lists** from 4 MiB up, cut in the pass that hashes the file, their
  hash in `xprs_refs.ph`, so the X6's seal covers them.
- **Everybody seeds**: verified pieces are served while the rest is fetched,
  and a follower announces itself with its first bytes.
- **Best source first**: tiers from 13.0.4 (mobile data and capped plans last,
  then battery); within a tier the faster link gets more by itself.
- **Order** per download: any (rarest first) or in sequence.
- **A hub forgets links**: a silent link is opened again after 12 s. Measured
  over hub1: 1 GB from two seeders, one stopped at 404 MB, 24 links lost, whole.

Not yet: playing while it loads, a direct lane between two devices (WebRTC
under Reticulum, hub as the fallback), private torrents by pieces.

## 3. On the wire: existing XPRS words only

No new word and no new value is needed (owner, 2026-11-30). Each need below
is met by words §7.7 and §4 already define.

### 3.1 Nothing is announced: followers ask (owner, 2026-11-30)
The admin and the archives that host a collection do nothing when it
changes. They don't publish, push or notify. They only answer people who ask.
Following is passive on the holder's side: it costs the holder one answer per
question, and nothing when nobody follows.

- **A collection's id is its `X6`** (§2b.1), stable across versions and
  owners. The archive file itself is still a `.zx` named by its hash when its
  bytes are fetched.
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
  with existing words (owner, 2026-11-30).

### 3.2 Keeping a whole copy (keepers)
A keeper holds the collection file itself. A zx file only grows, so a keeper
of version N has every byte of version N+1 up to N's end. It asks for the
tail with `cmd:file off:` (§11.2), or with an HTTP `Range:`, and then checks
that the new Seals chain to the one it trusted. Adding a few files costs
their bytes plus a small Index, not the collection again.

### 3.3 Submissions

See §2b.3: a `t:file` to the `X6`, accepted by a moderator signing a new
version, refused with `hide:message`.

## 4. Finding collections and their files

- **One kind of holder record, in the spec.** §12.9.2's `t:file f:<holder>`
  records and the DHT `ProviderRecord`s say the same thing. Step 1 picks one
  as the source of truth and writes the other as a cache of it. Records expire
  when the file is evicted (§12.11.1). Today they never do.
- **Archives are asked, not the heard table** (the rule that discovery goes
  through archives). An archive answers "which collections match these
  words" from the catalogs it keeps, using each catalog's full-text index. It
  adds no service of its own. Since 2026-12-29 the directory says first which
  archives keep which `X6`, and only those are asked.
- **Following a collection** replaces plan-file-sharing §2.3's XFL1 following:
  - A keeper fetches the new tail (§3.2), which carries the new and changed
    files themselves. It checks the Seal and is up to date.
  - A reader fetches only the catalog part and sees what changed (a zx diff
    of two generations).
  - Files removed in a new version stay readable in the older generations.
    Compaction (zx-format §9.2) reclaims them when the keeper decides.
- **XFL1 stays as an export.** Writing a flat XFL1 listing from a catalog keeps
  §7.7.3 readers working. The listing is no longer the thing that syncs.

## 5. Archives index collections; people hold them

Replaced by §2d (owner, 2026-12-07). An archive never pins, caches or
keeps a collection's files. "Keep" is a person's choice on their own device
(§2d.5).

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
  model those are the archives that keep a collection, the people whose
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
4. **Suggestions and search across archives.**
5. **The app:**
   - a Collections page: browse, follow, keep, suggest;
   - Arca sidecars imported into zxdb metadata;
   - search through the archives.
   It replaces the retired Files/Torrents wapps, so there is a single entry
   point.
6. **Clean-up** (§6).

Steps 1 to 5 are built (2026-12-07). What §2d asks, in order:

7. **Spec** (XPRS.md, no new words): §12.9.2 becomes "the archive is the
   index" (holders hold, archives point at them); §12.11.1's file classes
   stay for mail attachments and deposits, never for collections; §10.11 says
   a holder announces the collection and archives index its hashes;
   app/docs/archiver.md follows.
8. **Holder announcements:** a device holding a collection, owner or keeper,
   announces it signed as itself, once per version (§2d.2).
9. **The archive's holder index:** its own zx store (hash, size, type,
   metadata flag, holder, whole or partial, last confirmed), filled by
   reading a holder's catalog on a new announcement or version, bounded per
   holder, aged out; `q:have` answered from it with `m:try`; totals per
   holder and per collection; passed between archives. Measured on the Pi.
10. **The Reticulum piece engine** (§2d.7): pieces from every holder at
    once, bitfields, partial holders seeding, holders ranked by hops,
    interface and measured throughput, resumable; behind `MediaFetch.want`,
    which asks the archives when it knows no holder.
11. **Followers hold the catalog** (§2d.4): browse, describe, search and
    open work on a followed collection.
12. **Keep is a real copy** (§2d.5): catalog and files into a chosen folder,
    served by reference, announced.
13. **Metadata** (§2d.8): the listing job extracts the text a file carries
    (subtitles, tags, titles), bounded, into the catalog; the index flags it.
14. **Search on large archives** (§2d.8): an archive that offers it
    downloads metadata (never files), indexes it and answers searches
    across the network.
15. **Server parity** (§2d.6): one host-neutral piece for making, listing and
    serving by reference; `collection add` stops copying.
16. **One holder system** (§6): the DHT provider records, the torrent tier,
    folder swarms and I2P leave the file path; the retired Files and
    Torrents wapps go.
17. **Validation over Reticulum on real devices:** the C61 shares a folder;
    the Pi's server, as archive, indexes it; the n5 or a desktop finds it
    through the archive (by name and by words inside a file) and downloads
    a file from the C61 and a second holder at once; with the C61 off, the
    same file comes from a device that kept a copy.

## 8a. Layers and events (architecture.md §3)

| Piece | Layer | Learns of change by |
|---|---|---|
| `XprsCollection` (catalog read/write over zx) | core | the store's own write (no watcher) |
| Answer "what changed" (holder) | core (`services/collections`) | a question arriving. It never acts on its own |
| Ask "what changed", tail fetch (follower) | core (`services/collections`) | the collection's holder coming into reach (`uplinkUps`, `relayPeerFound`, heard on Bluetooth), the person opening the collection, and a slow pass at the follower's own cadence (hours, never under a minute) on `CoreHost.keepAlive` |
| Keep a copy (a person's) | core (`services/collections`) | the follow's news; downloads through `MediaFetch.events` |
| Holder index (archive, §2d) | core (`services/xprs`, beside `XprsFileIndex`) | a holder's announcement arriving; a `q:have` arriving |
| Search across archives | core API, answered by each archive that offers it | a request; metadata fetched when the index learns of a file that has some |
| Piece engine (§2d.7) | reticulum-dart file transfer, driven by core `MediaFetch` | link events and piece arrivals; a one-shot stall deadline per link |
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
- How a follower narrows `cmd:history only:X6…` to one folder of the
  collection without a new word (a second `only:` value, or `m:`).
- Where a submission waits when no moderator is in reach: the holders keep
  it (§2b.3), but for how long.
