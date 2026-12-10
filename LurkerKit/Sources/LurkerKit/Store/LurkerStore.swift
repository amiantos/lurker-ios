// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Combine
import Foundation

/// How the live socket stands, for a connection state the user can actually see.
public enum SocketStatus: Equatable, Sendable {
    case connecting
    case connected
    case reconnecting
    /// The server and this build can't talk (#17). Nothing reconnects: every attempt would end
    /// the same way until the app or the server is updated.
    case incompatible(Incompatibility)

    /// Why the server and this build can't talk, when that's where things stand.
    public var incompatibility: Incompatibility? {
        if case .incompatible(let incompatibility) = self { return incompatibility }
        return nil
    }
}

/// A line the server refused, waiting for its composer — with the reply it went out as, if any.
public struct UnsentLine: Equatable, Sendable {
    public let text: String
    public let reply: PendingReply?
}

/// Immutable snapshot of everything the chat UI renders. The map keys are `BufferKey.id`.
public struct ChatState: Sendable {
    public var connection: SocketStatus = .connecting
    /// Whether the device has a network path at all, per the OS — fed in by the app
    /// (`ChatViewModel.setReachable`), the same way foreground/background is, so this
    /// package stays free of the `Network` framework (whose `NWPath` would also collide
    /// with our own `Network` model type).
    ///
    /// Deliberately separate from `connection`: they're two different truths. The socket
    /// only ever reports connecting/connected/reconnecting — it has no way to say "there
    /// is no internet" — so without this the indicator could never legitimately show red.
    public var reachable: Bool = true
    /// Whether this socket has delivered its `snapshot` yet.
    ///
    /// False from `socketOpen` until the burst's first frame lands. That's the window where
    /// `connection` already reads `.connected` but `peerPresence` and every network's state are
    /// still what they were before the drop, and `rowPresence` waits it out (#167). Not
    /// `burstActive`: that only turns on when the snapshot itself arrives.
    public var snapshotSinceOpen = false
    /// A socket is being opened and hasn't sent its first frame. ⚠ Needed beside `connection`: a
    /// forced reconnect (the foreground's stale-socket check) replaces the socket without the state
    /// ever leaving `.connected`, and the new one takes writes during its upgrade and loses them if
    /// the attempt fails. Read only by `socketWritable`, so the banner and title don't move; the
    /// client's own connect burst writes through regardless.
    public internal(set) var socketOpening = false

    /// Whether a write the user makes can reach the server now: the device has a path, our socket
    /// has opened, and it isn't being replaced. The one rule every user write asks (the client
    /// sweep's offline-writes batch), here and in `canWrite(networkId:)`.
    public var socketWritable: Bool { reachable && connection == .connected && !socketOpening }
    /// Highest persisted message id seen (excluding the system buffer, which has its own
    /// id space) — replayed as `?since=` on reconnect so the server ships only the gap.
    /// Populated now so #4 can resume without a store change.
    public var maxEventId: Int = 0
    public var networks: [Int: Network] = [:]
    public var buffers: [String: Buffer] = [:]
    /// Whether a full snapshot burst has finished this session — i.e. `buffers` is the
    /// server's whole answer rather than a prefix of it.
    ///
    /// The buffer list needs this to tell "still arriving" from "you genuinely have no
    /// buffers". Three plausible signals are all wrong, in ways that only show on some
    /// accounts:
    ///
    ///  - **`connection`** — the socket reports `.connected` *before* the burst is applied,
    ///    so it flashes the empty state in the gap. The same trap `BufferPlaceholder`
    ///    documents for the message list.
    ///  - **The `snapshot` frame** — not authoritative for buffer existence (see
    ///    `ServerFrame.snapshot`): its `channels` is empty for every network that isn't
    ///    currently connected, and DMs and `:server:` logs are never in it. A DM-only account,
    ///    or any launch while the networks are still connecting, would flash "no buffers".
    ///  - **Emptiness itself** — indistinguishable from the answer being empty.
    ///
    /// So it's latched on `backlog-complete`, the frame that exists to say the burst is done.
    ///
    /// Never cleared on a drop. A reconnect resends everything, but the roster we already have
    /// stays on screen while it does, so going back to "loading" would blank a list with
    /// perfectly good content in it. `reset()` builds a fresh `ChatState`, so sign-out clears it.
    public var backlogComplete = false
    public var messages: [String: [Message]] = [:]
    public var members: [String: [Member]] = [:]
    /// Each channel's modes, param values, creation time and topic setter (lurker#727), keyed
    /// like `members`. A side table rather than fields on `Buffer` because the backlog path
    /// replaces a buffer row wholesale, and this is state no backlog carries.
    ///
    /// ⚠⚠ Never holds the key — see `ChannelModeState`.
    public var channelModes: [String: ChannelModeState] = [:]
    /// Buffer favorites (the Friends/Contacts successor): one server-authoritative
    /// global ordered list spanning networks, seeded and corrected wholesale by
    /// `favorites-changed`. The UI splits it by kind — DMs → Friends, channels →
    /// Favorites.
    public var favorites: [FavoriteEntry] = []
    /// The user's custom categories (lurker#1531), in sidebar order: seeded and replaced whole
    /// by `categories-changed`. Empty on a server that predates them.
    public var categories: [BufferCategory] = []
    /// Whether this server has said anything about categories at all. An empty list alone
    /// can't tell "none yet" from a server that predates them, where a New Category… item
    /// would be a tap that does nothing.
    public var categoriesKnown = false
    /// The built-in sections that are folded to their header (`categories-changed`'s
    /// `sections`).
    public var foldedSections: Set<SidebarSection> = []
    /// The networks folded to their header (lurker#1432): the snapshot's `collapsed`, then
    /// `network-collapsed-changed`. A set and not a field on `Network`, whose rows the roster
    /// merge rewrites.
    public var foldedNetworks: Set<Int> = []
    /// Whether this server folds networks at all: it has stated a fold, in a snapshot or a
    /// frame. One that predates it would refuse the verb and never keep the fold.
    public var networkFoldKnown = false
    /// Saved-message ids — what the bookmark toggle reads. **Read through
    /// `isBookmarked(_:)`.**
    ///
    /// A cache of what this session has *seen*, not a mirror of what the account owns. There
    /// is deliberately no bookmark snapshot in the connect burst: the server used to send
    /// every saved id on every connect, which is the one piece of connect state that grows
    /// without bound over an account's life. Instead each message row carries its own
    /// `bookmarked` flag, so this fills in from the pages the client was going to render
    /// anyway, and an id that isn't here is simply one whose line isn't loaded.
    ///
    /// That's sound because the only question ever asked of it is "is the line the user is
    /// looking at saved?" — and a line being looked at is a line that was loaded. The full
    /// Bookmarks list comes from `GET /api/bookmarks`, not from here.
    ///
    /// A page is authoritative for the rows it CONTAINS, in both directions — an unflagged
    /// row means unsaved — but says nothing about the rows it doesn't. Silence about an id is
    /// not an unsave. See `noteBookmarks(in:networkId:)`.
    ///
    /// The other way in is `noteBookmarked(ids:)`, for the `GET /api/bookmarks` feed, whose
    /// rows carry no flag because every one of them is saved by definition.
    ///
    /// Ids are `messages` table ids. System-buffer lines have a *separate* id sequence that
    /// overlaps this one, but they can't be bookmarked at all (the server's ownership check
    /// joins through networks, which they have none of) — so nothing ever puts one in here,
    /// and `MessageActions` never asks about one.
    public var bookmarkedIds: Set<Int> = []
    /// The IRCv3 reactions standing on each line we've seen, by message id (iOS #183). **Read
    /// through `reactionGroups(for:)`.**
    ///
    /// Beside the message rows rather than on them for the reason `bookmarkedIds` is: rows are
    /// never patched in place, and a side map survives slices being swapped wholesale. Fed the
    /// same two ways — each row that arrives is authoritative for itself (no `reactions` = none
    /// stand on it now), and a live `reaction` frame adds or removes one. A cache of what this
    /// session has SEEN; an id with no entry has no reactions as far as any loaded line goes.
    ///
    /// Network lines only. System-buffer rows have an id sequence of their own that overlaps
    /// this one, so they never touch it. And only lines a buffer HOLDS: a `reaction` frame for a
    /// line nobody loaded is dropped — the row brings its reactions with it when it's fetched —
    /// so the map is bounded by what's loaded, and `dropBuffer` can free a buffer's share.
    public var reactions: [Int: [MessageReaction]] = [:]
    /// Bumped per buffer (`BufferKey.id`) whenever the reactions on its lines change. A chat
    /// screen compares its own buffer's entry — one integer — so a reaction elsewhere doesn't
    /// redraw it, and the gate that runs on every frame stays cheap.
    public internal(set) var reactionsRevisions: [String: Int] = [:]
    /// The lines we've seen that were deleted, by message id (lurker#1013). **Read through
    /// `redaction(for:)`**, or draw after `Redactions.presenting`.
    ///
    /// Beside the rows for the reason `reactions` is, and fed the same two ways: a row that arrives
    /// deleted marks itself, and a live `message-redacted` frame marks one. Network lines only.
    /// A deletion is for good, so a mark is never taken back — not by a stale page that read the
    /// line before its REDACT landed (the web's overlay would; this one keeps the stronger rule).
    /// Unlike `reactions`, a frame for a line no buffer holds is kept: the feeds (bookmarks,
    /// activity, search) show lines outside any buffer and draw from here too, and `dropBuffer`
    /// leaves them be for the same reason. Bounded by how many lines get deleted, which is few.
    /// A change to a held line bumps its buffer's `reactionsRevisions` entry: the deletion takes
    /// the line's reactions down with it, and the screen's redraw gate already watches that
    /// integer — and compares this map too, for a quote whose parent isn't held.
    public var redactions: [Int: Redaction] = [:]
    /// Peer presence keyed `networkId → lowercased nick → state`. Mirrors the server's
    /// MONITOR-fed presence: seeded from each network snapshot's `peerPresence` blob and
    /// patched by live `peer-presence` events. Read through `presence(networkId:nick:)`,
    /// which layers the network's own connection state on top.
    public var peerPresence: [Int: [String: PresenceState]] = [:]
    /// Peers with a live DCC chat session, keyed `networkId → display nicks` (lurker#270). Read
    /// through `isDccChatLive`.
    ///
    /// ⚠ Independent of the network's state, which is the reverse of a DM: a DCC chat is a
    /// socket the server holds straight to the peer, so it keeps working while the IRC link is
    /// down — and a snapshot lists a disconnected network's chats for that reason. Seeded by
    /// every snapshot, patched by `dcc-chat-state`.
    public var dccChats: [Int: [String]] = [:]
    /// DCC chat offers made to us and not yet answered, oldest first (lurker#270).
    ///
    /// Retired by `dcc-chat-offer-closed`, and reconciled against every snapshot's
    /// `dccChatOffers` too, because that event is exactly the kind a phone misses: its socket
    /// sleeps in the background. An offer that is gone but still here would leave the app asking
    /// about it, and accepting then sends the peer a FRESH offer instead — a different act from
    /// the one the question named.
    public var dccChatOffers: [DccChatOffer] = []
    /// The last id minted for a `DccChatOffer` — see its `id`.
    var lastDccChatOfferId = 0
    /// Pinned buffer targets per network, in the user's own order (`pins-changed`).
    ///
    /// A list the user arranged on the web and this app only renders — so it's held verbatim
    /// rather than folded into the buffers themselves. Ordered, and a superset of what can be
    /// shown: a pin row outlives its buffer being parted or closed.
    public var pinned: [Int: [String]] = [:]
    /// Who is composing, keyed `BufferKey.id → lowercased nick → entry`.
    ///
    /// Purely ephemeral — there is no snapshot for it, so this starts empty on every connect
    /// and is fed entirely by live `typing` frames.
    ///
    /// **Read through `typists(in:now:)`, never directly.** An entry is removed only by an
    /// event — a `done`/unrecognized state, a message from that nick, the buffer closing, the
    /// socket dropping. Nothing prunes on a clock, so a lapsed entry stays in this map until
    /// one of those happens; `typists` filters it out of the answer rather than deleting it.
    /// Reading the map raw therefore reports people who stopped typing minutes ago.
    ///
    /// The residue is bounded and small — one entry per nick who typed here and then went
    /// quiet without sending anything — so it's left to be cleaned up by the events above
    /// rather than by a sweep that would only exist to tidy a map nobody reads directly.
    public var typing: [String: [String: TypingEntry]] = [:]
    /// Who has spoken in each buffer and when, keyed `BufferKey.id`. Seeded from the server's
    /// `speakers` list on `backlog`/`history` and kept current from live traffic — see
    /// `SpeakerMap`. Drives the `.smart` event tier (#63) and consolidation's name ranking.
    public var speakers: [String: SpeakerMap] = [:]
    /// Whether the roster is settled: a burst has completed and none is in flight, so
    /// `buffers` is the server's whole answer *right now* and a missing key is proof the
    /// buffer isn't open.
    ///
    /// `backlogComplete` alone isn't that proof — it latches for the session, so it stays
    /// true while a *later* burst (a reconnect, an in-band resync) is still arriving and
    /// `buffers` is mid-rebuild. Reading absence during that window would condemn buffers
    /// whose frames simply hadn't landed yet. Both conditions together are what §4.3's
    /// "absence is proof" actually licenses.
    public var rosterSettled: Bool { backlogComplete && !burstActive }
    /// Bumped once per snapshot burst. The identity of "everything the server has told us
    /// so far" — a change means it started over.
    ///
    /// This is what one-shot-per-connection requests must key off, NOT `connection`.
    /// `connection` looks like the obvious signal and isn't: `handleClose` drops a close
    /// callback that arrives after the socket has already been replaced (correct — a stale
    /// close must not clobber its live replacement), so a socket can die and be replaced
    /// with `connection` never leaving `.connected`. A request written to the dead socket
    /// is then lost with no observable state change, and anything that latched "I already
    /// asked" waits forever for a reply that cannot come.
    ///
    /// A burst, by contrast, is unmissable: every reconnect produces one, and it is the
    /// server saying "here is everything again", which is exactly the moment a pending
    /// request from the previous socket becomes void.
    public internal(set) var burstGeneration = 0
    /// Live events that arrived while a buffer was detached (#42), keyed like `messages` —
    /// kept aside instead of being appended, and merged back in when it re-attaches.
    ///
    /// A detached buffer can't take a live event into its log: the slice sits far below the
    /// tail, so appending would splice a hole. But *dropping* it loses the message outright,
    /// because the re-attach fetch was built by the server BEFORE the event existed — a hole
    /// the client can never notice and nothing ever refetches. That's the real cost, and it
    /// isn't a rare race: walking a detached slice forward (#45) fires an `after` page per
    /// screenful, and everything said during the last of those round trips falls in it.
    ///
    /// Capped per buffer at `heldLiveCap`, oldest dropped first. Trimming from the OLD edge is
    /// what makes the cap safe: the re-attach keeps only the held events newer than the slice
    /// it fetched, and that slice is itself the newest few hundred rows — so anything the trim
    /// discards is either already in the fetch or older than it, never the gap above it.
    var heldLive: [String: [Message]] = [:]

