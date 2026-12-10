// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Foundation

/// A parsed, typed update from the server — REST or WS — for the store to fold in.
/// Parsing the raw JSON into these here keeps the JSON layer an implementation detail
/// the store and UI never see.
enum ServerFrame: Equatable, Sendable {
    /// REST `GET /api/networks`: the roster (names live here, not in the snapshot).
    case networks([Network])

    /// WS `snapshot`: live per-network state + joined channels and their members.
    ///
    /// **Not authoritative for which buffers exist.** Its per-network `channels` is empty for
    /// every network without a live connection, and is read before auto-rejoin JOINs land even
    /// for one that has it. DMs and `:server:` logs aren't in it at all — they arrive as
    /// separate `backlog` frames afterwards. Use `backlogComplete` to know the burst is done.
    ///
    /// `globalIgnores` is the un-scoped half of the ignore rules (lurker #350) — rules that
    /// apply on every network, so they belong to no network blob. Spelled out as its own
    /// value rather than hidden in a default because a snapshot that dropped it would leave
    /// the most common kind of rule silently inert until the next time one was edited.
    ///
    /// `uploadLimits` are the account's advertised upload cap (lurker#627) and static-image
    /// dimension (lurker#872), refreshed on every reconnect. **Each nil is "the server didn't
    /// say", not "no limit"** — an instance older than the field is a normal condition, and
    /// reading its silence as a number would be the guess these replaced. See
    /// `Uploads.compressionTarget(advertised:)` and `ImageShrink`.
    ///
    /// They belong to the account rather than to any network, so they ride the frame the way
    /// `globalIgnores` does — grouped as one struct, because a third and fourth positional
    /// value is where a tuple stops being readable.
    ///
    /// `cursor` is the global max message id, sent on a fresh connect only (§4.3). The shell
    /// backlogs that follow carry no rows, so it is the only thing that moves the resume
    /// cursor past the server logs; nil on a resume, which already has one.
    case snapshot(
        [NetworkSnapshot], globalIgnores: [IgnoreRule], uploadLimits: UploadLimits, cursor: Int? = nil
    )

    /// WS `backlog-complete`: the terminal frame of a snapshot burst (lurker #635).
    ///
    /// The only frame that says "that's all of it". The server sends it last on every
    /// snapshot — connect, in-band resync, fresh-network re-emit — and deliberately *not* at
    /// all if the burst throws partway, since a truncated snapshot has proved nothing about
    /// the buffers it never reached. So it means "the roster you have is the whole roster",
    /// which is exactly what an empty list needs before it can claim to be empty.
    case backlogComplete

    /// WS `backlog`: a buffer, plus its history when `hydrated`. A shell arrives
    /// unhydrated with no events (the "fetch on open" marker).
    ///
    /// `append` distinguishes a `?since=` resume slice that carries only the gap
    /// (`reset:false` → append it) from a full/latest backlog or an oversized-gap reset
    /// (`reset:true` or no `reset` field → replace wholesale). Getting this wrong
    /// silently wipes pre-gap history the moment resume (#4) starts sending `?since`.
    ///
    /// `speakers` is nil when the frame didn't carry the field at all, which the wire treats as
    /// different from an empty list: a shell deliberately omits it (`wsHub.ts`'s
    /// `buildBufferShell`) precisely so a client that *replaces* on this field can't be made to
    /// wipe a map it already holds. This client merges either way (`ChatState.seedSpeakers`), so
    /// both spellings are a no-op here — the optionality mirrors the wire rather than branching
    /// behavior, and it's the honest shape for a field a server may simply not send.
    case backlog(
        buffer: Buffer, messages: [Message], hydrated: Bool, append: Bool, speakers: [Speaker]?
    )

    /// WS `irc`: one live event, its fields spread flat on the frame.
    case live(networkId: Int?, target: String, message: Message)

