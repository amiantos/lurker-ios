// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Foundation

/// The slash-command surface, ported from the web client's `handleCommand` dispatcher
/// (`vue_client/src/components/MessageInput.vue`). The two clients speak the same wire, so a
/// command has to translate to the same verbs on both — `/me` is an `action`, `/join` is a
/// `join`, `/nick` is a `raw NICK`, and anything unrecognized falls through to `raw` exactly
/// as the web does. The parsing is pure and lives here (not in the composer) so the whole
/// vocabulary is unit-testable without a UI.
///
/// What the app deliberately does NOT carry, and why:
///  - `/set` `/get` — web-only settings console; iOS settings are a native screen (#20).
///  - `/network` `/net` — network CRUD is REST-heavy and owns its own issue (#11).
///  - `/highlight` `/unhighlight` — highlight-rule management, still unported (#13).
///  - `/e2e` `/list` `/jitsi` — web-specific or unbuilt features. `/dcc` carries its chat verbs
///    only; DCC file transfers have no screen here, and say so.
///  - `/server` — adding a network is a form on this client (the networks screen), not a
///    command; intercepted with a note rather than left to the raw fallback.

// MARK: - Effects

/// One thing a parsed command asks the app to do. A command resolves to zero or more of
/// these: `/cycle` is a part then a join, `/msg alice hi` is a send then an activate. The
/// parser only decides; `ChatViewModel` performs the I/O. Effects that touch a network
/// (`send`/`action`/`notice`/`raw`/`join`/`part`/`close`/`ctcp`) run against the issuing
/// buffer's network — they carry a target/channel but not the id, which the executor
/// supplies from context. So do `away`/`back` (lurker#994), which the server then scopes:
/// that network, or every network for `-all`, the `away.all_networks` setting, or no
/// network at all (the system buffer).
public enum CommandEffect: Equatable, Sendable {
    /// PRIVMSG to a target. The server splits it on newlines and byte-length, so the full
    /// text goes as one `send` — the client never chunks (see `LurkerClient.sendMessage`).
    case send(target: String, text: String)
    /// CTCP ACTION — `/me`, `/slap`.
    case action(target: String, text: String)
    /// NOTICE.
    case notice(target: String, text: String)
    /// A raw IRC line on the issuing network: the escape hatch for `NICK`, `MODE`, `KICK`,
    /// `WHOIS`, service messages, server queries, and every unknown command.
    case raw(line: String)
    /// Join a channel, with an optional key.
    case join(channel: String, key: String?)
    /// Part a channel with an optional reason. The buffer survives, parted.
    case part(channel: String, reason: String?)
    /// Close a buffer (parts a channel / untracks a DM).
    case close(target: String)
    /// Hide this buffer's history behind a `/clear` marker, or drop the marker (#121).
    ///
    /// Server-side and per-user, so it takes effect on every device — and NOT a local wipe:
    /// nothing is deleted, the messages are hidden behind a boundary the user can undo from
    /// the divider or with `/clear off`.
    case clear(target: String, undo: Bool)
    /// Away on the network it's typed on; an empty message clears it (the server treats
    /// `/away` with no text as `/back`). `all` is the `-all` (true) or `-one` (false) flag, nil
    /// without one, which leaves the scope to the server's `away.all_networks` setting
    /// (lurker#994).
    case away(message: String, all: Bool?)
    /// Back on the network it's typed on, scoped like `away`.
    case back(all: Bool?)
    /// A CTCP request aimed at a target — `/ctcp`, `/ping`.
    case ctcp(target: String, type: String, args: String)
    /// Open the target buffer and switch the UI to it — the DM that `/msg` and `/query`
    /// open. The executor turns this into navigation.
    case activate(target: String)
    /// Ask the server to store an ignore rule (#86).
    ///
    /// Unlike every wire effect above, this carries its own scope rather than running on the
    /// issuing buffer's network — because the two aren't the same question. **A nil `scope` is
    /// a GLOBAL rule, applying on every network**, and it's the default: `-network` is what
    /// opts a rule into the connection it was typed on (#350). (Note that's the opposite of
    /// the nil convention buffers use, where no network means the app-scoped system buffer.)
    ///
    /// `receipt` is the line to print *if the frame reaches a socket*. It rides along rather
    /// than being a separate `info` effect because whether it may be said isn't known until
    /// the verb is sent: there is no queue behind these, so a composer used before the socket
    /// is up (the cold-launch window, where `start()` awaits a REST call first) would
    /// otherwise print "ignore added" for a rule that went nowhere.
    case addIgnore(scope: Int?, rule: IgnoreRule, receipt: String)
    /// Ask the server to drop ignore rules — by `id` (what a listed index resolves to) or by
    /// `mask` (every rule carrying it). `scope` and `receipt` read as they do for `addIgnore`;
    /// a by-mask removal on a network scope clears matching globals too, which is the server's
    /// rule and why the receipt counts what the client can see rather than claiming a total.
    case removeIgnore(scope: Int?, id: Int?, mask: String?, receipt: String)
    /// Ask the server to mark or unmark a nick as a relay/bridge bot (#277).
    ///
    /// `networkId` is carried rather than supplied by the executor because a mark is *about* a
    /// connection rather than sent *on* one — it's per-(network, nick) view state, like a nick
    /// note, and it's stored whether or not that network is currently up.
    ///
    /// `pattern` is the custom envelope template; empty means the built-in formats. `receipt`
    /// rides along and is withheld when the verb never reached a socket, exactly as it does for
    /// the two ignore effects above.
    case setRelayBot(networkId: Int, nick: String, marked: Bool, pattern: String, receipt: String)
    /// Ask the server for one change to the user's categories (lurker#1531). `receipt` is
    /// withheld when the verb never reached a socket, as the ignore and relay receipts are.
    case category(CategoryWrite, receipt: String)
    /// Open a person's profile (#12) — what `/whois` does now.
    ///
    /// ⚠ Deliberately NOT paired with a `.raw("WHOIS …")`. The profile asks for itself on
    /// open, through `requestWhois`, which owns the in-flight bookkeeping; sending one here
    /// too would put two WHOIS on the wire for one command, and the second would be dropped
    /// by that very bookkeeping. The server buffer still gets the raw numerics either way —
    /// they arrive by the default-show `raw` path, not because of who asked.
    case showProfile(nick: String)
    /// Start the issuing buffer's network — `/connect` (#152).
    ///
    /// The three lifecycle effects are REST verbs (`POST /api/networks/:id/connect` and its
    /// siblings), not socket frames: they answer with a refusal or with nothing, and the
    /// transition itself arrives later as `state` events. They carry no network id for the
    /// same reason the wire effects don't — the executor supplies the issuing buffer's.
    case connect
    /// Stop the issuing buffer's network — `/disconnect`, `/quit`. A nil reason lets the
    /// server send its default quit message, the same line an auto-disconnect uses.
    ///
    /// ⚠ Never a `.raw("QUIT …")`. A raw QUIT leaves irc-framework's `requested_disconnect`
    /// flag unset, so the close looks unexpected and the server reconnects on its own; the
    /// disconnect endpoint is what records the intent (the web learned this in lurker#785).
    case disconnect(reason: String?)
    /// Restart the issuing buffer's network — `/reconnect`. Idempotent server-side: it works
    /// whether the network is up, mid-retry, or stopped after a `/disconnect`.
    case reconnect
    /// Open a DCC chat with `nick` on the issuing buffer's network — `/dcc chat` (lurker#270).
    /// Also how an offer `nick` made us is ACCEPTED: the server answers a waiting offer rather
    /// than making a counter-offer, the same doubling irssi's `/dcc chat` has.
    ///
    /// A REST verb (`POST /api/dcc/chat`), like the connection ones: the server answers once the
    /// offer is away, and everything after — connected, refused, timed out — arrives as notices
    /// in the chat's `=nick` buffer. `passive` asks the peer to listen instead of us.
    case dccChat(nick: String, passive: Bool)
    /// End a DCC chat with `nick`, cancel our offer to them, or decline theirs — `/dcc close chat`.
    case dccCloseChat(nick: String)
    /// React to the last line someone else said in the issuing buffer — `/react` (iOS #183).
    /// The parser has already checked the value; which line it lands on is the executor's
    /// question, since only the store knows what was said last.
    case react(value: String)
    /// Delete your most recent line in the issuing buffer, with an optional reason — `/delete`
    /// (lurker#1013). Which line that is, and whether the network takes it, is the executor's.
    case delete(reason: String?)
    /// A local, ephemeral info line printed into the issuing buffer: `/commands` output, a
    /// usage hint, or a "not in the app yet" note. Never touches the network.
    case info(String)
}