    /// Buffer keys the server has named in the snapshot burst currently in flight, so
    /// `backlog-complete` can prune the ones it *didn't* — see `pruneToBurst`.
    var burstSeen: Set<String> = []
    /// bufferId → storage key (`BufferKey.id`). Maintained by every path that
    /// writes a `buffers` row with a known id; consumed by rename-following.
    public internal(set) var keysById: [Int: String] = [:]
    /// Whether a snapshot burst is in flight (a `snapshot` frame arrived, its terminal
    /// `backlog-complete` hasn't). Guards the prune: a stray `backlog-complete` with no
    /// burst behind it must not be read as "the server listed nothing", which would wipe
    /// the roster.
    var burstActive = false
    /// The account's ignore rules (lurker #301). Seeded by the connect `snapshot` — global
    /// rules from the frame, per-network ones from each network blob — and replaced a bucket
    /// at a time by `ignore-list-updated`.
    ///
    /// Server-authoritative and read-only here: rules are authored on the web and fanned to
    /// every device, so what this holds is the same set the server itself matched against
    /// when it stamped the messages now on screen. Filtering happens at *render* time
    /// (`ChatViewController.apply`, the member list, the feeds) rather than on the way into
    /// this store, so a rule arriving mid-session re-filters the backlog already held — and
    /// a rule going away brings those lines straight back with no refetch.
    public var ignores: IgnoreSet = .empty
    /// The account's relay-bot marks (#277). Seeded by the connect `snapshot` — one list per
    /// network blob — and patched a nick at a time by `relay-bot-updated`.
    ///
    /// Server-authoritative and fanned to every device, like `ignores` above, and applied at the
    /// same place for the same reason: `ChatViewController.apply` re-attributes at *render* time,
    /// so marking a bot re-labels the backlog already held and unmarking hands it straight back.
    public var relayBots: RelayBotSet = .empty
    /// The account's notes about nicks (#12). Seeded by the connect `snapshot` — one list per
    /// network blob — and patched a nick at a time by `nick-note-updated`, exactly like
    /// `relayBots` above and for the same reason: both are user-authored, server-stored, and
    /// fanned to every device.
    public var nickNotes: NickNoteSet = .empty
    /// The channels whose `notify_always` flag is on, as `BufferKey.id`s (lurker#359, Mobile
    /// lurker#1087) — "All messages" on the notification ladder. Seeded by the connect
    /// `snapshot`, one map per network blob, and patched a channel at a time by
    /// `channel-notify-changed`.
    ///
    /// Only the channels that have it: absent is off, which mirrors the server deleting the row
    /// when the flag is cleared. Keyed by buffer key so a target is compared the way every other
    /// per-buffer map here compares it. It is moved by a rename and gone with its network, but
    /// a closed buffer KEEPS it: the server does, so a rejoined channel still reads right.
    ///
    /// Server-authoritative: picking a rung *asks*, and this changes when the echo lands.
    /// **Read through `notifiesAlways(networkId:target:)`.**
    public internal(set) var notifyAlways: Set<String> = []
    /// Every nick's IRCv3 metadata the server holds (lurker#607, Mobile lurker#1203): display
    /// names, avatars, pronouns, homepage, status. Seeded by the connect `snapshot` — one map per
    /// network blob — and patched a nick at a time by `user-metadata`, like `relayBots` above.
    /// Server-authoritative; read through `metadata(networkId:nick:)` and
    /// `displayName(networkId:nick:)`, which applies the setting.
    public var userMetadata: UserMetadataSet = .empty
    /// Cached WHOIS replies, `networkId → folded nick → reply` (#12).
    ///
    /// ⚠ Volatile by nature and deliberately not persisted: who is on a network, idle for how
    /// long and in which channels is stale within minutes, and a stale answer presented as a
    /// current one is worse than none. It survives a reconnect within a session (matching the
    /// web) because the screen re-asks on every open anyway — the cache exists to render
    /// something *immediately* while that round trip is out, not to save the round trip.
    public var whois: [Int: [String: WhoisResult]] = [:]
    /// The lookups currently out, as `networkId::folded nick`.
    ///
    /// ⚠⚠ **"A lookup is in flight", not "we asked once."** Three rules, each of which was a
    /// shipped bug on the web (lurker#818) before it was a rule:
    ///
    /// 1. Freed when the lookup answers — **including a `not_found`, which IS an answer**.
    ///    Leaving it claimed is what made a failed lookup un-retryable for the session.
    /// 2. Claimed only when the WHOIS actually left the socket. A slot held for a request that
    ///    never went out wedges identically: no reply is coming to free it.
    /// 3. Readable per (network, nick), so a screen can demote a **cached miss** back to
    ///    "waiting" while a refresh is out — otherwise reopening a profile seconds after that
    ///    nick connected asserts they aren't on the network for a whole round trip.
    ///
    /// A `Set` rather than the web's single slot: this app pushes profiles onto a navigation
    /// stack, so two can be waiting at once.
    public var whoisPending: Set<String> = []
    /// The user's server-side settings (#65). Seeded by `/api/settings/bootstrap` and patched
    /// by live `settings` frames, so a change made on the web takes effect here without a
    /// relaunch. Read through `settings.effective(_:)` / its typed helpers — never `values`.
    public var settings = Settings()
    /// The largest **file** this account may send, as the server last advertised it
    /// (lurker#627, iOS #149). Seeded by the `snapshot` frame and refreshed on every
    /// reconnect; re-sent on a `settings` frame when the user changes their own cap.
    ///
    /// ⚠⚠ nil is **"the server hasn't said"**, never "no cap" and never zero. A self-hosted
    /// instance can legitimately be older than the app, and reading its silence as a number
    /// would be exactly the hardcoded guess this replaced. Resolve it through
    /// `Uploads.compressionTarget(advertised:)`, which is where the pre-snapshot fallback
    /// lives, rather than unwrapping it at a call site.
    ///
    /// ⚠ It is a FILE cap: the multipart envelope is already subtracted server-side, so size
    /// the file to exactly this and don't budget for the boundaries again.
    public var maxUploadBytes: Int?
    /// The longest edge, in pixels, the server keeps of a static image (lurker#872, #155) —
    /// the number to shrink a photo to before uploading it. Carried exactly like
    /// `maxUploadBytes`: seeded by the snapshot, patched by a `settings` frame that touched it.
    ///
    /// ⚠⚠ nil is **"the server hasn't said"**, and then images go up as they always did. There
    /// is no fallback dimension: a guessed 2048 would shrink photos on an instance that keeps
    /// 4096, and that loss is the user's, invisibly. Read it through `ImageShrink.plan`.
    public var maxStaticImageDimension: Int?
    public var error: String?
    /// Text the server refused to send, waiting for the buffer it was TYPED IN. Keyed by
    /// `BufferKey.id`.
    ///
    /// ⚠⚠ Held rather than handed straight to the composer, because the composer that should
    /// get it may not be on screen. `/msg bob hi` activates the DM before the ACK lands, so the
    /// failure belongs to a buffer the user has already navigated away from — writing it into
    /// whatever composer is in front of them would strand the line in the wrong conversation.
    /// The web hits this too and documents it on `restoreFailedSend`.
    ///
    /// Drained by `takeUnsent(_:)` when that buffer next has a composer to put it in.
    public var unsent: [String: [UnsentLine]] = [:]
    /// Each buffer's composer draft as the server holds it (iOS #188), by `BufferKey.id` —
    /// seeded by `draft-snapshot`, patched by `draft-updated`, and written by this device's own
    /// flushes. Sparse: an empty draft has no entry, so a key here is a buffer with a draft.
    /// **Read through `hasDraft(_:)`** for the list's pencil.
    ///
    /// Not what the composer reads while you type: an edit lives in the view model until it is
    /// flushed (`ChatViewModel.draft(for:)`), so a keystroke doesn't publish a whole `ChatState`
    /// to every screen. Kept apart from `buffers` too — a draft can arrive for a buffer whose
    /// row the burst hasn't delivered yet.
    public var drafts: [String: ComposerDraft] = [:]

    public init() {}

    /// Whether this buffer has a draft waiting — the buffer list's pencil.
    public func hasDraft(_ key: BufferKey) -> Bool { drafts[key.id] != nil }

    /// Fold a `draft-snapshot`: the server's whole answer, except for the buffers in `keeping`,
    /// where this device holds something newer (an unflushed edit, or a composition) and its own
    /// copy stays — one the server didn't list included, since it may never have heard of it.
    mutating func seedDrafts(_ entries: [DraftEntry], keeping: Set<String> = []) {
        var next: [String: ComposerDraft] = [:]
        for entry in entries {
            let id = entry.key.id
            guard !keeping.contains(id) else { continue }
            let draft = resolvedDraft(entry, reply: entry.reply)
            if !draft.isEmpty { next[id] = draft }
        }
        for id in keeping { next[id] = drafts[id] }
        drafts = next
    }

    /// Fold a `draft-updated`. A frame with no `reply` key keeps the reply we hold.
    mutating func applyDraftUpdate(_ entry: DraftEntry) {
        let id = entry.key.id
        var draft = resolvedDraft(entry, reply: entry.reply)
        if !entry.carriesReply { draft.reply = drafts[id]?.reply }
        drafts[id] = draft.isEmpty ? nil : draft
    }

    /// An entry as the composer holds it: the reply named as the timeline quotes its line.
    private func resolvedDraft(_ entry: DraftEntry, reply: DraftReply?) -> ComposerDraft {
        ComposerDraft(
            body: entry.body,
            reply: Drafts.pendingReply(
                from: reply,
                networkId: entry.networkId,
                target: entry.target,
                ignores: ignores,
                relayBots: relayBots,
                ownNick: networks[entry.networkId]?.nick
            )
        )
    }

    /// Forget a buffer completely — the row and everything keyed to it.
    ///
    /// "Closed is absent" (lurker `CLIENT_PROTOCOL.md` §9.1): the server keeps the history,
    /// so a reopen restores it in full and there is nothing here worth preserving. Clearing
    /// `members`/`typing` alongside the messages is what stops a reopened buffer inheriting a
    /// nicklist or a "still typing…" line from before the close.
    ///
    /// `speakers` goes with them, for the same reason: the reopen's hydrate carries a fresh
    /// server list, and a stale one would decide which of the new backlog's events render.
    ///
    /// `peerPresence` is deliberately untouched — it's keyed by network+nick rather than by
    /// buffer, and that nick may still be visible in channels we're in.
    ///
    /// The one shared definition of "drop it", used by all three paths that need it: this
    /// device closing a buffer (`removeBuffer`), the server saying another device did
    /// (`buffer-closed`), and reconciling a burst that no longer lists it (`pruneToBurst`).
    mutating func dropBuffer(_ key: String) {
        if let id = buffers[key]?.bufferId, keysById[id] == key { keysById[id] = nil }
        // The reactions on its lines go with them: a reopen's rows carry their own again. Network
        // buffers only — system-buffer ids are another sequence, and would free network lines'.
        // ⚠ Asked before the row goes, which is what says which kind this is.
        // ⚠ Not the marks in `redactions`: a feed open on one of these lines still draws from them,
        // and the map is bounded by deletions, not by what's loaded.
        if buffers[key]?.networkId != nil {
            for message in messages[key] ?? [] { reactions.removeValue(forKey: message.id) }
        }
        reactionsRevisions[key] = nil
        buffers[key] = nil
        messages[key] = nil
        members[key] = nil
        channelModes[key] = nil
        typing[key] = nil
        speakers[key] = nil
        heldLive[key] = nil
        // ⚠ A refused line held for this buffer goes with it. Closing is deliberate, and text
        // keyed to a buffer that is no longer on the list would resurface without warning
        // whenever it was reopened. The cost is real — it is the user's own writing — but a
        // buffer they closed is not where they are looking for it.
        unsent[key] = nil
        // The draft too: the server deletes its row on a close.
        drafts[key] = nil
        // ⚠ Not its "All messages" flag. The server keeps that row when a channel is closed and
        // reads it again on a rejoin, so dropping it here would show "Highlights only" on a
        // channel that still notifies on every message, with no step that could turn it off.
        // A snapshot replaces the set whole, which is what retires a flag the server dropped.
    }

    /// Forget a network and everything under it — the local half of a delete, whether it
    /// happened here or on another client.
    ///
    /// Its buffers go with it: server-side the delete cascades, and a buffer whose network no
    /// longer exists has no section to sit under, no connection to send to, and no way to be
    /// closed. Everything else keyed by network id goes too, so a later network reusing the
    /// id — ids are per-instance and a fresh row gets a fresh one, but this costs nothing —
    /// cannot inherit the old one's presence.
    mutating func dropNetwork(_ id: Int) {
        for key in buffers.values.filter({ $0.networkId == id }).map(\.key.id) { dropBuffer(key) }
        networks[id] = nil
        peerPresence[id] = nil
        pinned[id] = nil
        foldedNetworks.remove(id)
        nickNotes = nickNotes.removing(networkId: id)
        userMetadata = userMetadata.removing(networkId: id)
        whois[id] = nil
        // Nothing is coming back to free these: the connection they were asked over is gone.
        // Left behind, they'd be a permanent "waiting for whois reply…" on every nick that had
        // a lookup out at the moment the network was deleted — and, if the id were reused, on
        // whoever now answers to those nicks.
        whoisPending = whoisPending.filter { !$0.hasPrefix("\(id)::") }
        // A deleted network's chats end with it (the server closes them first), and an offer on
        // it can no longer be answered — left here, the app would go on asking about one.
        dccChats[id] = nil
        dccChatOffers.removeAll { $0.networkId == id }
        // Drafts are kept apart from `buffers`, so the loop above misses one whose row we never
        // held.
        drafts = drafts.filter { !$0.key.hasPrefix("\(id)::") }
        // Likewise the notify flags: the loop above only reaches a channel whose row we hold.
        notifyAlways = notifyAlways.filter { !$0.hasPrefix("\(id)::") }
    }

    /// Move everything keyed by `from` onto `to` — the rename mirror of
    /// `dropBuffer`'s map set, plus `burstSeen` (a rename landing mid-burst
    /// must not let the closing prune delete the survivor) and the id index.
    /// The `to` slots are overwritten: the only caller (the `bufferRenamed`
    /// reduce) drops the absorbed side first on a merge, so a collision here
    /// means stale local state losing to the surviving buffer, which is right.
    mutating func rekeyBuffer(from: String, to: String, newTarget: String) {
        guard let buf = buffers[from] else { return }
        let renamed = buf.renamed(to: newTarget)
        // Casing-only rename: same storage key (BufferKey folds case), so nothing
        // moves — but the display name still changed, and it's the whole frame.
        if from == to {
            buffers[to] = renamed
            return
        }
        buffers[from] = nil
        buffers[to] = renamed
        messages[to] = messages[from]
        messages[from] = nil
        members[to] = members[from]
        members[from] = nil
        channelModes[to] = channelModes[from]
        channelModes[from] = nil
        typing[to] = typing[from]
        typing[from] = nil
        speakers[to] = speakers[from]
        speakers[from] = nil
        heldLive[to] = heldLive[from]
        heldLive[from] = nil
        // ⚠ Moved, not dropped. Left under the dead key this is unreachable forever — nothing
        // ever reads that id again — and the user's refused line is gone with no way to notice.
        // Same class as the in-flight page flags `ChatViewModel` rekeys for the same reason.
        unsent[to] = unsent[from]
        unsent[from] = nil
        // The draft follows its buffer. On a merge the absorbed side was dropped first, so this
        // is the survivor's — what the server keeps too, with a `draft-updated` behind the
        // rename if that changed anything.
        drafts[to] = drafts[from]
        drafts[from] = nil
        // Moved with its lines, so a renamed DM's chips still redraw when a reaction lands.
        reactionsRevisions[to] = reactionsRevisions[from]
        reactionsRevisions[from] = nil
        // The flag follows its buffer. A set, so landing on a destination that already has it
        // is the web's "destination wins" with nothing to choose between.
        if notifyAlways.remove(from) != nil { notifyAlways.insert(to) }
        if burstSeen.remove(from) != nil { burstSeen.insert(to) }
        if let id = renamed.bufferId { keysById[id] = to }
    }

