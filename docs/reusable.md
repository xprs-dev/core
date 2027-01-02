# core — reusable components

What in this package is worth reaching for before writing something new. Every
entry is plain Dart: usable from the app, the server, a `tool/` script or a
test. Paths are under `lib/src/`; everything is also exported by
`package:xprs_core/xprs_core.dart`.

When you write code in the app or the server that would serve both, it belongs
here. Add it to this list when you move it.

## Packets and names

### `XprsPacket` + `xprs_vocab` — the wire, parsed and written once

`services/xprs/xprs_packet.dart` parses and builds the XPRS wire; `xprs_vocab.dart`
holds the vocabulary (types, keys) and the time format: `xprsParseTs` and its
inverse `xprsFmtTs`. Never hand-format a `ts:` or split a wire on spaces.

The ONE packet codec (2026-12-08): build with `XprsPacket.of({'t': ..., 'f':
..., 'm': ...})` (the JSON form, XPRS.md 4.10; null/empty values left out,
m:, sig:, via: placed last by `encode()`; throws ArgumentError on a value
with a space) and read with `XprsPacket.parse(w)?[key]` / `toJson()`. Never
glue `'t:x f:$me ...'` or split on `' m:'`; app/tool/arch_guard.dart's
`one-packet-codec` rule refuses both. Wapps get `toJson()` as `"packet"` on
every row and send the JSON form back (hal_xprs_send); the page has its twin
in portal/page/xprs_packet.js and the firmware in common/xprs_codec.

### `xprs_callsign` — the shape of a callsign, decided once

`xprsNormaliseCallsign`, `xprsIsCallsignShaped`, `xprsIsSelfGenerated`,
`xprsLooksIssued`, `xprsIssuedCallsignRefusal`, `xprsIsForeignNodeNumber`.
Anything that takes a callsign from a person or a packet asks these rather than
writing its own regex.

### Naming archives: `xprsArchivesOf` / `xprsArchiveFields` — `archive:` and `hold:`

`lib/src/services/xprs/xprs_archive_key.dart`, exported with `xprs_packet.dart`.
The archives a person, a bot, a group or a collection names are one field
under two keys (XPRS.md 9.12): `archive:` since 2026-12-28, `hold:` before.

- **Reading:** `xprsArchivesOf(p)` (the list), `xprsArchivesCsv(p)` (as
  written), `xprsNamesArchives(p)` (has either). `archive:` when it is there,
  `hold:` otherwise, for good. Never read `p['hold']` yourself.
- **Writing:** spread `...xprsArchiveFields(csv)` into the map given to
  `XprsPacket.of`: both keys, `hold:` first, the same list. Where both may
  not fit 250 bytes, try that first and fall back to
  `xprsArchiveFields(csv, both: false)` (`XprsGroupAct.found`, `identities`).
  `XprsMailbox.pieces` cuts a long list counting both keys.
- Plain functions with no singleton: they run on worker isolates.

### `xprs_id` — packet identity

`xprsIdentifier(packet)`: XPRS.md §5, the first 6 hex characters of sha256 of
the packet with `sig:` and `via:` removed, so a message keeps one identity at
every hop. Dedup, replies, reactions and history replay all key on it.

### Who is behind an account — `XprsIndex`

`services/people/xprs_index.dart`. `await XprsIndex.instance.whoIs(idtype, value)`
or `whoIsCall(callsign)` gives an `XprsWho`: key, `X1`, issued callsigns bound to
that key, and how many keys claim the account (known only when it is one). Asks
the canonical index at most once a day, never waits longer than 90 s, goes on with
the kept answer. `known` / `knownCall` answer at once, without asking.

### Words from one network into another — `XprsRouter`

`services/bridges/xprs_router.dart`. What a network is like is a line of
`kXprsNetworks` (`xprs_networks.dart`); it joins as an `XprsNetwork` with
`addressed` (whom words are for) and `say`. `overheard` looks at every packet for
words that name somebody elsewhere. `XprsNodesNetwork` is a mesh that boards
speak, `XprsAccount` a person's own account (send, react, history, find);
`cross(words, into: id)` returns '' or the reason in words; `answer` takes a
reply back to where its addressee wrote from. Licence, owner, length, hourly
budget, age, proof and repeats are decided there, for every network alike.
`xprsCarriedMessage` (`xprs_origin.dart`) writes the packet of a gateway.

### Something that comes back, learned by listening: `PassWatch`

`services/radio/pass_watch.dart`, pure: `note(ms, off, level)` for each packet of a
frequency; `passing`, `lasts`, `cycle`, `next(ms)` say what was learned of a
satellite there, with no orbit, place or internet.

### Weather satellites: `LrptReceiver`, `LrptPackets`, `LrptPicture`, `lrptImages`

`services/radio/lrpt/`, pure. 192000 samples a second in, whole frames out; frames in,
packets out; packets in, the channels of the camera and finished pictures out.
`ReedSolomon.correct`, `LrptReceiver.viterbi` and `fourier` in the same place are good
for other signals. `test/radio/lrpt_signal.dart` makes the signal for a test.

### What a radio heard, over a restart: `RadioHistory`

`services/radio/radio_history.dart`: numbered lines of JSON by owner, kind and
direction, read in pages before a number, written together on a `StoreWorker`.

### Several channels out of one stream of samples: `radioTurns`, `FmReceiver`

`services/radio/fm_receiver.dart`, pure. `radioTurns(hz, rate)` says which
frequencies are heard at once and where to tune, `radioRate(hz, signed:)` how many
samples to ask for, and one `FmReceiver(shift:)` per channel takes its own out of
the same bytes. About 3% of a core of n5 for each. With `wide` it also hands out the band
before the sound is made (`band`), for what is not FM.

### Words that were only simulated: `xprsStaysHere`

`services/xprs/xprs_origin.dart`. True for a packet a simulated radio brought in.
Whatever hands packets to somebody else asks it first.

### Sealing a packet you composed, and reading it back — `XprsRedaction.sealedRedaction` / `openedWire`