    /// WS `history`: a paginated slice for an already-open buffer (distinct from
    /// `backlog`, which is connect-time / open-buffer hydration). `mode` decides how the
    /// store splices it in — `before` prepends, `after` appends, `latest`/`around` replace.
    /// `events` is always oldest-first.
    ///
    /// Every history reply carries `speakers` (see the `backlog` note for why it's optional
    /// anyway). This is the *primary* way the map loads: a fresh connect ships shells, so a
    /// buffer's first real speaker list arrives with the `latest` fetch its first open makes.
    /// `anchorMissing`: an `around` reply whose anchor the server no longer has (pruned since it
    /// was quoted). The server answers it with an empty slice and no history either side, which
    /// is not a description of the buffer — the store leaves what it holds alone.
    case history(
        networkId: Int?,
        target: String,
        events: [Message],
        mode: HistoryMode,
        hasMoreOlder: Bool,
        hasMoreNewer: Bool,
        speakers: [Speaker]?,
        anchorMissing: Bool = false
    )

    /// WS `buffer-cleared`: the `/clear` marker moved (#121). Sent to the device that asked
    /// **and** fanned out to the account's others — the marker is server-side per-user state,
    /// so a clear on the desktop has to take effect on the phone.
    ///
    /// `clearedBeforeId == 0` with a nil `clearedAt` is the UNDO ("Show earlier messages" /
    /// `/clear off`), not a malformed frame: it is how the server says the marker is gone.
    case bufferCleared(networkId: Int?, target: String, clearedBeforeId: Int, clearedAt: Date?)

    /// A `channel-topic` event: RPL_TOPIC on join, i.e. "here's the topic" rather than
    /// "someone changed it". Ephemeral and silent — it carries no id and prints no line,
    /// which is why it's lifted out of `irc` into its own frame instead of arriving as a
    /// `Message` nothing would render. A topic *change* is a `topic` event and stays a
    /// message, because it's also something the channel said.
    ///
    /// `meta` is the 333 setter and time, when the frame stated them — nil leaves the held pair
    /// alone, a value replaces both (either half may itself be nil: a 333 can carry the time alone).
    case channelTopic(networkId: Int?, target: String, topic: String?, meta: TopicMeta? = nil)

    /// A `channel-modes` event (§7.2): the channel's whole mode state — every set letter, the
    /// values of set param modes, and its creation time. ⚠ Never the key; `k` is a letter only.
    /// Ephemeral and silent, like `channelTopic`.
    case channelModes(networkId: Int?, target: String, modes: String, params: [String: String], createdAt: Date?)

    /// Live `mode-spec` (§5.1): the network's channel-mode vocabulary. Arrives once the
    /// registration burst ends (the snapshot says nil until then) and again whenever a later
    /// 005 changes it.
    case modeSpec(networkId: Int, spec: ModeSpec?)

    /// A `names` event: the channel's full member list, replacing whatever we hold. The
    /// server sends it on our own join and re-broadcasts it whenever it re-learns the
    /// list wholesale (a prefix-mode change, a WHO ident/host backfill, an away flip via
    /// away-notify). Ephemeral and silent, like `channelTopic` — state, not a line.
    ///
    /// `pending` is the server's `membersPending` (§9.1): it hasn't heard this channel's NAMES
    /// since it last connected or attached, so `members` is only who it has learned of so far.
    case channelMembers(networkId: Int?, target: String, members: [Member], pending: Bool = false)

    /// A `member-update` event: one member's current snapshot, patched onto the list in
    /// place. The server's incremental alternative to re-broadcasting `names` for a
    /// one-nick edit (a chghost, an account change). Also ephemeral and silent.
    case memberUpdate(networkId: Int?, target: String, member: Member)

    /// A `channel-joined` event: **we** are in this channel (lurker `CLIENT_PROTOCOL.md` §9.1).
    /// A join request is only intent, so this is the one thing that says a join landed — ours,
    /// a reconnect's rejoin, or the channel a 470 forward actually put us in. It materializes
    /// the buffer when we hold no row, and marks the row `joined` either way.
    ///
    /// Lifted out of `irc` like `channelTopic`: no id, nothing to render. As a live event it
    /// minted a row with `joined` false and never set it on a row we already held — so once a
    /// reconnect re-sent a network's buffers as parted, nothing marked them joined again.
    case channelJoined(networkId: Int?, target: String)