    /// Merge a frame's `speakers` list into this buffer's map.
    ///
    /// Always a merge, never a replace. Everything already in the map either came from an
    /// earlier server list or from a live message this client watched arrive, and a later query
    /// returning fewer rows retracts neither — the server's list was computed when it built the
    /// frame, so on a `history` reply (fetched while the buffer is open) a replace would roll
    /// back speech from the conversation currently on screen. The web merges for the same reason.
    ///
    /// Which makes a nil list and an empty one both no-ops here, and that's fine: nil is a frame
    /// that never mentioned speakers (a shell, or a server too old to send them) and empty is a
    /// buffer nobody has spoken in, and neither is grounds for forgetting anything.
    mutating func seedSpeakers(_ list: [Speaker]?, forKey key: String) {
        guard let list, !list.isEmpty else { return }
        var map = speakers[key] ?? SpeakerMap()
        map.seed(list)
        speakers[key] = map
    }

    /// Learn (or confirm) a buffer's stable id → storage-key mapping. The
    /// index is what lets a rename be followed by a screen that only knows
    /// the id it was opened with.
    mutating func indexBufferId(_ buffer: Buffer, key: String) {
        guard let id = buffer.bufferId else { return }
        keysById[id] = key
    }

    /// Drop every buffer the just-finished snapshot burst didn't mention.
    ///
    /// The burst enumerates exactly the user's OPEN buffers — the server skips closed rows
    /// when building it (`wsHub.ts:651`) — so after `backlog-complete`, a buffer we hold that
    /// got no frame is one the server no longer considers open. That is the *only* way we
    /// learn about a close that happened while this device wasn't listening, and on a phone
    /// that's the common case: `buffer-closed` is fanned out to connected sockets only, and
    /// reconnect is a `?since=` gap-fill that replays messages, not buffer lifecycle. Without
    /// this, closing a buffer on the web while the phone is backgrounded left the row on the
    /// phone until the app was relaunched.
    ///
    /// Safe because it drops only what's in memory. §4.3's warning — "don't purge local
    /// history, drafts, or a saved read position on the strength of a missing frame" — is
    /// about *persisted* state, of which this client has none per buffer: messages are a
    /// cache refetched on open, and read state is server-owned. Rendering the buffer as
    /// absent is exactly what a missing frame licenses.
    mutating func pruneToBurst() {
        guard burstActive else { return }
        // Collected before mutating: `buffers` is being written in the loop below.
        let doomed = buffers.keys.filter { !burstSeen.contains($0) }
        for key in doomed { dropBuffer(key) }
        burstActive = false
        burstSeen = []
    }

    /// Whether `message` is a persisted line this buffer already holds — a backlog/live overlap,
    /// which a live frame must not append twice, or alert about twice. Held lines count: a
    /// detached buffer keeps live ones in `heldLive` rather than `messages`. Id 0 is ephemeral
    /// and never a repeat.
    func alreadyHolds(_ message: Message, key: String) -> Bool {
        guard message.id != 0 else { return false }
        return messages[key]?.contains { $0.id == message.id } == true
            || heldLive[key]?.contains { $0.id == message.id } == true
    }

    /// What the app-icon badge should read: unread highlights across every buffer (#490).
    ///
    /// Mirrors the server's `computeTotalHighlights`, which is what it stamps on each push
    /// — so the number the icon shows while the app is closed and the number it shows once
    /// it reopens come from the same definition rather than drifting apart. Per-buffer
    /// counts are server-authoritative, so this is a sum, never a local tally.
    ///
    /// It has to exist client-side at all because a push only ever REVISES the badge: iOS
    /// applies `aps.badge` and then nothing touches it again, so reading your messages
    /// would leave the icon stuck on whatever the last notification claimed until another
    /// one happened to arrive.
    public var totalHighlights: Int {
        buffers.values.reduce(0) { $0 + $1.highlights }
    }

    /// The buffer for `key`, synthesizing an empty one when the store has no row yet.
    ///
    /// Every screen that navigates somewhere by *key* rather than by a buffer in hand needs
    /// this: a launch restoring where you left off, a notification tap, a highlight tap, a
    /// channel you just asked to join. In all four the row may legitimately not exist yet —
    /// a push can beat its own backlog frame, a join's row arrives with `channel-joined` —
    /// and the screen's `hydrateIfNeeded` fills it in once it does.
    ///
    /// It lives here because the four call sites had each written the synthesis out and one
    /// had already drifted from `BufferKind.of`'s classification. One classifier
    /// (`ChannelName.isChannelTarget`, matching the server) — a site that guesses a kind
    /// gives its screen a member list and nick coloring the store row disagrees with.
    public func buffer(for key: BufferKey) -> Buffer {
        buffers[key.id]
            ?? Buffer(
                networkId: key.networkId,
                target: key.target,
                kind: BufferKind.of(networkId: key.networkId, target: key.target)
            )
    }

    /// Whether `key` is a channel we hold a row for and aren't in: parted, kicked, refused on
    /// rejoin, or on a network whose connection dropped (lurker#915 parts every channel then).
    ///
    /// ⚠ Asks the stored row, never `buffer(for:)`. That synthesizes a buffer whose `joined` is
    /// the initializer's `false` for any key the store hasn't materialized — a default, not a
    /// statement — and a favorite's chip reading it would dim a channel nobody said we'd left.
    /// DMs have no membership to lose, whatever their flag says.
    public func isParted(_ key: BufferKey) -> Bool {
        guard let buffer = buffers[key.id] else { return false }
        return buffer.kind == .channel && !buffer.joined
    }

    /// The status of a watched (network, nick), disconnected-aware — what a profile reads, and
    /// what `rowPresence` builds on. Mirrors the web client's `peerFor` + `deriveState`, plus a
    /// check the web doesn't need (its socket state drives the same store):
    ///  - if THIS client can't reach the server — no device network path, or a socket that
    ///    isn't up (connecting/reconnecting) — every cached row is stale, because presence only
    ///    ever arrives over a live socket. Report `offline` rather than a green dot over a dead
    ///    link; a stale snapshot can otherwise leave `Network.state` reading `.connected`.
    ///    ⚠ `ProfileStatus` depends on it being `offline`: it falls back to a cached WHOIS reply
    ///    whenever this says `unknown`, and that reply outlives the socket, so `unknown` here
    ///    would show a stale "Online" and offer Send DM while disconnected;
    ///  - a network we hold but that isn't connected reads `offline` (its cached presence
    ///    rows are stale, and a peer on a network we've dropped is unreachable from here);
    ///  - a connected network with no row for the nick reads `unknown` ("potentially online",
    ///    the no-MONITOR case), as does a network we've never heard of;
    ///  - otherwise the stored state maps through: `online`/`back` → online, `away`, `offline`.
    /// The setting that shows display names (lurker#607). Default on.
    public static let displayNamesKey = "look.nick.display_names"

    /// `nick`'s metadata record on `networkId`, raw — what the profile sheet reads, setting or
    /// not: a user's pronouns are theirs whether or not we rename them in the list.
    public func metadata(networkId: Int?, nick: String?) -> UserMetadata? {
        userMetadata.record(networkId: networkId, nick: nick)
    }

    /// The name to show for `nick` in place of the nick, raw with its mIRC codes for a surface
    /// that renders them, or nil to show the nick: the setting is off, there is no record, or the
    /// name strips to nothing. ⚠ The nick stays the identity — colour, sort, mentions, the
    /// profile's title — so this answers what to *print*, never what to key on.
    public func displayName(networkId: Int?, nick: String?) -> String? {
        shownName(networkId: networkId, nick: nick)?.raw
    }

    /// `displayName` for a plain surface — the roster, a DM row, a chip: codes stripped.
    public func plainDisplayName(networkId: Int?, nick: String?) -> String? {
        shownName(networkId: networkId, nick: nick)?.plain
    }

    /// Both forms from one strip: the raw name is only shown when its plain form is something.
    private func shownName(networkId: Int?, nick: String?) -> (raw: String, plain: String)? {
        guard settings.bool(Self.displayNamesKey, default: true),
              let raw = metadata(networkId: networkId, nick: nick)?.displayName,
              let plain = UserMetadata.shown(raw)
        else { return nil }
        return (raw, plain)
    }

    /// What a plain surface prints for `nick`: its display name, else the nick itself.
    public func label(networkId: Int?, nick: String) -> String {
        plainDisplayName(networkId: networkId, nick: nick) ?? nick
    }

    public func presence(networkId: Int, nick: String) -> FriendPresence {
        guard reachable, connection == .connected else { return .offline }
        if let network = networks[networkId], network.state != .connected { return .offline }
        switch peerPresence[networkId]?[nick.lowercased()] {
        case .online, .back: return .online
        case .away: return .away
        case .offline: return .offline
        case nil: return .unknown
        }
    }

    /// `presence` as the buffer list shows it on a DM row or chip (#167): the same answer, except
    /// `unknown` until this client can see the server again and has heard from it.
    ///
    /// A row puts an offline peer's name in italics, and `offline` is a claim about the peer.
    /// While our own connection is down we know nothing about anyone, and `presence`'s `offline`
    /// would put every DM in italics under the "Connecting…" banner each time the app came back.
    /// Nor right after the socket reopens: `connection` reads `.connected` before the reconnect's
    /// snapshot replaces the cached rows, and passing those through put last session's away or
    /// offline back on a row for a moment (`snapshotSinceOpen`).
    ///
    /// The profile keeps `presence`'s answer — see the ⚠ there.
    public func rowPresence(networkId: Int, nick: String) -> FriendPresence {
        guard reachable, connection == .connected, snapshotSinceOpen else { return .unknown }
        return presence(networkId: networkId, nick: nick)
    }

    /// Whether a DCC chat buffer has a live session behind it — whether a line typed there will
    /// arrive (lurker#270). False for anything that isn't a `=nick` buffer.
    ///
    /// The DCC counterpart to `presence`, and deliberately blind to the network's state: the chat
    /// keeps working while the IRC link is down, and a dead chat can't be resumed, only replaced.
    public func isDccChatLive(_ key: BufferKey) -> Bool {
        guard let networkId = key.networkId, DccChat.isTarget(key.target) else { return false }
        let peer = DccChat.peer(key.target).lowercased()
        return dccChats[networkId]?.contains { $0.lowercased() == peer } ?? false
    }

    /// `isDccChatLive` as a screen should show it: nil while this app can't know, because its
    /// socket is down or is back but hasn't had its snapshot yet.
    ///
    /// ⚠ `dccChats` keeps the last session's list through a reconnect (a snapshot replaces it,
    /// nothing else clears it), so read raw it shows a chat as live or dead on the strength of a
    /// list that may have gone stale — and the info sheet offered End or Start on that basis. The
    /// title light, the composer and the sheet all read this, so they can't disagree.
    public func dccChatSession(_ key: BufferKey) -> Bool? {
        guard connection == .connected, snapshotSinceOpen else { return nil }
        return isDccChatLive(key)
    }

    /// The one spelling of a `(network, nick)` cache key, so `whois` and `whoisPending` can't
    /// drift into folding differently — the two have to agree for a pending lookup to be
    /// matched with the reply that answers it.
    public static func whoisKey(networkId: Int, nick: String) -> String {
        "\(networkId)::\(nick.lowercased())"
    }

    /// The last WHOIS reply for this nick, or nil if we've never had one. A `not_found` reply
    /// is cached like any other — it is an answer, and `WhoisResult.isNotFound` is how a caller
    /// tells the two apart.
    public func whoisResult(networkId: Int, nick: String) -> WhoisResult? {
        whois[networkId]?[nick.lowercased()]
    }

    /// Whether a lookup for this nick is still out. See `whoisPending` for why callers need
    /// this to tell "no answer yet" from "the answer was nobody".
    public func isWhoisPending(networkId: Int, nick: String) -> Bool {
        whoisPending.contains(Self.whoisKey(networkId: networkId, nick: nick))
    }

    /// Whether this line is saved. See `bookmarkedIds` for why an unknown id reads as
    /// unsaved rather than unknown.
    public func isBookmarked(_ messageId: Int) -> Bool { bookmarkedIds.contains(messageId) }

    /// The chips for one line: its reactions grouped by value, first-reacted first. Empty for a
    /// line with none, or one this session hasn't loaded.
    public func reactionsRevision(for key: BufferKey) -> Int { reactionsRevisions[key.id] ?? 0 }

    /// Whether this line was deleted (lurker#1013), and by whom: the store's mark, which also
    /// reflects a `message-redacted` since the row arrived, else the row's own. Nil otherwise.
    /// Network lines only — a system-buffer row's id is another sequence (`redactions`).
    public func redaction(for message: Message, networkId: Int?) -> Redaction? {
        guard networkId != nil, message.id != 0 else { return message.redaction }
        return redactions[message.id] ?? message.redaction
    }

    /// Whether you hold a prefix mode in this channel right now — op, halfop, voice, any of them
    /// — which is who ergo lets delete other people's lines (lurker#1013, `Redactions.deletable`).
    /// False for a DM, for a channel whose roster hasn't arrived, and where you're not listed.
    public func moderates(in key: BufferKey) -> Bool {
        guard ChannelName.isChannelTarget(key.target), let ownNick = key.networkId.flatMap({ networks[$0]?.nick })
        else { return false }
        return (members[key.id] ?? []).contains { !$0.modes.isEmpty && NickCompletion.sameNick($0.nick, ownNick) }
    }

    public func reactionGroups(for messageId: Int) -> [ReactionGroup] {
        guard messageId != 0, let list = reactions[messageId], !list.isEmpty else { return [] }
        // A deleted line's reactions came down with it (lurker#1013): none are drawn even if a
        // page read before the REDACT landed put them back in the map.
        guard redactions[messageId] == nil else { return [] }
        return Reactions.groups(list)
    }

    /// Whether a write for this network can reach it right now: the device has a path, our socket
    /// is up, and the network is connected — the one rule `/join`, a DM's `open-buffer` (iOS #201)
    /// and a reaction share, so a reconnect can't make them disagree.
    ///
    /// ⚠ All three, not just the network's row. After a drop `connection` reads `.reconnecting`
    /// while the network row still says `.connected`, and the client keeps the closed socket until
    /// it reconnects — so a send there "succeeds" and nothing ever answers.
    public func canWrite(networkId: Int?) -> Bool {
        guard socketWritable, let networkId else { return false }
        return networks[networkId]?.state == .connected
    }

    /// Which tags can go out on this network right now: it's connected and its last registration
    /// said so (§5.1). `.nothing` otherwise. Each answer is its own — irc.so takes a reaction and a
    /// reply's tag but not a take-back (lurker#1101) — so read the field you mean. Resolve it once
    /// for everything drawn together (a row's chips, the sheet), not per control.
    ///
    /// ⚠ Our own socket first, like `presence`: while it's down `network.state` is whatever the
    /// last snapshot said, and nothing we send goes anywhere.
    public func tagSupport(networkId: Int?) -> TagSupport {
        guard canWrite(networkId: networkId), let networkId else { return .nothing }
        return networks[networkId]?.tagSupport ?? .nothing
    }

    /// Whether a line sent with `replyTo` here right now carries its reply tag — what makes a
    /// reply a reply rather than a plain line.
    public func canReply(networkId: Int?) -> Bool { tagSupport(networkId: networkId).canReply }

    /// Whether we've reacted `value` to this line — what makes choosing it a take-back.
    public func isOwnReaction(_ value: String, messageId: Int) -> Bool {
        (reactions[messageId] ?? []).contains { $0.isSelf && $0.value == value }
    }

    /// Whether choosing `value` on `message` (in `target`, on `networkId`) would do anything right
    /// now — `Reactions.canToggle` for a caller that doesn't already know whether the value is
    /// ours: the send itself (`ChatViewModel.toggleReaction`) and a tap re-checked against the
    /// store. Where a `ReactionGroup` is in hand, ask `Reactions.canToggle` with its `mine`.
    public func canToggleReaction(_ value: String, on message: Message, target: String, networkId: Int?) -> Bool {
        Reactions.canToggle(
            mine: isOwnReaction(value, messageId: message.id), on: message, target: target,
            support: tagSupport(networkId: networkId)
        )
    }