`sealedRedaction(plain, recipientKeyHex:)` takes a finished `t:message`
(any envelope fields, `m:` last) and seals its `m:` into `x:` with
`xprsBuildDirect`, refusing rather than splitting; the envelope (here `xr:`)
stays in the clear. `openedWire(wire)` is the way back for EITHER end: it
tries the key of `f:` then `d:` (ECDH is symmetric, so the author opens their
own message against the reader's key) and returns the wire with `m:`
restored, or the wire unchanged when it was not sealed. Use it wherever a
stored sealed wire has to be read as text again (restoring bars, quoting).

### `web_chat_forum` — a room's posts as topics and comments

`forumPosts(rows)` turns `blog` history rows into posts with their parts
joined (7.6) and the whole's identifier, holed sets left out; `forumTopics`
folds them into the newest topics by last activity with a reply count
(18.5). Pure functions: the server's `/api/rooms?topics=` and any app screen
listing a forum share one fold. Events (26) replace by title the same way a
post does, so an events index would start here.

### `XprsGroupMirror` — one group kept in step with a peer station

A standing `cmd:history only:<X5> since:<mark>` to each (group, peer) pair
the host names, 12.9.3's neighbour ask narrowed to one group: pages
continued before the oldest row (11.2.1), the mark moved to the ask's own
time on 200/404, a minute after news and doubling to ten while quiet, 429
honoured; an act parked for want of its signer's key makes it ask the peers
for that identity (`XprsGroups.onUnknownSigner`). Every send and clock is a seam. The web chat API supplies the
pairs (`mirrorPairs`) and the serving gate the history server consults
(`roomServable`, via `XprsHistoryServer.hostedRoom`). Anything else that
should keep a bounded record in step between two stations, a category of
events, a place's notices, is the same shape with a different `only:`.

### `XprsArchive.cursor` / `filedAfter` — what was filed since an ask

The last 1024 rows filed are numbered in memory. `cursor` says where the
filing stands; `filedAfter(cursor)` gives the identifiers filed since, or
null when it cannot say (another run, too old), and the caller answers in
full. `WebChatApi` uses it for `after=` on every history listing
(spec/API-HTTP.md). Anything that asks the archive again and again and
wants a row once (a line client, a wapp's poll of a station) is the same
two calls; read `cursor` before the rows.

### `XprsArchive.maxGroupBytes` — a ceiling per group

10.9.3's fourth axis on eviction: every twentieth flush, a group whose rows
exceed the ceiling loses its oldest ones (never its acts, its identity or
this station's own words). Anything else that keeps a bounded record per
addressee would be the same query with a different prefix.

### Holding a split packet until it verifies — `WebChatApi._postPart`

A split plain packet is signed once, on its last part, over the whole
(9.1.1). The pattern: decide who may post from the envelope, offer each part
to an `XprsPartTable`, and when the set completes verify the reassembled
packet and file THAT, never the parts: a part's `sig:` reads as forged on its
own and the archive drops it at flush, and a reader wants the post, not its
fragments (`WappDelivery._whole` files a rejoined message the same way).
Anything that takes split packets from an untrusted sender through an API
wants the same shape.

## Relaying and delivery

### Passing on somebody else's packet — `XprsPublisher.relayedBy(wire)`

Anything a station airs that it did not write (a replay, a web visitor's
post, a deposit, a hand-on) goes through `relayedBy` first: it appends this
station to `via:` (outside the signature and the identifier), leaves our own
packets and already-marked ones alone. Unmarked, a history replay put people
on other continents in every phone's Nearby list (2026-12-07). Firmware twin:
`xprs_carry` in `common/xprs_codec`.

### Did we hear its author, or a copy? — `XprsMonitor.offer` returns it

`offer` returns whether the packet was heard first-hand: no `via:`, composed
in the last ten minutes, and on the LAN from the author's own address
(`_lanOwn`; an address airing many people's beacons is an archive). Read
that answer, or `XprsStation.bearersFirstHand` / `direct`, for anything that
concludes an author is here (presence, Nearby, `hears:`, gossip, mail
release); `bearers` / `bearersFresh` are only "how a copy reached us".

### Injected sends — `XprsMailbox` (and the app's `XprsForwarder`)

A routine that decides WHERE a packet goes takes its sends and its evidence as
function fields with device defaults (`sendTo`, `reachable`, `held`,
`holdersOf`, `publish`), so the whole decision runs on a bench against a
virtual air. `debugReset()` clears state AND the seams. Reuse this shape for
anything whose failure only shows between machines. The app's
`test/support/mail_relay_sim.dart` is the simulation that runs it.

### A visitor heard through the API — the `viaApi` pattern

A browser on the station's web page is a station the core HEARS, not a
second kind of peer: the host hands its wire to `PacketGateway.receive`
on bearer `lan` with `viaApi: true, localLink: <on our network?>`, and
`XprsIngest.heard` carries the same two flags. Nothing new reaches the
wire. What the flag changes, in one place each: `XprsMonitor.offer`
marks the entry (`XprsStation.viaApi`, `lastRadioMs`) so
`heardDirectly(radioOnly: true)` excludes a page-only visitor (the
mailbox's `reachable` asks with it: a browser hears no re-air);
`XprsGossip.noteDirect(shortRange:)` writes the durable layer only for a
visitor on the station's own network (12.9.4); `onDirectHeard(..., viaApi:)`
lets the receiver report the hearing and skip the re-air. A visitor who
only proved a session is `XprsMonitor.noteVisitor` (a synthetic `lan`
sighting) and `MeshService.visitorHeard`. Reuse the flag for any lane
that delivers through something other than the air (a socket page, a
push channel) rather than inventing a bearer word.

### The station as a visitor's mailbox — `XprsArchive.noteServed` / `servesVisitor`

`served_visitors(call, since, last)` plus a RAM set: `noteServed` (the
offer), `touchServed` (seen again), `servesVisitor` (one lookup, safe on
the receive path), `servedVisitors`, `forgetServed`. The archive answers
for a served visitor as if it had declared this station: `holdersFor`
returns `[self]` until a real declaration, `hasActiveDecl` is true,
`caredFor` counts it toward `room:`. The funnel shelves their mail
`Tier.followed` (protected), `XprsForwarder` never forwards it away, and
`XprsMailbox.armDeposit(onBehalf: true)` deposits their outgoing mail
with the station's archives (12.8.3 step 1 for somebody who has no
archive). The seam that decides whether to offer is
`MeshService.offerMailbox` (public archive with room, `_hasRoom`).

### `WebChatApi` visitor seams — `receiveFrom`, `onVisitor`, `holdersOf`, `offerMailbox`, `mailFor`

`receiveFrom(wire, {local})` replaces `receive` when a host can say where
the browser is; `onVisitor(call, {local})` fires on a proven session.
`/api/session` then answers `holders` (list), `offer` (this station, only
when nobody holds) and `mail` (count); `/api/services` says
`page.mailbox: true` when `holdersOf` and `mailFor` are wired. A
`t:mailbox` or `t:receipt` through `/api/xprs/send` must verify against a
key the station knows (409 `identity unknown`, 400 `forged`), because
both are acted on by whoever hears them. Both hosts (server `Station`,
app `ShareAppService`) wire the same five lines.

### `XprsDirectory` — who keeps what, between archives (XPRS.md 12.9)

`services/xprs/xprs_directory.dart`: `XprsDirectory.compose/parse` (the
`XDIR1` listing, sorted, one line per callsign), `shaOf`, `refOf`,
`announces(p)`. `XprsDirectoryAnnouncer` publishes it from the minute
sweep every ten minutes, only when the digest changed, as a signed
`t:service … file:<ref>.xdir` aired and deposited; every side effect is a
seam (`entries`, `count`, `store`, `air`, `deposit`, …). `XprsDirectoryConsumer`
reads a named archive's announcement once per (archive, digest) through
an injected `fetchText` and keeps POINTERS in `XprsGossip.notePointers` /
`keepersOf` (`directory_ptr`, bounded by `directoryMaxRows`). The archive's
lines are `XprsArchive.directoryEntries`. `XprsHistoryServer.tryFor` is
the one composer of a 404's `m:try`: holders, keepers, then gossip.

### Replays: one on the radio, many on directed lanes

`XprsHistoryServer` decides who is answered and on what (XPRS.md 12.9.4
"concurrent"): `_radio` is the one replay on the broadcast bearers; an
always-on archive runs up to `directedMax` more in `_directed`, sent only by
`_sendDirected` (the LXMF destination for the callsign) at
`directedInterPacket`, `perAskerMax` questions per asker (`_question`:
kinds + `only:`). Tests drive it through `directedPathOverride` /
`directedTxOverride` beside `txOverride`. Anything else that answers many
askers (a future `cmd:file` index, `q:have`) should reuse this split rather
than add a second "busy" rule.

### `XprsKeyWait` — a send held until the key it needs arrives

`services/xprs/xprs_key_wait.dart`: a direct message that cannot be sealed yet
waits under a held id (6 hex, the §5 shape), persisted in the profile store,
bounded and expiring; the core looks for the key (`ask`: `q:identity` and
`XprsFetch.requestKey`), and `keyLearned` (called from
`RnsService.recordCallsignPubkey`) seals and sends it, reporting the real id
(`report`, which becomes `xprs.status.tx` with `newId`). Every seam injected
(`test/xprs_key_wait_test.dart`). The pattern for any send blocked on a fact
the core learns later.
A held group post is retried when the groups' records change
(`groupsChanged`, wired to `XprsGroups.changes`); a seal that answers
`XprsKeyWait.notMember` drops it and reports `notmember`, so the wapp can turn
the words into a request to join instead of waiting for ever.

### `XprsGatewayDedup` — one message, however many gateways

XPRS.md 9.11.5: two gateways that translate one Meshtastic transmission across
a minute boundary produce two identifiers. This catches the second copy by the
foreign network's own message id (`zmid:`) plus the part number. It's checked
at the one receive door, bounded at 256 entries and ten minutes. A server
bridging several networks uses it the same way the phone does.


**The device's own translation gives way (2026-12-24).** A device logged in
to the person's own account translates a bridged group too, and its copy
can differ from the gateway's (no link card, no `r:`). `duplicate(p, local:
true)` (the internet door passes it when the bearer is the author's
network) never holds ours against a gateway's; the gateway's is let
through after ours, and `replacesOf(p)` names ours so the row says
`replaces`. A bridge calls `noteLocal(zmid, id)` for what it says again.

**Marks on a group's plain post.** `WappDelivery.asHistory` / `asOwn` /
`asReplacing` are honoured on the packet shape too (`history`, `own`,
`replaces`, before `packet`), not only on the opened shape. `own` is also
set for any unsigned packet whose author is the person on another network:
`WappDelivery.isOwnForeign(address)` (an account in `ownForeign`, which a
bridge fills at login, or an address the station's own callsign or active
key states, however many other callsigns state it). Ask that, never
`personOf() == self`, which is null when several callsigns state one
account. Rig: `test/telegram_bridged_forum_test.dart`.

**The same answer for rows read back.** `xprsWappRows` (what
`hal_xprs_history` hands a wapp) sets `own` for words of another network by
the same rule, never from the archive's `own` (what this station said or
carried: a gateway host would read everybody's words as its own). A reader
who is not the person of this device passes `ownForeign:` (the web
visitor's reader passes "nobody's").
Test: `test/wapp_rows_own_foreign_test.dart`.

**A link's preview from the other network.** `XprsTelegram.withPage(words,
message)` adds the preview Telegram made (`TgMessage.pageTitle`,
`pageSummary`, mtproto-dart `TgAccount.pageWords`) as the one card line
every card is (`xprsCardLine`, `xprsWithCard`). Another bridge whose
network hands over a title and a summary uses the same two functions; the
picture does not travel yet.

### `XprsDigipeater` — repeating what we heard, on the medium we heard it

The digipeat decision (what to repeat, where, how often), with no radio in it.

### `XprsQos` — what a constrained lane admits and how it spends the hour (spec QoS.md)

`services/xprs/xprs_qos.dart`. Pure decisions, injected facts (no timer, no
clock, no `dart:io`), so the same code runs in the app, the server, the web
build and the replay harness. Three layers: `XprsQosProfile` (one kind of
lane: budget, repeat intervals, pace; `loraLongFast`, `loraXprs`, `lora1pct`,
`aprs1200`, `unmetered`), `XprsQosGate` (admission by class, the 10% owner
reserve, fair share, pace, an exact rolling-hour ledger — for a caller with
its own queue) and `XprsQosQueue` (the gate plus a bounded queue in XPRS.md
11.10 order with expiry and eviction — for a lane that lets it decide what
goes next). `XprsQos.of(lane)` is the gate per lane the core transmits on;
`MeshService.airOnLane` and the digipeater ask it, and the publisher asks it
on metered lanes. A new radio lane gets a profile in `forBearer`, nothing
else. Harness: `test/xprs_qos_replay_test.dart` replays a bench trace made by
`tool/qos_trace.py` and checks QoS.md's nine criteria.

### `XprsAirtime` / `XprsRetryLedger` — one airtime budget across every bearer

XPRS.md §31.1. Ask it before airing; don't keep a second counter.

### `xprs_presence` — is this an XPRS device, who is it, can we reach it

`XprsCandidate` / `XprsDevice`: one place that turns a sighting on any bearer
into a device. Use it rather than reading advert bytes yourself.

### Station and archive policy

`XprsStationPolicy` (what a station airs about itself, each builder returning
the unsigned wire or null when it does not fit 250 bytes), `XprsArchivePolicy`
(what is kept and for whom), `XprsArchiverChoice` (which archives to lean
on: `fill` keeps the picks and tops them up to `kAutoTarget` besides the
named ones, `ranked`/`compare` order any list of `ArchiverOffer`s by bearer,
room, conditions, `bw:`, hops and distance, so a new "best archive for X"
reuses it; reliability over the week comes before the conditions),
`XprsCadence` (how often to ask it), `XprsOwnedStations`
(stations an operator owns).

### One archive of each person — `XprsMailbox.depositCopies`

What a person says to a person goes to ONE archive of the writer and ONE of
the recipient, the first in each list that is in reach and takes it,
delivered or not; the others are handed it by that one (12.9.9).
`depositIfUnanswered` is the older rule for asks. Anything else that must
reach "the places that keep this person" calls one of the two, never a loop
of its own: the copy ledger, the waiting list (out of reach, or waiting for
Wi-Fi; the first of a side back takes it, the rest drop it) and the counters
come with it.

### A person's archives in step — `XprsArchive.coHeld` / `sharedWith` / `partners`

Who else holds the people this archive holds for, read from the signed
declarations that name it (cached five minutes). `sharedWith(holder)` is the
permission the history server uses to serve a partner those people's words
and mail (`query(about:)`); `partners()` is the list `XprsCatchup` asks.
Anything that must act "for the other archives of the same person" starts
here, not from a list of its own.

### How reliably an archive is there — `XprsArchiverChoice.noteHeard` / `seenSlots`

The 28 six-hour slots of the last week in which an archive was heard, kept
in one preference line (`exportSeen`/`importSeen`). `ArchiverOffer.reliability`
turns it into steps (an always-on look counts until measured). Reuse it for
any "is this station usually there" question rather than a new counter.

### Who may use this archive — `XprsArchiverAccess.admits` / `admitsTraffic`

The owner's answer to "may this person use my archive": open (everybody but
the people put out) or closed (owners plus the people let in, `use:listed`
with `first:` on the wire, `room:no` announced). Every door that stores or
serves FOR somebody asks it: `xprsAdmitTier(admitted:)`, `hasActiveDecl`,
`caredFor`, the history server's `_ownOnlyFor` and `cmd:put`, the page's
`offerMailbox`. A new door that keeps or serves something for another person
asks it too, rather than reading the lists. Never asked for custody (a
message left with the station is carried for anybody). `revision` says it
changed; `XprsArchive.caredForCalls` lists who declared the archive;
`forgetDepositor` drops what was kept for someone put out.

### Which country a place is in — `xprsCountryAt` / `xprsCountryOfPos`

`lib/src/geo/xprs_country.dart`: the country (ISO 3166-1 alpha-2, and its
name in en/pt/es/fr/de) at a latitude and longitude, from outlines kept in
the core (Natural Earth 1:50m, public domain, `tool/country_shapes.py`
builds `country_shapes.g.dart`). Offline, every host, nothing asked of the
network. `xprsCountryOfPos` takes a `pos:` value and remembers the answer;
`XprsKnownArchiver.country` and `xprsCountryOfStation(call)` use it. Use it
for anything that needs a country from a place, such as XPRS.md 9.11.2's
"does this station relay a `scope:PT` packet", rather than a lookup service.

### How good an archive is for me, and how far — `XprsKnownArchiver.marks` / `metresFrom`

`lib/src/services/xprs/xprs_archivers_known.dart`: `marks` gives three yes/no
verdicts (power that survives a cut, an unmetered line, room of 1 GB or more),
`markCount` 0-3, and `metresFrom(here)` the distance from its announced place.
They read the archive's observation, then its `t:service`, which now carries
`pos:`/`acc:` and the conditions a reader would not assume, when they fit
(`XprsDirectoryAnnouncer.place` / `conditions`). `xprsPosOfStation(call)`
gives the place of a station that is only heard. Use these for any list of
archives rather than re-reading the fields.

### Which archives to ask for something — `xprsMapSources` and `DeviceIdentity.asker`

Anything a device did not hear itself is asked of archives (app
`docs/archiver.md`): the chosen ones first (`prefs.xprsArchivers`), then the
known always-on ones in choosing order (`xprsKnownArchivers()`), stations
only. `xprsMapSources(chosen:, known:)` (`xprs_archivers_known.dart`) builds
that list; reuse it for any "who may hold X" search instead of reading the
heard table, which LAN-digipeated strangers crowd. Ask the archive's own
questions as the device's X3 (`DeviceIdentity.instance.asker(self)`,
`XprsArchive.archiverName`); the person's mail and closed groups stay X1,
since `d:` mail is served only to its addressee.

A result found by a search that outlives the first request is announced on an
`Observable` (`WebChatApi.borrowedRevision`, with `borrowing` while it runs)
and kept in the station store (`station.borrowedMaps`), so a screen redraws
when it lands and after a restart, never on a clock.

### Files go where their publications go (XPRS.md 12.9.2)

`XprsPublisher.depositArchivers` hands a copy of each of this station's own
publications to its chosen archives, and now also the BYTES behind a `file:`
the publication references (`_placeFile`): once per archive and file, retried
on the next airing when refused, files up to `XprsPublisher.archiverFileMax`.
The deposit itself is the injectable `depositFileTo(archiver, fileValue)`,
wired by `MeshService` to `RnsService.depositFileToCallsign`; the archive
stores the file and advertises itself on the DHT, so the hash is found while
the author sleeps. A wapp that wants its picture fetchable later describes it
in a `t:file` publication and does nothing else. `publishWire` also
advertises any `file:` a caller-composed wire carries (hash only, never a
push to `d:`), as the conversation paths always did.

**Waiting for an archive to be known:** listen to `xprsArchiverNews` (`xprs_archivers_known.dart`). It rises when a `t:service` claiming `serve:archive` is filed for the first time (fed from `XprsArchive.onFiled` in mesh_service). Use it instead of a retry clock for anything that has nobody to ask yet; `WebChatApi.archiversChanged` is the example.

## Mesh (BLE street mesh, docs/mesh.md in the app)

- `MeshSession` / MSP types — the Mesh Session Protocol v1 (Plane 2).
- `MeshFrame` — one view over the two frame formats in flight.
- `MeshBeacon`, `mesh_bloom` — the route beacon codec and its have-digest
  (the bloom fixture is shared with the C firmware).
- `MeshTable` — neighbour registry and distance-vector routes.
- `mesh_custodian` — who should carry mail we can't deliver.
- `XblobSession` — the blob transfer over a mesh session.

All are codecs and state machines with no radio: test them on the host.

## People (who a key is, how its holder is reached)

### `XprsPeople` — `services/people/xprs_people.dart`
One record per npub, with every identity learned under it: derived and issued
callsigns, Reticulum identities, LXMF addresses, static Bluetooth and WLAN
addresses, a node on another mesh, an e-mail address. Each with its evidence
(`XprsIdEvidence`: relayed, observed, noted, signed, derived), first and last
seen, and the scope its holder allows. **Any "who is this" or "how do I reach
this callsign" lookup goes here**, not into a new map: `note` / `noteForCall`
to file something, `of` / `valuesOf` for a holder's identities, `holders` /
`personWith` for who has a value, `reachCall(callsign, type)` for another
identity of whoever goes by a callsign, `claim` when a key proves a keyless
record is its own. Kept in `people.zx`, bounded, writes batched.
`RnsService.identityForCallsign` is the first reader (app
`docs/plan-people.md` lists the tables still to be moved onto it).

### Bridges: this device's identity on other networks

`services/bridges/` — `BridgeIdentities` (new or imported Meshtastic nodes,
new MeshCore ones), `BridgeNames` (each network's name rules, callsign
always last) and `XprsBridges` (kept per profile in `bridges.zx`, public
halves in `state()`, `bridges.*` admin actions). The app's
`docs/reusable.md` "XprsBridges" has the details.

## Storage (zx stores)

### `openStoreDb` / `openStoreDbWithSecret` / `openMemoryStoreDb` — `storage/store_db.dart`
Every store file is a zx store opened here: inside an encrypted profile it
gets its secret (`storeSecretFor(path)`: HKDF of the profile master key and
the store's relative path), a plain profile opens it unencrypted, a locked
one throws `ProfileLockedException`. An isolate without the keyring gets the
secret looked up beforehand and opens with `openStoreDbWithSecret` (the
Nostr engine, the file export worker). No store imports zx directly.

### `storeExists(db, query, args)` — `storage/store_db.dart`
"Is there such a row?" as one value: `SELECT EXISTS(query)`. Use it instead
of `db.select(...).isNotEmpty`, which builds a row per match and is what the
guard's no-page-fetch-to-count rule flags. `MeshStore`'s duplicate and
receipt checks and `XprsArchive`'s empty-spool probe use it.

### Batching writes
Each autocommit is a generation (KBs of file, ms of time): a store written
often wraps bursts in `db.transaction` (SQL) or `kv.batch` (KV; KV writes do
not join an SQL transaction). `XprsGossip`'s write buffer and reticulum's
`ServeStats` are the buffered pattern.

### Naming the index: `_Half` and `XprsArchive._byIndexRows`
zx's planner takes the first index an equality fits, not the narrowest: for
`toc = '' AND type = ?` it reads idx_pk_to (most of a spool) and sorts, 5 s
for forty rows of 315,000. A statement that knows better says so with
`FROM t INDEXED BY idx WHERE ...`. An ask that is an OR across columns is
several `_Half`s (clause, arguments, index), each an indexed range read
newest first, merged by `_byIndexRows`. The archive's indexes: `idx_pk_type`
for undirected asks of a few types, `idx_pk_ft` / `idx_pk_tt` for one
callsign's rows of a type (sent / received). Any store with two indexes on
one table should check its hot statements the same way.

### A list inside a column, asked by member: `heard_by` and `XprsArchive._heardRows`
"Which rows name X in their list" has no index on the rows' own table. The
archive keeps `heard_by(callc, byc, pts, id)`, one line per member, and reads
a range of it newest first, then each row by id through the ask's own WHERE
(`_heardRows`: paged, so a filter that turns rows away still fills the page).
Filled once by the writer thread (`_fillHeardBy`, its index created last as
the mark that it is whole), written on insert, pruned of gone rows once a
start. The same shape fits any "members of a list field" question.

### Measuring a store on a real file — `tool/plan_probe.dart`, `tool/history_time.dart`, `tool/station_asks_time.dart`
`plan_probe.dart <file.zx>`: a statement's `EXPLAIN QUERY PLAN` and its time,
twice. `history_time.dart <archive.zx> [callsign]`: what a page asks of an
archive, first ask and asked again, and the per-type row counts.
`station_asks_time.dart <archive.zx> [asker] [station] [now ms]`: what other
stations ask (`cmd:history`), as a known station and as a stranger. Run them
on a COPY of a station's file before and after changing a query.

### The profile store — `EncryptedProfileStorage` (`profile.zx`)
Loose files of an encrypted profile: KV `files` (path → mtime, kind,
content), `dirs`, and `parts` for files copied in from outside, which stream
in and out in 256 KiB pieces. The same pieces pattern serves any large value
a KV store must hold without putting it whole on the heap.

### A thing as one archive — `ArchiveProfileStorage`, `XprsBotArchive`
`profile/profile_storage_archive.dart`: a whole file tree inside one KV
store of one zx archive (key: path, value: the file), a `ProfileStorage`
for anything that must be carried whole. `services/xprs/xprs_bot_archive.dart`:
a bot is `bots/bot_<CALL>.zx` (identity with its key, build, figures,
approval, files, tables), one shared handle per archive (`of`), `delete`,
`closeAll`, `touchesHost` to keep a module's SQL off the host's part, and
`takeTablesOf(path)` to copy another zx database's tables in, page by page
(never over the host's part).

### `KeyDerivation` — `profile/key_derivation.dart`
Sync HKDF-SHA256 and AES-256-GCM for code that cannot await (the WASM HAL):
the profile key hierarchy and `SecureProfileFile`.

## Folders

`FolderEvent` / `FolderState` (mutable folders as signed NOSTR events, and the
reducer to their current contents), `FolderMeta`, `FolderRelay` (discovery by
key, no indexer), `NtorrentRef`.

Large files on disk (docs/plan-file-sharing.md):
- `readFileRange(path, offset, length)` (`folders/disk_folder.dart`): one
  seek and one bounded read. Every ranged read of a file on disk goes through
  it (`DiskFolderSource.readRange`, `WebChatApi.openFile` for held disk files).
- `DiskFolderSource(dir, indexPath:, recursive:)`: `indexPath` keeps the
  hashes between runs (re-hashed only when size or mtime change);
  `recursive: false` takes the top level only; `*.part` files are never indexed.
- `XprsSharedFolder(dir, indexDir:)` (`xprs/xprs_shared_folder.dart`): a
  directory held for `cmd:file` and `/api/xprs/file`, served on the files lane,
  and published as a signed folder (7.7.3) when its listing changes.
  `list()` holds the files without a network and says nothing to anyone (a
  station does it before its first visitor); `refresh()` publishes too. The
  server's `share_dirs` uses it. The app's `/api/xprs/folder/publish` does the
  same steps by hand and could call it.
- `XprsFileServer.heldFile(sha)`: what the station holds for a digest, with
  its path when it is on disk.

## I2P

`I2pNode` ties a pure-Dart I2P node together (NTCP2, tunnel build and data,
LeaseSet2, datagrams, reseed); `I2pWorker` runs it on its own isolate;
`SwarmStore` is the BitTorrent-style collective download over it.

## The host seams (`platform/`)

### `CoreHost` — the one place the core asks its host for anything

`platform/core_host.dart`. A static field per need (keep-alive, preferences,
keychain, assets, battery, radio, notifications, location, USB serial, ...),
each with a default that is right for a program that has none of it. Before
adding a field: is there already one that answers the question? Reuse it
(the flasher's directory and the media cache both ask `appSupportDir`). A new
one is the calls actually made and nothing more, with a headless default; the
app's answer goes in `xprs/lib/boot/`. README.md has the table.

### Interfaces with a stand-in, for tests and the server

- `KeyValueStore` / `MemoryKeyValueStore` — settings (a test seeds the map).
- `SecureStore` / `NoSecureStore`, `AssetSource` / `NoAssets`.
- `BatterySource` / `NoBattery` — passes the RAW condition through, so each
  reader keeps its own "on mains" rule; folding states in a seam would have
  silently changed one of three.
- `AdvertRadio` / `NoAdvertRadio`, `BleRnsRadio`, `UsbSerialHost`.

### Stand-ins for what Flutter used to provide

- `Observable<T>` (`util/observable.dart`) — ValueNotifier's API in plain
  Dart. A widget watches one through `.listenable`
  (`xprs/lib/util/observable_listenable.dart`, one cached adapter per value).
- `offThread(fn, arg)` (`platform/off_thread.dart`) — `compute`: Isolate.run
  natively, a microtask on the web. One-shot only; a stream of items wants a
  long-lived worker (performance.md 8.1).
- `kIsWeb`, `setEquals` (`util/compat.dart`).
- `platform/os.dart` — OS checks, paths, subprocesses, locale (import as
  `platform`); `platform/fs.dart` — the file system, native or browser.

### Host-registered counters — `CoreHost.perfSources`

A subsystem the core does not own (the USB flasher's session counters) adds
`name -> drain()` and TaskMonitorService prints it in its once-a-minute
`perf:` lines. Use it instead of teaching the core about the subsystem.

## Deciding for the caller

### Intent in, lanes chosen here — `RnsService.react`, `addNostrLane`

A screen asks for the effect ("like this post"); the core picks the lanes and
their order (Reticulum first, then every NOSTR lane a host registered with
`addNostrLane`, best-effort). Copy the shape for any "send this" whose lanes
used to be picked by the caller.

### One verdict, read by everyone — `RnsService.inReach`

The presence dot's verdict (heard on the air OR reachable over the internet)
is computed here once; screens read it. A second place that combines the same
sources is the bug "Who is on the mesh, decided once" (architecture.md) names.

### Who is better to ask, by what keeps it going — `xprsConditionsRank`

13.0.4's order (survives an outage, then the uplink, then an unlimited plan)
as one number, from a station's newest `t:observation`. The archive choice
(`XprsKnownArchiver.rank`) and a torrent's holders in `m:try`
(`XprsHistoryServer.tryFor`) both use it; anything else that picks among
stations holding the same thing uses it too, never its own order.

### "Somebody I was waiting for is back" — `RnsService.nodeBack`

An identity hash, on a node's first announce this run, its first after ten
minutes of silence, or its first on another interface (a reconnect). Retry
whatever waited on that device (a follow's keep: `XprsCollectionFollows._holderBack`)
instead of on a clock.

### Reach a station known only by its identity hash — `RnsService.reachIdentity`

A callsign whose announce never reached us (a client of another hub, which
does not pass its clients' announces on) is still reachable when its device
stated its Reticulum identity (`t:identity f:<X3> idtype:reticulum
data:<hash>`, aired and deposited by `XprsPublisher.publishDeviceIdentity`,
filed by `XprsPeople`). `reachIdentity(call, aspects:)` returns the identity
at once when its key is held, else computes the destination from the hash
(`RnsService.destOfIdentityHash`, pure) and waits on `pathTo` (the path
answer carries the key), 15 s at most. Use it wherever a callsign must
become an identity to open a link; `fetchFileFromCallsign` does.

### A catalog from whoever keeps it — `XprsCollectionFollows.keepNow(also:)`

A collection's catalog is a content-addressed archive checked against its
ref and its admin's seals, so it may be read from any station that keeps a
copy. `keepNow(key, also: [...])` asks the holder first, then each of
`also` in order, and takes the first that has more than the local copy.
The archive passes `XprsCollectionIndexer.keepersOf(ref)`: the record's
`via:` nearest first, then `MediaFetch.archivers`. The indexer is itself an
`AsyncRangedFileSource` serving the catalogs it keeps by ref.

### Name others on a miss — `XprsFileServer.triesFor`

A `q:have` or `cmd:file` miss names holders from the index; with none known,
up to three other archives (`otherArchivers`), never the asker or itself.
Reuse it for any answer that should point onwards instead of fetching for
the asker.

### A file source before the node is up — `RnsService.addFileSource`

Sources added before Reticulum starts are kept and served once it is up (and
after a node restart); no need to wait for `isUp` before adding one.

### A fetch the core times, a screen merges — `FeedBackfill` (`services/social/feed_backfill.dart`)

The pattern for "keep pulling X from peers while a page is open": the core
object owns the timer and the triggers, and calls back with read results;
the page only merges them into its view. `FeedBackfill` recovers Activity
posts (into the `ActivityArchive`) and group messages (handed to the page)
every 3 minutes, and on `RnsService.uplinkUps` / `relayPeerFound` until
peers first answer: events instead of a sub-minute poll. `BackfillNote` is a
recovered note read once (callsign of its key, `activityMid`, `toRow()`).
Call `start()` when the person opens the feed or a group, again for the next
group. `BackfillPace` (`services/social/backfill_pace.dart`, pure) says whether
a topic may be asked again and which peer: kept for the whole app, one minute
after an empty answer, doubling to half an hour. Use it for anything that asks
peers the same question more than once. `NomadnetPoller` is the same shape for the Nomadnet feed.

### Notifications by topic — `XprsNotification.withSource`

The core raises `core:<topic>` (`core:nostr`, `core:archiver`); the host maps a
topic to the wapp that shows it (`routeCoreNotification`,
`xprs/lib/boot/core_host_app.dart`). Never `source: 'wapp:<name>'` here.

## Small utilities

- `NostrSigner` / `LocalSigner` — "this program can sign as you" without
  holding the key; take a signer, not an nsec.
- `LogService` — the in-memory ring behind `/api/log` (never a person's words).
- `xprsProfileScalar()` / `xprsProfilePubXonly()` (`services/xprs/xprs_sig.dart`)
  — the active profile's signing scalar and its 32-byte public key (derived
  once per profile). A station never hears its own packets, so any check of
  an act this device signed itself (its acceptance of a group's offer) uses
  the second; the group key resolver in `RnsService` falls back to it for
  `XprsSelf.isMine` callsigns.
- `XprsGroupRead` (`services/xprs/xprs_group_read.dart`) — a closed group's
  reading keys (XPRS.md 10.7.1): `currentPubHex(group)` to seal a post to,
  `open(packet, senderPub)` to read one (newest key first), `learn` /
  `takeKeyMessage` on the member's side, `tend()` on the admin's (mint, renew
  on a departure, hand each member what they lack). `XprsSend.message` to an
  `X5` uses it, and `WappDelivery` opens sealed group posts with it.
- `XprsGroupRead.modeOf/isPublic/setPrivate` — a closed group public
  (anyone reads, members post; members told `nsec:-`) or private (sealed to
  the reading key). `XprsSend.message(..., joinRequest: true)` sends a
  non-member's request to join (refused as "already a member" only when
  the group's record is held and lists us); `WappDelivery.mayAcceptFor(group)` says
  whether this station (admin or moderator) sees and answers requests;
  `XprsGroupOps.grant/revoke` sign as a moderator when this station is one.
- `XprsGroupOps.grant(g, [c], role: 'mod')` appoints (an offer answered
  with `accept:mod`; the member keeps posting meanwhile), a plain grant to a
  moderator takes the role back; `XprsRoster.offerRoles` says which offer
  waits. Wapps: `hal_xprs_group_appoint`.
- `xprsGroupNickShown(wire)` (`xprs_group_act.dart`) — a group's `nick:` as
  people read it (`_` is a space, 10.1). Use it wherever a group's name is shown.
- `XprsGroupRead.noteSeen(group, sealed:, tsMs:)` — a station outside a
  group learns its mode from what it reads (newest post decides); the admin's
  own say is never overridden.
- `xprsCommandExpired(p)` (`xprs_vocab.dart`) — 11.4's 300 s window; nothing
  relays or holds a command past it.
- `WappDelivery.groupAuthorMayPost(dest, author, tsMs:)` — a group post judged
  by its author's role when it was written (10.4).
- `RnsService.followGroup(name, on)` / `XprsArchive.followedGroups` — an open
  group (7.3) followed by name: its talk is kept as a room's
  (`XprsIngest._isRoomTalk`), fetched by `XprsCatchup` (`only:<NAME>`) and
  served to anyone by `XprsHistoryServer` (`_fellowMember`). Wapps reach it
  with `hal_xprs_follow("PICNIC", 1)`.
- `openStoreDb(..., pageCacheBytes:)` — every store's decoded-page budget
  (`storePageCacheBytes`, 4 MB; blocks 1 MB). Ask for more only for a store
  read hard, as the packet archive does (8 MB).
- `XprsProfiles.instance.nickFor(call)` — the name a callsign gave itself in
  its verified `t:identity`. `XprsMonitor.stationsJson` rows carry it as
  `nick` for a person (`kind:user`), so a picker can say "Bea (X13SUZ)".
- `geohash`, `nostr_imeta` (NIP-92), `note_text` (`NoteMention`).
- `ActivityArchive` (`services/storage/`) — a time-ordered feed store; one
  zx store per owner.

## Visitors and the station's administrator (`services/web_chat_api.dart`)

- `isPrivateAddress` — whether a socket's peer is on a private network
  (RFC 1918, loopback, link-local, CGNAT, IPv6 ULA, `::ffff:` IPv4). Pure;
  a host widens it with its own IPv6 prefixes (server: `Station.isLocalPeer`).
- `WebChatApi` administration — an administrator proved by a session (a
  signed nonce, no password), claimable once from the station's network, and
  settings kept in a `KeyValueStore`; reuse the pattern for any setting a
  visitor-facing host lets its owner change from a browser.
- `WebChatApi` moderation (XPRS.md 10.10) — a station's own rooms moderated
  through `XprsGroups` with the station as the group: `signAsStation` +
  `publish` for the admin's acts, moderators' acts verified and fed to the
  replay, `XprsRoster.away` (who an open room sent away, and until when).
  Any host with open rooms (the app's share server) reuses it by passing
  `groups`, `signAsStation` and `publish`.
- The station API is a contract with a conformance suite: the webchat
  repo's `contract/conformance.py` drives `/api/services`, `/api/session`,
  `/api/admin`, `/api/rooms`, history and send from outside, and the ESP32's
  C engine (`firmware/common/xprs_webchat`) passes the same run. A rule
  added to `WebChatApi` goes into the suite, and the other engine follows.
- `WebChatApi` hosted rooms and alerts (XPRS.md 10.10.1, 10.10.2) — closed
  groups whose key the host holds (`WebChatRoomKeys` over `XprsGroupKeys`),
  filed with `keep` and read with `roomRows`, never aired; `who_may_alert`
  gates `t:warning`/`t:info` through the page. The server wires it in
  `Station._webChatApi`; the app's share server can pass the same three.

## A public name and HTTPS (`connections/internet/public_name/`)

- `PublicName` (`public_name.dart`, io + web stub) — the whole loop: public
  addresses, a nip.io name, UPnP ports, an outside reachability test (Let's
  Encrypt staging: port 80, then 443 through a redirect), a real certificate,
  HTTPS, renewal. A host hands it its web server as an `AcmeWebServer`
  (`StationWebServer`). Hosts do not wire it themselves: `StationReach` does.
- `AcmeClient` (`acme_io.dart`) — RFC 8555 HTTP-01 against any ACME CA;
  `certificateExpiry` reads notAfter from a PEM with no X.509 library.
- `EcKey` (`ec_key.dart`, pure Dart) — P-256: JWK + thumbprint, ES256 (raw)
  and DER signatures, SEC1 PEM for `SecurityContext`, a PKCS#10 CSR with
  SANs; `der*` / `pem` are a minimal DER writer for any other ASN.1 shape.
- `discoverPublicAddresses`, `askPublicAddress`, `nipName`, `isPublic`,
  `isEui64` (`public_address_io.dart`) — what the internet sees of this
  machine, by one UDP DNS query (TXT ip.nip.io), no HTTP service.
- `PublicName.urls` / `PublicName.pending` + `WebChatApi.addresses` — what
  works now and which names still wait for the router, for the page's
  Station view (`/api/services` `urls`, `urls_pending`); any host that
  serves the web chat on the internet wires the two in one line.
- `XprsPublisher.setPublicUrl` / `XprsProfiles.urlFor` — a host announces
  where it serves the web chat (6.3.2 `url:`, a decoration field) and a screen
  reads another station's; `PublicName.onUrl` feeds the first.
- `UpnpGateway` (`upnp_io.dart`) — SSDP discovery, IPv4 port mappings
  (falls back to a permanent lease), IPv6 pinholes, the router's public IPv4.

## Names for stations (`services/names/`)

- `NamesKeeper` (`names_keeper.dart`, pure Dart) — `<callsign>.<zone>` for
  any station that proves its key (XPRS.md 13.0.3): the challenge, the
  signed `t:service dial:` claim checked in order (shape, signature, key
  derives the callsign, nonce, timestamp, source address), the six-month
  lock per label, rate limits, reserved labels, the sweep and the operator's
  release. Storage (`NamesStore`, with `MemoryNamesStore`) and DNS
  (`NamesDns`) are seams, so a test drives it with fakes and a host picks
  its store. `isClaimableAddress` / `normalizeAddress` are the public-address
  rules for any service that takes an address from a client.
- `DesecDns` (`desec_dns_io.dart`) — `NamesDns` over deSEC's bulk RRset
  API, 429 as `NamesDnsBusy`; the token never leaves it. `shown(label)` asks
  the public name servers themselves (through `EmailDns`): what the API holds
  is not always what they show (2026-12-28). The keeper compares after each
  write, and its own names every five minutes; what is missing is taken out
  and written again, since the same value once more publishes nothing. Its
  own IPv4 stays while none is seen (`keepOwn`).
- `NamesClient` (`names_client_io.dart`) — the station side: one claim per
  address family over a connection of that family (`HttpClient.connectionFactory`
  pinned to a looked-up address), which is how any client proves it can
  send from the address it names.
- `xprsPortAnswers` (`xprs_port_probe_io.dart`) — "does that station really
  answer on its port": a `t:ping` that must come back as a `t:pong` signed by
  the expected key. Use it wherever "the port is open" is not enough.
- `unmappedAddress` (reticulum-dart, `rns_tcp_server_interface.dart`) — an
  IPv4 peer on a dual-stack socket as the IPv4 address it is; every private
  range or label check on such a socket goes through it.
- `PublicName.extraNames` — the hook by which a host adds names it got
  elsewhere to the ones tested and certified; they go first, so the first
  reachable becomes the station's URL.

## Moving code here from the app

1. Cut the edges first: a file moves when nothing it imports is Flutter, a
   plugin or the app's UI. Replace what it borrowed with a `CoreHost` seam or
   a stand-in above.
2. Move with the app's path kept under `lib/src/`, leaving
   `export 'package:xprs_core/src/<path>';` at the old path; imports between
   moved files stay relative, imports of a shim become the package it
   re-exports.
3. Move the tests that only touch moved files (`flutter_test` -> `test`).
4. Check: the app's analyzer reports nothing new; `dart tool/arch_guard.dart`
   is clean and the baseline only shrinks (a moved violation reappears under
   `../core/` with the same line: that is the one allowed re-baseline); both
   test suites pass.

The tooling used for the November 2026 move (import-closure scan, the move
script that rewrites imports and refuses a file importing app-only code, the
re-baseline that refuses to hide a new violation) is described in
`docs/audit-2026-11-04.md`, "How the move was done".

| `LogService.onLine` | `services/log_service.dart` | a host that prints the log as it is kept (the server edition writes it to stdout / the journal) |
| `HeartbeatKeepAlive` | `platform/heartbeat_keep_alive.dart` | the core's heartbeat on a host with no native one (server, desktop): a Dart tick at a period the host passes, running only while listened to; hold/release delegated |
| `WebChatApi.hostSwitches` + `WebChatApi.settingsKey` | `services/web_chat_api.dart` | a true/false the HOST owns (the server's `auto_update`) set from Administration like any setting, stored with the station's and reported in `settings`; the host reads it back from its KeyValueStore under `settingsKey` even when the API is not running (the server's `update` command does, from a timer). Add a host's own switch here instead of a new endpoint |

### The trusted stations — `WebChatApi.trustedSet()` / `syncSet()`

One answer to "whom does this station trust": the administrator's list in
`named` mode, a mesh group's roster in `mesh` mode, nobody in `open` mode,
cached for 30 seconds. `syncSet()` is the few of them this station asks
(`syncFanout`, rotated weekly). Whatever needs the trusted stations (serving,
the mirror's pairs, the mesh policy's snapshot) asks these two, never the
settings directly.


- **Files by reference over HTTP** (`WebChatApi`, `/api/xprs/file/<ref>`):
  GET serves the bytes of a held public file from the injected `fileStore`
  (the mesh's `MeshService.instance.media`, the store every file lane ends
  in), gated by `XprsFileServer.instance.authorize` as an unsigned caller;
  POST keeps bytes that hash to the reference as a stranger's deposit
  (`putHosted`, tier 2). `WebChatReply.bytes` is the non-JSON reply both
  socket halves write. The app's share server and the server edition read
  the request body the same way, so that reading (raw bytes for the file
  route, text otherwise, one cap each) is a candidate to move here as one
  `*_io.dart` helper.

- **`CoreHost.requestHub(reason, hold)`**: ask for a public hub for a while,
  from the core, without knowing who provides it. A phone on battery holds
  none (the normal profile, app docs/performance.md 8.20); the app wires this
  to `RnsSession`, and the default does nothing (a server's hubs are always
  up). Call it at the moment a transfer or a directed wire needs the shared
  transport (`cmd:file` answered 202, an internet fetch, a wire for the
  Reticulum bearer), idempotently, never checking first.
- **`XprsMonitor.onBack`** (`services/xprs/xprs_monitor.dart`): a station is
  heard from itself, on any lane, after ten minutes of silence or for the
  first time. For whoever holds something for it; not a clock.
- **`RnsService.lxmfPathIsLocal(destHex)`**: no hub between us and that
  address, so one copy is enough. `sendLxmf` / `wappSendTo` take
  `proofWithin:` to wait for the peer's proof of a single packet before
  another lane is tried with the same words.
- **`XprsHubAsk`** (`services/xprs/xprs_hub_ask.dart`): whether a packet of
  our own opens that hub on battery. A receipt never does, words to somebody
  near only when they did not confirm in 30 s. A new kind of packet that
  wants a hub is decided there, not with a `requestHub` of its own.
- **`XprsBots.readHeard` / `writeHeard`**: the messages a bot was handed, kept
  in its archive. Anything that answers what it receives needs such a list on
  disk, or every restart answers the held copies again.
- **`CoreHost.radioAllowed()` + `RnsService.radioGranted()`**: whether the
  host may use Bluetooth right now (an Android runtime permission the person
  can refuse). While false, no BLE interface is built (`start(mode:'ble5'|
  'ble')` throws "Bluetooth not granted", the edge bridge is skipped), so the
  node never reports itself up on a radio it cannot use. The host calls
  `radioGranted()` when it turns true; a node up on a hub adds its BLE side
  then. Default: allowed (the server edition never asks).
- **The line lane** (`xprs_dial.dart`, `xprs_line.dart` with its `_io`/`_stub`
  halves): one idle socket from a phone to its archive (XPRS.md 13.0.2), the
  conditional export keeping `dart:io` off the web build. Moved here from the
  app with the battery work.


## The visitor API over Reticulum (`services/web_chat_rns.dart`)

`serveWebChatOverRns(api)` serves `WebChatApi.handle` over Reticulum links to
the station's xprs/wapp destination (`/xprs/api`) and lets a client check the
station (`/xprs/prove`): spec/API-HTTP.md, "The same API over a Reticulum
link". `RnsService.serveRequests(path, handler)` is the general hook for any
request handler on that destination; `attachFrameClient` attaches a gateway
client; `stationIdentity(call)` and `ownWappAnnounce()` serve resolution.
The app can call `serveWebChatOverRns` for its share server the same way.

## Visiting a station's API (`services/station/`)

The visitor's side of spec/API-HTTP.md: what the portal page does in
JavaScript, in Dart, one client for every deployment that serves the API
(firmware, server, phone).

- `StationVisits.instance.to(call)` opens the Reticulum link, checks the
  station's proof (`stationProofFault`) and returns a `StationVisit`; unused
  visits close after five minutes. `faultOf(call)` says why there is none.
- `stationWebChatApi(...)` (services/station/station_host.dart) is THE wiring of
  the visitor API, hosted rooms included: the server and the app both build
  theirs from it and add only what a host has (settings store, its network,
  the download page). Never wire a `WebChatApi` by hand again.
- `StationHost.instance`: this node as a station. `api` (set once by the
  host), `own()` (the owner's `StationVisit` on its own API, no link),
  `ensureOwner()` (the owner is the administrator before a guest can claim),
  `serve(on)` (answer visitors over Reticulum; off answers "not here" at
  once). `StationVisits.to(<own callsign>)` returns `own()`.
- `StationHost.instance.run(api)` (2026-11-29): the archive its
  administrator runs, the same on a server and a phone: Administration's
  mesh settings applied now and on every change (`applyMesh`), shared rooms
  kept in step (`XprsGroupMirror`), a minute pass on the host's heartbeat
  (`CoreHost.keepAlive`, never a Dart timer). `serve(on, claim: false)` is
  how a server answers over Reticulum without claiming itself.
- `StationWebServer` (services/station/station_web_server_io.dart): THE web
  side of a station, on every host. The page (gzip or plain), `/lib/<name>`
  from a loader, `/api/...`, files by reference streamed both ways with
  `Range:`, borrowed maps, the Reticulum gateway at `/rns` (`RnsGateway`,
  `rns_gateway_io.dart`), ACME challenges and HTTPS (`AcmeWebServer`).
  `startAnywhere(port:)` binds IPv6+IPv4 or IPv4 alone. A host adds only what
  it alone serves through `extra` (a phone's installers). Never write a
  second HTTP handler for the page or the API.
- `StationReach` (services/station/station_reach_io.dart): how the internet
  reaches a station directly, on any host: `PublicName` (UPnP, nip.io, ACME),
  the station's name from the names keeper (`NamesClient`, or the keeper it
  is), `dial:` and `url:` announced, `WebAddresses` for the page.
  `isOwnPublic(peer)` for hairpin NAT. The server runs it from its config; a
  phone runs it while it is a public archive (`ShareAppService.syncPublic`),
  on its own ports (8642, 8443) mapped from 80/443 by the router.
- `RnsService.pathTo(destHex, within:)`: wait for a path as an event (the
  announce that brings it), not by sleeping and looking again.
- `XprsHeldFile(reader: (offset, length) async => ...)`: hold a file whose
  bytes are read later (a collection's file, decoded in a worker) beside the
  disk `path` and the media `archiveToken` forms. HTTP serves it by range
  (`WebChatFile.read` is async), `cmd:file` stages it into the Bluetooth
  spool (`MeshBulkSpool.enqueueFromReader`, dropped once handed over), and
  Reticulum reaches an `AsyncRangedFileSource` through `RnsService`'s live
  source. `test/held_file_reader_test.dart`.
- `StationShare.instance.add(kind:, folder:, paths:, private:)` files what the
  owner picked in a room of that kind, as the page uploads (preview, file,
  item, `t:file`), streamed from disk. `stationSlug`, `stationSizeWord` are
  the page's `slugOf` and `galSize`.
- `webChatLinkProof(api, data, linkId)`: the `/xprs/prove` answer, for any
  host of the API.
- `RnsService.offersApi(call)` / `stationRequests(call)`: whether a station can be
  visited, and the link to it. They resolve the station's identity from its API
  announce, its beacon's `lx:`, or a named announce kept across restarts: ask
  these, never wait for one particular announce.
- `StationVisit`: `services()`, `session()` (posts the profile's identity on
  a 409, as the page does), `rooms()`, `topics(room)`, `collection(room)`
  (the page's `galTree` as `StationCollection`, read a page at a time with
  `into:`), `file(ref)`, `fileParts(ref, onPart, from:)` for a file of any
  size (`Range` over the link, resumable), `send(wire)` signed as the visitor.
- `StationCarrier` is the only thing that knows the transport.
  `stationLinkCarrier(RnsRequestClient)` for a link; `stationRequestCarrier`
  over anything that takes the `/xprs/api` request map, which is how
  `test/station_api_test.dart` runs every call against a real `WebChatApi`
  through `webChatLinkAnswer`. Write new client features against that test.
- `tool/station_visit.dart <gateway> <call>` runs the same client against a
  live station from a computer.

## DeviceIdentity (lib/src/profile/device_identity.dart)

The install's own `X3`: `ensure()` loads or makes it (public half in
`station/device.json`, private half in `CoreHost.secureStore` when there is a
keychain), `callsign`, `npub`, `scalar` to sign with, `isDevice(call)`,
`owners()` (the profiles on this device, active first, max four). Use it
whenever a packet states a fact about the machine rather than the person.

### Who may fetch a file — `WebChatApi._mayFetch`, `XprsFileAcl.groupOf` / `isOpen` / `openGroup`

XPRS.md 11.2 for the visitor API: a file posted in a hosted room
(`_bindRoomFiles` after `keep`, or `?room=` on an upload via `_uploadRoom` /
`_bindUpload`) is bound to that room in `XprsFileAcl` as a `group`, and every
GET (`_fileGet`, `openFile(session:)`) asks `_mayRead(room, session)` at that
moment, so a room's visibility is read live. `isOpen(sha)` is the one answer
for "anyone may have it" (unbound, public, or a group the host says is open
through `openGroup`); the mesh's `cmd:file` gate in `MeshService` uses it.
Anything that serves bytes by hash should ask `_mayFetch`/`isOpen`, never
`scopeOf` alone.

### Choosing a key by its callsign — `XprsGroupKeys.candidates` / `create(callsign:)`

A callsign derives from its key (XPRS.md 26.1), so "let the person pick the
callsign" means minting several keys and keeping the picked one.
`candidates(n)` mints n keys held in memory only (never stored, replaced by
the next call, spent by `create`) and returns their callsigns;
`create(nick:, callsign:)` / `XprsGroupOps.create(callsign:)` keeps the one
picked and mints fresh for anything else. About 45 ms per key on the Pi,
on the caller's isolate, so a few at a time only. A SEARCH (thousands of
keys) runs on a worker in the host and hands the one chosen key to
`offer(kp)`, which puts it in the same memory-only pool and returns its
callsign (null when a held group already wears it); `create` then picks it.

### Who is there by name — `XprsArchive.names`, `XprsNames.find`, `XprsCatchup.askNames`

The archive keeps a `names` table (callsign, newest nick, last announced,
a folded match key) beside the identities themselves, refreshed where
`_collapseIdentities` runs and only from VERIFIED rows, so a name search
never scans the spool. `XprsNames.find(query:, kind:, self:, ask:)` reads it
sorted into `user` / `station` / `group` and is what `hal_xprs_names` returns.
It is filled by what this station hears AND by `XprsCatchup`'s names pull:
`cmd:history kind:identity since:<mark>` to the named and always-on
archives, a persisted mark per archive (`names@<call>` in the catch-up
marks), a year back the first time, every 30 min, or now on `askNames()`
(XprsNames bounds that to once a minute). `CoreState.names` fires when an
identity is stored. Anything that lists people, stations or groups reads
this, never only the heard table.

### The archive's name: `XprsArchive.archiverName` and `DeviceIdentity`

- `XprsArchive.instance.archiverName` is the callsign the archive answers,
  announces and holds mail under: the device's X3 where the install has one,
  the profile otherwise. Use it for anything the archive says about itself
  (`hold:` offers, holders, status) rather than `tableCallsign`.
- `XprsHistoryServer._keyFor(self)` picks the signing key by the `f:` being
  written: the device scalar for the X3, `signingKey` (the person) otherwise.
  The publisher does the same for any non-verbatim wire `f:<X3>`, so a
  caller writing as the X3 needs no key of its own.
- `MeshService._archiverFields()` is the one source of `serve:`/`dial:`/
  `room:`/`mail:` for both observations; only one of the two carries them.
- `RnsService._lxmfAlias` holds a station's second name on an LXMF address
  shared with its person; `lxmfDestForCallsign` consults it after the
  observed table. `_noteStationSender` fills it from a station's own signed
  wire that arrived over LXMF (signature checked only on a change).
- Archive dials: `PreferencesService.xprsArchiverDials` is the effective
  map (heard, overlaid by hand); `rememberArchiverDial` writes only what was
  heard, `setArchiverDialByHand` only what the person typed (null clears).
  A setting the operator made must outrank one learned from the air; reuse
  this two-map pattern for any other learned-but-overridable value.
- `MeshService.redialArchivers()` applies a list/dial change now instead of
  on the minute tick. `XprsLineLane.nudge()` makes clients in a backoff dial
  at once (at most once a minute each); `RnsService.onUplinkUp` fires it when
  an internet uplink rises, i.e. the network is back.

## Choosing the station's callsign (`DeviceIdentity.candidate` / `replace`)

The X3 comes from its key (XPRS.md 3), so a new callsign is a new key:
`DeviceIdentity.candidate()` makes one (nothing stored), `replace(nsec)` keeps
it where the first key was (keychain, else `station/device.json`) and wears it
at once. Refused when the station key is the active profile (`isProfileKey`, a
headless server). Tests point storage at a temp folder with
`setStorageRootForTest(dir)` (storage_paths.dart) instead of the real data dir.

### Archives known from Reticulum — `RnsService.announcedArchivers()`

`lib/src/services/reticulum/rns_service.dart`. A view over the existing
relay directory (`relayDirectory.archivers()`, fed by
`_observeRelayAnnouncement` from the dedicated `xprs/relay` announce and the
relay announcement riding the chat announce after a NUL): the archives that
are stations (X2, X3) and announced a callsign, freshest first, with uptime.
Use it wherever a station needs an archive it cannot hear on the air:
`MeshService._reconsiderArchiver` offers them to `XprsArchiverChoice` as
`rns` offers. Never hard-code an archive, and never keep a second list of
them: the relay directory is the one record of who archives.

### An archive's directory over the internet — `cmd:history kind:service only:<archiver>`

`XprsCatchup._askDirectories`. An archive's `t:service` (which names its
directory and groups index) rides its radio and LAN only; a chosen archive
not heard on the air is asked for its own announcements of the last hour,
at most every 30 minutes. The replay enters through the receive door and
`XprsDirectoryConsumer.offer` reads it like a heard one. The same shape
(one type, one station, a short window) fits any "latest record of X from
its holder" need.

## Found on the phone, 2026-11-22

- `XprsPeople.disown(callsign, type, value)`: take an identity off a callsign's
  record when proof contradicts it. `RnsService.stationIsNot(call, identity)`
  uses it after a visit proof names another station, and `StationVisits`
  then tries the next address (`stationProofOther` is how that fault begins).
  Reuse the pattern wherever a claimed address can be tested: the test
  decides, and the wrong claim is removed instead of being asked again.
- `XprsIdType.normalise` takes an address or node number the way people write
  it (`aabbccddeeff`, `aa-bb-..`, `!a1b2c3d4`). Validate typed identities
  through it; do not add a second parser in a screen.
- `RnsService._dmDecoded`: a result keyed by a content hash is computed once
  (verify, decrypt), including the failure. Same rule for anything polled:
  the poll may repeat, the work on an unchanged item may not.
- `rnsArrivedLocally(via, wireHops)` and `rnsIfaceBearer(via, wireHops:)`
  (`rns_iface_kind.dart`): whether something came from nearby is the
  interface AND the hop count. Never name a bearer or call a node local from
  the interface label alone.
- `MeshCourier.keyLearned` / `XprsIngest.onKeyLearned`: the one hook for
  "this callsign's key is known now", fired from the identity packet and from
  `RnsService.recordCallsignPubkey`. Anything that waits for a key listens
  there instead of polling.
- `XprsGroupDeposit` (`xprs_group_deposit.dart`): a group's record handed to
  this station's archives (10.9.2), one group and one archive a turn, each
  pair once a week, due again after a new act (and then without waiting
  out the start-up settle, so a group made just now reaches them at once). The pattern for anything that
  must reach a station that is not an addressee: injected seams, driven from
  the minute sweep, a per-pair mark in the key-value store.
- `XprsArchive.query` keeps the answer to a standing question (the newest
  undirected rows of some types, in a room or not) and patches it with what
  was filed since (`_rooms`, `roomHits`/`roomScans`). The archive engine
  scans for these whatever index exists: do not add another polled query
  that filters on `wire` or on several types without going through it.
  `tool/room_time.dart <archive.zx>` times the page's questions on a real file.
- `XprsFetch.requestKey(call, first: [...])`: ask named stations before the
  archives. The carriers in a packet's `via:` are in reach by construction;
  use this whenever the thing needed is likely to be where the packet came
  from.
- A placeholder is not a delivery (`MeshCourier.deliverXprs(notice: true)`):
  nothing that stands in for content may acknowledge it, or the holders
  release what nobody read.
- `XprsArchive.flushInSlices()`: periodic database work goes a few rows at a
  time with the event loop given a turn between (the screen and the touches
  share this isolate). `flush()` stays for a caller that needs it written
  now. `tool/flush_time.dart <archive.zx>` measures a flush on a real file.
- `XprsOutbox.noteKept` / `keptAt`: where a message this station sent is kept
  (`held`: a station said so, `handed`: a copy was sent to an archive).
  `XprsIngest.noteHeld` takes a station's signed `t:observation s:held r:<id>`.

## A periodic job that names its own slow step

`mesh_service.dart` (the minute sweep: `lap('held')`) and
`xprs_archive.dart` (`_laps`, read by `flushInSlices`): a stopwatch and a
`lap(name)` after each step, collected only when a step costs 50 ms or more
and logged as one `perf: <job> took Nms (step=Nms ...)` line only when the
whole turn is felt (250 ms). Silent otherwise. Use it for any new periodic
job on the one isolate instead of guessing which step is slow; the app's
`docs/performance.md` 8.26 and 8.27 are two stalls it named.

## A store written on its own thread, read where it is

`XprsArchive` + `xprs_archive_writer_io.dart`: a long-lived isolate opens
the same zx file and runs the class's own write code (`openWriter`,
`writeBatch`), fed batches of plain data by the main isolate and answering
with what the main isolate must update (counters, caches, hooks). Reads stay
synchronous on the main isolate: zx shows each isolate the other's commits
on the next statement. Counters both sides write are stored as additions
(`_countsDelta`). Reuse this shape for any other store whose periodic write
shows up as a stall; the web build keeps an inline path behind a
conditional export (`xprs_archive_writer.dart`).

## StoreWorker: a store's writes on a thread of their own

`lib/src/storage/store_worker.dart` (`startStoreWorker(path, secret,
factory)`): a long-lived isolate opens the same zx file through a static
factory that returns a `StoreWorkerTarget`, and runs named operations in
order (`post` without waiting, `call` with an answer). The main isolate
keeps reading the file directly. First users: the observed-node cache
(`ObservedStore.openForWorker`); the archive writer predates it and has
the same shape. Reach for it whenever a store's periodic write shows up in
`perf: main isolate held ... by timer from ...`.

Reads go there too when they are heavy: write the read as a static
function of the db (`MeshStore.pendingCandidates(db, ...)`), call it inline
where there is no worker and through `call` where there is, and keep what
needs main-isolate state (a ledger, a hook) as a cheap second step on the
answer (`MeshStore.choose`). `MeshStore.pendingForOffThread` is the
example; data crosses as maps (`MeshCandidate.toMap`/`fromMap`).

## Reading each packet once: `XprsArchive.filedSince(after)` (2026-12-28)

What was filed after a place, oldest first, whenever it was written: a rowid
range, 0.5 ms a thousand rows passed, and the place holds over a restart. A
wapp asks with `after` in `hal_xprs_history` and keeps the `next` it is given
(Status, `catch_up`). Use it instead of "the newest N again" wherever a reader
mirrors packets. `filedAfter(cursor)` is its sibling in memory, for a page that
asks every second.

`ActivityArchive` (the feed) is the example of a store whose writes are said
anywhere, gathered for one turn, written by a `StoreWorker` that skips what is
held, and announced on `written`.

## What a carrier carries: XprsMailbox.worthCarrying

`services/xprs/xprs_mailbox.dart`: what a person said to a person (message,
receipt, like, file description, group act, alert), as opposed to
`worthKeeping` (what an archive keeps). Ask it before parking anything
for later or handing it to another station over a shared radio; asks,
answers and file pieces are handed over now or never (`MeshStore` `live`
rows, `liveFor`).

## What crosses between lanes: xprsBridgeKind / XprsBridge.worthBridging

`services/xprs/xprs_bridge.dart`: `xprsBridgeKind(p)` sorts a packet into
`said` (a person's words or a sensor's report: always crosses), `beacon`
(a station announcing itself: now and then) and `machine` (two stations
talking: only toward the one it is for). Firmware twin: `xw_worth`
(`common/xprs_bearer/xb_worth.c`). `worthBridging(p, kind, from, target)` is the
iGate rule on top (addressee heard there and not here, beacon rate, stale
replays). Ask it before repeating anything onto another medium: a gateway
to LoRa, Meshtastic or APRS-IS has the same question.

## StallWatch: name what holds an isolate

`lib/src/platform/stall_watch.dart`: a zone that times every callback and
logs any that holds the isolate 250 ms or more, naming a timer by where it
was created. On in the app and the server. Read its lines before changing
anything for a pause.

## HttpTransport.request maxBytes

`HttpTransport.shared.request(..., maxBytes: n)` reads at most n bytes of
the answer and drops the rest of the download. For any answer whose size is
not known to be small.

## A value with hidden digits (`services/xprs/xprs_shared_position.dart`)

- `xprsPosAuthored(lat, lon, radiusM)`: a position as its owner writes it for a
  range, `38((.7077)),-9((.1365))`, with its `barred` and `public` forms and
  the `acc:` to state. The pattern for any numeric field 6.2.1 permits
  (telemetry, energy): keep a prefix readable, mark the rest.
- `xprsPosStrip(v)` and `xprsPosCell(wire)`: a barred value read as every
  parser reads it, and as the middle of the square its readable digits name.
  Anything that draws or measures from a `pos:` uses `xprsPosCell`, never the
  stripped corner. `xprsParseLatLon` strips bars itself.
- `XprsDistance.to(call)` / `textTo(call)`, `xprsMetres(a, b)`,
  `xprsDistanceText(m, errM:)`, `xprsPosDigitsErrM(pos)`
  (`xprs_distance.dart`): how far a callsign is from this station, from what
  it last said of its own position (the monitor's row, hidden digits
  measured from the middle of their square) and this station's own fix, with
  the error its digits or `acc:` claim. One rule for a chat bubble, a
  person's page and the station list (`StationBrowse` uses `xprsMetres`).
  Never compute a distance anywhere else.
- `XprsSharedPosition._hide()` / `XprsPosUnlock.open()`: the shape for paying
  6.2.1's derivation once: keyed on what the answer depends on (value and
  code, or blob and code), worked out with `offThread`, the caller given the
  cheap answer meanwhile. Reuse it before adding another per-packet PBKDF2.
- `xprsNewPosCode()`: a code people read to each other: 16 characters, no
  look-alikes, four groups, 80 bits.
- `XprsMonitor.stationsJson(forOwner: true)`: one JSON, two readers. A visitor
  is told what the wire says; the owner's own screen gets what this reader may
  know. Use the flag rather than a second accessor when a row has a private
  reading.

## A file's fetch, moving: `MediaFetch.events`

`MediaFetch.instance.events` (`services/media/media_fetch.dart`) says when a
file's fetch moves: `ready` when its bytes land in the media archive (any lane:
the archive's `onPut` calls `notePut`), `fetching` when bytes arrive on a lane
(`noteBytes`, coalesced to one event per file per 250 ms). Every lane reports
there: the inline packet assembler (`XprsInlineAsm.onBytes`), the Bluetooth
bulk spool (`MeshBulkSpool.onInboundBytes`), Reticulum content fetches
(`FileTransferNode.onFetchProgress` → `RnsService.onFileFetchProgress`), and
the station-visit lane itself. A screen that shows a download listens there
and reads `MediaFetch.progress` when told, never on a timer. A new lane calls
`MediaFetch.instance.noteBytes(sha)` where its bytes land.

## A list of keys with authority: `XprsPublicModerators`

`lib/src/services/xprs/xprs_public_moderators.dart` (XPRS.md 10.10.3). The
pattern for "these binaries believe a published list of npubs":

- **The class is the list and the verdict only**: `refresh(text)` takes the
  JSON (and keeps the list held when the text is not one), `judge(packet)`
  says whether a listed key signed it at its own date, `offer(packet)` also
  remembers and announces on `removals`. No store, socket or clock inside, so
  it runs in a test as it runs in a station.
- **`xprsVerifyUnder(p, key)`** (`xprs_sig.dart`) checks a signature under
  exactly one key. Use it whenever the authority is the KEY: `xprsVerify`
  falls back to whoever holds the callsign in `f:`, which is right for "who
  wrote this" and wrong for "is this one of the listed".
- **`sync(...)`** is the refresh with everything injected (the switch, the
  kept copy, when it was last asked, the fetch): the kept copy first, the
  site at most every twelve hours. `xprsSyncPublicModerators()`
  (`xprs_public_moderators_sync.dart`) is the host half over
  `PreferencesService` and `package:http`; `MeshService` calls it at start and
  on `RnsService.uplinkUps`, never on a timer.
- **`XprsArchive.purgePublic(id)`** is the delete with a tombstone under `*`,
  beside `purgeModerated(group, id)` for a group's record.
- **Checks that fail are budgeted**: anybody can air a packet shaped like a
  listed key's act, and each costs a curve check per listed key
  (performance.md 8.15). `judge` spends from a per-minute budget of failed
  checks and tries a callsign's known key first, on a second budget; past
  it a packet is not checked (`unchecked`). Copy this for any "is this
  signed by one of a list" door.
- **`offer(p, outOfReach:)`**: the archive says whether the target is held
  and is nothing this authority reaches (`XprsArchive.publicOutOfReach`); the
  act is still accepted and handed on, but its target is not remembered as
  removed. `remember(ids)` restores what was removed before a restart from
  the archive's tombstones (`XprsArchive.publicRemoved`).
- **`XprsPublicModOps`** (`xprs_public_mod_ops.dart`) is the half that needs
  the profile's key and the transmitter: `listed` (is our key on the list) and
  `remove(id)` (sign, apply here, air). The app's HAL answers the three
  closed-group verbs for the group `*` with it, so the Chat wapp needed no new
  verb.
- **`CoreState.moderation`** (`core.moderation`) tells wapps a removal took
  effect or the list changed; `MeshService` wires `removals` and
  `listChanges` to it. `xprsSetHonourPublicModerators(on)` is the settings
  switch: kept, applied, announced.

## One archive telling the others: `XprsArchiverPush`, `XprsFileIndex`, `handTo`

XPRS.md 12.9.8 and 12.9.2. Three pieces, each reusable on its own:

- **`XprsPublisher.handTo(call, wire)`** is the one ladder for a wire meant
  for ONE station: the socket this station dialled, its LXMF address, the
  station lane (a server or a board often has no LXMF address under its
  callsign). Use it for anything directed; the forwarder and the mailbox each
  had their own shorter ladder, and mail for a person at another server went
  nowhere.
- **`XprsPublisher.canHandTo(call)`** says whether `handTo` has a lane NOW
  (table lookups). `handTo` uses only a lane with a route: a text socket
  either end opened, the station lane, an LXMF address that has a path. An
  LXMF address with no path took the wire and kept it. `handToOrHold` leaves
  it with the LXMF router instead, for a station known to be alive.
- **`XprsPublisher.relayedBy(wire)`**: somebody else's packet with this
  station's name added to `via:`; our own unchanged. Everything a station
  passes on for another goes through it (`handTo`, `depositArchivers`, the
  mailbox's send), because the receiver reads a line with no `via:` as its
  author being there (`XprsMonitor.noteRemote`, `XprsLinePeers.register`).
- **`XprsForwarder.retryPending`**: mail that found no lane is tried again
  on the minute, for the few targets that wait and nobody else.
- **`XprsArchiverPush.keyLearned(call)`**: a packet whose author's key is
  unknown is parked two minutes, the key asked of the hander, and offered
  again from `XprsIngest.onKeyLearned`. Reuse for anything that must be
  verified before it is acted on and may arrive before its key.
- **`XprsArchiverPush.offer(packet, bearer:)`** (`xprs_archiver_push.dart`):
  the funnel feeds it every accepted packet; it hands the ones that are this
  archive's to hand on (a publication of global scope, fresh, first-hand,
  verified, of the listed kinds) to its peers, once, marked with `via:`.
  `wants()` is the pure rule. Peers, the key check and the send are injected.
  A new kind that every archive should have at once is one word in `kinds`.
- **`XprsFileIndex`** (`xprs_file_index.dart`): `landed(sha, size, ext)` makes
  the `t:file` record of a file this archive holds (bounded per minute),
  `offer(packet)` notes another archive's record as a holder
  (`MediaArchive.addSource`, pruned with `pruneSources`). `xprsKnownHolders`
  then answers "who has this hash".
- **`XprsMonitor.noteRemote(call, present: false)`**: learn what a station
  says without counting it as in reach. Anything that feeds the monitor a
  packet its author did not send here itself (a relay, a replay) passes
  `present: false`.
- **The bench readings** (`xprs_bench_status.dart`, loopback only):
  `/api/xprs/archiver?call=X` adds `holders_of` and `heard_by`,
  `/api/xprs/files?sha256=` adds `holders_of`, and both carry the counters
  (`handedOn` with why a packet was not handed on, `forwarder`, `index`).
- **The test**: `portal/test/interop_federation.py` starts three real server
  stations and plays visitors at each. Add a scenario there for anything two
  archives owe each other.

## A device as a station its owners administer (2026-11-28)

`XprsDeviceAdmin` (`lib/src/services/xprs/xprs_device_admin.dart`): the
station side of XPRS.md 11.9 for a phone, a desktop or a server. It decides
an owner's `cmd:set` (`owner:`, `serve:`) with the pure rules already in
`xprs_station_policy.dart` (`xprsPolicyCode`, `xprsClaimCode`,
`xprsPolicyReplayCode`) and returns the unsigned `t:result`; persistence and
the archive switch are injected. Reuse it, and those three functions, for
any new settable station fact rather than writing another gate.
`DeviceIdentity.localOwners()` is the profiles on the device,
`owners()` adds the ones named on the wire. `XprsCommandCourier.toSelf` is
the hook for a command addressed to the device it was written on.

`room:` (13.0.2) rides the same gate (`roomOpen`/`setRoom`), and so does the
check-in point (11.9.1): `XprsCheckinPoint`
(`lib/src/services/xprs/xprs_checkin_point.dart`) holds what its owners set
(`XprsCheckinSettings.merge` over a `cmd:set`), decides a chaser's ask
(`xprsCheckinDecide`, ci.c's `ci_decide` word for word) and words the
certificate and the standing announcement (`xprsCheckinResultWire`,
`xprsCheckinPointWire`). The history server answers the ask; MeshService
renews the announcement on its minute pass. Any station-given answer that
the Check-in wapp used to give belongs here, not in a wapp.

## Bots (XPRS.md 3.3)

**Joining the parts of a message: `XprsPartTable.offer` (2026-12-23).** Any
door that hands words to a reader (a person's wapp in `MeshCourier`, the
terminal in `XprsPersons`, a bot in `XprsBots.offer`) opens each part, offers
it with its clear text and acts only on the whole it gets back (identifier of
the joined packet, one receipt for it). A door that returns on `n:` instead
drops every message longer than one packet without a word, as the bots did.

**One conversation per person across networks (2026-12-23).** Whose XPRS
callsign a chat of another network is: `WappDelivery.personOf` /
`XprsTelegram.statedCallOf`. The bridge says it in its `hal_xprs_station`
answer as `person`, a statement that changes it raises `core.names`, and Chat
folds the room (`room_fold`: messages move as history, the entry leaves the
list). Never a second entry for somebody who states the account.

- `XprsBots` (`lib/src/services/xprs/xprs_bots.dart`): the `X2` bots a
  profile runs. Holds their keys (`xprs/bots.json` in the profile's storage),
  signs what they say (the publisher asks `scalarFor(f:)`), and applies the
  gate of 11.4 and the budget of 30.2 to what is addressed to them
  (`offer`, called from both receive funnels beside `_noteOwner`). What
  passes is published on `xprs.bot`; a runner answers through `say(wire)`.
  All sends and reads are injected, so the gate is a unit test
  (`test/xprs_bots_test.dart`). Reuse it for anything that speaks under a
  key of its own on this install; do not add a second key holder.
- `xprsKindOf` now answers `XprsKind.bot` for `X2`; a pocket card is an
  owned station that said `site:portable` or `site:mobile`
  (`XprsOwnedStations.noteSite`), never a prefix.

## A record of authority with no key behind it: `XprsOpenGroupMods`

`lib/src/services/xprs/xprs_open_group_mods.dart` (XPRS.md 10.10.4). An open
group has no key, so who may act in it is a chain: the published moderators
(`XprsPublicModerators.signedByListed`, the check for ANY packet, budgeted)
and whoever one of the group's moderators named.

- **Keep the acts, judge by replay.** `offer(packet)` keeps an act when its
  signature holds; `rosterOf(group)` replays the acts in order of their own
  date and says who moderates (`mods`: moderator to appointer), what was
  removed (`removed`) and which acts counted (`counted`). An act that arrives
  before the one that gives it authority takes effect when that one arrives.
  Copy this shape for any authority that is delegated by signed packets.
- **A dismissal takes a line.** `OpenGroupRoster.lineOf(call)` is everybody
  appointed under somebody; a revoke removes the target and its line.
- **`XprsOpenGroupOps`** (`xprs_public_mod_ops.dart`) signs our own person's
  acts: `remove`, `appoint`, `dismiss(gone:)` (which hands back the line, for
  whoever owes them a word), `roleOf`.
- **For a wapp:** the closed-group verbs answer for an open group's name
  (`hal_xprs_group_roster` with `by`, `_appoint`, `_moderation`, `_role_at`,
  `_moderate`); `core.moderation` says when to read again. The Chat's
  `ogmods_*` functions are the example.
- **For the web page:** `/api/xprs/history?room=NAME` carries
  `moderation.moderators` (`call`, `by`) and `moderation.removed`.


### Another station's API from the host — `WebChatApi.visitGet`, `StationVisits.to`

- `StationVisits.instance.to(call)` opens (and proves) a Reticulum link to a
  station's API; `visit.call('GET', path, query, body, headers)` is any
  `/api/...` call there, `Range` included. A JSON answer comes back parsed
  (`StationReply.json`), anything else as `bytes`.
- `WebChatApi.visitGet` is that, injected by `stationWebChatApi`
  (`station_host.dart`), so the API itself stays free of transport. First
  use: a station without a world map borrows an archive's
  (`borrowMaps` lists it in `/api/services maps` with `from`;
  `borrowedPart` passes `/api/xprs/file/<ref>` ranges through, ≤256 KB).
  Reuse it for anything a station should show its visitors from a station
  it reaches, and ask the candidates at once (`_borrowFind`): boards never
  answer a visit.
- Candidates: `xprsArchiversHeard()` (freshest first), then
  `xprsKnownArchivers()` from the store, since just after a start few are
  heard.

## Firmware over the air from the owner's phone (`xprs_fw_*`, 2026-12-05)

`firmware/docs/update-carriers.md` is the contract. Reuse, do not re-spell:

- `xprs_fw_wire.dart` — every word of a transfer, pure: `xfwUpdateWire`,
  `xfwChunkWire` (128-byte `cmd:zfw` chunks, padded to a word, base85),
  `xfwSigWire`, `xfwQueryWire`, `xfwCarryWire`/`xfwCarryStopWire`,
  `xfwChanWire`, `xfwApprovalLine`, `xfwParseMissing` (`3,7,20-41`),
  `xfwResult`, `xfwCarryProgress`, `xfwTs`. A new road speaks these.
- `XfwSender` — the phone as sender to a station in reach: signed
  `cmd:update`, XBLOB when the station starts it, `zfw` text when not,
  `zfwsig`, `zfwq` rounds, resume. Written against `XfwLink`, so a test
  drives it with a fake station (`test/xprs_fw_sender_test.dart` has one that
  loses chunks).
- `XfwCarry` — the owner's side of a carrier: the target's signed
  `cmd:update`, the carrier's `cmd:zcarry` naming it by id, the optional
  `cmd:zchan` lease, and the carrier's 202/206/200 reports.
- `xprs_fw_folder.dart` — the publisher's folder, pure: `XfwMember`,
  `xfwParseFolder`, `xfwPick` (beta also sees stable), `xfwVerCmp`. Anything
  that asks "what is published for this board" reads it: the over-the-air
  updates, and the cable catalogue (`boardsWithFolder`, which offers each
  board the newest image on the channel `CoreHost.followsBeta` names).
- `XprsFwUpdate` — the one entry (`hal_fwup_*`, `core.fwup`): picks the image
  from the publisher's folder (`xfwParseFolder`, `xfwPick`, `xfwVerCmp`),
  dials the station (`GattPeer` + `hooks.dial`), runs one of the two.
- `services/flash/nrf52_dfu.dart` — the Adafruit nRF52 bootloader's serial
  DFU (SLIP, HCI frame, nrfutil CRC-16, START/INIT/DATA/STOP,
  `Nrf52Package.fromZip`, `touch1200`), and `isNrf52UsbVendor`. The flash
  service routes an nRF52 port here and never to the ESP32 ROM loader.
- `services/flash/esp_rom_loader.dart` — the ESP32 ROM loader. `connect()`
  first syncs the board as it is (`_tryConnect`); any failure there, a
  refused write ("short write" on some phones' USB host) as much as a silent
  board, falls through to the resets: native USB tries `_usbJtagReset`, then
  `_classicReset` and `_classicReset(extraDelayMs: 500)`; a UART bridge the
  other way round. Only `EspCancelled` stops it.
  Test fake: `test/esp_rom_loader_connect_test.dart` (`RefusingUntilReset`).
- `services/flash/station_console.dart` — talks to a flashed station's
  console. It waits for the boot banner and then for `heap after boot:`,
  the firmware's last boot line, before it writes (up to `_startMaxMs`,
  300 s); bytes sent earlier are held or lost by the booting board.

## Collections: one sealed zx archive (`services/collections/`, 2026-11-30)

- `XprsCollectionBook` (`collection_book_io.dart`): `create(path, name:,
  signKey:)`, `open`, `add([(disk, at)], signKey:)`, `remove`, `rename`,
  `setMeta(path, CollectionMeta, signKey:)` (zx_meta in the same file),
  `setMaintainers(adminKey:, add:, remove:)`, `entries(prefix:)`,
  `changesSince(generation, prefix:)`, `readRange`, `seals`, `admin`.
  Every edit is one sealed version; edits queue (one writer per file); a key
  that is neither admin nor maintainer is refused by zx. What changed is
  read from zx's own `zx_files` / `zx_file_history`, never kept twice.
- `CollectionEntry`, `CollectionChange`, `CollectionMeta`,
  `collectionPathUnder` (`collection.dart`): the plain values, web-safe.
- `XprsServedCollection(path)` (`collection_served_io.dart`): serves a
  collection's files by hash on every lane, like a disk folder: each held in
  `XprsFileServer` with a reader, the collection an `AsyncRangedFileSource`
  on Reticulum (`RnsService.addFileSource` / `removeFileSource`). Keeps
  nothing open: it opens the archive only to look again after a new version
  (`XprsCollectionBook.versions`, a process-wide event), then closes it.
  A host starts all of its collections with
  `XprsServedCollection.startAll(paths)`: one archive open at a time, the
  answerer installed first, and a question about an id that isn't known
  yet waits for that start (no 404 while opening).
- `collectionCompanionsOf(mainPath, candidates)` (`collection.dart`, pure
  Dart): which files beside a file are its companions (subtitles, a cover,
  stills, notes: Arca's `<base>.<lang>.srt` convention). Reuse it wherever
  a file is shown with what belongs to it.
- `XprsCollectionBook.describe(path)` / `search(query, n:)` / `name()`:
  one file with its metadata and companions (two keyed ranges of the
  catalog), a word search on the device (zx `fts_search`, then file
  names), and the collection's name from its version-1 descriptor.
- `collectionAnnouncement(...)` (`collection_served_io.dart`): the signed
  `t:file tag:collection` that makes a collection findable through the
  archives' `kind:file` replay; drops `name:`, then the description, to
  fit one packet.
- `CollectionBookPool.instance.use(path, (book) async {...})`
  (`collection_pool_io.dart`): the open catalogs (each an
  `XprsCollectionBook` with its database worker isolate), at most
  `maxOpen` (4), least recently used closed first, idle ones closed after
  10 min, reloaded on `XprsCollectionBook.versions`. Every catalog question
  (browse, describe, search, a holder's answer) goes through it: never an
  isolate per request (performance.md §8.5). `XprsCollectionBook.catchUp()`
  reads a version another process wrote.
- `CollectionReaderPool.instance` (`collection_pool_io.dart`): every
  collection's `ZxRangeReader` in the process, at most `maxOpen` (8) at once,
  least recently used closed first (never one reading), all closed after
  `idleClose` (10 min) without a read. `perf: collections reads= bytes=
  opens= closes= open=`.
- `XprsHistoryServer.collectionHistory` (set by `XprsServedCollection`):
  `cmd:history file:<collection id> only:<folder> since:` is answered from
  the collection (signed `t:file` lines: `file: size: name:` and the path
  in `m:`, then 200/206; 404 when not held or nothing changed). The holder
  does nothing until asked. A served collection is also held under its id
  (`XprsCollectionBook.id()`, the hash of version 1's bytes): range reads
  of the id answer from the newest version of the `.zx`.
- `XprsCollectionFollows.instance` (`collection_follow_io.dart`): what this
  person follows (a collection's id, a folder in it, the holder) and the
  news under each. `follow(id, holder, prefix:, mode:)`, `askNow`,
  `setMode`, `clearNews`, `changes` (a stream for screens). It asks
  `cmd:history file: only: since:` only when there is a reason (the holder in
  reach again, the person looking, its own cadence of hours); news is
  fetched or only shown by the follow's `CollectionFetchMode` (notify, wifi,
  any). The hosts start it at boot (server `station.dart`, app `hostBoot`).
  After news it checks the admin's signatures from the last trusted seal
  (`zxCheckSealsRemote` over a station visit's ranges, `rangeOverride` in
  tests): `check` is ok or broken, `root` the newest seal checked.
  `keep(id, holder, path)` / `keepNow(key)`: a whole copy kept by tails
  (fetched into `<copy>.tail`, resumed, checked with data from the trusted
  seal by `zxCheckSealsAt` off the UI isolate, appended; served copies
  follow through `XprsCollectionBook.versions`).


- **One station under two names** (`services/xprs/xprs_same_station.dart`):
  `xprsStationKeyOf(call)` (the LXMF address both names carry, replaceable in
  a test), `xprsSiblingsInEarshot(call)` (its other names heard directly now)
  and `xprsLocalLaneOfStation(call)` (the short-range lane any of its names is
  heard on directly, via `XprsMonitor.localLaneOf`). Used by the catch-up
  (`oneNameEach`), the publisher's path choice and the history server's
  answer lane. `XprsMonitor.stationOf(call)` reads one record without copying
  the table, which `stations` does.

## A long job over a folder of millions, on its own worker

`services/collections/collection_job_io.dart` (`collectionJobSpawn`): one
isolate per job that walks a folder synchronously (a directory read and a
stat each cost a round trip to the I/O thread when asked asynchronously,
ten times slower on a card), compares a chunk of 500 files at a time with
its own zx store (`... IN (?, ?, ...)`, one query per chunk), keeps what is
left to do in that store (a phone holds no list of millions; a job cut
short goes on where it was), reads with one reused buffer, and hands the
main isolate batches it must acknowledge before writing its own rows (so a
crash never thinks something is done that is not). The main isolate gets
counts twice a second and reads the store by keyed lookups only. Measure
with `core/tool/collection_scale.dart <files>` compiled ahead of time, as a
phone runs it: first progress, longest pause of the main isolate, memory.
Reuse the shape for any other job whose size is the user's data (an import,
an index of a card). `StoreWorker` is the better fit for a store's writes
alone, without a job's own loop.

**Many rows a statement.** zx takes `INSERT ... VALUES (...), (...), ...`;
50 to 100 rows a statement cost a fifth of one row at a time (more through
`ZxDatabaseAsync`, where each statement is a round trip to its worker).
But zx reads `WHERE k IN (?, ?, ...)` as a filter over the whole table, never
through an index: ask keyed questions one at a time through a prepared
statement (`db.prepare`), and to learn which rows of a batch were new, use
`INSERT OR IGNORE` and `SELECT changes()`.

**A bar whose size is not known yet.** People rows take `progress: -1`
(a moving bar); the foreground notification takes
`AndroidForegroundService.moving`.

**The road back for an answer.** `xprsBackRelay(cmd)` (`xprs_vocab.dart`)
gives ` relay:` and the command's `via:` stations last first, or '' when it
came direct (XPRS.md 11.4). Put it in every `t:result` head before `m:` and
before signing; a bot's results get it in `XprsBots.say` from the command's
identifier. The firmware's twin is `xauth_back(id)`.

**A published file without the web.** `XprsFileCatalog`
(`xprs_file_catalog.dart`): `newest(publisher, key, tag:, name:)` reads the
publisher's verified `t:file` descriptions (asking the archives
`kind:file only:` through `XprsFetch.requestFiles` when none matches here),
`fetch(found)` gets the bytes by digest from the holders in order, and
`keep(wire, key)` is what a mirror calls so its own archive can answer for
the files it holds. Use it for anything a publisher releases (firmware and
its approvals, maps, app updates, wapps) before reaching for a URL;
`xfwMeshMember` is the firmware's use of it. `XprsFetch.requestFiles`
completes when the ask closes: wait on it, never on a clock.

**Room left in one status packet:** `XprsPublisher.statusRoom(text, replyTo:, editOf:)`
builds the head exactly as `composeStatus` does (`_statusHead`) and returns
`250 - bytes`, with a signature of the real length in place of signing. Below zero the
post would need parts.

## Who was active in 24 h, on which network, and who is in reach: `XprsActivity` (2026-12-06, census 2026-12-31)

`lib/src/services/xprs/xprs_activity.dart`. `XprsActivity.now()` gives `day`:
everybody active in the last 24 h (`XprsActive`: callsign, time, `net`, `kind`,
`online`), from the archive's newest packet per author
(`XprsArchive.activeSince`, which also says the network an author was carried
in from, `aprs`) plus whoever is heard now (`RnsService.xprsPresence`), without
this station's own callsigns, cached for a minute. Beside it: `reachCount` (how
many of them a message can get to: everybody on XPRS and on the networks on the
air, `XprsNetworkRules.inReach`; Telegram, e-mail and LXMF are listed and not
added), `byNet`, `byKind` (`user`, `station`, `bot`, `device`), `online`, and
`totals()` for a screen. `XprsActivity.who(call)` is the one rule for the
network and the kind of a callsign, null for a group, a torrent or no callsign.
A Reticulum announce alone makes nobody active, and neither does an identity
announcement (`t:identity`, sent by every install every thirty minutes): the
archive keeps the newest packet per author that is not one (table `said`,
filled once for an older store by `_fillSaid`), and `XprsMonitor.saidMs(call)`
says when a callsign was last heard saying anything else, as the time that
packet was composed (a replay of old words is old words, whenever it arrives). A node whose person is active
on XPRS counts as that person. Every "how many" number reads it: the launcher
card, the notification and the Mesh wapp (`hal_station_read {"get":"active"}`).
The graph reads it too (`RnsService.graphSnapshot`, 2027-01-01): of the XPRS
devices it draws only those in `day`, and it adds one node for each person of
`day` a gateway brought in from a network in reach (id `net:<network>:<call>`,
`via` radio, the name of the network as the role); nobody of Telegram, e-mail
or LXMF is drawn. The stations the monitor heard are drawn by the same rule
(a replay of old words and a node a gateway aired on the LAN are in the
monitor and are not XPRS devices of the day). A `localOnly` snapshot stays
without them.
The graph draws the way to each, not a line from here to everybody
(2027-01-01). A station heard first-hand on a local bearer carries
`meta.links` (one bearer per line a screen draws, `XprsStation.bearersFirstHand`
without Reticulum); one heard only through another station has that station as
`relayer` (`XprsStation.lastVia`); a node of another network has every gateway
that brought it in as `meta.relayers`, the newest first as `relayer`
(`XprsArchive.broughtBy`: table `brought`, a row per author and gateway, the
first of the `via:` of a translated packet, kept at flush, filled once for an
older store by `_fillBrought`; plus the monitor for what was heard since the
start). A carrier that was not drawn is drawn for what hangs from it. Where no
way is known the node says `meta.path: unknown` and gets no edge. Test seam:
`RnsService.graphBroughtBy`.
History older than a day is the archives' (a search asks them), never a count
here. A new network needs one line in `xprs_networks.dart` and nothing here.
Test seams: `onlineCalls`, `archiveSince`, `personOf`, `nowMs`, `me`;
`reset()`.

## Who already has a copy: `XprsCopyLedger` (2026-12-07)

`lib/src/services/xprs/xprs_copy_ledger.dart`. One bounded, in-memory record
of which stations took a copy of one of our packets (`note`, `has`, `count`),
and each station's hourly share of Bluetooth copies (`bluetoothRoom`,
`countBluetooth`). The archive deposit (`XprsMailbox`) and the Bluetooth
hand-over (`MeshStore.mayMule`) both read and write it, so a packet is never
handed to the same station twice whichever lane got there first. Reuse it for
any new lane that hands our packets to other stations, instead of a second
"already sent to" set.

## "The app came to the foreground": `PowerState.addForegroundListener` (2026-12-07)

`lib/src/services/power_state.dart`. Called each time the app comes to the
front, which is when the owner is looking and a station may ask the system
for something it should not ask for in the background (a GPS fix: see
`XprsSharedPosition.refresh`, wired in `MeshService`). Use it instead of a
timer that checks `PowerState.foreground`.

## A last value kept across restarts with an age limit: `XprsSharedPosition` kept fix

The last GPS fix is saved with its time (`position.lastFix`,
`position.lastFixMs`), loaded once on the first `refresh`/`current`, and
ignored past `lastFixMaxAge`. The seams `loadFix`/`saveFix`/`nowMs` let a
test run it without preferences or a clock. The same shape fits any "say
what was last known until something newer arrives" value.

## Who holds which file: `XprsHolderIndex` (2026-12-07)

`lib/src/services/xprs/xprs_holder_index.dart`. The one answer to "who holds
this hash, how big is it": hash -> holders with size, type, partial and text
flags, last confirmed; a collection's members kept once whatever its number of
holders; totals per holder and per collection. Writes on a `StoreWorker`,
reads direct; bounded per holder; soft state (`prune`, `maxAge`). Fed by
`XprsCollectionIndexer` (`collections/collection_index_io.dart`) from
`XprsFileIndex.onRecord`, which every lane reaches. Reuse it for any new
"where is file X" question (search on archives, the piece engine choosing
holders) instead of a second holder table; the old DHT provider records are
to leave (plan-collections step 16).

## Asked again later, bounded: the indexer's retry (2026-12-07)

`XprsCollectionIndexer._keep`: a remote that was not reached is asked again
after the waits in `retryAfter` (1, 5, 30 min, then 2 h repeated), one
one-shot `Timer` per key, at most `maxWaiting` keys, dropped when the thing
asked about is forgotten. Use this shape (not a periodic poll) when a station
must come back to a peer it could not reach and no event says the peer is back.

## A soft-state lease: `XprsServedCollection.announceDue` (2026-12-07)

A claim the other side forgets unless renewed: said on change, again after
`reconfirmEvery` (well inside the other side's `maxAge`), and at once on an
event that means the other side never heard it (`MeshService.archiversChanged`).
The decision is a pure function, tested without a profile. Fits any record a
holder keeps alive at the archives.

## Say it again once there is a path: `RnsService.awaitReachable` + `tellWhenReachable` (2026-12-10)

An unacknowledged copy sent before the path exists is lost, and a lease
that records "said" never sends it again. `awaitReachable(call, within)`
completes at once when a path is held, else after one path request on the
transport's path event (no clock); `XprsServedCollection.tellWhenReachable`
uses it once per archive per run, re-armed by `uplinkUps`, `relayPeerFound`
and `RnsService.peerLearned` (a callsign whose key this run heard first).
Reuse it for anything else a holder deposits at start (identity, mailbox
declaration) if the bench shows the same loss.

### Read a whole file from one holder by ranges — `RnsService.fetchByRangesFrom`

`fetchByRangesFrom(fileHash, callsign)` reads a file in 1 MB ranges over one
kept link (`readRangeFromCallsign`), learns the size from the first range,
and verifies the SHA-256 off the UI isolate (`offThread`). For a holder that
serves ranges and pieces only (a collection's files served where they lie)
and has published no piece list. Capped by `rangeFetchMaxBytes`; past it, the
piece engine. `fetchFileFromCallsign` falls back to it on both of its paths.

### Ask an archive about a holder it named — `XprsFileFetch.holderNamed`

A `404 m:try <holder>` names a device the reader may have no address for.
`holderNamed(holder, namedBy)` (wired to `XprsFetch.requestKey(holder,
first: [namedBy])`) fetches its identity records from the archive that named
it, and the internet lane is started for the holder at once; its one-shot
retries pick the identity up when it lands. Reuse for any reference that
names a callsign the reader has never heard.

## Hashing files by the platform: `CoreHost.hashFiles` (2026-12-08)

SHA-256 of many files on disk, in the device's crypto instructions:
`CoreHost.hashFiles(paths)` answers hex (null for one not read), a group
per call, off the UI thread (Android: `FileHashBridge.kt`). Null where the
platform has nothing better; then hash in a worker with `package:crypto`.
The collection job (`collection_job_io.dart`, `['hash', id, paths]`) is the
reference for asking it from a worker isolate.

## A door for a few people: `CollectionDoor` (2026-12-09)

`services/collections/collection_door_io.dart`. Serving something to named
people only, without a shared key: the asker sends a signed `t:command` (the
words that already exist) over a Reticulum link request to the holder's
`xprs/wapp` destination; the holder verifies the signature against the key
it knows for the callsign, checks `ts:` freshness, then asks its owner's
`answer(from, ask, offset, length)` whether that callsign is let in. The link
is end-to-end encrypted, so the answer (lines or a byte range) reaches only
the asker. Taking somebody off the list closes it at once; nothing they hold
lets anyone else in. Reuse it for anything private-by-person (a private
folder, a closed group's files on demand) instead of minting a reading key.
`CollectionDoor.handle(data)` is the whole server side, callable from tests.
Client side: `CollectionDoor.read(holder, ref, offset, length)` tells "no
answer" (null: ask again, a fresh link is opened) from "the door said no"
(an answer without bytes); `history` and `range` are thin forms of it. A
whole file through the door, resumable and hashed as it streams, is
`XprsCollectionShelf._fetchThroughDoor` (copy its loop, not its body, for
other doors).

## Counted as kept, written by a change: `CollectionStats` (2026-12-09)

`services/collections/collection_stats_io.dart`. Totals and the last N days
of something that moves (bytes sent and received, reads, refusals), counted
where it passes, kept in a state store under one key, and written by a
one-shot timer the first change arms (`saveAfter`), never a poll; `changes`
fires on the same beat so a screen draws only when the numbers moved, and
`toJson()` hands every day of the window (0 where nothing moved) ready for
a sparkline. Copy its shape for any "how much did this cost" screen instead
of a counter per call site plus a periodic save.

## A folder's count and weight kept as it is written: `xprs_dirs` (2026-12-09)

`XprsCollectionBook.addRefs` keeps, for every folder, how many files are
under it and what they weigh (all levels), grown in the same version that
lists them: the paths a batch names in one folder are one keyed range read
(`dir, path`), so the new ones and a replaced file's difference are known
before writing. A catalog made before the weights gets them once
(`weigh`, one grouped pass in a version of its own). Browsing and the
totals are then keyed reads, never a count or sum over the catalog.

## The next distinct key without a scan

`SELECT k FROM t WHERE k > ? ORDER BY k LIMIT 1`, repeated, walks the
distinct values of the leading column of a primary key one keyed read each
(`XprsCollectionShelf._dropOrphans`): a bounded `SELECT DISTINCT` over a
table of millions of rows.

## Names a torrent accepts: `collection_names.dart` (2026-12-09)

`torrentNameRefusal(name, folder:)` says why a name cannot be in a torrent
(null when it can): letters of any alphabet, digits, spaces inside; files
also `. - _ ( )`, folders only `- _`; never hidden, '.'/'..', a space at an
end, over 255 bytes, '/', ':', '\\', control characters, signs or emoji.
`torrentPathRefusal(path)` checks every name of a path; `torrentSafeName`
gives what may be written to this disk from somebody else's name. Used by
the folder walk (left out, with why, per source: `ShelfRow.left/leftSome`),
`submit`/`accept`, `browse` (`"refused"` flag) and `open`. Reuse wherever
a name from a person or another device becomes a file.

## A torrent's reference: `collection_ref.dart` + `resolveRef` / `refOf` (2026-12-09)

`@X6M9Q8` the torrent, `@X6M9Q8/FIELD-DAY/PHOTOS` a folder,
`@X6M9Q8/PHOTOS/IMG-1-JPG` a file as it is now (follows its changes),
`@X6M9Q8-1F3A9C04B2E7` one version of a file (12 hex of its SHA-256). After
the X6, '/' starts a place and '-' a version, so '-' in a place is always
inside a name. `torrentRefName` writes a name as a mention does (capitals,
accents off, any other run one '-'); `parseTorrentRef` reads `@X6…` or
`xprs://in/x6…`. `XprsCollectionBook.resolveRef` matches each name against
the names really there (folders, then files at the last name, by keyed
first-letter ranges on (dir, path)); `refOf(x6, path, version:)` writes one
and says `exact: false` when a name beside it reads the same. Shelf ops
`reference {id,path,version}` / `resolve {id,ref}`. Reuse for any name that
has to survive being typed in capitals.

## A file by the start of its hash: `XprsCollectionBook.pathOfSha` (2026-12-09)

A keyed range on `xprs_refs (sha256)` (and the packed half of the catalog)
for a prefix of four to 32 bytes: what a torrent reference's
`-1F3A9C04B2E7` (six bytes) resolves to, behind `shelf.describe(sha:)`.
Reuse for any short hash a person types or taps.

## A follow that does not know yet whether it is private: `unsure` (2026-12-09)

`XprsCollectionFollows.follow(..., unsure: true)`: the holder's door is
asked first; let in settles it private, refused settles it open and asks on
the open lanes. For a follow made from a bare `@X6…` reference, which does
not say which it is.

## Who may see what of a private torrent: `_scopeOf` / `_let` (2026-12-09)

`XprsCollectionShelf._scopeOf(zx, call)` answers `''` (all of it), a folder
(`Photos/Saturday/`) or null (nothing): the one rule the door
(`CollectionDoor`), the station API (`memberCollectionHistory`,
`XprsFileServer.memberFile`) and `members()` share. `_let` is the one way in
(by callsign). Files are checked by their path with
`collectionPathUnder`; a folder guest never gets the archive.

## Where is a callsign held: `t:mailbox hold:` + `m:try` (2026-12-09)

A torrent link names only its X6. Its key signs `t:mailbox f:X6 hold:<device>`
(`collectionHolderDeclaration`, key from `_collectionKey`: group key store or
the station's `<zx>.key`), deposited with the archives after its
`t:identity`; archives keep it (`XprsArchive.recordMailboxDecl`) and answer
`holdersFor(x6)` — in a 404 `m:try` to `cmd:history only:X6` and in
`/api/xprs/groups?g=X6…`. A follower with no holder asks an archive
(`XprsCollectionFollows._askWhere`) and follows the `try`
(`xprsTryCallsigns`). Reuse this for anything else that must be found by a
callsign alone; no new words.

## One notion of a file's version (2026-12-09)

`XprsCollectionBook.fileVersion(path)`: packed files count zx's own history
(`zx_file_history`, every content kept), by-reference files count
`xprs_refs.version` (old content gone). An old content is found by
`pastOfSha(prefix)` and written out by `saveAt(path, generation, to)`
(`ZxArchive.open(version:)`). `resolveRef` returns `generation` (0 = now).
A future "keep versions of my own files" setting only has to pack changed
own files; nothing else changes.

## One commit per burst on a store the main isolate writes: `MeshStore._gather` (2026-12-09)

A zx statement outside a transaction is a whole commit (LZ4, AES, a new
generation) and drops the read cache. For bookkeeping written several times
per packet, open `BEGIN IMMEDIATE` on the first write and commit from a
one-shot `Timer(commitWindow)` (200 ms), `commitNow()` also before a write
that must be on disk (`_durable`) and at `close()`. Reads on the same
connection see the open transaction. Copy it for any store the main isolate
writes per event; a store that is written in bulk wants `StoreWorker`
instead (performance.md 8.28, 8.34).

## Check a signature off the main isolate, then act: `xprsVerdictKnown` + `xprsWarmVerdict` (2026-12-09)

`xprsVerdictKnown(p, key)` says whether `xprsVerify` would be a lookup;
when not, `xprsWarmVerdict(p, key)` works it out on the crypto worker and
`xprsVerify` afterwards is the lookup (a shed check falls back inline). Used
by `WappDelivery` (deliver once the verdict is known) and `XprsFileIndex`
(`warm`, offer again once it is). Any receive-path consumer that can wait a
few ms uses this pair rather than `xprsVerify` alone.

## Normalise a key when it is written, not when it is looked up: `_ObservedNode.bareCall` (2026-12-09)

A field others match by a normal form (a callsign trimmed, bare and upper
case) gets a setter that stores the normal form beside it
(`_ObservedNode.callsign` / `bareCall`, `lxmfName` / `bareLxmf` in
`rns_service.dart`). Scans compare the stored form; nothing normalises per
row per call (performance.md 8.35).

## Write only what moved: `XprsGossip._ptrLast` (2026-12-09)

A source that resends its whole list (a directory, a catalogue) keeps, per
source, the value last stored for each key; a read writes only keys whose
value moved, and a cap that needs a sorted DELETE runs only when rows were
added and a kept count passes it (`XprsGossip.notePointers`).

## An async start that belongs to one init: `MeshStore._workerGen` + `whenWorkerUp` (2026-12-10)

Something `init` starts asynchronously (a worker isolate, a connection)
takes the generation at its start (`_startWorker(path, ++_workerGen)`).
`close()` bumps it, and on arrival a starter whose generation is stale
closes what it made and runs nothing. A `whenUp()` future (`whenWorkerUp`)
lets tests and tools wait for it before deleting its folder
(performance.md 8.39).

## One writer at a time from several async callers: `IdentityBackup._writing` (2026-12-10)

A singleton that writes a file through tmp + rename chains its calls:
`final run = _writing.then((_) => _write(...)); _writing = run; return run;`.
Two overlapping writes would share the `.tmp`, and the second rename
would find it gone (performance.md 8.39).

## A link to a station, a group or a torrent: `xprsWebLink` / `xprsWebLinkName` (2026-12-10)

`lib/src/services/xprs/xprs_web_link.dart`. `xprsWebLink(name)` writes the
short `https://xprs.dev/<name>` (lower case, a leading `#` dropped), or
`/in/<name>` for a name in `kXprsWebLinkReserved` (pages the site has or
may have). `xprsWebLinkName(url)` reads every form back to the upper-case
name: `/<name>`, `/in/<name>`, `/in/g/<name>`, `xprs://in/<name>`; what the
name is (station, group, torrent) is the caller's. Use them instead of
writing or parsing `xprs.dev/...` by hand. The reserved list has three
twins outside Dart that must stay equal: the site's `404.html` `RESERVED`,
the chat wapp's `group_link()`, the portal's `groupLink()`.

## Another device of mine, not my echo: `XprsOwnDevices` (2026-12-11)

A packet signed `f:<our X1>` is either our echo or what another device of
the same person said (XPRS.md 3.1.4). `XprsOwnDevices.heard` tells them
apart with one keyed read (`XprsArchive.wireById`) and checks the
signature against our own key only for what is not held. Both receive doors
hand it every own-callsign packet instead of dropping it. Anything that
should travel between a person's devices (settings, lists) rides an
existing signed publication of theirs and is decided there; the archive
list is the first (`t:mailbox hold:` with `since:` = when it was chosen,
`xprsMailboxSince`; newer choice replaces, a default merges).

## Who a roster names: `XprsCollectionShelf.rosterCall` (2026-12-13)

A person typed into a "share with" field arrives as a callsign, a whole npub
(any case) or a group's `X5`. `rosterCall` turns it into the callsign a
roster keeps: the callsign as written (letters and digits, both, 3 to 12),
the one `XprsPeople` knows the npub by, else the one its key derives; null
for a word or a cut npub, so the field says what is wrong instead of saving
a name nobody has. A roster entry that is an `X5` lets in each member of the
group by its verified record (`XprsGroups.rosterOf`): access does not fail
open as display does (`mayPost`). Reuse it for any list of people a device
keeps (an archive's `first:`, a bot's allow list).

## A file's description beside a listing: `XprsCollectionBook.described` + `XprsServedCollection.aboutFiles` (2026-12-13)

`described(prefix:)` reads every described file (zx_meta, title or
description) in one keyed range; `aboutFiles(x6)` turns them into the 7.7.1
`t:file … tag: m:<title: description>` by hash. The station API adds one to
each torrent row its reader was already given (`about`), so a browser shows
a picture's title. The follower's protocol rows are not changed (`m:` is
their path there).

## Look at a torrent's folders again: `XprsCollectionShelf.rescan` (2026-12-13)

A torrent's sources are kept as `{folder on disk: place in it}` (several
folders may share a place, the top included) and `rescan(id, asked:)`
queues one job over all of them: new and changed files are listed, what is
known is skipped. Unasked (an open, `PowerState.addForegroundListener`) it
looks only past `rescanAfter` and up to `rescanFilesMax` files; Refresh asks
regardless. Removed files are not taken out (the catalog has no removal of
listed references yet).

## A picture's thumbnail: `collection_thumb.dart` + the catalog's `zx_media` (2026-12-13)

`collectionThumbFromExif(head)` takes the JPEG thumbnail a camera already put
in EXIF (first 128 KiB of the file, no decode of the photo) when it is at
least 150 px and of the photo's shape; `collectionThumbOf(bytes)` decodes and
scales to 320 px (package:image, orientation baked in). Both are pure and run
on a worker (the collection job's `previews` phase). Thumbnails live in the
torrent's own catalog, zx's `zx_media` table, kind `thumbnail`, keyed by the
picture's SHA-256 (`XprsCollectionBook.addThumbs` / `thumbOf` / `thumbedAll`),
signed in a version like everything else, so followers get them with the
catalog. Screens get a file path (`XprsCollectionShelf._thumbsOf`, a cache
under `<collections>/thumbs/`); browsers get `?thumb=1` on the file API
(`XprsServedCollection.thumbFor`). Reuse for any file list that should show
pictures small: never a new thumbnail store.

## Taking files out of a catalog: `XprsCollectionBook.removeRefs` (2026-12-13)

Removes paths in one signed version, notes each in `xprs_gone` (so
`changesSince` reports them `deleted` to followers), drops a thumbnail no
other path shares and shrinks `xprs_dirs` up the tree. A refresh calls it for
files gone from a source folder that is still there (a missing card removes
nothing: `rescan` skips sources that are not on disk).

## A bulk replay of signed records: warm the verdicts first (2026-12-13)

`XprsGroups.hydrateSliced` and `XprsIngest.rebindFromArchiveSliced` show the
shape: take a batch (64, under the 512-entry verdict cache), start
`xprsWarmVerdict` for each record whose `xprsVerdictKnown` is false, await
them together, then replay the batch as before; the replay's `xprsVerify` is
a lookup. Keep the slicing for verdicts the worker shed. Use it for any
start-up or catch-up pass that re-reads stored signed packets
(performance.md 8.41).

## A store read at start: on the store's worker once it is up: `ObservedStore._soon` (2026-12-13)

`_soon(op, arg, here)` answers on the store's thread when it runs and here
otherwise; the caller awaits the worker's start first (`RnsService._obWorkerUp`)
so the read is not made on main because it came too early. Add the op to the
store's `StoreWorkerTarget.handle`.

## LXMF propagation node (app/docs/lxmf.md 3)

- `LxmfPropagationNode` (reticulum-dart `lxmf/lxmf_propagation.dart`): the
  standard node logic (announce app data, stamped upload ingest, `/get`),
  storage behind `LxmfPropagationStore`. Reuse it for any host that keeps
  LXMF mail for others; the board port follows the same wire.
- `LxmfPropZxStore` (core `services/reticulum/lxmf_prop_store.dart`): the zx
  implementation, keyed reads, running byte total, oldest out past the cap.
  `LxmfMemoryPropagationStore` for tests and hosts without a disk.
- `lxmfStampValid` / `lxmfMakeStamp` (reticulum-dart `lxmf/lxmf_stamp.dart`):
  LXMF proof-of-work stamps, checked against upstream RNS vectors.
- `RnsAnnounceBuilder.build(forceStamp: true)`: stamp one destination's
  announce ahead of the fleet switch, for destinations only Python reads.
- `RnsLink.handleIdentify` / `identifyPacket` / `provePacket`: link identify
  and packet proofs, as Python RNS does them.
- reticulum-dart `tool/lxmf_prop_interop.dart`: the live check against
  upstream LXMF clients over a local rnsd.
- `XprsLxmfBridge` (core `services/xprs/xprs_lxmf_bridge.dart`): people on
  LXMF as `LX…` names, their full address and key kept in XprsPeople
  (`~lxmf:<address>`: `lxmf`, `lxshort`, `rnskey`, `name`), LXMF text <->
  `t:message`, the delivery proof as the tick. Its sends are injected; reuse
  the shape for the next network bridged in the core.
- `XprsIdType.rnskey`: a Reticulum public key kept for a device, so a reply
  is encrypted to it after a restart (`XprsLxmfBridge.identityFor`, wired as
  the router's `identityForDest` fallback).
- `lxmfSinglePacketProof` (reticulum-dart `lxmf_router.dart`): Reticulum's
  implicit proof for a packet to a SINGLE destination.
- server `tool/lxmf/chat_interop.sh`: an upstream LXMF user writing to an
  isolated test server over a local rnsd.
- `XprsLxmfBridge.sendPacket(call, packet, id)`: the one way anything of
  ours (or a page visitor's) reaches an `LX…` person; message, reply, like.
  `XprsSend` and the station API both hand it over, never the air.
- `XprsLxmfBridge.stampCostOf(appData)`: the stamp cost an `lxmf.delivery`
  announce asks for; `LxmfMessage.create(stampCost:)` makes the stamp.
- `lxmfOpportunisticToPacked` (reticulum-dart `lxmf_router.dart`): a single
  packet's plaintext in either form (LXMF's, or the old XPRS one) as the
  packed message; `LxmfRouter.standardSinglePacket` picks the form to send.
- server `tool/lxmf/visitor_send.dart`: post a signed wire as a throwaway
  page visitor (identity first); `chat_interop.sh` uses it for the way back.
- `LxmfRouter.propagate(message, node, cost)` + `lxmfPropagationEntry`
  (reticulum-dart): leave a message with any LXMF propagation node.
  `XprsLxmfBridge.noteNode` / `nodeFor` keep the nodes heard and pick one.
- server `tool/lxmf/prop_away.sh` + `away_peer.py`: upstream `lxmd` and an
  LXMF user who goes away and fetches later; the pattern for any
  propagation-node check.
- `lxmfFetchFromNode(client, me)` (reticulum-dart) + `RnsRequestClient.identify`:
  any `/get` from an LXMF propagation node; `RnsService.fetchLxmfFromNodes`
  is the one caller in the core.
- `LxmfRouter.onUnverified` + `XprsLxmfBridge.holdUnverified`: keep a message
  until its sender's key is heard, then verify and deliver.
- One-off store repair: `XprsArchive._repairVia` — bounded per start in the
  once-per-session housekeeping, remembered by name in the `fixes` table so
  no later start scans again. Copy it for the next data fix-up.
- `XprsGroupDeposit.spares` + `canName`: one spare archive for a group's
  record beside the chosen ones, the first the station can address
  (`MeshService._groupSpareArchivers`: in reach first, then the announced
  archives by rank). `statusJson()` is `groupDeposit` in
  `/api/xprs/archiver`: targets, spares (named or not), handed counts.
- `MeshService._spareArchivers`: the one rule for a spare copy (respects
  "Only with the archives I chose"); letters and group records share it.
- Where somebody reads, for leaving them something
  (`XprsPublisher.whereToLeave(call)`): their own `t:mailbox hold:` (9.12),
  then live gossip sightings, then the archives whose directories list them.
  Empty means ask: `XprsFetch.requestMailbox(call, first:)`
  (`cmd:history kind:mailbox only:<call>`, one page, completes when the fetch
  closes), then read `whereToLeave` again.
- `XprsPublisher.foundThrough(group)`: the archives a group reached this
  station through (`via:` of its own rows, the ranking's holders, directory
  keepers). `cameThrough(group, author)`: the way somebody's words to the
  group came, so the answer goes back the same way.
- `XprsGroupAct.mailbox(group:, hold:, scalar:)`: a group's own `t:mailbox`,
  signed as the group by its key holder (`MeshService._signGroupMailbox`,
  kept current in the group's deposited record, `_groupMailboxIfCurrent`).
  The same shape as a collection's holder declaration.

## Telegram Mini Apps: the server half (2026-12-16)

- `telegramInitDataCheck(initData, botToken)`
  (`services/bridges/telegram/telegram_mini_app.dart`): Telegram's signed
  launch data of a Mini App, checked as core.telegram.org/bots/webapps says
  (HMAC-SHA256 keyed by "WebAppData" and the bot token), at most a day old.
  It gives the fields, the person (`user`, `tgCallsign` = `TG<id>`) and
  `startParam`. Every Mini App that acts on who the person is asks this; the
  browser half is the portal's `page/xprs_tg.js` (`XprsTg.initData()`).
- `StationWebServer.isAppPath(path)`: `/<app>/`, one lower-case word, is
  answered with the station's page, which picks the app from its address. A
  new Mini App needs no server code.
- `StationReach.alsoNames` / server `also_names`: more names on the
  station's certificate (`hub1.xprs.dev`), after its own name.
- The page may be framed by itself and by `https://web.telegram.org` only
  (`content-security-policy: frame-ancestors`, set in `StationWebServer._bind`).
- `telegramInitDataSigned(initData, botId)`: the same launch data checked
  as a THIRD party, with no token: Telegram's Ed25519 signature
  (`signature`) over `"<botId>:WebAppData\n"` and the sorted fields, with
  Telegram's published key (`telegramThirdPartyKeyHex`), at most 10 minutes
  old. For anybody who is not the bot (the person's phone, another station).
- `XprsKeyHandover` (`services/xprs/xprs_key_handover.dart`): the person's
  phone gives their key to a Mini App their own Telegram account opened. The
  ask is a message in parts (6.6, signed once) with `idtype:telegram`, whose
  words are ONE 6.2 seal of the launch data from the Mini App's key, cut into
  20-character words (sealing each part on its own leaves room for a third
  of it). The phone checks it with `telegramInitDataSigned`, that the
  account is the one it states (XPRS.md 6.3.3), freshness and replay, and
  answers with a sealed private message: the nsec, or a reason of at most
  47 bytes. Each ask is logged (`Identity: Telegram ask from ...`). Taken in
  `MeshCourier.deliverXprs`; `XprsKeyHandover.isAsk` also keeps it from
  `WappDelivery.deliverPacket`, so no wapp ever shows it. Switch
  `PreferencesService.telegramShareIdentity` (on). Bots allowed to ask:
  `XprsKeyHandover.bots`. The page half is the portal's `tgKeyAsk`.
- `WebChatApi.statedBy` and `/api/xprs/history?kind=identity&idtype=&data=`:
  the signed statements claiming one identity (who states TG<id>), from
  `XprsPeople.holders(min: signed)`.

## A key nobody has heard, and who to ask first (2026-12-20)

- `XprsFetch.requestKey(call)` (or `requestKeys`, awaitable): asks
  `kind:identity` of the person's declared archives, ours, then
  `XprsCatchup.namesArchives` (where identities meet, always-on first).
  Never write a new "find this key" loop; a sealed send that must wait uses
  `XprsSend.message(..., holdForKey: true)`.
- `xprsCatchupOrder(stations, nameOf, mine:, silent:, near:)`: the order
  for anything with one ask slot: neighbours that answer, the chosen ones,
  the rest, then those that never answered. Pure and stable.

## One copy of each message: `xprsOneCopyEach` and the trailing fields (2026-12-20)

- **The message is `m:`'s value only.** `XprsPacket.parse` takes the fields
  after it (`sig:`, then `via:`) at the field boundary, and what a broken copy
  leaves beside them (an earlier copy's tail after the real end, a `via:` cut
  short) is dropped, never read as words. The same rule is in the page
  (`xpTrailer`, portal `page/xprs_packet.js`) and the firmware
  (`trailer_split`, `common/xprs_codec/xprs.c`); change all three together.
- **A reader that lists rooms** (the station history API, the wapps'
  `hal_xprs_history` rows) passes its rows through `xprsOneCopyEach(rows)`:
  each identifier worked out again from the wire, copies of one message
  collapsed onto the best verdict, and a non-verified copy of a post
  (author, second) held verified left out.
- **Live delivery** asks `XprsArchive.holdsVerifiedPost(from, ts)` (one keyed
  lookup) before handing a non-verified message or a joined set of parts to
  the wapps.
- **Rows already stored** are put right once per store by the archive's
  repair pass (`_repairVia`, fix key `trailer-2026-12-20`).

## A protocol client on a worker of its own (`TelegramLink`, 2026-12-20)

`services/bridges/telegram/telegram_link.dart` (the interface),
`telegram_engine.dart` (the only file that makes the client, run on the
`tg-link` worker), `telegram_worker_io.dart` (the 8.1 worker entry) and
`FakeLink` in `test/telegram_cache_first_test.dart`. Copy it for the next
network client written in pure Dart. `test/support/main_budget.dart`
measures how long a test held its isolate. Details: app docs/reusable.md,
same title, and app docs/performance.md 8.45.

## A web-fed mirror and a to-disk piece fetch (2026-12-20)

`services/updates/app_release_mirror.dart`: `AppReleaseMirror` (read a feed,
stream each file to disk, check the digest, keep the newest N per channel,
serve by digest, sign `t:file ... tag:update` records and leave them with the
archives) and `AppReleaseFinder` (ask archives `kind:file only:<them>`, fetch
from the holders). `RnsService.fetchContentAddressedToFile` with
`fetchByPiecesToFile` (`folders/piece_hashes.dart`) writes a big file piece
by piece and resumes after a break. Details: app docs/reusable.md, same
names.

### Believing a file because the publisher signed it (2026-12-20)

`appReleaseDescription(wire, pub)` and `appReleaseSignedAssets(doc, release,
pub)` in `services/updates/app_release_mirror.dart`: a `t:file
f:<publisher> tag:update` description, verified against the pinned key,
names a file by digest, size and name; anything a server hands over is
then checked against that digest. The firmware does the same
(`FirmwareFeed.parse`). Reuse it for any file a project publishes and many
stations carry: sign one description per file where it is published, relay
the signed bytes unchanged (`XprsFileCatalog.keep`, `depositArchivers`),
read them back with `XprsFileCatalog.described(publisher, key, tag:)`, and
fetch from whichever holder. `AppReleaseFinder.releases(signedOnly: true)`
is the read side; `ReleaseAsset.signedWire` carries the proof along.

## Who holds a callsign, and hub1 first (2026-12-21)

- **The holder**: `XprsPeople.instance.leaseHolder(callsign)` (memoised per
  minute) is the one answer for every keyed callsign; `heldByAnother(call,
  npub)` is the verdict a screen shows. Never derive "whose callsign" from a
  map of heard keys: `RnsService.pubkeyForCallsign` already asks the lease
  first.
- **Claiming**: `claimCallsign(npub, call)` for anything verified that binds a
  key (identity ingest, our own publish). It refuses a derived callsign the key
  does not derive and keeps one X1 to X6 per key.
- **hub1**: `xprs_primary.dart` (`kXprsPrimaryCallsign`, `xprsIsPrimary`,
  `xprsPrimaryPub`). Anything that must be signed by hub1 checks
  `xprsVerifyUnder(p, xprsPrimaryPub())`; a list of archives to ask for a key
  or a directory puts `kXprsPrimaryCallsign` first.
- **A file named on the directory**: `XKEY1 file:` follows `XGRP1 file:`
  (`_keysFileRef` beside `_groupIndexRef` in mesh_service: compose, putBytes,
  `XprsFileServer.hold`, drop the previous, at most every 30 min). A third
  such file copies the pair, and the consumer's `_keysPending` /
  `mayFetchKeys` shows how to hold a big download back on mobile data.
- **Asking hub1 over HTTPS** with the station API: `XprsCallsignFree`
  (injectable `fetch`, a timeout, `unknown` when offline). A screen calls it
  after showing what it has, never before.
- **A weekly pass**: ride the minute sweep (`sweepTick % 60 == 1`) and a
  persisted mark (`XprsPeople.markOf` / `setMark`), as `_leasesWeekly` does;
  never a timer of its own.
- **Wearing another name of the same key**: `IwiProfile.label` and
  `ownCallsign` (the X1 worn), read through `wireCallsign` and
  `allCallsigns`; `XprsPeople.longerLabel` names the next longer label of
  the key nobody else holds, and `XprsSelf.moveToLongerLabel` saves it,
  which re-airs the binding through `ProfileService`'s notifiers. The
  firmware keeps the same leases in `xprs_auth/xlease.c` (a text file
  under /idx, asked only when an identity arrives).

## Mail to and from other domains (`services/station/email/`, 2026-12-22)

- `EmailLimits` (`email_limits.dart`, pure): sliding windows by key, kept as
  JSON across restarts, with a smaller share and one common pool for new
  callsigns. The shape for any gateway a callsign can spend: a callsign costs
  nothing to make, so a limit by callsign alone limits nobody.
- `EmailDns` (`email_dns_io.dart`): MX, TXT, A and AAAA from the machine own
  resolver; `dart:io` has no MX or TXT.
- `EmailOutbound` (`email_outbound_io.dart`): a queue on disk with one timer
  for the next thing due (none while nothing waits) and an SMTP client, direct
  or through a relay. `emailIsPublicAddress`: ask it before connecting
  anywhere a stranger named.
- `emailMayClaim`, `emailSpf`, `emailDmarcPolicy` (`email_policy.dart`, pure)
  and `emailDkimPasses` (`email_dkim_io.dart`, a worker).
- `XprsReceipt.ackFor` and `XprsMailbox.handAgain`: a station that acts on a
  message for somebody else confirms it; the writer hands it over until then.

## Group names as people write them (2026-12-22)

- `xprsGroupName(typed)` (`xprs_group_act.dart`): a name as typed made into
  the spec's `name` value (XPRS.md 4.3: up to 50 characters, 64 bytes, any
  script, space as `_`). `xprsGroupNickShown` turns it back for a screen.
  Every door that names a group or folder goes through it (found, rename,
  `composeDecoration(groupName: true)`).
- `XprsGroupAct.identities(...)` and `.named(...)`: a group identity that
  carries a long name in its own packet, dated after the founding second.
  Callers loop over the list; never build the identity by hand.
- `XprsGroupOps.revoke(..., as:)` and `rename(..., as:)`: act as a bot that
  administers the group; the bot SDK reaches them as `group_rename` and
  `group_remove` (`apps/sdk/bot.h`, ops `rename` and `remove`).
- `XprsProfiles._awaitChain`: a decoration refused because its chain was not
  known yet is read again on `XprsGroups.changes`. The shape for any check
  that depends on state another service learns later: remember the refusal,
  listen once, retry on the event.
- The name a screen shows for a group is `XprsGroups.nickOf` (the name its
  chain of admins gave it, memoised on the groups revision), never the
  newest identity row alone: that may state something else (a Telegram
  link). In the app, `wappGroupName` (`lib/wapp/wapp_groups_order.dart`) is
  the one choice, with the newest identity carrying `nick:` as the fallback.
- A history page about an `X5` carries the identities of the group itself
  first (`XprsHistoryServer`, beside the keys of the authors): a page whose
  rows verify against a key the asker may not hold carries that key.
- The next page of a follow pull starts at the `until:` the archive put on
  its 206 (`_onFollowResult`), as in the conversation poll; counting rows
  here is only the fallback.
- `EmailDkimKey` (`email_dkim_key_io.dart`): the key mail is signed with, made
  once, and its DNS record; `EmailOutbound` signs for every name whose DNS
  publishes it. `DesecDns.setTxt`: a TXT record in the keeper zone.

## A group's state, served and recovered whole (2026-12-22)

- **Where a folder sits:** `XprsGroups.listingOf(folder)` gives the parent
  and the id of the act listing it; `XprsGroupKeys.actWire(group, id)` and
  `firstOf(group)` give the act and the founding from the group's own
  record. Use these to put a folder's context in front of anything served
  about it (`XprsHistoryServer`, a folder's page).
- **The roster is the record, not the archive:** `XprsGroupKeys.actsFor` is
  what the history server adds to a group's first page (whole for a fresh
  look, `XprsHistoryServer.rosterFreshLook`). Anything that serves or syncs
  a closed group's acts reads the record.
- **A lost act comes back by itself:** `XprsCatchup.rosterEvery` asks each
  group's roster whole (`kind:identity,moderate`, a week back, unmarked and
  unpaged). Another per-group state that a lost packet can leave stale is
  refreshed the same way, not with a new word.
- **Our own acts coming back:** `XprsIngest._ownAct` hands a `t:moderate`
  under our own callsign to the roster before the echo return, on both
  lanes. Any other state of ours an archive may hand back goes there too.

- `XprsGroups.namedBy(group)`: the ids of the identities that show a group
  under its name (its founding, and the newest that named it as it is now).
  A fresh look at a group sends them for each of its folders after the
  roster (`XprsHistoryServer._page`), so a reader draws every folder at once.
- `XprsMonitor.foreignNickOf(call)`: the name of a bridged person (nobody can
  sign for one), heard in this run or kept in the archive
  (`XprsProfiles.keptForeignNick`, one read per callsign).
- `XprsCatchup.likeliest(archives)`: archives in the order likely to answer
  (answered before, unknown, last ask unanswered). Used for a
  group's own archives and for who is asked for a group's picture.

## A group's or folder's picture (2026-12-23)

`XprsGroupOps.setPicture(group, token, as:)` announces it (at most 8 KiB); a
name too long to share the packet goes in one of its own, never shortened
(`composeDecoration(groupName: true)`). A bot hands an image or a colour and
a name: `hal_bot_group` op `picture`, in a script `group_picture(group,
bytes, len)` and `group_drawn(group, color, name)` (apps sdk/bot.h). Karma
copies Telegram's topic icons and group photos with it (bots/karma/bridge.h
"The pictures of folders"); a member's app says an icon in `cmd:ztopic
zicon:<colour>,<custom emoji id>`.

## Reaching a callsign that moved (2026-12-23)

`RnsService.identitiesForCallsign(call)` gives up to three Reticulum
identities of a callsign, the likeliest first: the address in its newest
signed beacon, then the others on its record. A fetch from a named holder
tries them in turn; `identityForCallsign` is the first alone. The address a
beacon signs for is kept with the time it was written, so an archive's replay
of an old beacon cannot move a station back. `XprsPeople.leftAddress` takes
an address off the people whose name the device there no longer announces.

## Link cards anywhere, and long messages relayed (2026-12-23)

- `xprsFirstUrl(text)`, `xprsWithCard(text, line)` (`xprs_card_line.dart`):
  the link of a message and the message with its card; the app's composer,
  the web page and bots write a card through them and `XprsLinkCards`.
- `XprsBots.linkCard`: links a bot carries in from another network
  (`hal_bot_say`) get cards; `cardOld(group, bot)` (op `cards`, script
  `group_cards`) corrects the ones carried before.
- `xprsEmbedAddress` / `xprsEmbedRead`: a post on X by its public embed
  answer (author and words; it names no picture).
- `xprsPartsOf(packet)`: the parts of a whole packet somebody else wrote,
  cut as its author cut it. `publishWire(verbatim: true)` uses it.

## Likes across a gateway (2026-12-23)

- In a script (apps sdk/bot.h): `watch_likes(fn)` hears every like in the
  owner's groups (`like_t`: group, from, id, on), `carry_like(group, from,
  id, on)` carries one in from another network, unsigned as its words are,
  and `group_find(group, id, mid, where, out)` says which group or folder
  holds a message, by its identifier or the other network's id of it
  (`hal_bot_group` op `find`, `XprsArchive.carriedAs`). Karma's
  `bridge_reacted`, `bridge_like` and `hers_settle` (bots/karma/bridge.h)
  are the worked example: one like per person, never counted twice.
- `XprsAccount.react`: a bridge with the person's own account
  there hears of their likes and reacts in their name
  (`XprsTelegram._react`, `TgAccount.react` in mtproto-dart).
- `XprsArchive.correctionsIn(group)`: the newest correction of each message,
  to serve it beside what it corrects (`XprsHistoryServer._page`).

## A held file kept on the device: `RnsService.saveArchivedFile` (2026-12-23)

`saveArchivedFile(sha, name:, into:)` beside `openArchivedFile`: streams the
file out of the media store on a worker (`exportArchiveFile`) into the
person's own folders (`savedFilesDir(kind)`: Pictures/XPRS or Download/XPRS
on Android, Downloads/XPRS elsewhere), byte for byte, under its name; a name
another file holds gets " (2)", the same file saved twice is one copy.
Answers the path. Anything that offers "save" for a file by hash calls this.

## Told when a preview's original is named: `MediaRefIndex.onOriginal`

A `t:file r:` naming the original behind a carried preview (XPRS.md 7.7.7)
calls `onOriginal(previewSha)`, wired to `MediaFetch.noteDescribed`, which
says a `MediaEvent` under the preview's hash. A screen drawing the preview
listens to `MediaFetch.events` and reads `originalOf` again; nothing polls.

### A derived list beside a big table, built once (XprsArchive)

**File:** `lib/src/services/xprs/xprs_archive.dart` (`heard_by`, `room_of`)

When an ask needs a fact that is only in a row's text (who an observation
hears, which chat room a message belongs to), keep it in a small table of
its own with the index the ask needs: written with the row in the flush,
filled once for an old file by the writer thread a page at a time
(`_fillHeardBy`, `_fillRoomOf`), its index created last so that the index
being there says the list is whole, and the old path used until then. Read
the list on its index, then each row by its key (`_heardRows`,
`_roomOfRows`). Deletes are by key or key range, never `NOT IN` over the
table (app/docs/performance.md 8.50, the scan guard). `_roomOf(packet)` is
the one rule for a packet's chat room, read through the codec.

## A private key locked under a password (2026-12-25)

- `Nip49` (reticulum-dart `util/nostr_nip49.dart`): NIP-49, a NOSTR private key
  sealed under a password as `ncryptsec1...` (scrypt, XChaCha20-Poly1305).
  `seal`, `open` with a list of passwords to try, `spend` for an answer that
  takes as long with nothing to open. Slow by design: call it through
  `offThread`.
- `TermLine.askKey(label, keys)`: one key as an answer, without Enter, from inside
  a command. Null when the person leaves (0, q, Ctrl-C). What was typed before the
  question, or in the first 200 ms, is not taken. A wapp asks with `cli.next`
  (apps `sdk/wapp_cli.h`), `WappText._runs` keeps it going.
- `LoginFile`, `XprsLogin`, `TerminalLogins`: the key of a person, locked under a
  password they set in the app, as a published file that only chosen stations can
  begin to open (app `docs/plan-ssh.md` A3). `LoginWords.draw()` is a password of
  five simple words, for any place that needs one.
- `XprsPublisher.withDecoration`: what else is said again once a day.
  `XprsFileIndex.listeners`: every verified description of a file, as it comes.
- `TermShell.inked(text, ink)`: a line in the 256 colors, two hex digits for
  each character, folded like any other line. What a wapp prints with
  `cli.print` and `ink` comes through here, so a wapp can color and nothing
  else (no control characters pass).
- `TerminalPasswords` (`services/terminal/terminal_passwords.dart`): a password
  instead of the nsec at the terminal. The rule for a chosen password
  (`faultOf`), the key sealed under the password repeated a hidden number of
  times and locked again under a secret of the station, `unlock` with
  `GuessGate` (wrong tries counted per callsign and per address, kept across
  restarts). Reuse `GuessGate` and `faultOf` for any other password a person
  chooses.
- `TermShell.own` / `ownHelp`: commands of the host itself that work in every
  folder (`password`), beside those of the wapps. `TermLine.askSecret` asks for
  what must not be shown.
- `XprsPacket.maxReadBytes` (8 KB): the longest text any door reads as one
  packet (TCP, HTTP, a Reticulum link, LXMF, a radio frame). A new door that
  takes a packet from a stranger checks it before `XprsPacket.parse`.

## The `xprs` command: an SSH client of our own (core, 2026-12-27)

`xprs x1watt@xprs.chat` (app/docs/plan-ssh.md F). Reuse, do not write again:

- `SshPackets` / `SshKeys` (`services/station/ssh/ssh_packets.dart`): one
  SSH packet sealed and opened under AES-GCM, and the key material of an
  exchange. The server half and the client half both use it; a new cipher
  goes here once.
- `SshClient` (`ssh_client.dart`): the client half, pure like
  `SshConnection` (bytes in through `feed`, out through `send`). It asks its
  host through `SshClientAsk` (is this the station, as whom to log in once
  the station proved its key, the password, a line to show) and says how it went through `shellOpen` and
  `done`. `SshClientIo.connect` is its socket. A test of anything on the
  terminal door can use it in place of the OpenSSH program.
- `XprsTarget.parse` (`services/terminal/client/xprs_command.dart`): what
  `x1watt@host:2222`, `x1watt` or `xprs.chat` means; `KnownStations`: the
  accepted keys as text, with the callsigns agreed for a login with the
  identity of the computer, the file is the caller's; `LocalIdentities`: the
  profiles of the desktop program read from the text of `profiles.json`
  (`choose(name)`, `keyFile(id)`, `keyOf(text)`), for any program beside the
  app that acts as the person of this computer; `TypedLine`: a line typed
  key by key, backspace taking a whole character.
- `XprsCommand` (`xprs_command_io.dart`): the keyboard read in one place,
  questions and the session taking keys in turn; `dart:io` only.
- Candidate for reuse later: further channels beside the terminal (files,
  music) belong in `SshClient` and `SshConnection` as one generic stream
  kind, not one channel type per feature.

## A wapp in the terminal of the person's own computer (core, 2026-12-29)

- `WappShell` (`services/terminal/wapp_shell.dart`): the shell of one wapp with no
  station and nobody logged in: `start()` for a person, `once(line)` for a program that
  was started with one command, `failed` says whether that worked, `leave` is what `cd ..`
  out of it does. Any other wapp can be offered as `xprs <wapp>` this way.
- `TermShell.asks` is a prompt of its own, `byNumber` takes a typed number as the line of
  the list and never as the beginning of a name. `TermLine.hold(future)` waits inside a
  command and ends with Ctrl-C.
- `XprsTorrentKeeper` / `TalkEnd` (`terminal/client/torrent_keeper_io.dart`,
  `torrent_talk.dart`): one program in the background per person, started by the first
  command that needs it, JSON lines over a socket only this person can open, a lock that
  says when it is up and when it is going. The shape for anything else a command leaves
  running.
- `TorrentDesk` (`services/collections/torrent_desk_io.dart`): the torrents of a computer
  one line each, and what a person does with one, for any screen that is not the phone.
- `typedPath(typed, home:, cwd:)` (`util/typed_path.dart`): `~`, `..`, quotes and
  relative paths as people type them.
- `SshSession.own` / `shown(name)` and `SshClientAsk.own` (`services/station/ssh/`): a wapp
  that the program at the other end shows itself, in the middle of a session. Any wapp that
  belongs on a person's own computer can be handed over this way.
- `TorrentWindow` (`services/collections/torrent_window_io.dart`): the questions of the
  Torrents wapp answered for a visitor of a station, who may look and nothing else.
- `RnsTransport.greet(label)` (reticulum-dart): a client that comes in on a hub hears the
  hub's own announces at once.
- `RnsService.awaitUp(within)`: up now, or as soon as it is. A program that was just
  started and has no other lane waits for it before it asks anybody anything
  (`TorrentTracker.whenUp`).
- `FileTransferNode.requestPathNow` (reticulum-dart): the path of a file somebody waits
  for goes before those asked for in advance. Anything that opens a link because a person
  waits asks with `requestPath(dest, force: true)`; the overlay does not.
- `HubRedial(then:)` (`services/reticulum/hub_redial.dart`): a dropped hub is dialled again
  soon, then ever more slowly, and with `then` for as long as it is wanted. For a program that
  has no regular check of its own.
- `TorrentPrograms` (`terminal/client/torrent_programs_io.dart`): shows a file or plays an
  address with a program of the person at the terminal (Linux, macOS, Termux), says when there
  is no screen, and starts nothing that is itself a program.
- `TorrentStart` (same file): a program of this person started with the computer, before a
  login where the system allows it, and taken out again without a trace. The shape for
  anything else a person wants running on their computer without root.
- `TorrentDownload.door` / `TorrentDownloads.atDoor`: a file from one place only, which is
  asked with the key of the person here; resumed, checked by its hash, given to nobody.
- `XprsKeepFor.wantKey`: when somebody is allowed something they will ask for with a signature,
  their key is looked for at once. An ask of theirs that cannot be checked yet is not refused
  but left for its next repeat (`XprsHistoryServer`, as for a check-in).

## A terminal over any line (2026-12-27)

- **`DoorSeats`** (`services/terminal/door_connection.dart`): seats, a
  deadline for each step of coming in (`DoorStage`) and the idle end for one
  door, whatever carries it. A new way in calls
  `take(place, peer, send:, hangUp:)`, feeds the connection and says `lost`;
  `shared: true` for a place many people come from as one. It also limits how
  many may come (per place a minute, from everywhere a second) and sends the
  oldest connection that is not inside away when one more comes.
  Users: `DoorListener` (TCP), `TerminalRns` (Reticulum).
- **`DoorPenalties`** (same file, pure, the clock is given): how long a place
  that misbehaved is not let in. `note(place, DoorOffence, now)` adds seconds,
  `refusedFor(place, now)` says how long it is still refused; doubles for who
  comes back, 10 minutes at most, forgotten after an hour, bounded. `DoorSeats`
  leaves such a place a narrow way for a private key (`held` of the connection
  it makes): whoever holds somebody back leaves a way for who can prove
  themselves cheaply. Use it for
  any other door that strangers reach (a web form, an API), do not write a
  second one. A connection reports through the `blame` it is made with.
- **`SshLine`** (`station/ssh/ssh_client_io.dart`): what carries an
  `SshClient`. `SshClientIo.dial` is the socket, `XprsRnsLine.open` a
  Reticulum link found by a hub and a callsign.

## What happened to a person: `XprsNotices` (core, 2026-12-27)

`services/people/xprs_notices.dart`. Likes, answers and mentions of the callsigns the
host asks for (`wanted`), noted as they are heard, with a signature check; `of(call)` the
newest first, `add` for what the host saw itself (a place lost in a game), `seen` and
`setSeen` locked with the key of the person. `TerminalNotices`
(`services/terminal/terminal_notices.dart`) puts them together with the mail of somebody
logged in, groups them and says each in one sentence (`say`). A page or a bell elsewhere
uses these two, not a search of the archive.

`XprsPersonArchives.keep(rows, of:, only:, tier:)`: files what another station answered,
signed and not here yet, and says how much of it was new.

## A wapp of a station as a text screen, from any device (core, 2026-12-27)

A person plays a wapp on the main station from their own phone or desktop,
with the text and keys of the terminal, and without SSH: the visit the
device already has (StationVisits, `/xprs/api` over Reticulum), a session
proven by signature, and one route.

- `services/terminal/station_text.dart` `StationText`: the station end,
  behind `POST /api/text` (`WebChatApi.textScreen`, API-HTTP.md). One
  `TermShell` per visitor and wapp over an `XprsHome(only: wapp)`; a call
  may wait for news (no poll); idle screens close by a deadline each call
  pushes back.
- `XprsPerson.visitor(call, pubHex, kvLock:)`: somebody whose key is not
  here. `hasKey` is false; `post` hands what was asked to `onDevicePost`
  (their device says it through `XprsSend.post`, signed with their key:
  `StationTextClient.sayAsMe`), and refuses with a notice when no device is
  there. Use it for anything
  a proven visitor does on a station.
- `services/people/person_kv_lock.dart` `personKvLock(keyHex)`: the one
  lock of what a wapp keeps per person on a station; the device makes it and
  sends it in place of the key (the server's `PersonKv.lockOf` calls it).
- `services/terminal/station_text_client.dart` `StationTextClient`: the
  device end. `open(cols, rows)`, `type(keys)`, `size`, `close`; `onOut`,
  `onState` (`connecting`, `open`, `offline`, `refused`, `ended`). Tries
  again on `RnsService.uplinkUps` or a key, never on a clock. The main
  station is `PreferencesService.xprsMainStation`, else `kXprsPrimaryCallsign`.
  One wapp may be played elsewhere: `StationTextClient.stationOf(wapp)`, set with
  `choose(wapp, call)`, and `forget(wapp, call)` takes one off the list.
- Pages instead of text (2027-01-01): with `scenes: true` in the call
  (`StationTextClient(onScene:)`) a wapp that draws pages has its newest one in
  the answer, as `scene`. `TermShell.scene` takes it, `WappText` tells the wapp
  (`cli.scene`, apps/wapps.md 6.1). A tap is a typed line. What was tapped on a
  page whose session is gone is dropped, and the client types what the page
  named in `again` to be back there.
- `services/terminal/term_screen.dart` `TermScreen`: a pure model of what a
  terminal shows (rows, colours, cursor, scroll back) for a screen that
  draws the text itself. `write(text)`, `runsOf(row)`, `text`.

## Torrents: files by hash, from everybody who has them (2026-12-27)

XPRS says who has what; the bytes move over Reticulum, in pieces.

- `services/collections/torrent_downloads_io.dart`, `TorrentDownloads`: the
  one download queue. `add(x6:, name:, path:, shaHex:, size:, pieceList:,
  order:, now:)`, `pause`, `resume`, `remove`, `setOrder`, `changes`. Pieces
  from every holder at once to `<file>.part`, resumed after a break or a
  restart, served to others while the rest comes.
- `torrent_tracker.dart`, `TorrentTracker.holders(ref, found)`: asks the
  archives `q:have file:<hash>` and gives each holder they name; `reach`
  makes it a Reticulum identity; `tierOf` what it costs to ask it (mobile
  data and battery last).
- `torrent_part_io.dart`, `TorrentPart`: a partial file whose pieces are
  hashed and written on a worker, `<part>.have` appended four bytes a piece.
- `torrent_lists_io.dart`, `TorrentLists` / `PieceCutter`: the piece list
  (`.xpl`, XPRS.md 7.7.2) cut while a file is hashed.
- `XprsCollectionFollows.catalogNow`: the list of a torrent's files, read by
  the torrent's KEY as a file is by its hash; no question to its holder.
- reticulum-dart `files/piece_swarm.dart`, `PieceSwarm`: the scheduler alone
  (sources join and leave, tiers, `PieceOrder.any` / `.sequential` with
  `head`), tested without a network.
- `tool/scratch`-style bench: two seeders and a reader over a public hub is
  the only test that finds a hub dropping links; do not trust the LAN.

A station's address comes from its own fresh `t:result`, its signed `lx:` or
its stated `idtype:reticulum`, never from who handed its packet over: an
archive replays other people's packets unchanged.

## Direct lanes and STUN (2026-12-27)

- reticulum-dart `reticulum/direct_lanes.dart`, `DirectLanes`: a WebRTC data
  channel between two devices as a Reticulum interface; `offer` / `answer` /
  `accept` with one small signal each way over any link they already have.
  The file plane owns it, `RnsService.setDirectLanes` is the owner's switch,
  `FileDirect` tells the file node when it is worth it. Anything that moves much between two devices behind a
  hub can offer one the same way.
- `reticulum/stun_server_io.dart`, `StunServer.start(port)` and the pure
  `stunAnswer`: "from which address do you see me?", without a third party.

## File bytes off the main isolate (2026-12-28)

- reticulum-dart `files/file_plane.dart`, `FilePlane`: links that carry files,
  their encryption, pieces and hashes in the isolate `rns-files`. Use
  `FileTransferNode` as before (`fetch`, `readRange`, `pieceSwarm`,
  `deposit`); with its `plane` set nothing heavy runs here.
- `RnsTransportClient.attach(port)`: another isolate sends, asks for paths and
  registers interfaces at the same transport engine without passing main.
- `RnsCrypto.fullHashOf([a, b])`: SHA-256 over parts, nothing joined.

## A station without a screen, from Dart (2026-12-28)

- `terminal/client/xprs_torrents_io.dart`, `XprsTorrents._start`: the least it
  takes to run the engine in a command: `FileKeyValueStore`
  (`platform/file_key_value_store_io.dart`, settings in one JSON file, also
  for the server), `useStorageRoot(dir)`, a station identity, mesh, follows,
  shelf, hubs.
- `XprsCollectionShelf.answerTo((req) => shelf.browse(req, id, path))`: any of
  the calls of the shelf (written for wapps, answered by a request name) as a
  future; what went wrong is a `StateError` in words a person can read.
- `XprsCollectionShelf.listChanges`, `nameOf`, `sharedFrom(folder)`, `jobOf`.
- `TorrentWords.parse`: a torrent by address, callsign or link, with the place
  in it.
- `torrentAddressOf(key)`, `TorrentRef.address`, `parseTorrentRef(text)`
  (`collections/collection_ref.dart`): the address of a torrent, `X6` and the
  whole key. Never write or read one by hand, and never put a domain before
  one; `parseTorrentRef` finds it in a sentence and refuses a mistyped one.
  Nothing secret is ever part of one: who asks is known by their key.
- `TorrentFinder` (`collections/torrent_search_io.dart`): a search in two steps,
  the directory first (which archives answer for which torrents), then the
  fewest that cover them, each once; answers handed on as they come, `silent`
  names the ones that did not answer. By words, by a file hash, or `like:` and a
  `pictureHash` (`collections/torrent_picture.dart`). `TorrentDirectory` and
  `torrentCover` (`collections/torrent_directory.dart`) are the directory and the
  cover, pure.
- `TorrentTracker.known(archive, ref)`: did an announcement arrive. Anything
  said once to an archive and never acknowledged can be checked this way.
- `XprsFetch` asks an archive that said `429 busy` again by itself; a caller
  only awaits.

## Something waits for a path: ask first (2026-12-28)

`RnsService.pathTo` and `awaitReachable` ask before the paths nobody waits
for. Use them; `requestPath` stands at the end of a line that is minutes long
on a phone. What was said to a station with no path to it yet is said again on
`RnsService.peerLearned`.

## What came late (2026-12-28)

- `XprsArchive.cameLate(fromMs:, beforeMs:, types:)`: the packets written
  before a moment that reached this station after it, in the order they came
  (table `late`, filled at the flush). For anything that asks "what is new
  since my last look": a `since:` by the date of writing never names them.
  `XprsHistoryServer` adds them to a history answer (XPRS.md 11.2.1).

## Three archives and no server (2026-12-29)

`app/docs/plan-three-archives.md` is the design. Do not write a second one of any
of these; each takes its lanes and its store as functions, so it runs in a test
as in a station.

| piece | what it answers |
|---|---|
| `XprsCanonical.instance.archives` (`xprs/xprs_canonical.dart`) | whom to ask who holds a callsign, and to leave an account's record with: hub1, or before it whoever stands in while hub1 is gone. Never write `kXprsPrimaryCallsign` in a list of archives to ask |
| `xprsPrimaryCallsign`, `xprsSetPrimary` (`xprs/xprs_primary.dart`) | the canonical index this network goes by; a network of its own sets another (`index:` in the server config) |
| `XprsTriplicate` (`xprs/xprs_triplicate.dart`, station side `_io`) | the archives of the same people hand on what is new and compare per week; `of(call)` says where somebody's copies are and what each lacks |
| `XprsArchive.copiesOf`, `isCopied`, `copyKinds`, `namesUs`, `coHeldPeople` | what is compared, whether a declaration names this station, whose other archives it shares |
| `XprsArchiverChoice.noteVisit`, `reachOf`, `toMeasure` | whether an archive answered a visit; choose by that, not by being heard |
| `MeshService.threeArchives()` | this archive and two others, for somebody who chose none |
| `XprsHosting` (`xprs/xprs_hosting.dart`) | what this device hosts of whom it follows, who hosts a callsign at an archive (`hostsOf`), and private follows (`isPrivate`, `setPrivate`, `hides`) |
| `torrentHostPick`, `torrentHostRoom` (`collections/torrent_hosting.dart`) | which files of a torrent a follower takes: the rarest, up to its room. Pure |
| `XprsKeepFor` (`collections/xprs_keep_for.dart`) | whose torrents this device keeps whole, up to what size, and the answers to `cmd:put` for a collection |
| `RnsService.stationPathFailed` | a path that brought no link is forgotten and asked for again |

`XprsHistoryServer._cardOf`: the key and the Reticulum identity of a station as it
signed them, sent with every announcement in an answer about archives. A name
without them is a name nobody can call.

Every packet that cannot be read ends in `RnsService._onInbound`; a program built
on the core needs no error zone for them.

A bench of seven stations with no way out: `portal/test/interop_three_archives.py`,
with a server built with `-DXPRS_BENCH_FAST=true`.

## Who does not answer: LxmfAway (2026-12-31)

`services/reticulum/lxmf_away.dart`, used by `RnsService.sendLxmf` for every
address. Before sending something that nobody waits for (a copy, a statement) ask
`RnsService.instance.lxmfAnswers(destHex)`; when it says no, keep it and listen to
`RnsService.instance.lxmfBack`. A loop of its own per message or per service is the
fault this replaced. The class is pure and takes a clock, for other lanes.

## Torrents several people build (2027-01-01)

`services/collections/`:

- `TorrentChange` (`torrent_change.dart`, pure): files added, removed, moved, described, as
  text lines, checked when read. Any change to a torrent is one; do not write a list another
  way.
- `TorrentFold.noteFolder(db, id, ts, wrote:, first:, gone:)`: an entry of the history for what
  `addRefs` / `removeRefs` write, through their `note:`, in the same version.
- `TorrentFold.fold(book, changes, signKey:)`: puts changes into a list, with the rights of
  who made them, in one version; what was not applied and the steps that take it back come
  out. The same for the signed list and for a working copy (`signKey: ''`).
- `XprsCollectionBook.edit(signKey, fn)`: any edit of the tables of a list, signed as one
  version. `ask(sql)`: rows, or none when the list has no such table.
- `TorrentChanges.shown(path)`: the list to READ. A reader that opens `keepPath` itself
  misses what others changed and the owner has not signed.
- `TorrentLog.roleAt` / `people` / `takesFiles` / `fateOf`: who may do what, what became of
  something sent.
- `XprsCollectionShelf.freshen(x6)`: asks what others did, when somebody looks.
- `torrent_private_io.dart`, for anything several people share without an archive: who may
  enter is a signed table in the list itself, `_meet` hears and gives at the doors,
  `_giveAtDoors` hands over something new, `_mayEnter` decides. `CollectionDoor.provenKey`:
  the key somebody proved by knocking.
- `TorrentVault` (`torrent_vault_io.dart`): files by hash in ZX archives; `pack`, `bytes`,
  `saveTo`, `save`/`listOf`/`adopt` for one file, `roomAt(path)` the free room of a disk.
  The library picks the format by the ending of a name: a temporary name ends in `.zx`.
- The shelf deletes archives in its folder that nothing names: a new store there goes into
  `_stores`.

## Which device of a person is asked: StationWays (2027-01-02)

`services/reticulum/station_ways.dart`. A callsign is known by several Reticulum
identities (phone and desktop, installed again). `RnsService.stationRequests(call)` takes the
one a path leads to, and after `dropStationRequests(call, failed: true)` or
`askAnotherOf(call)` the next one. Whoever opens a link to a person goes through these, never
through the best-attested identity alone, and calls `stationPathFailed` when no link came up.

## A name for a call from the platform: StallWatch.nowIn (2026-12-31)

The first word a callback says of itself is what `perf: main isolate busy` and
`held` call it: `StallWatch.nowIn('the heartbeat')`. For entry points that come from
the platform (channels, streams), which have no place in the code to be named by.