/// What a raw line of composer input turned out to be.
public enum ParsedInput: Equatable, Sendable {
    /// Ordinary text to PRIVMSG to the current buffer — a plain message, or a `//`-escaped
    /// line sent literally with the leading slash stripped.
    case message(String)
    /// Non-command input typed into the system buffer, which has no network to send to. The
    /// caller prints the nudge rather than dropping it silently.
    case notCommand
    /// A slash command, resolved to the effects to carry out in order.
    case command([CommandEffect])
}

// MARK: - Command table

/// How a command groups in the `/commands` cheatsheet and in the completion chips.
public enum CommandCategory: String, Sendable, CaseIterable {
    case messaging = "Messaging"
    case channels = "Channels"
    case moderation = "Moderation"
    case server = "Server"
    case status = "Status"
    case app = "App"
}

/// What an argument slot expects — the signal that drives autocomplete. Only `.channel` and
/// `.nick` produce completion chips; the rest are free text or opaque tokens the app can't
/// suggest for (and where an `@`-mention can still fire).
public enum ArgKind: Equatable, Sendable {
    case channel
    case nick
    /// Free text running to the end of the line (a message body, a reason, a topic).
    case text
    /// A single opaque token with nothing to suggest (a channel key, a raw mode string).
    case word
    /// Your own new nick — a value only you can supply.
    case newNick
    /// A literal word, typed as-is — `chat` in `/dcc chat <nick>`. Shown bare in usage, never
    /// completed, and what tells one of a command's forms from another.
    case keyword
    /// An option that may be typed in this position — `-passive`. Always optional: a token that
    /// doesn't start with `-` skips past it.
    case flag
    case none
}