    /// The newest lines of every loaded network buffer, for a `sync-reactions` after a resume:
    /// a `reaction` frame only reaches a connected socket and the resume ships only new rows, so
    /// a react or unreact on a loaded line while we were away would otherwise never land. The
    /// newest `Reactions.syncPerBuffer` of each — where reactions land — within the server's cap.
    public func reactionSyncIds() -> [Int] {
        var ids: [Int] = []
        for (key, buffer) in buffers where buffer.networkId != nil {
            let lines = messages[key] ?? []
            ids.append(contentsOf: lines.reversed().lazy.map(\.id).filter { $0 != 0 }.prefix(Reactions.syncPerBuffer))
            if ids.count >= Reactions.syncMaxIds { break }
        }
        return Array(ids.prefix(Reactions.syncMaxIds))
    }

    /// Membership in the favorites list, fold-consistent with every other key comparison
    /// (`BufferKey.id` lowercases both sides). The one owner of the predicate — screens
    /// must not hand-roll `favorites.contains { ... lowercased() ... }` copies that a
    /// future fold correction would have to chase individually.
    public func isFavorite(_ key: BufferKey) -> Bool {
        favorites.contains { $0.key.id == key.id }
    }

    /// The category a buffer is filed in, or nil. Keyed as `isFavorite` is.
    public func category(of key: BufferKey) -> BufferCategory? {
        categories.first { $0.buffers.contains { $0.key.id == key.id } }
    }

    /// A category by name, without case, as the server holds names unique.
    public func category(named name: String) -> BufferCategory? {
        let want = BufferCategory.normalized(name).lowercased()
        return categories.first { $0.name.lowercased() == want }
    }

    /// Whether every message in this channel notifies — its `notify_always` flag, the "All
    /// messages" rung (lurker#359). Case-insensitive on the target, as buffer keys are.
    public func notifiesAlways(networkId: Int, target: String) -> Bool {
        notifyAlways.contains(BufferKey(networkId: networkId, target: target).id)
    }

    /// Reconcile `bookmarkedIds` against a page of rows.
    ///
    /// Each row is authoritative FOR ITSELF, in both directions: the server computes
    /// `bookmarked` per row and omits it when false, so a row that arrives unflagged is
    /// saying it isn't saved. Without the clear, an unsave made on another device while this
    /// client was offline would never land — the `bookmark-updated` echo was missed, and the
    /// reconnect backlog that does carry the truth would be read for additions only, leaving
    /// the line lit until someone tapped it.
    ///
    /// What it must NOT do is evict ids the page says nothing about: a page knows its own
    /// slice and no more, so silence about an id is not an unsave.
    ///
    /// `networkId` gates the whole thing. System-buffer rows come from a different table with
    /// its own id sequence that overlaps this one, and they never carry the flag — reconciling
    /// against them would clear real bookmarks that happen to share an id.
    mutating func noteBookmarks(in messages: [Message], networkId: Int?) {
        guard networkId != nil else { return }
        for message in messages where message.id != 0 {
            if message.bookmarked {
                bookmarkedIds.insert(message.id)
            } else {
                bookmarkedIds.remove(message.id)
            }
        }
    }

    /// Reconcile `reactions` against a page of rows — the same contract as `noteBookmarks`: each
    /// row says what stands on it, in both directions, and silence about an id is not a removal.
    mutating func noteReactions(in messages: [Message], networkId: Int?, key: String) {
        guard networkId != nil else { return }
        var changed = false
        for message in messages where message.id != 0 {
            let list = message.reactions ?? []
            if list.isEmpty {
                if reactions.removeValue(forKey: message.id) != nil { changed = true }
            } else if reactions[message.id] != list {
                reactions[message.id] = list
                changed = true
            }
        }
        if changed { reactionsRevisions[key, default: 0] &+= 1 }
    }

    /// One live `reaction` frame, for a line its buffer holds (see `reactions`).
    mutating func applyReaction(_ change: ReactionChange) {
        let key = BufferKey(networkId: change.networkId, target: change.target).id
        guard messages[key]?.contains(where: { $0.id == change.messageId }) == true else { return }
        let current = reactions[change.messageId] ?? []
        // ⚠⚠ Ours is matched by `isSelf`, never by nick, and nobody else's ever matches ours: we
        // may have reacted under an older nick (so a nick match would leave ours standing
        // forever — the server's rule too), and someone may since have taken that nick (so a
        // nick match would fold their reaction into ours, and their unreact would take ours).
        let same = { (r: MessageReaction) in
            guard r.value == change.value, r.isSelf == change.isSelf else { return false }
            return change.isSelf || r.nick.lowercased() == change.nick.lowercased()
        }
        var next = current
        if change.remove {
            next = current.filter { !same($0) }
        } else if !current.contains(where: same) {
            // Appended, so a group keeps its place and a new value goes last.
            next = current + [MessageReaction(nick: change.nick, value: change.value, isSelf: change.isSelf)]
        }
        guard next != current else { return }
        reactions[change.messageId] = next.isEmpty ? nil : next
        reactionsRevisions[key, default: 0] &+= 1
    }

    /// The answer to `sync-reactions`: authoritative for every id it names that a buffer still
    /// holds (a buffer closed while the question was out has nothing to show them on).
    mutating func applyReactionsSync(messageIds: [Int], found: [Int: [MessageReaction]]) {
        var asked = Set(messageIds.filter { $0 != 0 })
        guard !asked.isEmpty else { return }
        for (key, buffer) in buffers where buffer.networkId != nil {
            var changed = false
            for message in messages[key] ?? [] where asked.remove(message.id) != nil {
                let list = found[message.id] ?? []
                if list.isEmpty {
                    if reactions.removeValue(forKey: message.id) != nil { changed = true }
                } else if reactions[message.id] != list {
                    reactions[message.id] = list
                    changed = true
                }
            }
            if changed { reactionsRevisions[key, default: 0] &+= 1 }
            if asked.isEmpty { break }
        }
    }

    /// The deletions a `reactions-sync` named (lurker#1013), applied as their frames would be —
    /// in one pass: the marks and the dropped reactions first, then one revision bump per buffer
    /// that holds any of the lines.
    mutating func applyRedactionsSync(_ found: [Int: Redaction]) {
        guard !found.isEmpty else { return }
        for (id, redaction) in found where id != 0 {
            redactions[id] = redaction
            reactions[id] = nil
        }
        for (key, buffer) in buffers where buffer.networkId != nil {
            if messages[key]?.contains(where: { found[$0.id] != nil }) == true {
                reactionsRevisions[key, default: 0] &+= 1
            }
        }
    }

    /// Seed `redactions` from a page of rows (lurker#1013): a row that arrived deleted marks
    /// itself. Additive only — a row WITHOUT a mark says nothing, since a page read before a
    /// REDACT landed can arrive after the frame that applied it (see `redactions`).
    mutating func noteRedactions(in messages: [Message], networkId: Int?, key: String) {
        guard networkId != nil else { return }
        var changed = false
        for message in messages where message.id != 0 {
            guard let redaction = message.redaction, redactions[message.id] != redaction else { continue }
            redactions[message.id] = redaction
            changed = true
        }
        if changed { reactionsRevisions[key, default: 0] &+= 1 }
    }

    /// A line was deleted (lurker#1013) — a `message-redacted` frame. Its reactions came down with
    /// it on the server, so they do here. Marked whether or not a buffer holds the line (see
    /// `redactions`); the buffer that does is told to redraw.
    mutating func applyRedaction(_ redaction: Redaction, messageId: Int, networkId: Int, target: String) {
        redactions[messageId] = redaction
        reactions[messageId] = nil
        let key = BufferKey(networkId: networkId, target: target).id
        if messages[key]?.contains(where: { $0.id == messageId }) == true {
            reactionsRevisions[key, default: 0] &+= 1
        }
    }

    /// Mark ids saved wholesale, for a source that carries no per-row flag because every row
    /// in it is saved by definition — the `GET /api/bookmarks` feed. Purely additive: unlike a
    /// message page, this one has nothing to say about the rows it doesn't contain.
    mutating func noteBookmarked(ids: [Int]) {
        for id in ids where id != 0 { bookmarkedIds.insert(id) }
    }

    /// The peers currently composing in `key`, display-cased, longest-running first.
    ///
    /// `now` is a parameter rather than an internal `Date()` so this is deterministic under
    /// test. The lease is evaluated *here* — the map itself is never pruned — which means a
    /// caller that stops asking simply sees expired entries gone the next time it does, with
    /// no timer needed to keep the state honest in the meantime.
    ///
    /// Ordered by when each peer started their current run, tie-broken on the folded nick so
    /// two entries stamped from the same instant (which is every fixture in the tests, and a
    /// real possibility for two frames in one runloop) still come out in a fixed order rather
    /// than at the mercy of dictionary iteration.
    ///
    /// An ignored peer is left out: someone whose messages you've hidden shouldn't announce
    /// that they're about to send one — the line would name a person whose next line you'll
    /// never see. The filter sits here rather than at the call site because every surface that
    /// shows typists reads through this one method, and a gate you have to remember to apply
    /// at each of them isn't one. Only a whole-identity rule counts (`isIgnored`): a typing tag
    /// carries no body or event type, so a content or level-scoped rule has nothing to judge.
    public func typists(in key: BufferKey, now: Date = Date()) -> [String] {
        guard let entries = typing[key.id] else { return [] }
        // Gated once rather than per entry: this runs inside the chat screen's
        // `removeDuplicates` on every frame the socket delivers, and again every second from
        // the typing ticker, so an account with no rules should pay one dictionary lookup for
        // the whole call and not one per person composing.
        let filtering = !ignores.isEmpty(for: key.networkId)
        return entries.values
            .filter {
                guard $0.isLive(at: now) else { return false }
                guard filtering else { return true }
                // Scoped to this buffer, so a `-channels #foo` rule silences the indicator in
                // the same buffer it silences the messages.
                return !ignores.isIgnored(
                    networkId: key.networkId, nick: $0.nick, userhost: $0.userhost,
                    channel: key.target, now: now
                )
            }
            .sorted { ($0.startedAt, $0.nick.lowercased()) < ($1.startedAt, $1.nick.lowercased()) }
            .map(\.nick)
    }

    /// A channel's members minus anyone an ignore rule erases (lurker #301).
    ///
    /// Here, next to `typists(in:)`, for the reason that one gives: `members` is read by the
    /// nicklist, the buffer-info count and nick completion, and a filter each of them has to
    /// remember to apply isn't one — the info sheet reported a count that included people the
    /// nicklist next to it was hiding.
    ///
    /// Only a whole-identity `ALL` rule removes somebody (see `IgnoreMatch.isMemberHidden`). A
    /// content, level-scoped or `NOHIGHLIGHT` rule leaves them listed, because they are still
    /// in the channel and still talking — a nicklist that disagreed with who is actually
    /// present would be lying about the room rather than filtering it.
    ///
    /// You are always listed. A hostmask rule can legitimately cover your own nick (a shared
    /// bouncer host, a wildcard on the network you're on), and disappearing yourself from your
    /// own nicklist is never what such a rule meant.
    /// Whether a channel's member list is still on its way (lurker#1292): the store holds none,
    /// and we are in the channel on a network that is up or coming back — so one is coming,
    /// with the buffer's hydration or the resume. A parted channel or a network that is
    /// `disconnected` has no list coming; a nil there is "nobody", not "not yet". The one rule
    /// for every screen that says "loading" (the member sheet, the info sheet's count).
    /// `joined` overrides the stored row's — for a buffer this screen synthesized.
    public func membersAwaited(in key: BufferKey, joined: Bool? = nil) -> Bool {
        guard members[key.id] == nil else { return false }
        guard joined ?? buffers[key.id]?.joined ?? false else { return false }
        guard let networkId = key.networkId, let network = networks[networkId] else { return false }
        return network.state != .disconnected
    }

    public func visibleMembers(in key: BufferKey) -> [Member] {
        let members = self.members[key.id] ?? []
        guard !ignores.isEmpty(for: key.networkId) else { return members }
        let ownNick = key.networkId.flatMap { networks[$0]?.nick }
        return members.filter { member in
            if let ownNick, member.nick.caseInsensitiveCompare(ownNick) == .orderedSame {
                return true
            }
            return !ignores.isMemberHidden(
                networkId: key.networkId,
                nick: member.nick,
                userhost: member.userhost,
                channel: key.target
            )
        }
    }

}

/// Holds the domain state and folds `ServerFrame`s into it. The fold is a pure function
/// (`reduce`) with no I/O, so it is fully unit-testable; the store just wraps it in a
/// `CurrentValueSubject` the UI observes. `@MainActor` because the client marshals every
/// frame to main before applying it, so no locking is needed.
@MainActor
final class LurkerStore {
    private let subject = CurrentValueSubject<ChatState, Never>(ChatState())

    var state: ChatState { subject.value }
    var statePublisher: AnyPublisher<ChatState, Never> { subject.eraseToAnyPublisher() }

    /// Clear everything session-scoped. Reachability survives: it's a fact about the
    /// device, not the session, and nothing re-reports it on sign-out — resetting it to
    /// the `true` default would leave an offline phone claiming it's online.
    func reset() {
        var next = ChatState()
        next.reachable = subject.value.reachable
        subject.value = next
    }

    /// Claim the in-flight slot for a WHOIS that **has already gone out**.
    ///
    /// ⚠⚠ Call this only after the send returned true. Claiming first and sending second is
    /// the wedge described on `whoisPending`: nothing frees a slot whose request never left
    /// the socket, so that nick's lookup declines to retry for the rest of the session.
    /// `ChatViewModel.requestWhois` is the only caller, and holds that order.
    func markWhoisPending(networkId: Int, nick: String) {
        var next = subject.value
        next.whoisPending.insert(ChatState.whoisKey(networkId: networkId, nick: nick))
        subject.value = next
    }

    /// Drop a buffer and its cached messages/members — the optimistic local half of a
    /// close-buffer (the server then hides it, so it won't re-appear on the next snapshot).
    func removeBuffer(_ key: BufferKey) {
        var next = subject.value
        next.dropBuffer(key.id)
        subject.value = next
    }

    func clearError() { subject.value.error = nil }

    /// Keep a refused line for the buffer it was typed in — see `ChatState.unsent`.
    ///
    /// ⚠⚠ A QUEUE, not a slot, and the single-slot version lost text. There is one composer, so
    /// only one line can be handed back at a time; a slot then had to choose between overwriting
    /// the waiting line and discarding the new one, and both lose a message the user wrote. It
    /// happens whenever two sends are outstanding when the wire goes: the first refusal restores
    /// into the composer, the second is left waiting, and re-sending the first — which fails
    /// again — arrives to find the slot occupied.
    ///
    /// Oldest first, so lines come back in the order they were written. Unbounded because every
    /// entry costs a deliberate send, so the user is the limit.
    func holdUnsent(_ key: BufferKey, text: String, reply: PendingReply? = nil) {
        guard !text.isEmpty else { return }
        subject.value.unsent[key.id, default: []].append(UnsentLine(text: text, reply: reply))
    }

    /// Take back the oldest line held for `key`, if any.
    ///
    /// Read-and-clear because it is a handoff, not a mirror: once the text is in a composer the
    /// composer owns it, and leaving a copy here would re-fill the field every time the buffer
    /// was reopened.
    func takeUnsentLine(_ key: BufferKey) -> UnsentLine? {
        guard var queue = subject.value.unsent[key.id], !queue.isEmpty else { return nil }
        let line = queue.removeFirst()
        subject.value.unsent[key.id] = queue.isEmpty ? nil : queue
        return line
    }

    /// `takeUnsentLine`'s text alone.
    func takeUnsent(_ key: BufferKey) -> String? { takeUnsentLine(key)?.text }