    /// A `channel-parted` event: we left, were kicked, were forwarded away (470), or lost the
    /// IRC connection, which parts every joined channel at once (lurker#915). Resolve, never
    /// materialize: mark the row parted, keep its history, drop its members — and with no row,
    /// do nothing, which is what a forward's part for a name we never had needs.
    case channelParted(networkId: Int?, target: String)

    /// A `join-error` event: the server refused a join — invite-only, banned, a bad key, full, too
    /// many channels, or it wants a registered nick (#57). Aimed at the channel it refused, which
    /// we're not in, so the store records nothing and creates no row (a row made for it read
    /// joined, #168). The view model tells the user when this device asked. `reason` is ready to
    /// show: "This channel is invite-only."
    case joinError(networkId: Int?, target: String, reason: String)

    /// An `own-nick` event: *our* nick on this network changed — by `/nick`, or because
    /// services renamed us. Network-scoped and target-less, like `peer-presence`.
    ///
    /// Silent by design: the visible line is the ordinary `nick` event fanned out to each
    /// shared channel, and this frame is only the state behind it. Without it `Network.nick`
    /// is whatever the last connect snapshot said, and everything that asks "is this me?"
    /// — the `.smart` tier's own-churn exemption (#63), the member list's self marking,
    /// nick-completion's exclusion of ourselves — answers with a nick we no longer have.
    case ownNick(networkId: Int, nick: String)

    /// A `state` event: this network's connection moved (`connecting` → `connected`, a drop
    /// to `disconnected`, a `reconnecting` backoff).
    ///
    /// The server publishes one on every transition, including a re-assertion of the state
    /// it was already in, precisely so a client that attached late is never wrong. Nothing
    /// else carries this: the connect `snapshot` states each network's connection once, and
    /// without this frame that value stands for the whole session — every status light
    /// frozen at whatever was true when the socket opened.
    ///
    /// `nick` is nil except on the connect transition, where the server sends it alongside.
    /// Nil means "unchanged", never "empty" — blanking `Network.nick` on a disconnect would
    /// break every "is this me?" test the way a missing `own-nick` does.
    case networkState(networkId: Int, state: ConnectionState, nick: String?)

    /// WS `read-state`: server-authoritative read counts for a buffer, broadcast to all of
    /// the user's devices (after a mark-read, or any countable event). The client mirrors
    /// these onto the buffer — it never derives unread/highlight counts locally.
    case readState(networkId: Int?, target: String, lastReadId: Int, unread: Int, highlights: Int)

    /// WS `favorites-changed`: the user's buffer favorites — the Friends/Contacts
    /// successor — as ONE global ordered list spanning networks. Sent in the connect
    /// burst and re-sent wholesale on every favorite/unfavorite/reorder/merge, so the
    /// store simply replaces what it held.
    case favoritesChanged([FavoriteEntry])

    /// WS `categories-changed` (2.9.0): every custom category, in sidebar order, each with its
    /// buffers in order. Sent in the connect burst and whole after each change, so the store
    /// replaces what it held. No frame at all is an older server, and no categories.
    ///
    /// `sections` is the built-in sections' folds from the same frame; a side it didn't state is
    /// left as it is.
    case categoriesChanged([BufferCategory], sections: SectionFolds)

    /// WS `network-collapsed-changed`: one network was folded to its header or opened again
    /// (lurker#1432), on any of the account's devices. View state only.
    case networkCollapsedChanged(networkId: Int, collapsed: Bool)

    /// WS `bookmark-updated`: a message was saved or unsaved, on any of the account's
    /// devices — including this one. The server echoes to every socket rather than
    /// answering the sender alone, so this is the single source of truth for the toggle
    /// and nothing needs to guess optimistically.
    ///
    /// Note there is no bookmark *snapshot* to pair with it: a save the client never
    /// witnessed arrives on the `bookmarked` flag of the message row itself. So a
    /// `saved: false` for an id the store never knew about is normal, not a lost update —
    /// it just means that line isn't loaded here.
    case bookmarkUpdated(messageId: Int, saved: Bool)