/// One positional argument in a command's grammar. Used for the usage hints in `/commands`
/// and to tell the completer what the slot under the caret wants.
public struct ArgSpec: Equatable, Sendable {
    public let label: String
    public let kind: ArgKind
    public let optional: Bool
    /// Whether this slot swallows the rest of the line. A trailing `.text` reason or body is
    /// `rest`; a channel or a nick is a single token.
    public let rest: Bool

    public init(_ label: String, _ kind: ArgKind, optional: Bool = false, rest: Bool = false) {
        self.label = label
        self.kind = kind
        self.optional = optional
        self.rest = rest
    }
}

/// A command's identity for the table: its names (canonical first, then aliases), where it
/// files, a one-line summary, and its argument grammar. This is the single source the
/// `/commands` help and the completion chips both read; the actual wire translation lives in
/// `CommandParser` (a switch, mirroring the web's `handleCommand`), the same split the web
/// keeps between its `COMMANDS_LINES` cheatsheet and its dispatcher.
public struct CommandSpec: Equatable, Sendable {
    public let names: [String]
    public let category: CommandCategory
    public let summary: String
    /// The grammar, one entry per form. Nearly every command has one. `/dcc` has two —
    /// `chat [-passive] <nick>` and `close chat <nick>` — told apart by their keywords, because
    /// one positional list could only describe them as a shape neither form actually has.
    public let forms: [[ArgSpec]]
    /// The first form: a single-form command's whole grammar.
    public var args: [ArgSpec] { forms.first ?? [] }
    /// Runs without an active network — the system buffer can issue it (`/away`, `/back`,
    /// `/commands`, `/ignore`, `/unignore`). Everything else needs a channel or DM.
    ///
    /// Documentation, not the gate: what actually lets a verb run there is its `case` sitting
    /// above `CommandParser.resolve`'s `guard networkId != nil`, and nothing reads this field.
    /// Kept as the table's statement of the same fact — the two are checked against each other
    /// by `testEveryNetworkAgnosticSpecIsActuallyReachableFromTheSystemBuffer`.
    public let networkAgnostic: Bool