    /// Append a client-authored info line to a buffer — the app answering the user in
    /// place, the web client's `localInfo`. Ephemeral by construction: id 0 never
    /// persists, so resyncs and reloads drop it, exactly like the web's local lines.
    func appendLocal(_ key: BufferKey, text: String) {
        var next = subject.value
        let line = Message(id: 0, type: .system, nick: nil, text: text, level: .info)
        next.messages[key.id] = (next.messages[key.id] ?? []) + [line]
        subject.value = next
    }

    /// Mirror the OS's view of network reachability into the state. Not a `ServerFrame`
    /// because it isn't one — it comes from the device, not the server — so it sits
    /// alongside the other direct mutations rather than lying in `reduce`.
    func setReachable(_ reachable: Bool) {
        guard subject.value.reachable != reachable else { return }
        subject.value.reachable = reachable
    }

    /// A socket is being opened (see `ChatState.socketOpening`); its `socketOpen` clears it.
    func setSocketOpening() {
        guard !subject.value.socketOpening else { return }
        subject.value.socketOpening = true
    }

    /// Record that the server and this build can't talk (#17). A direct mutation rather than a
    /// fold, because the answer comes from `/api/config` as often as from the socket.
    func setIncompatible(_ incompatibility: Incompatibility) {
        guard subject.value.connection != .incompatible(incompatibility) else { return }
        subject.value.connection = .incompatible(incompatibility)
    }

    /// The server takes this build again. What follows is a fresh connect, not a reconnect.
    func clearIncompatible() {
        guard subject.value.connection.incompatibility != nil else { return }
        subject.value.connection = .connecting
    }

    /// Record a fetched page of saved messages as bookmarked, in ONE mutation.
    ///
    /// Not a `ServerFrame` because it isn't one — it comes from a REST read, like
    /// `setReachable` comes from the device. Per-id `bookmark-updated` frames would say the
    /// same thing, but each `apply` publishes a whole `ChatState`, so a 50-row page would
    /// wake every subscriber 50 times to communicate a single set union.
    func noteBookmarked(ids: [Int]) {
        guard !ids.isEmpty else { return }
        var next = subject.value
        next.noteBookmarked(ids: ids)
        subject.value = next
    }

    /// Record the deletions a fetched feed page carries (lurker#1013), in ONE mutation — like
    /// `noteBookmarked(ids:)`. A bookmark or a search hit read after its line was deleted is how a
    /// deletion missed while away reaches every other copy of the line this session shows.
    func noteRedactions(from rows: [Message]) {
        let marks = rows.filter { $0.id != 0 && $0.redaction != nil }
        guard !marks.isEmpty else { return }
        var next = subject.value
        for row in marks { next.redactions[row.id] = row.redaction }
        subject.value = next
    }

    func apply(_ frame: ServerFrame) {
        subject.value = Self.reduce(subject.value, frame)
    }

    /// `draft-snapshot`, keeping this device's own copy wherever it holds something newer.
    func seedDrafts(_ entries: [DraftEntry], keeping: Set<String>) {
        var next = subject.value
        next.seedDrafts(entries, keeping: keeping)
        subject.value = next
    }

    /// Record a draft this device just sent — or tried to: the pencil and the next visit read
    /// it either way, and an edit that found no socket goes out after the next snapshot.
    func setDraft(_ key: BufferKey, _ draft: ComposerDraft) {
        let value: ComposerDraft? = draft.isEmpty ? nil : draft
        guard subject.value.drafts[key.id] != value else { return }
        subject.value.drafts[key.id] = value
    }