    /// WS `draft-snapshot` (connect burst, frame 2): every composer draft the account has
    /// saved. Authoritative for the buffers it lists and the ones it doesn't — except where this
    /// device has an edit the server hasn't heard yet (`DraftSync`).
    case draftSnapshot([DraftEntry])

    /// WS `draft-updated`: another device (or a rename/merge) changed one buffer's draft.
    /// Never echoed to the socket that wrote it.
    case draftUpdated(DraftEntry)

    /// WS `reaction`: an IRCv3 reaction was added or (with `remove`) taken back on a stored
    /// line, by anyone, ours included — the network's echo is the only thing that ever lights a
    /// reaction up here (iOS #183). Patches a line we may not hold; never reopens a buffer.
    case reaction(ReactionChange)

    /// WS `message-redacted` (lurker#1013): the line was deleted, by its author or an op. Its
    /// text is gone and its reactions came down with it. Patches a line we may hold; never
    /// reopens a buffer.
    case messageRedacted(MessageRedacted)

    /// WS `reactions-sync`: the answer to `sync-reactions`. Every id in `messageIds` is
    /// authoritative — one absent from `reactions` has none standing now. `redactions` names the
    /// lines among them deleted meanwhile (§5.3), each applied as a `message-redacted` would be.
    case reactionsSync(messageIds: [Int], reactions: [Int: [MessageReaction]], redactions: [Int: Redaction] = [:])

    /// Live `react-support` (§7.2): which tags can go out on this network changed — the burst
    /// ended (CLIENTTAGDENY rides a 005 after the snapshot), or a later 005 moved it.
    case reactSupport(networkId: Int, support: TagSupport)

    /// WS `upload-progress`: how far along the server is with an upload *this* device is
    /// running (#47), correlated by the `progressToken` we put in the multipart body.
    ///
    /// **The one frame that never reaches the store** — it is an answer to something this device
    /// started, not state the account owns. It also fans out to every socket the user has open —
    /// two devices uploading at once would otherwise drive each other's readouts — so
    /// `LurkerClient` matches the token against its in-flight uploads and drops anything it
    /// didn't ask for.
    ///
    /// ⚠ It used to be one of two. `search-result` was correlated the same way until search
    /// became a REST read (#123), which is why the interception in `LurkerClient` now has a
    /// single case in it.
    case uploadProgress(token: String, progress: UploadServerProgress)

    /// WS `buffer-closed`: the user closed this buffer — from *any* of their devices.
    /// Drop it from the model entirely: closed is absent (lurker `CLIENT_PROTOCOL.md` §9.1).
    ///
    /// This is the only buffer-lifecycle frame that needs a handler, and it's the only one
    /// that travels alone. `buffer-opened` and `buffer-reopened` both arrive alongside
    /// something that already materializes the buffer — an `open-buffer` reply ships a
    /// `backlog` with it, and a reopen is caused by an event that arrives as a normal `irc`
    /// frame. Closing has no such companion, which is exactly why its absence was invisible:
    /// opening a buffer on the web propagated here fine, closing one silently didn't, and the
    /// stale row sat in the list until the app was relaunched.
    ///
    /// Dropping rather than flagging is deliberate and matches the web client: the server
    /// keeps the buffer's history, so a reopen restores it in full and there is nothing local
    /// worth preserving. `Buffer.state` has no `closed` case for the same reason.
    case bufferClosed(networkId: Int?, target: String)