    public init(
        _ names: [String],
        _ category: CommandCategory,
        _ summary: String,
        args: [ArgSpec] = [],
        forms: [[ArgSpec]]? = nil,
        networkAgnostic: Bool = false
    ) {
        self.names = names
        self.category = category
        self.summary = summary
        self.forms = forms ?? [args]
        self.networkAgnostic = networkAgnostic
    }

    /// The canonical name, without the leading slash.
    public var name: String { names[0] }

    /// The kind of the argument being typed, given the whole tokens already typed after the verb
    /// (`preceding`) and the part of this one before the caret (`typing`).
    ///
    /// Resolved from what was typed rather than by counting, so a form's keywords can pick it and
    /// an optional flag can be there or not: `/dcc close chat b` and `/dcc chat -passive b` both
    /// land on the nick. The first form the tokens fit answers. For a command with one form — every
    /// command but `/dcc`, `/invite` and `/kickban` — this is exactly a position count, with a
    /// trailing `rest` slot answering past its end (so the third nick of `/op a b c` still reads as
    /// a nick).
    ///
    /// A form whose filled slots agree with their tokens wins first: a channel in each channel
    /// slot, and no channel in a nick slot. That's what picks `/invite #chan <nick>` over
    /// `/invite <nick> [channel]`. Failing that, the first form the tokens fit at all, so
    /// `/msg #chan hi` still completes as a message.
    public func argKind(after preceding: [String], typing: String = "") -> ArgKind {
        for strict in [true, false] {
            for form in forms {
                if let kind = Self.kind(in: form, after: preceding, typing: typing, strict: strict) {
                    return kind
                }
            }
        }
        return .none
    }

    /// Walk one form. Nil when the typed tokens don't fit it.
    private static func kind(
        in form: [ArgSpec], after preceding: [String], typing: String, strict: Bool
    ) -> ArgKind? {
        // A flag slot is filled by a `-` token and skipped by anything else.
        func skipFlags(_ slot: inout Int, before token: String) {
            while slot < form.count, form[slot].kind == .flag, !token.hasPrefix("-") { slot += 1 }
        }
        var slot = 0
        for token in preceding {
            skipFlags(&slot, before: token)
            guard slot < form.count else {
                // Past the end, only a trailing `rest` slot takes more.
                if form.last?.rest == true { continue }
                return nil
            }
            let arg = form[slot]
            if arg.kind == .keyword, token.lowercased() != arg.label.lowercased() { return nil }
            if strict, !agrees(arg, token) { return nil }
            slot += 1
        }
        skipFlags(&slot, before: typing)
        if slot < form.count {
            // The half-typed token counts too, once there is one: `/invite #ot` is a channel.
            if strict, !typing.isEmpty, !agrees(form[slot], typing) { return nil }
            return form[slot].kind
        }
        if let last = form.last, last.rest { return last.kind }
        return nil
    }

    /// Whether `token` can fill `arg` for the strict pass: a channel in a channel slot, no channel
    /// in a nick slot. Any other slot takes anything.
    private static func agrees(_ arg: ArgSpec, _ token: String) -> Bool {
        guard arg.kind == .channel || arg.kind == .nick else { return true }
        return ChannelName.isChannelTarget(token) == (arg.kind == .channel)
    }

    /// The usage line shown by `/commands`, e.g. `/msg <nick> [message]` — one per form, joined.
    public var usage: String {
        forms.map { form in
            (["/" + name] + form.map(Self.usage(of:))).joined(separator: " ")
        }.joined(separator: " · ")
    }

    private static func usage(of arg: ArgSpec) -> String {
        switch arg.kind {
        case .keyword: return arg.label
        case .flag: return "[\(arg.label)]"
        default:
            let inner = arg.rest && arg.kind == .nick ? "\(arg.label)…" : arg.label
            return arg.optional ? "[\(inner)]" : "<\(inner)>"
        }
    }
}