    /// The pure core. Given the current state and a frame, produce the next state.
    ///
    /// `now` exists only for the typing lease — the one piece of state whose meaning depends on
    /// the clock. It's a defaulted parameter rather than a `Date()` inside the typing branch so
    /// this stays a pure function of its inputs and the lease behavior is testable without
    /// sleeping through it.
    static func reduce(_ state: ChatState, _ frame: ServerFrame, now: Date = Date()) -> ChatState {
        switch frame {
        case .networks(let networks):
            return applyNetworks(state, networks)
        case .snapshot(let networks, let globalIgnores, let uploadLimits, let cursor):
            // Frame 1 of every burst (CLIENT_PROTOCOL.md §4.3), so this is where the
            // roster reconciliation window opens. Start collecting the keys the server
            // names; `backlog-complete` closes the window and prunes the rest.
            // Open the window BEFORE applying, not after: `applySnapshot` materializes
            // rows and records them as seen, and clearing afterwards threw those
            // entries away — leaving any buffer the snapshot named but that got no
            // backlog frame of its own to be pruned by the terminal frame.
            var next = state
            next.burstSeen = []
            next.burstActive = true
            next.burstGeneration &+= 1
            // This socket has spoken: from here `peerPresence` and the networks' states are its
            // own, not what was left over from before a drop (see `rowPresence`).
            next.snapshotSinceOpen = true
            // Assigned outright, nil included: the snapshot is the limits' refresh point, so a
            // reconnect to an instance that no longer advertises one has to put us back on
            // the fallback rather than leave a number from the last server in force.
            next.maxUploadBytes = uploadLimits.maxUploadBytes
            next.maxStaticImageDimension = uploadLimits.maxStaticImageDimension
            // A fresh connect's channels arrive as shells, so without this the cursor stops at
            // the newest server-log row, and a drop before anything live lands resumes from
            // there — a resume slice for every buffer, the cost shells exist to avoid (#469).
            if let cursor { next.maxEventId = max(next.maxEventId, cursor) }
            return applySnapshot(next, networks, globalIgnores: globalIgnores)
        case .backlogComplete:
            // The burst is over, so whatever `buffers` holds now is the whole roster — even
            // when that's nothing. Latched: a later resync re-sends it, and re-asserting true
            // costs nothing, but going back to false would blank a populated list.
            var next = state
            next.backlogComplete = true
            // ...and "the whole roster" cuts both ways: anything we still hold that the
            // burst didn't name is no longer open. This is the only signal for a close that
            // happened while this device wasn't connected.
            next.pruneToBurst()
            return next
        case .backlog(let buffer, let messages, let hydrated, let append, let speakers):
            return applyBacklog(
                state, buffer, messages, hydrated: hydrated, append: append, speakers: speakers
            )
        case .live(let networkId, let target, let message):
            return applyLive(
                state, networkId: networkId, target: target, message: message, now: now
            )
        case .channelTopic(let networkId, let target, let topic, let meta):
            var next = applyChannelTopic(state, networkId: networkId, target: target, topic: topic)
            // The setter rides with the topic only when the server stated it; absent leaves the
            // held pair alone. Patched onto a channel we hold, like the topic itself.
            let key = BufferKey(networkId: networkId, target: target).id
            if let meta, next.buffers[key] != nil {
                next.channelModes[key, default: ChannelModeState()].topicSetBy = meta.setBy
                next.channelModes[key, default: ChannelModeState()].topicSetAt = meta.setAt
            }
            return next
        case .channelModes(let networkId, let target, let modes, let params, let createdAt):
            // Resolve, never materialize — a mode state for a channel with no row has nowhere to
            // show, and the snapshot that brings the row carries its modes. Replaces the mode half
            // wholesale: the frame IS the whole mode string.
            var next = state
            let key = BufferKey(networkId: networkId, target: target).id
            guard next.buffers[key] != nil else { return next }
            var held = next.channelModes[key] ?? ChannelModeState()
            held.modes = modes
            held.params = params
            held.createdAt = createdAt
            next.channelModes[key] = held
            return next
        case .modeSpec(let networkId, let spec):
            // Never materializes a network, like `react-support`.
            var next = state
            next.networks[networkId]?.modeSpec = spec
            return next
        case .bufferCleared(let networkId, let target, let clearedBeforeId, let clearedAt):
            // Patched onto a buffer we already hold, never conjuring one: the marker is a
            // property OF a buffer, and a clear for a row this client has never seen has
            // nothing to hide. The backlog that brings the row carries the marker itself.
            var next = state
            let key = BufferKey(networkId: networkId, target: target).id
            next.buffers[key]?.applyCleared(beforeId: clearedBeforeId, at: clearedAt)
            // ⚠ Local lines go with them. `appendLocal` synthesizes dateless `.system` rows
            // with id 0 — an unrecognized command, a refusal — and the row filter cannot judge
            // those against a boundary, having neither an id nor a date to compare. Left alone
            // they outlive a clear they predate and render UNDER the divider, as though they
            // had arrived after it. They are ephemeral by construction (id 0 never persists,
            // and a resync drops them anyway), so a clear is exactly the moment to let them go.
            if clearedBeforeId > 0 {
                next.messages[key] = next.messages[key]?.filter { $0.id != 0 }
            }
            return next
        case .channelMembers(let networkId, let target, let members, let pending):
            return applyChannelMembers(
                state, networkId: networkId, target: target, members: members, pending: pending
            )
        case .memberUpdate(let networkId, let target, let member):
            return applyMemberUpdate(state, networkId: networkId, target: target, member: member)
        case .channelJoined(let networkId, let target):
            // Marks the row we hold — after a reconnect the only thing that does, since the
            // re-sent buffers carry `joined` read before the rejoins land — and materializes one
            // when there's no row, which is how a first join's buffer appears (§9.1).
            var next = state
            let key = BufferKey(networkId: networkId, target: target).id
            if next.buffers[key] == nil {
                next.buffers[key] = Buffer(
                    networkId: networkId, target: target,
                    kind: BufferKind.of(networkId: networkId, target: target)
                )
            }
            next.buffers[key]?.joined = true
            // The server just named this buffer, as a backlog frame does, so it survives the
            // burst's closing prune: a rejoin can land inside a burst built before it.
            next.burstSeen.insert(key)
            return next
        case .channelParted(let networkId, let target):
            // Resolve, never materialize (§9.1): a forward's part names a channel we never had.
            // The members and typists go even without a row — both are side tables, and anything
            // they hold for a channel we're not in is stale. Left, a typist from before the part
            // stayed on screen until their lease ran out, up to 30 seconds.
            var next = state
            let key = BufferKey(networkId: networkId, target: target).id
            next.buffers[key]?.joined = false
            next.members[key] = nil
            next.typing[key] = nil
            return next
        case .joinError:
            // Nothing to record: the refused channel is one we're not in, and above all there is
            // no row to make (#168). Telling the user is the view model's job, and only when this
            // device asked (#57).
            return state
        case .ownNick(let networkId, let nick):
            // Patched onto a network we already know, never conjuring one: a nick for a
            // network with no row is nothing to apply it to, and the snapshot that creates
            // the row carries the current nick anyway.
            var next = state
            next.networks[networkId]?.nick = nick
            return next
        case .pinsChanged(let networkId, let pinned):
            // Replaces wholesale, unlike most of this reducer's patches: the server re-sends
            // the whole list on every pin, unpin and reorder, so it IS this network's set, and
            // merging would keep a pin the user just dropped.
            var next = state
            next.pinned[networkId] = pinned
            return next
        case .networkState(let networkId, let connection, let nick):
            // ⚠⚠ This one DOES materialize an unknown network, unlike `own-nick` and
            // `away-state`. Those describe a network the connect snapshot has already named;
            // this one is also the first thing said about a network created *since* we
            // connected — `POST /api/networks` starts the connection before it answers, so
            // its `connecting` (and against a fast server its `connected`) can beat the
            // roster re-read that would otherwise create the row. Dropped here, the network
            // then appeared with `ConnectionState`'s default and read "offline" while
            // genuinely connected, with no further transition coming to correct it.
            //
            // Nameless is a real state now (#136) and it is self-correcting: a network with
            // no name makes `ChatViewModel` re-read the roster, which either names it or —
            // since that read is authoritative — removes it again.
            //
            // The nick is applied only when the frame carried one — it rides the connect
            // transition alone, and treating its absence as "" would blank the nick on every
            // disconnect.
            var next = state
            if var existing = next.networks[networkId] {
                existing.state = connection
                if let nick { existing.nick = nick }
                // A link that drops comes back through a fresh registration, and until its burst
                // ends the server can't say what it allows (it re-announces `react-support`
                // then). Holding the old answer would offer React on the strength of the last
                // connection's CLIENTTAGDENY.
                if connection != .connected { existing.tagSupport = .nothing }
                // Same for the mode vocabulary: the next registration restates it once its
                // burst ends, and until then the last link's answer is not this one's.
                if connection != .connected { existing.modeSpec = nil }
                // And the metadata caps (lurker#607): the next registration states them again.
                if connection != .connected { existing.metadataLimits = nil }
                next.networks[networkId] = existing
            } else {
                next.networks[networkId] = Network(
                    id: networkId, name: nil, state: connection, nick: nick ?? ""
                )
            }
            return next
        case .history(
            let networkId, let target, let events, let mode, let hasMoreOlder, let hasMoreNewer,
            let speakers, let anchorMissing
        ):
            return applyHistory(
                state, networkId: networkId, target: target,
                events: events, mode: mode, hasMoreOlder: hasMoreOlder,
                hasMoreNewer: hasMoreNewer, speakers: speakers, anchorMissing: anchorMissing
            )
        case .readState(let networkId, let target, let lastReadId, let unread, let highlights):
            return applyReadState(
                state, networkId: networkId, target: target,
                lastReadId: lastReadId, unread: unread, highlights: highlights
            )
        case .favoritesChanged(let favorites):
            var next = state
            next.favorites = favorites
            return next
        case .categoriesChanged(let categories, let sections):
            var next = state
            next.categories = categories
            next.categoriesKnown = true
            for (section, folded) in [(SidebarSection.friends, sections.friends), (.favorites, sections.favorites)] {
                guard let folded else { continue }
                if folded { next.foldedSections.insert(section) } else { next.foldedSections.remove(section) }
            }
            return next
        case .networkCollapsedChanged(let networkId, let collapsed):
            var next = state
            if collapsed { next.foldedNetworks.insert(networkId) } else { next.foldedNetworks.remove(networkId) }
            next.networkFoldKnown = true
            return next
        case .reaction(let change):
            var next = state
            next.applyReaction(change)
            return next
        case .reactionsSync(let messageIds, let found, let deleted):
            var next = state
            next.applyReactionsSync(messageIds: messageIds, found: found)
            next.applyRedactionsSync(deleted)
            return next
        case .messageRedacted(let frame):
            var next = state
            next.applyRedaction(
                frame.redaction, messageId: frame.messageId, networkId: frame.networkId, target: frame.target
            )
            return next
        case .reactSupport(let networkId, let support):
            // Never materializes a network: it describes one the snapshot already named.
            var next = state
            next.networks[networkId]?.tagSupport = support
            return next
        case .draftSnapshot(let entries):
            // Unprotected: what this device has unflushed is the view model's to know, and it
            // folds through `seedDrafts(_:keeping:)` itself.
            var next = state
            next.seedDrafts(entries)
            return next
        case .draftUpdated(let entry):
            var next = state
            next.applyDraftUpdate(entry)
            return next
        case .bookmarkUpdated(let messageId, let saved):
            var next = state
            if saved {
                next.bookmarkedIds.insert(messageId)
            } else {
                // A remove for an id we never held is normal, not a lost update: without a
                // connect snapshot, the set only knows the lines this session has loaded.
                next.bookmarkedIds.remove(messageId)
            }
            return next
        case .ignoreListUpdated(let networkId, let rules):
            // One bucket at a time — the server fans the global list or one network's, never
            // both — and the list it carries is complete for that scope, so it replaces rather
            // than merges. A removal has no other way to reach us.
            var next = state
            next.ignores = state.ignores.replacing(networkId: networkId, with: rules)
            return next
        case .relayBotUpdated(let networkId, let nick, let marked, let pattern):
            // One nick at a time, so this patches where the ignore arm above replaces — the
            // difference is in the frames, not in the two features (see `RelayBotSet.applying`).
            var next = state
            next.relayBots = state.relayBots.applying(
                networkId: networkId, nick: nick, marked: marked, pattern: pattern
            )
            return next
        case .nickNoteUpdated(let networkId, let nick, let note, let updatedAt):
            // A patch, like the relay mark above. Fanned to every device including the one
            // that asked, so the editor writes nothing locally — this frame IS the save, and
            // a note written in a browser reaches the phone by exactly this route.
            var next = state
            next.nickNotes = state.nickNotes.applying(
                networkId: networkId, nick: nick, note: note, updatedAt: updatedAt
            )
            return next
        case .channelNotifyChanged(let networkId, let target, _, let notifyAlways):
            // A patch, one channel at a time. Off removes the entry rather than storing a
            // false, mirroring the server's row delete.
            var next = state
            let key = BufferKey(networkId: networkId, target: target).id
            if notifyAlways {
                next.notifyAlways.insert(key)
            } else {
                next.notifyAlways.remove(key)
            }
            return next
        case .whoisResult(let networkId, let whois):
            var next = state
            var byNick = next.whois[networkId] ?? [:]
            // Keyed by the server's spelling of the nick, folded. Not by what was asked for:
            // a reply can name a different casing, and the asker's key has to find it.
            byNick[whois.nick.lowercased()] = whois
            next.whois[networkId] = byNick
            // ⚠⚠ The lookup answered, so the slot is free — and a `not_found` answered too.
            // Not freeing it here is the whole of lurker#818: the slot stayed claimed for the
            // session, so reopening the same nick declined to retry forever.
            next.whoisPending.remove(ChatState.whoisKey(networkId: networkId, nick: whois.nick))
            return next
        case .bufferClosed(let networkId, let target):
            // The live half: a close on another device while this one is connected. The
            // offline half — a close we were never told about — is `pruneToBurst`.
            var next = state
            next.dropBuffer(BufferKey(networkId: networkId, target: target).id)
            return next
        case .bufferRenamed(
            let networkId, let from, let to, let bufferId, let merged, _):
            // Protocol §9.7: same buffer, new name. On a merge the ABSORBED
            // buffer (the stale one that already held `to`) is dropped FIRST,
            // so the rekey lands with no collision; its storage key equals the
            // survivor's post-rename key (BufferKey folds case), which is why
            // a viewer sitting in the absorbed DM self-heals — the key they
            // watch simply becomes the survivor. The survivor's history
            // interleaves two streams server-side, so its local slice is
            // wiped and de-hydrated: the ordinary hydrate path refetches
            // rather than guessing at the interleave.
            var next = state
            let fromKey = BufferKey(networkId: networkId, target: from).id
            let toKey = BufferKey(networkId: networkId, target: to).id
            // Taken before the absorbed row is dropped below, which takes its draft with it: the
            // server adopts that draft when the survivor has none (`renameBuffer.ts`).
            let absorbedDraft = merged && toKey != fromKey ? next.drafts[toKey] : nil
            if next.buffers[fromKey] != nil {
                // `toKey != fromKey` is belt-and-braces: the server never merges a
                // casing-only rename, but if a malformed frame said so, dropping
                // `toKey` here would delete the very row being renamed.
                if merged, toKey != fromKey { next.dropBuffer(toKey) }
                next.rekeyBuffer(from: fromKey, to: toKey, newTarget: to)
            } else if merged, var held = next.buffers[toKey] {
                // We never held the source (a live rename can beat the source's
                // backlog frame mid-burst, or a reconnect left a gap) — so the row
                // we hold under the new name is the ABSORBED one, already swallowed
                // server-side by a survivor this device hasn't seen. CONVERT it
                // rather than drop it: dropping vanishes the buffer under a reader,
                // and conversion is exactly what the absorbed-seat self-heal
                // produces anyway. Its id is the dead one — un-index and clear it;
                // the frame's id (stamped below) is the survivor's.
                if let dead = held.bufferId, next.keysById[dead] == toKey {
                    next.keysById[dead] = nil
                }
                held.bufferId = nil
                next.buffers[toKey] = held.renamed(to: to)
            }
            if var survivor = next.buffers[toKey] {
                if let bufferId { survivor.bufferId = bufferId }
                if merged {
                    survivor.hydrated = false
                    survivor.hasMoreOlder = true
                    next.messages[toKey] = []
                }
                next.buffers[toKey] = survivor
                next.indexBufferId(survivor, key: toKey)
            }
            // A draft can be held for a buffer whose row hasn't arrived (`drafts`), and then
            // `rekeyBuffer` never ran. It follows the rename all the same — over the absorbed
            // side's on a merge, since the renamed buffer is the one that survives.
            if toKey != fromKey, let draft = next.drafts.removeValue(forKey: fromKey) {
                next.drafts[toKey] = draft
            }
            if next.drafts[toKey] == nil { next.drafts[toKey] = absorbedDraft }
            // The notify-always flag is held without a row too (a closed channel keeps it), and
            // follows the rename the same way. A no-op when `rekeyBuffer` already moved it.
            if toKey != fromKey, next.notifyAlways.remove(fromKey) != nil {
                next.notifyAlways.insert(toKey)
            }
            // The favorites list carries target strings too, and the server only
            // republishes favorites-changed after MERGES — a plain nick-follow
            // rename would otherwise leave the entry pointing at the dead name
            // until the next echo: a ghost Friends chip under the old nick, plus
            // the renamed DM leaking back into its network roster (every section
            // split keys off entry targets). Rewrite by bufferId — the identity
            // the frame proves — and drop nothing: a merge's absorbed-favorite
            // adoption arrives via its own favorites-changed follow-up.
            if let bufferId {
                next.favorites = next.favorites.map { entry in
                    entry.bufferId == bufferId
                        ? FavoriteEntry(networkId: entry.networkId, target: to, bufferId: bufferId)
                        : entry
                }
                // A category's entries carry target strings the same way, and are rewritten the
                // same way: left alone, the renamed buffer would drop back under its network
                // until the next `categories-changed`.
                for index in next.categories.indices {
                    next.categories[index].buffers = next.categories[index].buffers.map { entry in
                        entry.bufferId == bufferId
                            ? CategoryEntry(networkId: entry.networkId, target: to, bufferId: bufferId)
                            : entry
                    }
                }
            }
            return next
        case .peerPresence(let networkId, let nick, let peerState):
            var next = state
            var map = next.peerPresence[networkId] ?? [:]
            // A null state (server reports nothing known) is stored as absence, so it reads
            // back as `unknown` rather than a stale prior state.
            if let peerState {
                map[nick.lowercased()] = peerState
            } else {
                map.removeValue(forKey: nick.lowercased())
            }
            next.peerPresence[networkId] = map
            return next
        case .userMetadata(let networkId, let nick, let values):
            // One nick at a time, whole record, nil forgets — see `UserMetadataSet.applying`.
            // Not gated on holding the network: a record for one we don't hold is harmless and
            // the snapshot that brings the network replaces the bucket anyway.
            var next = state
            next.userMetadata = state.userMetadata.applying(networkId: networkId, nick: nick, values: values)
            return next
        case .avatarSetsChanged:
            // REST-fed state (`ChatViewModel.refreshAvatarSets`), nothing held here.
            return state
        case .awayState(let networkId, let away):
            // Only ever a patch onto a network we already hold. The away stream is broadcast
            // from a live connection, so its network is in the snapshot by definition —
            // materializing a row from this frame would invent a network with no name, no
            // state and no channels, which the roster would then render.
            guard var network = state.networks[networkId] else { return state }
            network.away = away
            var next = state
            next.networks[networkId] = network
            return next
        case .dccChatOffer(let networkId, let nick, let passive):
            // A fresh id even when this peer already had an offer waiting: they offered again,
            // and that is a new question. The server replaces its record the same way.
            var next = state
            next.dccChatOffers.removeAll { $0.isFrom(nick, on: networkId) }
            next.lastDccChatOfferId += 1
            next.dccChatOffers.append(DccChatOffer(
                id: next.lastDccChatOfferId, networkId: networkId, nick: nick, passive: passive
            ))
            return next
        case .dccChatOfferClosed(let networkId, let nick):
            var next = state
            next.dccChatOffers.removeAll { $0.isFrom(nick, on: networkId) }
            return next
        case .dccChatState(let networkId, let nick, let live):
            var next = state
            var peers = next.dccChats[networkId] ?? []
            peers.removeAll { $0.lowercased() == nick.lowercased() }
            if live { peers.append(nick) }
            next.dccChats[networkId] = peers.isEmpty ? nil : peers
            return next
        case .invited, .callerIdBlocked:
            // A moment, not state: the view model offers the Join or the Accept, and the system
            // buffer's line is the record.
            return state
        case .typing(let networkId, let target, let nick, let activity, let userhost):
            return applyTyping(
                state, networkId: networkId, target: target,
                nick: nick, activity: activity, userhost: userhost, now: now
            )
        case .settingsBootstrap(let registry, let values):
            var next = state
            next.settings.load(registry: registry, values: values)
            return next
        case .settingsChanged(let changes, let uploadLimits):
            var next = state
            // Patch, never replace — the frame carries only what moved, so assigning it
            // wholesale would drop every other stored setting until the next bootstrap.
            next.settings.apply(changes: changes)
            // ⚠⚠ Conditional, for the same reason: the limits ride this frame ONLY when one of
            // them changed. Assigning them unconditionally would clear the advertised numbers
            // every time the user toggled anything else, quietly putting the compressor back
            // on the fallback — and photos back to full size — until the next reconnect.
            if let bytes = uploadLimits.maxUploadBytes { next.maxUploadBytes = bytes }
            if let dimension = uploadLimits.maxStaticImageDimension {
                next.maxStaticImageDimension = dimension
            }
            return next
        case .settingsValues(let values, let keys):
            var next = state
            // The written keys only, each replaced — present or absent (see `Settings.applyStored`).
            next.settings.applyStored(values, for: keys)
            return next
        case .serverError(let text):
            var next = state
            next.error = text
            return next
        case .sendResult:
            // ⚠⚠ Deliberately inert here, and the restore is done by `ChatViewModel` instead —
            // it is the only thing holding the correlation from `clientId` back to the buffer
            // and the line as typed.
            //
            // ⚠⚠ It used to set `state.error`, which surfaces a MODAL ALERT. That was written
            // when this frame never actually arrived, so the cost was invisible; since
            // lurker#809's writable-connection gate, `ok:false` is the ordinary outcome of any
            // reconnect, and a modal per send during an outage is not a thing to inflict on
            // somebody. The `ConnectionBanner` is already saying "Reconnecting…" — the failure
            // is announced, and what was missing was the message coming back.
            //
            // ⚠ The failures that DO warrant words still get them: `unknown-network` and
            // `account-paused` arrive as bare `error` frames alongside this one and keep the
            // alert unchanged. `not-connected` is the case the server deliberately does not
            // announce, because the client already knows.
            return state
        case .socketOpen:
            var next = state
            next.connection = .connected
            next.socketOpening = false
            // Connected, but this socket hasn't said anything yet: until its snapshot lands, every
            // presence row and network state is left over from before the drop.
            next.snapshotSinceOpen = false
            next.error = nil
            return next
        case .socketClosed:
            var next = state
            // Once we've been connected, a drop is a reconnect; a drop before the first
            // open is still the initial connect.
            switch next.connection {
            case .connected, .reconnecting: next.connection = .reconnecting
            case .connecting: next.connection = .connecting
            // Closed because the server can't take this build (#17). That's still the story,
            // and nothing is reconnecting.
            case .incompatible: break
            }
            // Every network's mode vocabulary was this socket's word, and a dropped socket can't
            // hear the `state` frame that would retire it. The next snapshot restates it; until
            // then it's unknown, which is what nil says.
            for id in next.networks.keys {
                next.networks[id]?.modeSpec = nil
                next.networks[id]?.metadataLimits = nil
            }
            // Nobody is typing at us over a socket that isn't there. The lease would retire
            // these on its own, but a `paused` entry holds for 30s — long enough to survive a
            // reconnect and show a peer composing when we've heard nothing from them since
            // before the drop.
            next.typing = [:]
            // ⚠⚠ And no WHOIS still out over that socket is going to be answered either. This
            // is the third in-flight set cleared on a drop — the view model does the same to
            // `loadingOlder`/`loadingNewer` — and leaving it claimed is the wedge documented on
            // `whoisPending`, arriving by the most ordinary route there is: a reconnect between
            // asking and RPL_ENDOFWHOIS. `requestWhois` would then refuse that nick for the rest
            // of the session, leaving the profile on "waiting…" with an inert Refresh.
            next.whoisPending = []
            return next
        case .unauthorized, .incompatible, .ignored:
            // Session-level / no-op; the view model intercepts `.unauthorized` and
            // `.incompatible` first.
            return state
        case .uploadProgress:
            // Doesn't reach here — `LurkerClient` consumes it: an upload's progress drives the
            // readout of the upload that minted its token. Handled explicitly rather than folded
            // into the no-op case above so that "this is a reply, not state" stays a stated rule
            // instead of a silent one.
            //
            // ⚠ It used to be one of two, alongside a WS `search-result` that resumed the call
            // awaiting it. Search is a REST read now (#123).
            return state
        }
    }

    // MARK: - Reducers

    /// Fold a peer's `+typing` tag into the typing map.
    ///
    /// **Resolve, never materialize.** A typing tag must not conjure a buffer. It's an ambient
    /// signal *about* a conversation, not evidence one exists, and a DM row invented from one
    /// would be a phantom the user never opened — the incoming PRIVMSG is what opens a DM
    /// (`CLIENT_PROTOCOL.md:632`; this was web bug #292). So an entry is stored only when a
    /// buffer row is already present, and the frame is otherwise dropped.
    ///
    /// Case folding comes free from `BufferKey.id`, which lowercases the target: a tag for
    /// `#Chan` lands on a buffer joined as `#chan`, and one cased `Bob` finds the DM opened as
    /// `bob`. Servers are inconsistent here and it has bitten before (web #289).
    private static func applyTyping(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        nick: String,
        activity: TypingActivity?,
        userhost: String?,
        now: Date
    ) -> ChatState {
        let key = BufferKey(networkId: networkId, target: target).id
        guard state.buffers[key] != nil else { return state }
        var next = state
        var entries = next.typing[key] ?? [:]
        // One entry per peer regardless of how the server cased them across two tags.
        let canon = nick.lowercased()

        guard let activity else {
            // `done`, or a value we don't recognize: they've stopped. Removing beats storing a
            // terminal state — an entry parked here with no lease left to run out is precisely
            // the stuck indicator the web had to go back and fix.
            entries.removeValue(forKey: canon)
            next.typing[key] = entries.isEmpty ? nil : entries
            return next
        }

        // A refresh preserves the original start time so the displayed order doesn't shuffle
        // mid-run — but only while the previous entry is still live. Once a peer's lease has
        // lapsed they stopped and started again, and that's a new run which belongs at the end
        // of the list rather than back at its original place.
        let previous = entries[canon]
        let startedAt = previous.flatMap { $0.isLive(at: now) ? $0.startedAt : nil } ?? now
        entries[canon] = TypingEntry(
            nick: nick,
            activity: activity,
            startedAt: startedAt,
            expiresAt: now.addingTimeInterval(activity.lease),
            userhost: userhost
        )
        next.typing[key] = entries
        return next
    }