    /// A buffer kept its identity and changed names (protocol §9.7) — today, a
    /// DM following its peer's /nick. Like `bufferClosed`, this travels alone:
    /// nothing else re-materializes the buffer under its new name, so an
    /// unhandled rename strands the old row AND phantoms a new one when the
    /// next live event arrives. `bufferId` is the surviving buffer's stable id
    /// (it did not change); `merged` means a stale buffer already held `to` and
    /// was absorbed — `mergedFromBufferId` names it, and the survivor's history
    /// interleaves server-side (wipe and re-hydrate, never guess).
    case bufferRenamed(
        networkId: Int?,
        from: String,
        to: String,
        bufferId: Int?,
        merged: Bool,
        mergedFromBufferId: Int?
    )

    /// WS `ignore-list-updated`: one scope's ignore rules, re-sent whole (lurker #301).
    ///
    /// `networkId` nil means the global bucket, a number means that network's own — the
    /// server fans one or the other, never both, and the client replaces the matching bucket.
    /// Note this is the opposite of the nil convention buffer frames use, where nil means the
    /// app-scoped system buffer: an ignore scope of "no network" is *every* network.
    ///
    /// Fanned to every one of the account's devices, which is the point — rules are authored
    /// on the web (`/ignore`, the settings pane) and this client has no editor, so this frame
    /// is the whole of how a rule reaches the phone mid-session. It also carries the expiry
    /// sweeper's deletions, so a `-time` rule stops applying here without a reconnect.
    case ignoreListUpdated(networkId: Int?, rules: [IgnoreRule])

    /// WS `relay-bot-updated`: one nick was marked or unmarked as a relay/bridge bot (#277).
    ///
    /// One nick per frame, not a network's whole list — so the store patches rather than replaces
    /// (see `RelayBotSet.applying`). `marked` false is the clear, and `pattern` is the custom
    /// envelope template, empty for the built-in formats.
    ///
    /// Fanned to every one of the account's devices, including the one that asked, which is why
    /// nothing here is applied optimistically: this frame is the mark, and a mark made in a
    /// browser reaches the phone by exactly this route.
    ///
    /// Unlike `ignoreListUpdated`, `networkId` is a plain number: a relay mark is always about one
    /// connection, so there is no global bucket for a nil to mean.
    case relayBotUpdated(networkId: Int, nick: String, marked: Bool, pattern: String)

    /// WS `nick-note-updated`: the note about one nick was written or cleared (#12).
    ///
    /// Same shape and same rules as `relayBotUpdated` above — one nick per frame, fanned to
    /// every device including the one that asked, so nothing is applied optimistically. An
    /// empty `note` is the clear; that's the server's own encoding (`setNickNote.ts` deletes
    /// the row for an empty string and echoes `note: ''`), not a convention invented here.
    case nickNoteUpdated(networkId: Int, nick: String, note: String, updatedAt: Date?)

    /// WS `channel-notify-changed`: one channel's `notify_always` flag was set or cleared — the
    /// "All messages" rung of the notification ladder (lurker#359, Mobile lurker#1087).
    ///
    /// One channel per frame, fanned to every device including the one that asked, so nothing
    /// is applied optimistically: this frame is the change, whichever client made it.
    ///
    /// `bufferId` is the server's id for the channel's buffer, nil when it has none. It rides
    /// along as the frame carries it; the store keys the flag by network and target, as the
    /// snapshot that seeds it does.
    case channelNotifyChanged(networkId: Int, target: String, bufferId: Int?, notifyAlways: Bool)

    /// A `whois_result` ephemeral (rides `irc`, `type:"whois_result"`) — a WHOIS reply (#12).
    ///
    /// ⚠⚠ It carries **no target**, so it has to be recognised above `parseIrc`'s target guard
    /// or it is dropped. It is about a person on a network, not about a conversation: the
    /// screen that asked is the one waiting for it, and the server buffer separately gets the
    /// raw numerics through the ordinary `raw` path.
    ///
    /// A reply whose `error` is `not_found` IS an answer — see `WhoisResult.isNotFound` for
    /// where that signal actually comes from, which is not where it looks like it comes from.
    case whoisResult(networkId: Int, whois: WhoisResult)