/// The client's command vocabulary. Order within a category is the order `/commands` prints.
public enum CommandRegistry {
    public static let all: [CommandSpec] = [
        // Messaging
        CommandSpec(["me"], .messaging, "Send an action to this buffer",
                    args: [ArgSpec("action", .text, rest: true)]),
        CommandSpec(["msg", "query"], .messaging, "Open a DM and optionally send a message",
                    args: [ArgSpec("nick", .nick), ArgSpec("message", .text, optional: true, rest: true)]),
        CommandSpec(["notice"], .messaging, "Send a NOTICE",
                    args: [ArgSpec("target", .nick), ArgSpec("message", .text, rest: true)]),
        CommandSpec(["react"], .messaging, "React to the last line someone else said",
                    args: [ArgSpec("emoji or text", .text, rest: true)]),
        CommandSpec(["delete"], .messaging, "Delete your most recent line",
                    args: [ArgSpec("reason", .text, optional: true, rest: true)]),
        CommandSpec(["slap"], .messaging, "Slap someone with a large trout",
                    args: [ArgSpec("nick", .nick)]),
        CommandSpec(["shrug"], .messaging, "Say ¯\\_(ツ)_/¯, after your own text if any",
                    args: [ArgSpec("text", .text, optional: true, rest: true)]),
        CommandSpec(["ctcp"], .messaging, "Send a CTCP request",
                    args: [ArgSpec("target", .nick), ArgSpec("type", .word), ArgSpec("args", .text, optional: true, rest: true)]),
        CommandSpec(["ping"], .messaging, "CTCP PING a user",
                    args: [ArgSpec("nick", .nick)]),
        // Caller ID (lurker#1184): `-nick` takes one off, and no argument lists them.
        CommandSpec(["accept"], .messaging, "Caller ID (+g): let nicks message you",
                    args: [ArgSpec("nick", .nick, optional: true, rest: true)]),
        // irssi's syntax exactly (lurker#270), type-first on close: `/dcc close chat bob`.
        // `-passive` asks the peer to listen, for when this server can't be reached.
        CommandSpec(["dcc"], .messaging, "Start a direct (DCC) chat, or end one",
                    forms: [
                        [ArgSpec("chat", .keyword), ArgSpec("-passive", .flag, optional: true),
                         ArgSpec("nick", .nick)],
                        [ArgSpec("close", .keyword), ArgSpec("chat", .keyword), ArgSpec("nick", .nick)],
                    ]),

        // Channels
        CommandSpec(["join", "j"], .channels, "Join a channel",
                    args: [ArgSpec("channel", .channel), ArgSpec("key", .word, optional: true)]),
        CommandSpec(["part", "leave", "p"], .channels, "Leave a channel (keeps the buffer)",
                    args: [ArgSpec("channel", .channel, optional: true), ArgSpec("reason", .text, optional: true, rest: true)]),
        CommandSpec(["cycle", "hop"], .channels, "Part and rejoin this channel",
                    args: [ArgSpec("reason", .text, optional: true, rest: true)]),
        CommandSpec(["close"], .channels, "Close this buffer"),
        // Both literals, and `.word` rather than `.text`: `off` and `undo` are the whole
        // vocabulary and each is a single token, so a free-text slot running to the end of the
        // line would invite arguments that silently do the opposite of what they read.
        CommandSpec(["clear"], .channels, "Hide this buffer's history (undo with /clear off)",
                    args: [ArgSpec("off|undo", .word, optional: true)]),
        CommandSpec(["topic"], .channels, "View or set the channel topic",
                    args: [ArgSpec("new topic", .text, optional: true, rest: true)]),
        CommandSpec(["nick"], .channels, "Change your nick",
                    args: [ArgSpec("newnick", .newNick)]),
        CommandSpec(["whois"], .channels, "Look up a user",
                    args: [ArgSpec("nick", .nick, optional: true)]),
        // Channel-first too, as /kick takes it; `argKind` picks that form when a channel leads.
        CommandSpec(["invite"], .channels, "Invite a user to a channel",
                    forms: [
                        [ArgSpec("nick", .nick), ArgSpec("channel", .channel, optional: true)],
                        [ArgSpec("channel", .channel), ArgSpec("nick", .nick)],
                    ]),

        // Moderation
        CommandSpec(["kick"], .moderation, "Kick a user from this channel",
                    args: [ArgSpec("nick", .nick), ArgSpec("reason", .text, optional: true, rest: true)]),
        CommandSpec(["kickban"], .moderation, "Ban a user from this channel, then kick them",
                    forms: [
                        [ArgSpec("nick", .nick), ArgSpec("reason", .text, optional: true, rest: true)],
                        [ArgSpec("channel", .channel), ArgSpec("nick", .nick),
                         ArgSpec("reason", .text, optional: true, rest: true)],
                    ]),
        CommandSpec(["mode"], .moderation, "Set channel or user modes",
                    args: [ArgSpec("modes", .text, rest: true)]),
        CommandSpec(["op"], .moderation, "Give operator status",
                    args: [ArgSpec("nick", .nick, rest: true)]),
        CommandSpec(["deop"], .moderation, "Remove operator status",
                    args: [ArgSpec("nick", .nick, rest: true)]),
        CommandSpec(["voice"], .moderation, "Give voice",
                    args: [ArgSpec("nick", .nick, rest: true)]),
        CommandSpec(["devoice"], .moderation, "Remove voice",
                    args: [ArgSpec("nick", .nick, rest: true)]),
        CommandSpec(["halfop"], .moderation, "Give half-operator status",
                    args: [ArgSpec("nick", .nick, rest: true)]),
        CommandSpec(["dehalfop"], .moderation, "Remove half-operator status",
                    args: [ArgSpec("nick", .nick, rest: true)]),
        CommandSpec(["ban"], .moderation, "Ban a mask",
                    args: [ArgSpec("mask", .nick, rest: true)]),
        CommandSpec(["unban"], .moderation, "Lift a ban",
                    args: [ArgSpec("mask", .nick, rest: true)]),
        CommandSpec(["quiet"], .moderation, "Quiet a mask",
                    args: [ArgSpec("mask", .nick, rest: true)]),
        CommandSpec(["unquiet"], .moderation, "Lift a quiet",
                    args: [ArgSpec("mask", .nick, rest: true)]),
        // Ignoring is personal moderation — it files with /ban and /quiet, which are the same
        // intent aimed at a channel instead of at your own screen. Network-agnostic: rules are
        // global by default, so the system buffer can list and write them.
        CommandSpec(["ignore"], .moderation, "Ignore someone, or list your ignore rules",
                    args: [ArgSpec("mask", .nick, optional: true),
                           ArgSpec("levels", .text, optional: true, rest: true)],
                    networkAgnostic: true),
        CommandSpec(["unignore"], .moderation, "Drop an ignore rule by its listed number or mask",
                    args: [ArgSpec("index|mask", .word)], networkAgnostic: true),

        // Server
        CommandSpec(["raw", "quote"], .server, "Send a raw IRC line",
                    args: [ArgSpec("line", .text, rest: true)]),
        CommandSpec(["ns"], .server, "Message NickServ",
                    args: [ArgSpec("message", .text, rest: true)]),
        CommandSpec(["cs"], .server, "Message ChanServ",
                    args: [ArgSpec("message", .text, rest: true)]),
        CommandSpec(["names"], .server, "List the users on a channel",
                    args: [ArgSpec("channel", .channel, optional: true)]),
        CommandSpec(["who"], .server, "Run a WHO query",
                    args: [ArgSpec("mask", .text, optional: true, rest: true)]),
        CommandSpec(["whowas"], .server, "Look up a departed nick",
                    args: [ArgSpec("nick", .nick, optional: true)]),
        CommandSpec(["motd"], .server, "Show the message of the day"),
        CommandSpec(["version"], .server, "Query server version"),
        CommandSpec(["time"], .server, "Query server time"),
        CommandSpec(["lusers"], .server, "Show network user counts"),
        CommandSpec(["links"], .server, "List server links"),
        CommandSpec(["map"], .server, "Show the network map"),
        CommandSpec(["stats"], .server, "Query server statistics",
                    args: [ArgSpec("query", .text, optional: true, rest: true)]),
        CommandSpec(["admin"], .server, "Show server admin info"),
        CommandSpec(["info"], .server, "Show server info"),
        CommandSpec(["userhost"], .server, "Look up a user's host",
                    args: [ArgSpec("nick", .nick, optional: true)]),
        CommandSpec(["ison"], .server, "Check whether nicks are online",
                    args: [ArgSpec("nick", .text, optional: true, rest: true)]),
        CommandSpec(["help"], .server, "Ask the server for help",
                    args: [ArgSpec("topic", .text, optional: true, rest: true)]),
        // Connection lifecycle (#152): REST verbs on this buffer's network, never raw lines —
        // see `CommandEffect.disconnect`. `/disconnect` is the canonical name here because it
        // pairs with `/connect` and with the networks screen's own label; the web lists
        // `/quit` first and `/disconnect` as its alias. Same verbs either way.
        CommandSpec(["connect"], .server, "Connect this network"),
        CommandSpec(["disconnect", "quit"], .server, "Disconnect this network",
                    args: [ArgSpec("reason", .text, optional: true, rest: true)]),
        CommandSpec(["reconnect"], .server, "Reconnect this network"),

        // Status / app
        // irssi's and WeeChat's flags: `-all` reaches every network, `-one` just this one.
        CommandSpec(["away"], .status, "Set yourself away (-all: every network, -one: this one)",
                    args: [ArgSpec("-all|-one", .flag, optional: true),
                           ArgSpec("message", .text, optional: true, rest: true)], networkAgnostic: true),
        CommandSpec(["back"], .status, "Clear your away status (-all: every network, -one: this one)",
                    args: [ArgSpec("-all|-one", .flag, optional: true)], networkAgnostic: true),
        // Files under App rather than Moderation, where `/ignore` sits: a relay mark hides
        // nothing and silences nobody, it tells this client how to *read* a bot's lines. The
        // thing it changes is the log, not the room.
        CommandSpec(["relay"], .app, "Mark a bridge bot so its lines show the real speaker",
                    args: [ArgSpec("list|add|remove", .word, optional: true),
                           ArgSpec("nick", .nick, optional: true),
                           ArgSpec("pattern", .text, optional: true, rest: true)]),
        CommandSpec(["category", "cat"], .app, "Custom categories in the buffer list",
                    forms: [
                        [ArgSpec("list", .keyword, optional: true)],
                        [ArgSpec("add", .keyword), ArgSpec("name", .text, rest: true)],
                        [ArgSpec("rename", .keyword), ArgSpec("name", .word), ArgSpec("new name", .word)],
                        [ArgSpec("remove", .keyword), ArgSpec("name", .text, rest: true)],
                        [ArgSpec("order", .keyword), ArgSpec("name", .word), ArgSpec("position", .word)],
                        [ArgSpec("move", .keyword), ArgSpec("buffer", .word, optional: true),
                         ArgSpec("name", .text, rest: true)],
                        [ArgSpec("unmove", .keyword), ArgSpec("buffer", .word, optional: true)],
                    ], networkAgnostic: true),
        CommandSpec(["commands"], .app, "List the commands you can run", networkAgnostic: true),
    ]