    /// `GET /api/networks` is the whole roster, so it decides membership as well as names.
    ///
    /// ⚠⚠ Authoritative in BOTH directions. Merging names in and never removing anything left
    /// a deleted network on screen for the life of the process — its section header in the
    /// buffer list, its entry in the join menu, its name resolving `on:` in search — with no
    /// frame able to retract it: `pruneToBurst` prunes buffers only, and `applySnapshot`
    /// merges. Deleting from this app couldn't reconcile its own delete, and a network deleted
    /// from the web survived every reconnect.
    ///
    /// ⚠ This is why `parseNetworks` refuses an unreadable body instead of reporting an empty
    /// roster: with removal in play, "we couldn't read the answer" would wipe every network
    /// the user has.
    private static func applyNetworks(_ state: ChatState, _ networks: [Network]) -> ChatState {
        var next = state
        for network in networks {
            // Merge the REST fields in without clobbering any live state the snapshot set.
            // Which fields those are is `Network`'s to say — the list lives beside the
            // declarations it tracks, after a copy kept here left `position` out (f69c30a)
            // and needed `blocked` added by hand. Reachable whenever the roster read loses a
            // race with the socket: a failed initial fetch, or a network created while the
            // app is running.
            if var existing = next.networks[network.id] {
                existing.mergeRoster(network)
                next.networks[network.id] = existing
            } else {
                next.networks[network.id] = network
            }
        }
        // Collected before mutating, matching `pruneToBurst` above. Iterating `keys` while
        // dropping is actually well-defined — the view holds its own reference, so the
        // mutation copies on write and the loop walks the pre-mutation snapshot — but that is
        // a language guarantee a reader has to know to be sure of, and one file should not
        // spell the same operation two ways.
        let named = Set(networks.map(\.id))
        let doomed = next.networks.keys.filter { !named.contains($0) }
        for id in doomed { next.dropNetwork(id) }
        return next
    }

    private static func applySnapshot(
        _ state: ChatState,
        _ networks: [NetworkSnapshot],
        globalIgnores: [IgnoreRule]
    ) -> ChatState {
        var next = state
        // Ignore rules replace wholesale, both buckets at once — the snapshot IS the account's
        // rule set, so a rule deleted while this device was away has to disappear here rather
        // than survive as a leftover. Built from the frame alone for the same reason: merging
        // the per-network buckets into what we already held would keep a rule belonging to a
        // network that has since been removed.
        var ignoresByNetwork: [Int: [IgnoreRule]] = [:]
        for snapshot in networks where !snapshot.ignoredMasks.isEmpty {
            ignoresByNetwork[snapshot.id] = snapshot.ignoredMasks
        }
        next.ignores = IgnoreSet(global: globalIgnores, byNetwork: ignoresByNetwork)
        // Relay marks replace wholesale for exactly the reason the rules above do: the snapshot IS
        // the account's set, so a bot unmarked while this device was away has to disappear here
        // rather than survive as a leftover that keeps rewriting its lines' authors.
        var relayBotsByNetwork: [Int: [RelayBot]] = [:]
        for snapshot in networks where !snapshot.relayBots.isEmpty {
            relayBotsByNetwork[snapshot.id] = snapshot.relayBots
        }
        next.relayBots = RelayBotSet(byNetwork: relayBotsByNetwork)
        // Notes replace wholesale for the same reason: the snapshot is the account's whole set,
        // so a note cleared on the web while this device was away has to be gone here rather
        // than survive as a leftover the profile screen would keep showing.
        var nickNotesByNetwork: [Int: [NickNote]] = [:]
        for snapshot in networks where !snapshot.nickNotes.isEmpty {
            nickNotesByNetwork[snapshot.id] = snapshot.nickNotes
        }
        next.nickNotes = NickNoteSet(byNetwork: nickNotesByNetwork)
        // The notify flags replace wholesale too: a channel taken off "All messages" on the web
        // while this device was away has to read that way here, not keep a leftover yes.
        next.notifyAlways = Set(networks.flatMap { snapshot in
            snapshot.notifyAlways.map { BufferKey(networkId: snapshot.id, target: $0).id }
        })
        // Metadata (lurker#607) replaces wholesale for the same reason again: the snapshot is
        // what the connection holds now, so a nick forgotten while this device was away is gone
        // here rather than left showing a stale name.
        var metadataByNetwork: [Int: [String: UserMetadata]] = [:]
        for snapshot in networks where !snapshot.userMetadata.isEmpty {
            metadataByNetwork[snapshot.id] = snapshot.userMetadata
        }
        next.userMetadata = UserMetadataSet(byNetwork: metadataByNetwork)
        // DCC chats (lurker#270) replace wholesale too: the snapshot lists every live session,
        // a disconnected network's included, so a chat that ended while this device was away is
        // gone here rather than left reading as live.
        var dccChats: [Int: [String]] = [:]
        for snapshot in networks where !snapshot.dccChats.isEmpty {
            dccChats[snapshot.id] = snapshot.dccChats
        }
        next.dccChats = dccChats
        // Offers reconcile rather than replace. One the snapshot still lists keeps the offer we
        // hold, id and `passive` flag included, so a reconnect doesn't make it a new question;
        // one we'd missed arrives new; one it doesn't list is over.
        var offers: [DccChatOffer] = []
        for snapshot in networks {
            for nick in snapshot.dccChatOffers where !offers.contains(where: { $0.isFrom(nick, on: snapshot.id) }) {
                if let held = next.dccChatOffers.first(where: { $0.isFrom(nick, on: snapshot.id) }) {
                    offers.append(held)
                } else {
                    next.lastDccChatOfferId += 1
                    offers.append(DccChatOffer(
                        id: next.lastDccChatOfferId, networkId: snapshot.id, nick: nick, passive: false
                    ))
                }
            }
        }
        next.dccChatOffers = offers
        for snapshot in networks {
            if var existing = next.networks[snapshot.id] {
                existing.state = snapshot.state
                existing.nick = snapshot.nick
                // Assigned rather than merged, nil included: the snapshot is this network's
                // whole live state, so an away cleared while this device was disconnected has
                // to disappear here. Keeping the old value would leave a stale "away" divider
                // in every buffer with no event able to retract it.
                existing.away = snapshot.away
                existing.tagSupport = snapshot.tagSupport
                existing.modeSpec = snapshot.modeSpec
                existing.metadataLimits = snapshot.metadataLimits
                next.networks[snapshot.id] = existing
            } else {
                // ⚠⚠ No name, rather than a placeholder that reads like one (#136). The
                // snapshot carries no network names at all, so a network the roster hasn't
                // named — a roster fetch that failed, or a network added from another client
                // while this app was running — arrives here nameless. The literal `"network"`
                // this used to store was indistinguishable downstream from a real name, which
                // is why the bug presented as the app calling a network "network" forever
                // instead of as a fetch that never happened. `ChatViewModel.handle` watches
                // for a nil name and re-reads the roster.
                next.networks[snapshot.id] = Network(
                    id: snapshot.id, name: nil, state: snapshot.state, nick: snapshot.nick,
                    away: snapshot.away, tagSupport: snapshot.tagSupport, modeSpec: snapshot.modeSpec,
                    metadataLimits: snapshot.metadataLimits
                )
            }
            for channel in snapshot.channels {
                let key = BufferKey(networkId: snapshot.id, target: channel.name).id
                var buffer = next.buffers[key]
                    ?? Buffer(networkId: snapshot.id, target: channel.name, kind: .channel)
                buffer.joined = true
                buffer.topic = channel.topic
                next.buffers[key] = buffer
                next.members[key] = membersAfter(next.members[key], channel.members, pending: channel.membersPending)
                next.channelModes[key] = channel.modeState
                // Third path that can materialize a row, so it owes `burstSeen` an entry
                // like the other two — otherwise the burst's closing prune could drop a
                // buffer the snapshot itself just created. Unreachable against today's
                // server (this list and the burst's enumeration are built from the same
                // live `conn.channels` map, so anything here also gets its own frame), but
                // that's a cross-repo invariant this client can't enforce and shouldn't
                // silently depend on.
                next.burstSeen.insert(key)
            }
            // The snapshot is authoritative for this network's presence — replace wholesale,
            // so a reconnect drops any stale rows for peers no longer watched.
            next.peerPresence[snapshot.id] = snapshot.peerPresence
            // Same rule for pins, and the same reason: a pin dropped from the web while this
            // device was away has to disappear here rather than survive as a leftover.
            next.pinned[snapshot.id] = snapshot.pinned
            // And for the fold: the snapshot states it for every network it names.
            if let collapsed = snapshot.collapsed {
                next.networkFoldKnown = true
                if collapsed { next.foldedNetworks.insert(snapshot.id) } else { next.foldedNetworks.remove(snapshot.id) }
            }
        }
        return next
    }


    private static func applyBacklog(
        _ state: ChatState,
        _ frameBuffer: Buffer,
        _ messages: [Message],
        hydrated: Bool,
        append: Bool,
        speakers: [Speaker]?
    ) -> ChatState {
        var next = state
        next.noteBookmarks(in: messages, networkId: frameBuffer.networkId)
        next.noteReactions(in: messages, networkId: frameBuffer.networkId, key: frameBuffer.key.id)
        next.noteRedactions(in: messages, networkId: frameBuffer.networkId, key: frameBuffer.key.id)
        let key = frameBuffer.key.id
        next.seedSpeakers(speakers, forKey: key)
        // The server named this buffer, so it survives the burst's closing prune. Recorded
        // unconditionally: outside a burst `burstSeen` is dead state that the next `snapshot`
        // clears, so there's nothing to guard against.
        next.burstSeen.insert(key)
        let prior = next.buffers[key]
        // The buffer is parked on an `around` slice below the live tail (#42). A backlog frame
        // has nothing to say about what's on screen, and every way of applying one is wrong:
        //
        //  - Appending a resume gap splices a PERMANENT hole. The gap starts at `?since=`,
        //    which `applyLive` advanced past every event it held back during the detach — so
        //    the rows between the slice and the gap were never delivered and never will be.
        //  - Replacing throws away the window the user jumped to, silently, while they're
        //    reading it.
        //  - Either way the frame's own `hasMoreNewer` (parseBacklog never sets it, so it's
        //    the `false` default) would clear the detach flag — retiring the jump-to-latest
        //    pill, resuming live appends onto the old slice, and leaving a buffer that reads
        //    as live while missing everything in between. That was the bug: jump to an old
        //    message, background the app, come back, and the reconnect's resume frame quietly
        //    stitched the present onto two months ago.
        //
        // So the log waits. Re-attaching is always a fresh `history mode:latest` fetch, which
        // is where the live tail comes from — the same call the web's `replaceBacklog` makes
        // (`vue_client/src/stores/buffers.ts:520`). Buffer-level state below still applies:
        // read counts and `joined` are slice-independent.
        let detached = prior?.hasMoreNewer == true
        var buffer = frameBuffer
        // Never un-hydrate: a later shell for an already-read buffer keeps its history.
        buffer.hydrated = hydrated || prior?.hydrated == true
        // …and never un-know the read state, for the same reason: a frame that omits
        // `lastReadId` hasn't retracted one we were already told.
        buffer.readStateKnown = frameBuffer.readStateKnown || prior?.readStateKnown == true
        // The reply count is the screen's bookkeeping, not the frame's to reset.
        buffer.historyRevision = prior?.historyRevision ?? 0
        // Which also means keeping the VALUES a pointer-less frame would otherwise overwrite
        // with its defaults. `frameBuffer` replaces `prior` wholesale, and all three of these
        // parse to 0 when absent — so a frame that says nothing about read state would
        // otherwise say "read nothing, no unreads", which is a claim it never made.
        if !frameBuffer.readStateKnown, let prior, prior.readStateKnown {
            buffer.lastReadId = prior.lastReadId
            buffer.unread = prior.unread
            buffer.highlights = prior.highlights
        }
        // The frame carries no topic — the server doesn't put one there — so assigning it
        // wholesale would blank whatever the connect `snapshot` had just set, and it ships
        // BEFORE the per-buffer backlogs it would be blanked by.
        buffer.topic = frameBuffer.topic ?? prior?.topic
        // Never un-learn the id either: a frame from a pre-id server (or a
        // synthesized row) hasn't retracted the id a real frame stated.
        buffer.bufferId = frameBuffer.bufferId ?? prior?.bufferId
        // ⚠ The `/clear` marker is deliberately NOT rescued from `prior` the way the three
        // above are. It rides the server's `bufferStateFields`, which every backlog frame
        // shares — `buildBufferBacklog`, `buildBufferShell` and the snapshot loop alike — so
        // even a shell states it, and the frame is authoritative. Rescuing it would keep a
        // marker the server has since dropped: an unclear on another device fans out a
        // `buffer-cleared`, but a reconnect right after it would restore the stale boundary.
        // A resync shell (hasMoreOlder defaults true) must not reset the paging or detach
        // state of a buffer we've already paged into or jumped within (#42) — and neither may
        // a real backlog while we're detached, for the reasons above. Only a hydrated backlog
        // for an ATTACHED buffer is the latest tail, and only it gets to say.
        if let prior, detached || (!hydrated && prior.hydrated) {
            buffer.hasMoreOlder = prior.hasMoreOlder
            buffer.hasMoreNewer = prior.hasMoreNewer
        }
        next.buffers[key] = buffer
        next.indexBufferId(buffer, key: key)
        // Not in the channel, so nobody's list and nobody typing. The live `channel-parted` clears
        // both too, but a part this device never heard — the connection dropped while the app was
        // away — reaches it only as this frame's `joined`, and the old nicklist would otherwise
        // outlive the part.
        if buffer.kind == .channel, !buffer.joined {
            next.members[key] = nil
            next.typing[key] = nil
        }

        if detached {
            // The slice stands. See above.
        } else if !hydrated {
            // Shell: register the buffer but keep any messages we already hold.
            if next.messages[key] == nil { next.messages[key] = [] }
        } else if append {
            // Resume gap slice: append past the tail, de-duping by persisted id.
            next.messages[key] = appendMerged(next.messages[key] ?? [], messages)
        } else {
            // Full / latest backlog: replace — but keep any live events that arrived after
            // the server built this backlog (id past its tail), so hydrating mid-traffic
            // (e.g. a message lands between open-buffer and its reply) can't punch a hole.
            let tail = messages.map(\.id).max() ?? 0
            let heldNewer = (next.messages[key] ?? []).filter { $0.id > tail }
            next.messages[key] = messages + heldNewer
        }
        next.maxEventId = maxEventId(next.maxEventId, frameBuffer.networkId, messages)
        return next
    }