    /// A `peer-presence` ephemeral (rides `irc`, `type:"peer-presence"`, network-scoped via a
    /// `:server:<id>` target): a watched nick changed state. `state` is nil when the server
    /// reports no known state, which the store reads as `unknown`.
    case peerPresence(networkId: Int, nick: String, state: PresenceState?)

    /// A `user-metadata` ephemeral (rides `irc`, `type:"user-metadata"`, network-scoped via a
    /// `:server:<id>` target): a nick's whole IRCv3 metadata record, to replace what we hold
    /// (lurker#607, Mobile lurker#1203). `values` nil forgets the nick — a rename arrives as the
    /// old nick's nil, then the new nick's record.
    ///
    /// ⚠ Like `peer-presence`, recognised above the target guard and never a line: left to fall
    /// through, every profile change on the network drew an empty row in the server buffer.
    case userMetadata(networkId: Int, nick: String, values: UserMetadata?)

    /// WS `avatar-sets-changed`: the account's uploaded avatar tile sets changed on some device
    /// (lurker#607). No payload — re-read `GET /api/avatar-sets`.
    case avatarSetsChanged

    /// An `away-state` ephemeral (rides `irc`, `type:"away-state"`, network-scoped via a
    /// `:server:<id>` target): *your own* away state changed — from this device, another one,
    /// or the server's own idle auto-away.
    ///
    /// `away` is nil when the account has no away on record. The server sends that literally
    /// (`away: null` when there's no `since`), so it's a value to store rather than a frame to
    /// drop: it is how "cleared" arrives.
    case awayState(networkId: Int, away: AwayState?)

    /// A `dcc-chat-offer` ephemeral (lurker#270): `nick` wants to open a DCC chat with us.
    /// Nothing is dialled until we accept. Network-scoped via a `:server:<id>` carrier target;
    /// the peer rides in `from`, not `target`.
    case dccChatOffer(networkId: Int, nick: String, passive: Bool)

    /// A `dcc-chat-offer-closed` ephemeral: `nick`'s offer is gone — accepted, declined,
    /// expired or torn down. Whatever was asking about it should stop.
    case dccChatOfferClosed(networkId: Int, nick: String)

    /// A `dcc-chat-state` ephemeral: a session with `nick` opened (`live`) or ended. The live set
    /// also rides every snapshot, which is what a fresh connect reads.
    case dccChatState(networkId: Int, nick: String, live: Bool)

    /// An `invite` ephemeral naming us: `from` invited us to `channel`. Network-scoped via a
    /// `:server:<id>` carrier, like the DCC offer. Nothing is stored; the system buffer's line
    /// is the record, and this is only the moment to offer a Join. `userhost` is the inviter's,
    /// for the ignore check.
    case invited(networkId: Int, channel: String, from: String, userhost: String? = nil)

    /// A `callerid-blocked` ephemeral (lurker#1184): `from` messaged us and our caller ID (+g)
    /// discarded it. The invite's shape, on a `:server:<id>` carrier. Nothing is stored; the
    /// system buffer's line is the record, and this is the moment to offer an `ACCEPT`. The
    /// server has already skipped ignored nicks, so there's no check to make here.
    case callerIdBlocked(networkId: Int, from: String)

    /// WS `pins-changed`: this network's pinned buffers, in the user's order.
    ///
    /// Authoritative and wholesale — the server re-sends the whole list on every pin, unpin
    /// and reorder — so the store replaces rather than patches. Sent per network, so it says
    /// nothing about the others.
    case pinsChanged(networkId: Int, pinned: [String])

    /// A `typing` ephemeral (rides `irc`, `type:"typing"`): a peer's `+typing` tag, scoped to
    /// the channel or DM they're composing in. `activity` is nil for `done` and for anything
    /// unrecognized, which the store reads as "stop showing them".
    ///
    /// Our *own* typing never arrives here: under `echo-message` the server sees its own
    /// TAGMSG reflect back and drops it, case-folded, before publishing
    /// (`ircConnection.ts:2621`). So the client deliberately does not re-check for self —
    /// that verdict has an owner, and duplicating it would just be a second place to get the
    /// case-folding wrong.
    case typing(
        networkId: Int?,
        target: String,
        nick: String,
        activity: TypingActivity?,
        userhost: String?
    )