    /// The spec whose names include `verb` (case-insensitive), or nil for an unknown verb.
    public static func spec(for verb: String) -> CommandSpec? {
        let needle = verb.lowercased()
        return all.first { $0.names.contains(needle) }
    }

    /// A bare `/` can't rank by likelihood, so it shows a hand-picked starter set that spans
    /// categories rather than the first N of the table (which would be one category's block).
    /// Most useful first — the completer puts the head of the list nearest the composer.
    public static let featured = ["join", "msg", "me", "nick", "topic", "away"]

    /// Specs whose canonical name starts with `query` (case-insensitive), best first, capped
    /// at `limit`. An empty query returns the `featured` starter set. Only the canonical name
    /// is matched, not aliases — the chips shouldn't offer `/query` and `/msg` as two things.
    public static func matching(_ query: String, limit: Int = 6) -> [CommandSpec] {
        guard !query.isEmpty else {
            return Array(featured.compactMap { name in all.first { $0.name == name } }.prefix(limit))
        }
        let needle = query.lowercased()
        return Array(all.filter { $0.name.hasPrefix(needle) }.prefix(limit))
    }

    /// The `/commands` cheatsheet as one multi-line block, grouped by category.
    public static func helpText() -> String {
        var lines = ["Commands you can run here:"]
        for category in CommandCategory.allCases {
            let specs = all.filter { $0.category == category }
            guard !specs.isEmpty else { continue }
            lines.append("")
            lines.append(category.rawValue)
            for spec in specs {
                lines.append("  \(spec.usage) — \(spec.summary)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