    private static func applyLive(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        message: Message,
        now: Date
    ) -> ChatState {
        var next = state
        let key = BufferKey(networkId: networkId, target: target).id
        let existing = next.messages[key] ?? []
        if next.alreadyHolds(message, key: key) { return next }
        // ⚠⚠ A channel row comes from a persisted line or not at all (§9.1: `channel-joined` is
        // the materialization signal, and our own join's line is the persisted one that beats
        // it). An ephemeral event can name a channel we're NOT in — a refused join's `join-error`
        // is aimed at the channel it refused — and a row minted for it read joined, so the list
        // showed the refused channel and `/join`'s wait switched the user into it.
        //
        // A row fetched after the fact (`replay`) is no better evidence: it is persisted, but it
        // says where things stood, and a channel closed on this device mid-fill came back joined.
        if next.buffers[key] == nil, message.id == 0 || message.replay,
           BufferKind.of(networkId: networkId, target: target) == .channel {
            return next
        }
        if next.buffers[key] == nil {
            // A live event can be the first sign of a buffer (a new incoming DM), so
            // materialize a row for it. Unhydrated, so tapping it fetches history.
            let kind = BufferKind.of(networkId: networkId, target: target)
            next.buffers[key] = Buffer(
                networkId: networkId, target: target, kind: kind,
                // A line is no statement that we left a channel, and our own join's line lands
                // before its `channel-joined` — so a channel minted here reads joined until a
                // part or a backlog says otherwise. At the initializer's `false`, a fresh join
                // read as parted until `channel-joined` landed.
                joined: kind == .channel
            )
            // A DM that materializes mid-burst was created after the server enumerated the
            // roster, so the burst legitimately won't name it — mark it seen or the closing
            // prune would drop a buffer that just arrived.
            next.burstSeen.insert(key)
        }
        // A topic change is both a line and the topic itself. This has to sit *below* the
        // id de-dupe above, not with the parse: a `topic` event replayed by a backlog/live
        // overlap would otherwise re-apply an old topic over the current one, silently
        // reverting the channel's topic to whatever it was at replay time. The Vue client
        // hit this first and its handler carries the same warning.
        //
        // ⚠ And not at all for a row fetched after the fact (`replay`, §9.6): a gap filled from
        // the network's history is new as a row and old as state, whatever its id. The rejoin's
        // 332 and NAMES already said where things stand.
        if message.type == .topic, !message.replay {
            next.buffers[key]?.topic = message.text
            // …and who set it, from the same line: its author and its time.
            if next.buffers[key] != nil {
                next.channelModes[key, default: ChannelModeState()].topicSetBy = message.nick
                next.channelModes[key, default: ChannelModeState()].topicSetAt = message.date
            }
        }
        // Membership churn folds into the member list here, and only here — the same
        // seat below the id de-dupe the topic needs, and for the same reason: a
        // replayed join must not resurrect a member who has since parted. Backlog and
        // history replays deliberately don't fold — the snapshot/`names` list is the
        // authoritative baseline those events predate.
        // A fetched-after-the-fact row (`replay`) doesn't fold either, for the same reason.
        if !message.replay {
            next.members[key] = foldMembership(next.members[key], message)
        }
        // Who spoke here and when (#63) — the same seat below the id de-dupe as the fold above,
        // so a replayed line can't restate a speaker's recency.
        //
        // This is the half of the map no fetch supplies: the server's list was computed when it
        // built the frame, and the join-unmask rule is entirely about speech that happens after
        // that. `message`/`action` only, matching what the server's own `listSpeakers` counts —
        // a notice is a bot talking at the channel, not somebody in the conversation. Our own
        // messages don't count for the same reason they don't there: the question the filter
        // asks is whether anyone *else* was talking to this nick.
        if message.type == .message || message.type == .action, !message.isSelf,
           let nick = message.nick {
            next.speakers[key, default: SpeakerMap()].record(nick: nick, at: message.date ?? now)
        }
        // A rename carries the entry with it, so someone who spoke and then went `_afk` doesn't
        // read as a stranger when they quit ten seconds later.
        // A replayed rename carries it too: a replayed line records its speaker just above, and
        // the entry has to end up under the nick they hold now.
        if message.type == .nick, let old = message.nick, let new = message.newNick {
            next.speakers[key]?.rename(from: old, to: new)
        }
        // Anything we hear *from* this nick ends their typing run, and the same seat below
        // the id de-dupe applies for the same reason.
        //
        // This is the spec's first clear condition, not an optimization: `typing=done` is only
        // sent "when the user clears the text-input field WITHOUT sending a message"
        // (`client-tags/typing.md:38`), so a conforming client — senpai, Goguma, gamja —
        // never announces `done` on send. Without this, their message lands and the "alice is
        // typing…" line stays pinned underneath it for the rest of the lease: 6s after an
        // `active`, 30s after a `paused`. Lurker-to-Lurker hides the bug, because our own
        // composer emits a (non-spec) `done` on send.
        //
        // Covers the spec's second condition too — a part/quit/kick from someone mid-sentence
        // clears them rather than leaving a ghost typing in a channel they've left. The web
        // does the same, keyed off the resolved buffer (`stores/buffers.ts:444`).
        //
        // Not for a replayed row: an old line says nothing about who is typing now.
        if !message.replay, let speaker = message.nick?.lowercased(), next.typing[key]?[speaker] != nil {
            next.typing[key]?.removeValue(forKey: speaker)
            if next.typing[key]?.isEmpty == true { next.typing[key] = nil }
        }
        // A detached buffer (showing an `around` slice below the live tail, #42) holds live
        // events out of the log — appending them would splice a hole past the slice. Member
        // and topic state above stays current; only the message log waits.
        //
        // HELD, not dropped (`heldLive`). The re-attach fetches the latest slice, but the
        // server built that slice before this event existed, so dropping it leaves a hole at
        // the seam that nothing ever fetches again — the client can't even tell it's there.
        // Keeping it means the re-attach can put back exactly what it can't have asked for.
        //
        // `maxEventId` still advances so the resume cursor doesn't re-request an event the
        // client has already been given.
        if next.buffers[key]?.hasMoreNewer == true {
            next.heldLive[key] = trimmedToCap((next.heldLive[key] ?? []) + [message])
            next.maxEventId = maxEventId(next.maxEventId, networkId, [message])
            return next
        }
        next.messages[key] = existing + [message]
        next.maxEventId = maxEventId(next.maxEventId, networkId, [message])
        return next
    }

    /// One live membership event applied to a channel's member list. Nicks match
    /// case-insensitively throughout: servers echo inconsistent casing, and `toLowerCase`
    /// matching is house style (see `BufferKey`).
    ///
    /// Nothing seeds a list from nil (lurker#1292): nil is "the list hasn't arrived", and the
    /// `names` behind our own join brings the whole roster. Removals against nil stay nil
    /// too: a quit fans out to DM buffers too, which have no list to edit.
    private static func foldMembership(_ members: [Member]?, _ message: Message) -> [Member]? {
        switch message.type {
        case .join:
            guard let nick = message.nick, !nick.isEmpty else { return members }
            // No list, no seeding (lurker#1292): `nil` is "the list hasn't arrived", and a join
            // folded into nothing would make a one-person room that reads as held — and that a
            // pending `names` would then defer to. Our own join is no exception: the 366 that
            // follows brings the whole list, ourselves included.
            guard let list = members else { return nil }
            // Already present (e.g. the list arrived via `names` before our fold ran):
            // keep the existing entry and whatever modes/away it carries.
            guard !list.contains(where: { $0.nick.lowercased() == nick.lowercased() })
            else { return members }
            return list + [Member(nick: nick)]
        case .part, .quit:
            return removingMember(members, nick: message.nick)
        case .kick:
            // `kicked` is who left; `nick` is the actor doing the kicking.
            return removingMember(members, nick: message.kicked)
        case .nick:
            guard let old = message.nick?.lowercased(), let new = message.newNick, !new.isEmpty
            else { return members }
            return members.map { list in
                list.map { member in
                    guard member.nick.lowercased() == old else { return member }
                    return Member(
                        nick: new, modes: member.modes, away: member.away,
                        user: member.user, host: member.host
                    )
                }
            }
        default:
            return members
        }
    }

    private static func removingMember(_ members: [Member]?, nick: String?) -> [Member]? {
        guard let nick, !nick.isEmpty else { return members }
        return members.map { list in
            list.filter { $0.nick.lowercased() != nick.lowercased() }
        }
    }

    /// RPL_TOPIC on join. Unlike a `topic` event this carries no id, so there's nothing to
    /// de-dupe against — the server only sends it when it's telling us the current truth.
    ///
    /// Deliberately does not materialize a missing buffer, which `applyLive` does: a topic
    /// for a channel we have no row for is nothing to show and nowhere to show it, and the
    /// snapshot that creates the row carries the topic anyway.
    private static func applyChannelTopic(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        topic: String?
    ) -> ChatState {
        var next = state
        next.buffers[BufferKey(networkId: networkId, target: target).id]?.topic = topic
        return next
    }

    /// A `names` broadcast: replace the member list wholesale — it IS the list, the same
    /// authority the snapshot carries. Stored even if no buffer row exists yet: `members`
    /// is a side table keyed like the buffers, so an early entry creates nothing visible,
    /// and the row that makes it visible is on its way (our own join precedes `names`).
    private static func applyChannelMembers(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        members: [Member],
        pending: Bool
    ) -> ChatState {
        var next = state
        let key = BufferKey(networkId: networkId, target: target).id
        next.members[key] = membersAfter(next.members[key], members, pending: pending)
        return next
    }

    /// The member list to hold once the server sends `incoming` — which is the list, unless it is
    /// `pending` (`membersPending`, §9.1): the frame is not the list. Every connect-snapshot
    /// channel says so (lurker#1292: the snapshot carries no members, and the list arrives as a
    /// `names` with the buffer's first hydration), and so does a `names` while the server hasn't
    /// heard the channel's NAMES since it last attached (lurker#863), when `incoming` is only us
    /// plus whoever has joined since. Taking either would read as everyone leaving, so a list
    /// already held stands; with none held, something beats nothing — but an EMPTY pending list
    /// over nothing stays nothing: `nil` is what the member sheet reads as "loading", and `[]`
    /// would show "No members yet." for the round trip until the real list lands.
    private static func membersAfter(_ held: [Member]?, _ incoming: [Member], pending: Bool) -> [Member]? {
        if pending {
            if let held, !held.isEmpty { return held }
            if incoming.isEmpty { return held }
        }
        return incoming
    }

    /// A `member-update` patch: replace the matching member with the server's snapshot.
    /// Wholesale replace is safe because the server always sends the complete member
    /// (its `memberSnapshot`), never a partial. Resolve, never create — an attribute
    /// patch for a nick we don't hold has nothing to attach to (matching the web
    /// client's `updateMember`), and matching is case-insensitive because a CHGHOST
    /// echoes the nick as the server holds it, which needn't match what NAMES gave us.
    private static func applyMemberUpdate(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        member: Member
    ) -> ChatState {
        var next = state
        let key = BufferKey(networkId: networkId, target: target).id
        guard var list = next.members[key],
              let index = list.firstIndex(where: { $0.nick.lowercased() == member.nick.lowercased() })
        else { return next }
        list[index] = member
        next.members[key] = list
        return next
    }

    /// Mirror server-authoritative read counts onto the buffer. The counts are never
    /// derived locally — a `read-state` broadcast (from this device's mark-read, another
    /// device's, or any countable event) is the single source of truth.
    private static func applyReadState(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        lastReadId: Int,
        unread: Int,
        highlights: Int
    ) -> ChatState {
        var next = state
        let key = BufferKey(networkId: networkId, target: target).id
        guard var buffer = next.buffers[key] else { return next }
        buffer.lastReadId = lastReadId
        buffer.unread = unread
        buffer.highlights = highlights
        // This frame carries the pointer by definition, so it's one of the two that can say
        // the read state is known (see `Buffer.readStateKnown`).
        buffer.readStateKnown = true
        next.buffers[key] = buffer
        return next
    }

    /// Splice a `history` page in: `before` prepends older, `after` appends newer,
    /// `latest`/`around` replace. Always de-dupes by persisted id — a page can overlap
    /// events the live fan-out already delivered.
    private static func applyHistory(
        _ state: ChatState,
        networkId: Int?,
        target: String,
        events: [Message],
        mode: HistoryMode,
        hasMoreOlder: Bool,
        hasMoreNewer: Bool,
        speakers: [Speaker]?,
        anchorMissing: Bool = false
    ) -> ChatState {
        var next = state
        let key = BufferKey(networkId: networkId, target: target).id
        // An `around` for a message the server no longer has answers with an empty slice and
        // "no history either side" — about the anchor, not the buffer. Installing it used to
        // replace a loaded buffer with nothing, hydrated, nowhere to page: "No messages yet"
        // over a channel full of them, and a later jump refused its fetch on the strength of
        // it. Only the reply count moves, so the screen's watch sees its answer and the jump
        // gives up where the reader already is.
        if mode == .around, anchorMissing {
            next.buffers[key]?.historyRevision &+= 1
            return next
        }
        next.noteBookmarks(in: events, networkId: networkId)
        next.noteReactions(in: events, networkId: networkId, key: key)
        next.noteRedactions(in: events, networkId: networkId, key: key)
        next.seedSpeakers(speakers, forKey: key)
        let existing = next.messages[key] ?? []
        let wasDetached = next.buffers[key]?.hasMoreNewer == true
        switch mode {
        case .before:
            let held = Set(existing.compactMap { $0.id != 0 ? $0.id : nil })
            next.messages[key] = events.filter { $0.id == 0 || !held.contains($0.id) } + existing
        case .after:
            next.messages[key] = appendMerged(existing, events)
        case .latest:
            // Return-to-live: replace, but keep live events newer than this slice's tail so a
            // message that outran the fetch isn't dropped (the slice is at the tail, so there's
            // no gap).
            let tail = events.map(\.id).max() ?? 0
            next.messages[key] = events + existing.filter { $0.id > tail }
        case .around:
            // A jump slice is centered on an arbitrary (possibly old) message, so anything
            // already held is on the far side of a gap — keeping it would splice the old window
            // onto unrelated newer messages. Replace outright, like the web's applyAroundSlice.
            next.messages[key] = events
        }
        if var buffer = next.buffers[key] {
            buffer.hydrated = true
            // The slice-replacing modes only — the ones a screen waits on by count. A page
            // (`before`/`after`) can be in flight when a jump starts and land first; counting
            // it would answer the jump's request and abandon the jump onto the stale window.
            if mode == .around || mode == .latest { buffer.historyRevision &+= 1 }
            if mode != .after { buffer.hasMoreOlder = hasMoreOlder } // `after` pages newer
            // Detach state (#42): an `around` slice may sit below the tail → detached; `latest`
            // is the tail → re-attached; `after` carries whether newer remains. `before` pages
            // older within whatever attachment we already have, so it's left untouched.
            switch mode {
            case .around, .after: buffer.hasMoreNewer = hasMoreNewer
            case .latest: buffer.hasMoreNewer = false
            case .before: break
            }
            next.buffers[key] = buffer
        }
        // Detach transitions decide what happens to the events held aside while detached.
        switch (wasDetached, next.buffers[key]?.hasMoreNewer == true) {
        case (_, true) where mode == .around:
            // A fresh jump. Whatever was held belongs to the window we just left, and this
            // slice is somewhere else entirely — start the hold over.
            next.heldLive[key] = []
        case (true, false):
            // Re-attached. The slice we just fetched is the server's answer as of the moment
            // it ran the query; everything said *after* that is what we've been holding, and
            // it is contiguous with the slice's tail because the socket delivered every one of
            // them. Anything at or below the tail is already in the slice — `appendMerged`
            // de-dupes those by id.
            let held = next.heldLive.removeValue(forKey: key) ?? []
            let tail = (next.messages[key] ?? []).map(\.id).max() ?? 0
            // `id == 0` is an ephemeral the server never persisted — a `ctcp` or `e2e` status
            // line — so no fetch can ever contain it and no id can place it. It survives on
            // the same terms it does everywhere else in the store (`appendMerged`): always
            // kept, always appended. Comparing it against the tail would discard every one of
            // them (0 is never greater), which is precisely the loss this hold exists to stop,
            // and the only kind of it that's unrecoverable.
            next.messages[key] = appendMerged(
                next.messages[key] ?? [], held.filter { $0.id == 0 || $0.id > tail }
            )
        default:
            break
        }
        next.maxEventId = maxEventId(next.maxEventId, networkId, events)
        return next
    }

    /// How many live events a single detached buffer holds before the oldest start falling off.
    ///
    /// Generous next to what re-attaching actually fetches (a `latest` slice is a couple of
    /// hundred rows), which is the number that has to be covered — see `ChatState.heldLive`.
    /// Bounded at all because a buffer can sit detached indefinitely: leave a jump slice open
    /// on a busy channel overnight and an unbounded hold is the session's whole traffic.
    private static let heldLiveCap = 500

    private static func trimmedToCap(_ held: [Message]) -> [Message] {
        held.count > heldLiveCap ? Array(held.suffix(heldLiveCap)) : held
    }

    /// Append `incoming` onto `existing`, dropping any persisted id already present.
    private static func appendMerged(_ existing: [Message], _ incoming: [Message]) -> [Message] {
        let seen = Set(existing.compactMap { $0.id != 0 ? $0.id : nil })
        return existing + incoming.filter { $0.id == 0 || !seen.contains($0.id) }
    }

    /// The `?since=` watermark. The system buffer (nil networkId) is skipped — it has a
    /// separate id space, so its ids must not pollute the resume cursor.
    private static func maxEventId(_ current: Int, _ networkId: Int?, _ messages: [Message]) -> Int {
        guard networkId != nil else { return current }
        return max(current, messages.map(\.id).max() ?? 0)
    }
}