    /// REST `GET /api/settings/bootstrap`: the registry plus the user's *stored* values.
    /// Defaults are not merged in — see `Settings.effective`.
    case settingsBootstrap(registry: [String: SettingOption], values: [String: SettingValue])

    /// WS `settings`: the keys that just changed, fanned out to every device (including the
    /// echo of this client's own `PATCH`). A patch, never a full set.
    ///
    /// ⚠⚠ `uploadLimits` ride this frame **only when a limit was actually touched** — the
    /// server recomputes and re-sends both when `uploads.image.max_upload_mb` or
    /// `uploads.image.max_dimension` is among the changes, and omits them otherwise. So nil
    /// here means "unchanged", NOT "no limit", and the store must patch each conditionally
    /// rather than assign it. Overwriting with nil would drop the advertised numbers on every
    /// unrelated settings change the user made.
    case settingsChanged([String: SettingValue], uploadLimits: UploadLimits)

    /// The `{values}` a REST reply carries (`PATCH /api/settings`) — the user's complete stored
    /// set — and the `keys` that write sent. Only those keys are taken from it (see
    /// `Settings.applyStored`): a key set back to its default is dropped server-side and comes
    /// back as an absence that a merge would never notice, and the rest of the set is no newer
    /// than what we hold — a reply landing after another write would put its old value back.
    case settingsValues([String: SettingValue], keys: Set<String>)

    /// WS `send-result`: ack for a send/action/notice, keyed by the client's clientId.
    case sendResult(clientId: String?, ok: Bool, error: String?)

    /// WS `error`.
    case serverError(String)

    /// A 401 mid-session (REST or the WS upgrade): the token expired or was revoked
    /// from another device. The owner drops to sign-in rather than a dead-end (#3).
    case unauthorized

    /// The WS upgrade was refused with 426: the server no longer serves the protocol version
    /// this build announced (#17). The owner stops reconnecting rather than retrying forever.
    case incompatible(Incompatibility)

    /// Socket opened. Reconnect/resume is #4.
    case socketOpen

    /// Socket closed or failed.
    case socketClosed(reason: String?, code: Int?)

    /// A frame we parse but the 1.0 foundation doesn't act on yet.
    case ignored
}

/// The four `history` request modes. `before`/`after` page older/newer, `around` jumps
/// to a message, `latest` returns to the live tail. See the server's `history` verb.
public enum HistoryMode: String, Equatable, Sendable {
    case before
    case after
    case around
    case latest
}

/// The per-network live view from the WS `snapshot` (no `name` — see `.networks`).
struct NetworkSnapshot: Equatable, Sendable {
    let id: Int
    let state: ConnectionState
    let nick: String
    let channels: [ChannelSnapshot]
    /// Watched-peer presence for this network, `lowercased nick → state`. The connect-time
    /// seed the live `peer-presence` events then patch. Defaulted so the many existing
    /// snapshot call sites that predate presence don't have to name it.
    var peerPresence: [String: PresenceState] = [:]
    /// This network's own ignore rules — the connect-time seed for the per-network bucket
    /// that `ignore-list-updated` then replaces. Rules with no network scope ride the
    /// snapshot frame itself (`globalIgnores`), not this.
    var ignoredMasks: [IgnoreRule] = []
    /// The nicks marked as relay/bridge bots on this network (#277) — the connect-time seed that
    /// live `relay-bot-updated` frames then patch. Defaulted, like the fields above it, so the
    /// snapshot call sites that predate the feature don't have to name it.
    var relayBots: [RelayBot] = []
    /// This account's notes about nicks on this network (#12) — the connect-time seed that live
    /// `nick-note-updated` frames then patch. Defaulted like its neighbours.
    var nickNotes: [NickNote] = []
    /// The channels on this network whose `notify_always` flag is on (lurker#359) — the
    /// connect-time seed that live `channel-notify-changed` frames then patch. Only the
    /// channels that have it; absent is off. Defaulted like its neighbours.
    var notifyAlways: [String] = []
    /// Your own away state on this network (#68) — the connect-time seed for what live
    /// `away-state` events then replace. Nil when the server reports none, which is the
    /// normal case for a user who has never been away.
    var away: AwayState?
    /// The targets this network's buffers are pinned to, in the user's order — the
    /// connect-time seed for what live `pins-changed` frames then replace.
    ///
    /// Ordered, so it's an array and not a set: the order IS the payload. It is also a
    /// superset of what can be shown, since a pin row survives its buffer being parted or
    /// closed.
    var pinned: [String] = []
    /// Whether the buffer list folds this network down to its header (lurker#1432): the
    /// connect-time seed for what `network-collapsed-changed` then replaces. Nil from a server
    /// that predates the fold and says nothing.
    var collapsed: Bool?
    /// Peers with a live DCC chat on this network (lurker#270) — listed for a disconnected
    /// network too, because a chat's socket outlives the IRC link.
    var dccChats: [String] = []
    /// Peers whose DCC chat offer to us still awaits an answer.
    var dccChatOffers: [String] = []
    /// Which tags can be sent on this network — reactions, taking ours back, reply tags (§5.1).
    /// None until the registration burst ends, then kept current by `react-support`.
    var tagSupport = TagSupport.nothing
    /// The network's channel-mode vocabulary (§5.1). ⚠ Nil until the registration burst ends —
    /// "unknown", not the RFC defaults — then kept current by `mode-spec`.
    var modeSpec: ModeSpec?
    /// Every nick's IRCv3 metadata this connection holds, `folded nick → record` (lurker#607) —
    /// the connect-time seed that live `user-metadata` events then patch. Empty on a server that
    /// predates it. Defaulted like its neighbours.
    var userMetadata: [String: UserMetadata] = [:]
    /// What the network can carry, or nil without `draft/metadata-2` (and on an older server).
    var metadataLimits: MetadataLimits?
}

struct ChannelSnapshot: Equatable, Sendable {
    let name: String
    let topic: String?
    let members: [Member]
    /// Modes, param values, creation time and the topic's setter — never the key.
    var modeState = ChannelModeState()
    /// The server's `membersPending` (§9.1) — see `ServerFrame.channelMembers`.
    var membersPending = false
}

/// Who set a channel's topic and when — 333, or a live TOPIC. Either half may be nil.
public struct TopicMeta: Equatable, Sendable {
    public let setBy: String?
    public let setAt: Date?

    public init(setBy: String?, setAt: Date?) {
        self.setBy = setBy
        self.setAt = setAt
    }
}

/// What an acked verb answered (§6): `send-result` with the verb's result as `data`. Read by
/// `LurkerClient.request`, never by the store.
public struct VerbReply: Equatable, Sendable {
    public let ok: Bool
    /// The refusal code — `not-connected`, `refused`, `no-reply`, … — or `no-answer` /
    /// `connection-lost` when nothing came back.
    public let error: String?
    /// For a `refused` list fetch: the IRC numeric and the server's sentence.
    public let numeric: String?
    public let text: String?
    /// A list fetch's entries.
    public let entries: [ModeListEntry]?

    public init(ok: Bool, error: String?, numeric: String? = nil, text: String? = nil, entries: [ModeListEntry]? = nil) {
        self.ok = ok
        self.error = error
        self.numeric = numeric
        self.text = text
        self.entries = entries
    }

    /// Nothing came back before the wait ran out.
    public static let noAnswer = VerbReply(ok: false, error: "no-answer")
    /// The socket it went down ended first, taking the answer with it. Whether the change reached
    /// IRC is unknown — only that this socket will never say.
    public static let connectionLost = VerbReply(ok: false, error: "connection-lost")
    /// It never went out: no socket to write to.
    public static let notSent = VerbReply(ok: false, error: "not-connected")
}
