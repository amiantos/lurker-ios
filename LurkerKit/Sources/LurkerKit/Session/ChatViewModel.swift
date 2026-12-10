// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Combine
import Foundation

/// Owns the client + store for the app's lifetime. The client does I/O and emits frames;
/// the store folds them into `state`; the UI observes `statePublisher`. This is the seam
/// the foundation issues hook into.
///
/// Owns two lifecycles:
///  - **session (#3):** restore a Keychain-persisted token on launch; a mid-session 401
///    bounces cleanly to sign-in.
///  - **connection (#4):** reconnect with backoff when the socket drops, resuming from the
///    highest event id seen (`?since=`); and on return-to-foreground, reconnect a socket
///    that died while backgrounded. The app feeds foreground/background via
///    `enterForeground()`/`enterBackground()` (keeping this package UIKit-free).
@MainActor
public final class ChatViewModel {

    /// Where the account stands with the server.
    public enum SessionState: Sendable {
        case loggedOut
        case loggingIn
        case loggedIn
    }

    private let store = LurkerStore()
    private let sessions: SessionStore
    private let oauthClients: OAuthClients
    private lazy var client = LurkerClient(onFrame: { [weak self] frame in self?.handle(frame) })

    private let sessionSubject = CurrentValueSubject<SessionState, Never>(.loggedOut)
    private let statusSubject = CurrentValueSubject<String?, Never>(nil)

    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var isForeground = true
    private var backgroundedAt: Date?
    /// Buffer keys with an older-history page in flight, so scroll-up can't spam requests.
    private var loadingOlder: Set<String> = []
    /// Buffer keys with a newer-history page in flight (#45), so scroll-down can't spam requests.
    private var loadingNewer: Set<String> = []
    /// Highest message id we've already marked read per buffer, to dedupe mark-read spam.
    private var lastMarked: [String: Int] = [:]

    /// Fired when a buffer changes names (protocol §9.7), AFTER this model's
    /// own bookkeeping rekeys and BEFORE the store applies the frame. The app
    /// layer uses it to rewrite persisted UserDefaults keys (favorites,
    /// recents, last-buffer) in place — state LurkerKit has no business
    /// touching directly.
    public var onBufferRenamed: ((_ from: BufferKey, _ to: BufferKey) -> Void)?

    /// The server refused a line typed in `key`, and it is waiting in `state.unsent`.
    ///
    /// ⚠ A nudge, not the delivery. The screen for `key` may be on top (fill the composer now) or
    /// may not exist (it drains on next open, from `takeUnsent`) — this only says the hold
    /// changed, because a screen cannot tell "a line arrived for me" from a whole-state
    /// republish by diffing `ChatState`.
    public var onSendRefused: ((_ key: BufferKey) -> Void)?

    /// A join this device asked for landed, and the asker wanted to be taken there (#57). The app
    /// navigates. Fired with the stored row's key, in the server's spelling of the name.
    public var onJoinOpened: ((_ key: BufferKey) -> Void)?

    /// A join this device asked for didn't happen: refused, unanswered, or never sent (#57). The
    /// app shows it as a toast.
    public var onJoinNotice: ((_ notice: JoinNotice) -> Void)?

    /// A buffer this device opened has a row to go to: a DCC chat opened or accepted
    /// (lurker#270), or a DM from a profile, a Friends row or `/msg` (iOS #201). The app
    /// navigates, the same move as `onJoinOpened`. Fired with the stored row's key.
    public var onBufferOpened: ((_ key: BufferKey) -> Void)?

    /// Someone invited us to a channel we aren't in (lurker#261). The app offers a Join, which is
    /// `requestJoin(…, opens: true)`; the system buffer already holds the line, so a prompt that
    /// is never answered loses nothing. Not fired for a channel we're already in.
    public var onInvited: ((_ networkId: Int, _ channel: String, _ from: String) -> Void)?

    /// Our caller ID (+g) discarded a message from `from` (lurker#1184). The app offers an
    /// Accept, which is `acceptCaller`; it lets their NEXT message through, since this one is
    /// gone. The system buffer already holds the line, so a prompt never answered loses nothing.
    public var onCallerIdBlocked: ((_ networkId: Int, _ from: String) -> Void)?

    /// A live line the server says to alert about, with its kind's toggle on (see
    /// `StatusNotification`). The app decides whether it's worth showing — not for the buffer
    /// already on screen, not while backgrounded, where push has it.
    public var onNotify: ((StatusNotification) -> Void)?

    /// Where each raw line this device sent was typed, and when, by network and verb, oldest
    /// first, until a 421 names that verb — see `noteUnknownCommand`. A queue rather than the
    /// latest send: `/foo` in #a then in #b answers twice, in that order, and each answer belongs
    /// where its line was typed. Entries past `unknownCommandWindow` are dropped as it's touched.
    private var rawCommandOrigins: [String: [(key: BufferKey, sentAt: Date)]] = [:]

    /// How long a raw line waits for its 421. The ircd answers within a round trip; past this
    /// the line was accepted, or its answer was lost with the socket, and a 421 that matches now
    /// is someone else's — another device typing the same verb.
    static let unknownCommandWindow: TimeInterval = 30

    /// The buffer we just opened, until its row exists — see `PendingOpens`. Giving up is quiet.
    /// A DCC chat's notices say what happened, in a buffer the list will show; a DM's refused
    /// `open-buffer` comes back as the server's `error` frame, which already says so.
    private var pendingOpens = PendingOpens()

    /// The joins waiting on an answer — see `PendingJoins`, where the rules live and can be tested.
    private var pendingJoins = PendingJoins()

    /// Last-known setting values, so behavior is right from the first frame rather than from
    /// whenever the bootstrap fetch lands — see `SettingsCache`.
    private let settingsCache: SettingsCache

    public init(
        sessions: SessionStore = SessionStore(),
        settingsCache: SettingsCache = SettingsCache(),
        oauthClients: OAuthClients = OAuthClients()
    ) {
        self.sessions = sessions
        self.settingsCache = settingsCache
        self.oauthClients = oauthClients
        // Seed before anything can read a setting. Patched in as *values* only — no registry —
        // so `settings.loaded` stays honestly false until a real bootstrap arrives, while every
        // behavior gate already reads the user's actual choice.
        let cached = settingsCache.load()
        // No limits: the cache holds setting VALUES, and the advertised limits are not among
        // them — each is the server's resolution of an operator policy and a user setting, and
        // only one of those is the user's. nil here is the honest "nobody has said yet", and
        // the snapshot lands on connect, well before there is anything to upload.
        if !cached.isEmpty { store.apply(.settingsChanged(cached, uploadLimits: .unstated)) }
        restoreSession()
    }

    // MARK: - What the UI observes

    /// Live lines as they arrive, and each new socket's snapshot — for the channel settings screens
    /// (lurker#727), which patch an open list from live `MODE ±b/e/I/q` rows and read a Save's
    /// refusal off the channel's `error` rows.
    ///
    /// ⚠⚠ Taken off the frames rather than out of `state.messages`: a DETACHED buffer (the
    /// reader jumped back into history) holds live lines out of its log, and those screens still
    /// need every one. Sent after the store has applied the frame.
    public var channelEvents: AnyPublisher<ChannelEvent, Never> { channelEventsSubject.eraseToAnyPublisher() }
    private let channelEventsSubject = PassthroughSubject<ChannelEvent, Never>()

    public enum ChannelEvent: Sendable {
        /// ⚠ Never a row fetched after the fact (`Message.replay`): those screens fold a line in
        /// as the newest word on the channel, and an old `-b` or `+k` from a filled gap is not.
        case line(BufferKey, Message)
        /// A new socket's snapshot has been applied, so the store's word on each network is this
        /// socket's now. A list fetched before the drop can't be patched up to date — the gap
        /// arrives as backlog rather than live rows — and this is the moment to decide whether
        /// asking again can work.
        case resynced
    }

    public var state: ChatState { store.state }
    public var statePublisher: AnyPublisher<ChatState, Never> { store.statePublisher }

    public var session: SessionState { sessionSubject.value }
    public var sessionPublisher: AnyPublisher<SessionState, Never> { sessionSubject.eraseToAnyPublisher() }

    /// Transient status/error text for the login screen (why a sign-in failed, or why a
    /// session ended).
    public var statusPublisher: AnyPublisher<String?, Never> { statusSubject.eraseToAnyPublisher() }

    // MARK: - Actions

    /// Sign in through the server's approval page, then load the roster and open the socket,
    /// saving the session so the next launch reconnects without signing in again. Returns
    /// whether it worked; on failure `statusPublisher` carries the reason. Closing the browser
    /// sheet, or choosing Deny, isn't a failure worth a message.
    ///
    /// `authorize` shows the page and returns the address the page sent the browser to, or
    /// nil when the sheet closed first. The app supplies it, because the browser sheet is UIKit.
    @discardableResult
    public func signIn(
        server rawServer: String,
        appName: String,
        authorize: @MainActor (URL) async -> URL?
    ) async -> Bool {
        sessionSubject.value = .loggingIn
        statusSubject.value = nil
        let server = ServerAddress.normalize(rawServer)
        // The transport policy runs before any request, so its verdict is sign-in copy rather
        // than a failed connect (#29).
        if let reason = ServerAddress.rejection(of: server) { return signInFailed(reason) }

        // A saved registration is checked before it's used, because a server that lost it would
        // say so on the approval page, where the app can't hear it (see `OAuthClients`).
        var saved = oauthClients.clientId(for: server)
        if let id = saved, await client.isClientKnown(server: server, clientId: id) == false {
            oauthClients.forget(server)
            saved = nil
        }
        let clientId: String
        if let saved {
            clientId = saved
        } else {
            switch await client.registerApp(server: server, name: appName) {
            case .registered(let id):
                oauthClients.save(id, for: server)
                clientId = id
            case .failure(let message):
                return signInFailed(message)
            }
        }

        let pkce = PKCE()
        let state = OAuth.randomString()
        guard let page = OAuth.authorizeURL(server: server, clientId: clientId, challenge: pkce.challenge, state: state)
        else { return signInFailed("That server URL doesn't look right.") }
        guard let callback = await authorize(page) else { return signInFailed(nil) }
        let code: String
        switch OAuth.callback(callback, state: state) {
        case .code(let value): code = value
        case .denied: return signInFailed(nil)
        case .invalid: return signInFailed("Sign-in didn't finish. Try again.")
        }

        switch await client.exchangeCode(server: server, clientId: clientId, code: code, verifier: pkce.verifier) {
        case .token(let token):
            sessions.save(PersistedSession(server: server, token: token))
            client.restore(server: server, token: token)
            sessionSubject.value = .loggedIn
            Task { await loadConfig() }
            store.setSocketOpening()
            await client.start()
            return true
        case .unknownClient:
            oauthClients.forget(server)
            return signInFailed("Sign-in didn't finish. Try again.")
        case .failure(let message):
            return signInFailed(message)
        }
    }

    private func signInFailed(_ message: String?) -> Bool {
        sessionSubject.value = .loggedOut
        statusSubject.value = message
        return false
    }

    /// The deliberate sign-out. Local teardown is immediate — the client revokes
    /// server-side in the background — so the bounce to sign-in never waits on the network.
    ///
    /// The device token goes with it: this phone must stop receiving the departing user's
    /// DMs. Handed to the client rather than deregistered here, because it has to happen
    /// against the session being revoked and therefore before the revoke lands (#490).
    public func logout() {
        // What was being typed is still the account's: save it before the session ends, so it's
        // there on the next sign-in, here or anywhere. Mid-composition too — there's no commit
        // coming now. Over HTTP inside the logout's own sequence, ahead of the revoke: the
        // socket is closed the moment `logout` starts, which would cancel a queued write.
        for task in draftFlushes.values { task.cancel() }
        draftFlushes.removeAll()
        let drafts = draftSync.takeAll().map { ($0.key, $0.draft) }
        cancelReconnect()
        // Owed a revoke until the server confirms it (#218), so a sign-out made offline still
        // reaches the server later instead of leaving the token, and its pushes, live for good.
        let ending = client.currentSession.map { PendingRevoke(server: $0.server, token: $0.token, since: Date()) }
        if let ending {
            sessions.addPendingRevoke(PersistedSession(server: ending.server, token: ending.token), at: ending.since)
            revoking.insert(ending.token)
        }
        client.logout(deviceToken: deviceToken, relayEndpoint: relayEndpoint, drafts: drafts) { [weak self] outcome in
            guard let self, let ending else { return }
            self.revokeFinished(ending, outcome)
        }
        resetPush()
        sessions.clear()
        // The next account's preferences are not this one's — and a privacy switch in
        // particular must not carry across users. Both this and the deliberate sign-out clear
        // it, because either can be followed by someone else signing in on this phone.
        settingsCache.clear()
        resetTimeZoneSync()
        // Previews carry the same hazard the settings cache does, plus two more: the metadata
        // is the previous account's reading history, and the `asked` set would suppress
        // re-resolution against a DIFFERENT instance — whose signed proxy tokens wouldn't verify
        // anyway, so every image would 403. Both of these were dead code until now.
        linkPreviews.reset()
        onPreviewCachesCleared?()
        // ⚠ And the BYTES, which are the part that actually identifies a reading history. The
        // decoded-image cache goes via the closure above (it's UIKit, this package isn't); this
        // drops the on-disk HTTP cache the images were served from.
        client.clearMediaCache()
        client.clearStagedMedia()
        features = InstanceFeatures()
        // The departing account's sets, for the same reason as `features` (lurker#607) — and a read
        // of them still out, which would otherwise land in the next account's session.
        avatarSetsSubject.send(.none)
        uploadedSetReads.supersedeInFlight()
        manifestReads.supersedeInFlight()
        lastPreviewToggles = nil
        store.reset()
        // ⚠ The correlator holds the TEXT of every unanswered send, so it is account data and
        // goes with the rest of it. Neither teardown path emits `.socketClosed` — `close()`
        // cancels the socket without firing its handler, and a 401 arrives as `.unauthorized` —
        // so the abandon that path does would never run here.
        unsent.abandonAll()
        // Drafts are account data too, and a timer left armed would flush into the next session.
        resetDrafts()
        // A raw line's origin names a buffer of this account; the next one's ids may reuse it.
        rawCommandOrigins.removeAll()
        // Joins too: a pending one names a channel the next account never asked for, and its timer
        // would otherwise toast "No response" over the sign-in screen (#57).
        pendingJoins.removeAll()
        // And notification picks: a kept one names this account's buffer.
        pendingNotify.removeAll()
        pendingOpens.cancel()
        loadingOlder.removeAll()
        loadingNewer.removeAll()
        lastMarked.removeAll()
        statusSubject.value = nil
        sessionSubject.value = .loggedOut
    }

    // MARK: - Push (#490)

    /// This install's APNs device token, once the OS has issued one. Held so sign-out can
    /// deregister it, and so a re-register after reconnect doesn't need the app layer to
    /// remember.
    private var deviceToken: String?

    /// The server's `/api/push/config` — kept only when it says the server pushes over APNs
    /// itself (hosted), which is fixed for a server. Any other answer is asked again on the
    /// next activation: the admin can turn the relay on or off, or the key can change, and
    /// the app has to notice without a restart.
    private(set) var pushConfig: PushConfig?

    /// How this install gets pushes from the signed-in server, once decided. Settings
    /// follows it through `pushRoutePublisher`.
    public var pushRoute: PushRoute? { pushRouteSubject.value }
    public var pushRoutePublisher: AnyPublisher<PushRoute?, Never> {
        pushRouteSubject.eraseToAnyPublisher()
    }
    private let pushRouteSubject = CurrentValueSubject<PushRoute?, Never>(nil)

    /// The relay endpoint this install registered, so sign-out can drop it. Recorded before
    /// the request goes out: a registration whose answer was lost may still have landed.
    private(set) var relayEndpoint: String?
    /// The token filed directly over APNs, so moving to the relay can drop it. Otherwise a
    /// server that changed routes would push both ways.
    private(set) var directToken: String?

    /// Bumped by every teardown. A push request captures it, and a reply that lands after
    /// the session it belonged to has ended changes nothing: a late 403 from the last
    /// account must not clear the next one's route.
    private var pushGeneration = 0

    /// Where the relay keys live: the Keychain group the app's Notification Service
    /// Extension shares, or nil for an unsigned build, which has no group to share. Tests
    /// swap in memory.
    public var pushKeyStore: (any WebPushKeyStore)? = KeychainWebPushKeyStore.forMainBundle()
    /// Which APNs gateway issued this build's token — from its signing, see
    /// `ProvisioningProfile`. Part of the relay endpoint.
    public var apnsEnvironment: APNsEnvironment = .production
    /// Debug builds may use any https relay (for a relay under development); release
    /// builds only push.lurker.chat (RELAY_PLAN.md §6.2).
    public var allowAnyHTTPSRelay = false

    /// Can this server push to the app, and how? A self-hosted server holds no Apple key;
    /// it pushes through push.lurker.chat only when its admin turned that on. Asking the
    /// user for notification permission when it can't would be a lie — we'd get the grant
    /// and never deliver anything.
    ///
    /// `nil` means we couldn't ask. Deliberately NOT folded into `.unavailable`: the two are
    /// one wifi blip apart, and collapsing them makes a transient failure report a permanent
    /// fact about the server's configuration. The last real answer stands meanwhile.
    public func resolvePushRoute() async -> PushRoute? {
        let generation = pushGeneration
        let config: PushConfig
        if let cached = pushConfig {
            config = cached
        } else {
            guard let fetched = await client.pushConfig(), generation == pushGeneration else { return nil }
            config = fetched
        }
        let route = PushRoute.decide(config, allowAnyHTTPSRelay: allowAnyHTTPSRelay)
        pushConfig = route == .apns ? config : nil
        pushRouteSubject.value = route
        return route
    }

    /// Drop the kept APNs answer, as a new session would. Tests only: a server can't move a
    /// signed-in session from hosted to the relay.
    func forgetPushConfigForTests() { pushConfig = nil }

    /// What a device registration came to.
    public enum PushRegistration: Equatable, Sendable {
        case registered
        /// The admin turned the relay off since the config was read.
        case relayOff
        /// This server can't push to the app (or isn't signed in).
        case unavailable
        case failed(String)
    }

    /// Hand the OS-issued device token to the server: directly for a server holding our
    /// APNs key, or as a relay endpoint for one whose admin turned on push.lurker.chat.
    /// Idempotent — iOS re-issues the same token on most launches, and the server upserts.
    @discardableResult
    ///
    /// Re-files on every call rather than remembering it already did: iOS hands the app its
    /// token on every activation, and the server's upsert is what restores a subscription
    /// the admin's relay switch deleted while the app was in the background.
    public func registerPushDevice(token: String) async -> PushRegistration {
        deviceToken = token
        guard session == .loggedIn else { return .unavailable }
        let generation = pushGeneration
        let route: PushRoute?
        if let pushRoute { route = pushRoute } else { route = await resolvePushRoute() }
        guard generation == pushGeneration else { return .unavailable }
        switch route {
        case .apns:
            // Moved off the relay: drop its subscription, or the server pushes both ways.
            if let old = relayEndpoint {
                relayEndpoint = nil
                await client.deregisterWebPush(endpoint: old)
            }
            directToken = token
            let ok = await client.registerDevice(token: token)
            guard generation == pushGeneration else { return .unavailable }
            return ok ? .registered : .failed("the server refused the device token")
        case .relay(let origin, let serverKey):
            guard let keys = pushKeyStore?.loadOrCreate() else {
                return .failed("couldn't store push keys where the notification extension can read them")
            }
            // Moved onto the relay: drop the direct registration, for the same reason.
            if let old = directToken {
                directToken = nil
                await client.deregisterDevice(token: old)
            }
            let endpoint = RelayEndpoint.apns(
                origin: origin, environment: apnsEnvironment, token: token, serverKey: serverKey
            )
            relayEndpoint = endpoint
            let result = await client.registerWebPush(endpoint: endpoint, keys: keys)
            guard generation == pushGeneration else { return .unavailable }
            switch result {
            case .registered:
                return .registered
            case .relayOff:
                pushConfig = nil
                pushRouteSubject.value = .unavailable
                return .relayOff
            case .failed:
                return .failed("the server refused the relay subscription")
            }
        case .unavailable, .relayUnsupported, nil:
            return .unavailable
        }
    }

    /// Both teardowns — sign-out and a lost session — leave push in the same state. The relay
    /// keys go too: a push for this account already queued at APNs, or still filed after an
    /// offline sign-out, can't then be decrypted for whoever signs in next — it shows only
    /// the relay's placeholder. The next registration makes new keys, and the server's rebind
    /// replaces the old ones.
    private func resetPush() {
        pushGeneration += 1
        pushKeyStore?.delete()
        deviceToken = nil
        directToken = nil
        relayEndpoint = nil
        // The next sign-in may be against a different server, whose answer differs.
        pushConfig = nil
        pushRouteSubject.value = nil
    }

    /// Fill in a shell's contents — what a screen calls when it opens on a buffer we already
    /// hold but haven't fetched. A pure read; see `LurkerClient.loadLatest`.
    ///
    /// Deliberately the same request as `loadLatest(_:)` rather than a verb of its own. The
    /// server's `history` verb predates every version of the app, so hydration keeps working
    /// against an older self-hosted instance — which `protocol.ts` treats as a normal
    /// operating condition, since operators upgrade on their own schedule.
    public func hydrate(_ key: BufferKey) {
        // 200, not `loadLatest`'s default 100: this replaces what `open-buffer` used to
        // answer, and `buildBufferBacklog` ships 200. Taking the default would have quietly
        // halved every buffer's first screenful — the exact quantity `countBy` exists to
        // protect — and started the scroll-up pager a page sooner.
        client.loadLatest(
            networkId: key.networkId, target: key.target, countBy: historyCountBy, limit: 200
        )
    }

    /// Open a buffer for real: reopen, mint, or JOIN. Deliberate user intent only — this is a
    /// write, and the user's other devices are told about it. Filling in a shell is
    /// `hydrate(_:)`.
    ///
    /// Returns whether it was handed to a socket. That alone isn't "it went out" — a dropped socket
    /// isn't nil'd — so a caller that tells the user asks `ChatState.canWrite` first.
    @discardableResult
    public func openBuffer(_ key: BufferKey) -> Bool {
        if let openBufferSeam { return openBufferSeam(key) }
        return client.openBuffer(networkId: key.networkId, target: key.target, countBy: historyCountBy)
    }

    /// Test seam: stands in for the socket `openBuffer` writes to, which no test has.
    var openBufferSeam: ((BufferKey) -> Bool)?

    /// Test seam: stands in for the socket a command's PRIVMSG goes out on (`/msg bob hi`), so a
    /// test can have a line that went — target and text in, whether it went out.
    var sendMessageSeam: ((String, String) -> Bool)?

    /// Test seam: stands in for the socket a raw line goes out on (`/frobnicate`).
    var sendRawSeam: ((String) -> Bool)?

    /// Test seam: stands in for the settings write `syncTimeZone` makes.
    var timeZoneWriteSeam: ((String) -> Void)?

    /// The phone's time zone, written to `system.timezone` when the server's differs (sweep L08), as
    /// the web's `syncDetectedTimezone` does. The server formats in it with no client connected: push
    /// quiet hours, and the "since …" others see in the auto-away message. A phone that never wrote
    /// it left both on the zone of whichever browser bootstrapped last, or on the server's clock.
    ///
    /// On each settings bootstrap — every start and every reconnect — so a phone that has travelled
    /// corrects it on its next foreground. Never in answer to a `settings` frame: another device's
    /// write isn't answered, so two devices in different zones can't trade it back and forth.
    ///
    /// `autoupdatingCurrent`, not `current`: `current` is a snapshot that can outlive a zone change
    /// in a process that stayed alive through a flight.
    ///
    /// ⚠ One write out at a time, and a bootstrap that arrives meanwhile is answered when it lands,
    /// against the zone and the stored value as they are THEN. Two writes out together could land in
    /// either order and leave the old zone stored; a bootstrap simply skipped would be lost if the
    /// write out failed. Only a skipped bootstrap asks again, so a zone the server refuses is asked
    /// once per bootstrap, never in a loop.
    func syncTimeZone(_ detected: String = TimeZone.autoupdatingCurrent.identifier) {
        if timeZoneWrite != nil {
            timeZoneResyncOwed = true
            return
        }
        guard !detected.isEmpty, store.state.settings.values["system.timezone"] != .string(detected) else { return }
        let write = UUID()
        timeZoneWrite = write
        // The seam's write never finishes on its own; a test finishes it (`timeZoneWriteFinished`).
        if let timeZoneWriteSeam { return timeZoneWriteSeam(detected) }
        Task {
            // Not worth a word on failure: the next bootstrap asks again.
            _ = await client.updateSettings(["system.timezone": .string(detected)])
            // A sign-out since then ended it; the next session starts clean.
            if timeZoneWrite == write { timeZoneWriteFinished() }
        }
    }

    /// The write out has landed, either way: a bootstrap that waited for it is answered now.
    /// Internal for tests.
    func timeZoneWriteFinished() {
        timeZoneWrite = nil
        guard timeZoneResyncOwed else { return }
        timeZoneResyncOwed = false
        syncTimeZone()
    }

    /// The time zone write out, if any, so its answer can tell it still belongs to this session.
    private var timeZoneWrite: UUID?

    /// A bootstrap arrived while a write was out, and is answered when it lands.
    private var timeZoneResyncOwed = false

    /// Session-scoped: a sign-out drops both, so the next account's first bootstrap is never skipped.
    private func resetTimeZoneSync() {
        timeZoneWrite = nil
        timeZoneResyncOwed = false
    }

    /// Open a DM and go there once its row exists (iOS #201): Send Message on a profile, a Friends
    /// row whose DM is closed. The app is taken there through `onBufferOpened` — at once if the row
    /// is already here, else as soon as the server's answer mints it, and not at all if that hasn't
    /// happened within `PendingOpen.patience`. If the `open-buffer` couldn't go out, nothing waits
    /// and `onJoinNotice` says so.
    ///
    /// ⚠⚠ Never `openBuffer` and then navigate. `open-buffer` only queues a write, and the row it
    /// mints comes back later on the socket. A chat screen that opens first finds no row while the
    /// roster is settled, which `handleBufferDisappeared` reads as "this buffer isn't coming" — and
    /// it backs out to the list. The DCC chat had the same race and the same cure (lurker#270), so
    /// the two share one wait: the buffer asked for last is the one to land on.
    ///
    /// ⚠ DMs only. The server's `open-buffer` mints a row only for a nick: for a channel it JOINs,
    /// and only a `#` one, so a wait on `&local` or an invite-only channel would never be met.
    public func openAndShow(_ key: BufferKey) {
        if !openThenShow(key) { sayDmNotConnected(key) }
    }

    /// The DM's `open-buffer` couldn't go out, so nothing waits: tell the user rather than leave
    /// them tapping a row that does nothing.
    private func sayDmNotConnected(_ key: BufferKey) {
        guard let networkId = key.networkId else { return }
        let network = store.state.networks[networkId]?.displayName ?? "the network"
        onJoinNotice?(.dmNotConnected(nick: key.target, network: network))
    }

    /// `openAndShow`, for a caller that tells the user its own way when it fails — `/query` gives
    /// the line back to the composer. False when the `open-buffer` couldn't go out; nothing waits
    /// then.
    private func openThenShow(_ key: BufferKey) -> Bool {
        let now = Date()
        let plan = pendingOpens.plan(key, held: store.state.buffers[key.id] != nil, now: now)
        guard plan != .alreadyWaiting else { return true }
        // ⚠ Before the write, not after it worked. This is the newest ask to be taken somewhere,
        // and one that fails is still newer: left standing, the older DM, DCC chat or join landed
        // after the "can't message" toast and took the user somewhere they'd stopped asking for.
        supersedeLandings()
        // The rule `/join` uses, so a reconnect can't make the two disagree.
        if plan == .write, !(store.state.canWrite(networkId: key.networkId) && openBuffer(key)) {
            return false
        }
        pendingOpens.waitFor(key, now: now)
        settlePendingOpen()
        return true
    }

    /// Hand a buffer this device opened to the app once its row exists, or let go once it's clearly
    /// not coming. Run after every frame, and straight after a wait goes in, so a row that's
    /// already here is gone to without waiting for one.
    private func settlePendingOpen() {
        if let key = pendingOpens.settle(buffers: store.state.buffers, now: Date()) {
            onBufferOpened?(key)
        }
    }

    /// Nothing asked for so far may land: something newer has the user's attention. Called for
    /// every new ask to be taken somewhere — a DM, a DCC chat, a join that opens — and by the app
    /// whenever a buffer goes on screen, since landing later would pull the user off what they
    /// chose (iOS #201). A landing calling it cancels nothing: its own wait has already ended.
    ///
    /// ⚠ Joins wait in `PendingJoins` and opens in `PendingOpens`, so "the latest ask wins" holds
    /// only if each kind stands the other down: `/join #slow` and then Send Message to bob landed
    /// on bob, then yanked the user to #slow when its join came back.
    public func supersedeLandings() {
        pendingOpens.cancel()
        pendingJoins.stopOpening()
    }

    /// The page-size unit every history read asks for (#10). Read fresh each time rather than
    /// cached: `chat.consolidate_joins` is server-side, so it can change from the web mid-session
    /// and the next fetch should already agree with what the next render will do.
    private var historyCountBy: HistoryCountBy {
        HistoryCountBy.forRendering(store.state.settings)
    }

    /// Fetch a page of recent highlights (#13). `before` is the previous page's
    /// `nextBefore` cursor, nil for the first page. Returns nil on failure (a 401 also
    /// bounces the session); the caller renders an error state. The page itself returns
    /// straight to the caller rather than folding into `state` — highlights span every buffer
    /// and are shown in their own list, not merged into any one buffer's log.
    ///
    /// The saved flags are the exception, for the same reason `fetchBookmarks` and
    /// `searchMessages` fold theirs: a cross-buffer feed is one of the few places a saved line
    /// the user has never opened can become known, and without it, jumping from the row to the
    /// message offers "Save Message" for something already saved. Every feed that can surface a
    /// bookmark now says so, rather than two of the three.
    ///
    /// Filtered to the saved rows and inserted rather than reconciled, which is the additive
    /// `noteBookmarked(ids:)` path the other two feeds already take. The reconciling half
    /// (`noteBookmarks(in:networkId:)`) isn't reachable from here and isn't wanted: it's a
    /// `ChatState` mutation applied inside `reduce` while handling a frame, keyed to the one
    /// `networkId` that frame belongs to — a cross-buffer page has no single network to hand
    /// it. Additive is also all this cache is for: it answers "is the line the user is looking
    /// at saved?", an unsave arrives as its own `bookmark-updated` frame, and a feed page was
    /// never a mirror of what the account owns. One mutation, not one per row, because each
    /// `store.apply` publishes a whole `ChatState`.
    public func fetchHighlights(before: Int? = nil) async -> FeedAnswer {
        let answer = await client.fetchHighlights(before: before)
        let items = answer.page?.items ?? []
        store.noteBookmarked(ids: items.filter(\.message.bookmarked).map(\.message.id))
        store.noteRedactions(from: items.map(\.message))
        return answer
    }

    /// A page of the activity feed — highlights and reactions to your lines (iOS #183). Bookmark
    /// flags noted the way `fetchHighlights` notes them; a reaction row carries none.
    public func fetchActivity(cursor: FeedCursor? = nil) async -> FeedAnswer {
        let answer = await client.fetchActivity(cursor: cursor)
        store.noteBookmarked(
            ids: (answer.page?.items ?? []).filter { $0.reaction == nil && $0.message.bookmarked }.map(\.message.id))
        return answer
    }

    // MARK: - Link previews

    /// The app-wide preview cache.
    ///
    /// One store, not one per screen: the same link shows up in a channel, in the highlights
    /// feed and in search results, and it should be resolved once for all three. Lazy because
    /// with both settings off nothing ever asks it anything, and it shouldn't cost even an
    /// allocation for the people who — reasonably — don't want this feature.
    public lazy var linkPreviews = LinkPreviewStore { [weak self] urls in
        await self?.client.resolveLinkPreviews(urls) ?? []
    }

    /// Called on sign-out so the app layer can drop its decoded-image cache. A closure rather
    /// than a direct call because the image cache is UIKit and this package is not.
    public var onPreviewCachesCleared: (() -> Void)?

    /// Instance feature flags from `/api/config`, read again on every reconnect.
    ///
    /// ⚠ Off until proven on. Link previews are a whole feature behind an operator env flag: when
    /// it's off the server doesn't even mount the routes, so the settings rows are HIDDEN rather
    /// than offered inert, and nothing is primed.
    public private(set) var features = InstanceFeatures()

    /// Which avatar tile sets exist (lurker#607, Mobile lurker#1203): the bundled sets' counts
    /// from their manifests, the account's uploaded sets from `GET /api/avatar-sets`. REST-fed,
    /// so it lives here rather than in `ChatState`; read again on every connect snapshot and on
    /// `avatar-sets-changed`. The pointer itself (`look.avatars.set`) is in `state.settings`.
    public var avatarSets: AvatarSets { avatarSetsSubject.value }
    public var avatarSetsPublisher: AnyPublisher<AvatarSets, Never> { avatarSetsSubject.eraseToAnyPublisher() }
    private let avatarSetsSubject = CurrentValueSubject<AvatarSets, Never>(.none)
    /// One ticket per answer, not per refresh: a refresh whose list GET failed must not
    /// outrank an older one whose list arrived late, and the manifests are read on their own.
    private var uploadedSetReads = NewestAnswer()
    private var manifestReads = NewestAnswer()

    /// Re-read the uploaded sets and every bundled manifest. The manifests too, every time: a
    /// deploy that re-cuts a set changes its count without changing its URL, and a deploy is what
    /// drops the socket — the same reason `/api/config` is read on every reconnect. A few small
    /// revalidating GETs. A failed read keeps the last answer — one 502 must not blank every tile.
    private func refreshAvatarSets() {
        let uploadedRead = uploadedSetReads.start()
        let manifestRead = manifestReads.start()
        Task {
            // Every read at once: they are independent, and tiles after a connect shouldn't wait
            // for one round trip after another.
            async let list = client.fetchAvatarSets()
            // Directory names under `/avatars`, not set ids: a Plain set has one per ink.
            let dirs = AvatarSets.builtinManifestDirs
            let read: [AvatarSetManifest?] = await withTaskGroup(of: (Int, AvatarSetManifest?).self) { group in
                for (index, dir) in dirs.enumerated() {
                    group.addTask { (index, await self.client.fetchAvatarManifest(setId: dir)) }
                }
                var out = [AvatarSetManifest?](repeating: nil, count: dirs.count)
                for await (index, manifest) in group { out[index] = manifest }
                return out
            }
            var manifests: [String: AvatarSetManifest] = [:]
            for (dir, manifest) in zip(dirs, read) {
                if let manifest { manifests[dir] = manifest }
            }
            let uploaded = await list
            guard session == .loggedIn else { return }
            var next = avatarSetsSubject.value
            // A failed read consumes no ticket: the answer it didn't get may still come from an
            // older refresh, and that answer is newer than nothing.
            if !manifests.isEmpty, manifestReads.accept(manifestRead) {
                next.manifests.merge(manifests) { _, fresh in fresh }
            }
            if let uploaded, uploadedSetReads.accept(uploadedRead) { next.uploaded = uploaded }
            if next != avatarSetsSubject.value { avatarSetsSubject.send(next) }
        }
    }

    /// The size to compress media to before uploading — the server's advertised cap when it
    /// has given one, else `Uploads.fallbackMaxBytes` (#149).
    ///
    /// Read at the moment of the upload rather than captured: the cap is refreshed on every
    /// reconnect and re-sent when the user changes their own limit, so a copy taken when a
    /// screen was built is a number that may since have moved.
    public var uploadCapBytes: Int { Uploads.compressionTarget(advertised: state.maxUploadBytes) }

    /// The longest edge the server keeps of a static image, or nil when it hasn't said — in
    /// which case images go up untouched (#155). Read at upload time, like `uploadCapBytes`.
    public var maxStaticImageDimension: Int? { state.maxStaticImageDimension }

    /// Which `/api/config` answer is the current one. Every reconnect attempt starts a read, so
    /// several can be out at once, and an older answer landing last must not undo a newer one. See
    /// `NewestAnswer` for why a newer read that fails doesn't count.
    private var configReads = NewestAnswer()

    /// Read `/api/config`: the instance's feature flags, and whether this build can talk to the
    /// server at all (#17).
    ///
    /// ⚠⚠ **Never awaited ahead of `client.start()`.** It was, and that put an untimed HTTP GET
    /// in front of the WebSocket for every user, previews or not: launch behind a captive portal
    /// or an overloaded cell that accepts TCP but black-holes `/api/config`, and the buffer list
    /// renders while the app sits with no socket, no buffers and no messages for up to a minute.
    /// `LurkerClient.start()` documents that exact hazard and detaches `fetchSettings()` for it;
    /// this is the same trade and it wants the same answer. A flag that decides whether to
    /// DECORATE messages must never delay getting them.
    ///
    /// Ordering costs nothing now, because arriving late is handled rather than raced: turning
    /// out to be enabled re-primes what is already loaded, exactly as flipping the setting does,
    /// and a socket that opened before a refusal arrived is closed when it does.
    ///
    /// ⚠ Read on EVERY reconnect, where it used to be re-read only until it had answered once. A
    /// server's version moves when it's deployed, and a deploy is what drops the socket, so the
    /// reconnect is exactly when to ask. A failed read keeps the last answer: one 502 must not
    /// switch previews off, or clear a refusal.
    private func loadConfig() async {
        let read = configReads.start()
        guard let config = await client.fetchConfig(), session == .loggedIn, configReads.accept(read)
        else { return }
        let wasEnabled = features.linkPreviews
        features = config.features
        if config.features.linkPreviews, !wasEnabled { primeLoadedBuffers() }
        if let incompatibility = config.incompatibility {
            onIncompatible(incompatibility)
        } else if store.state.connection.incompatibility != nil {
            // The server takes this build again: it was rolled back, or updated.
            store.clearIncompatible()
            guard isForeground else { return }
            reconnectSocket()
        }
    }

    /// The server and this build can't talk (#17). Reconnecting stops, because every attempt
    /// would be refused the same way, and the session stays: the token is fine, and the app
    /// connects again once it or the server is updated.
    ///
    /// Only `/api/config` saying otherwise clears it, and that's asked again whenever the app
    /// comes back to the foreground or back online (`doReconnect`).
    private func onIncompatible(_ incompatibility: Incompatibility) {
        cancelReconnect()
        store.setIncompatible(incompatibility)
        client.dropSocket()
    }

    /// Bytes from the server's media proxy, for a server-minted path off a `LinkPreview`.
    ///
    /// Goes through the client because the proxy is authenticated and native auth is a Bearer
    /// header — there's no cookie for a bare `UIImage(contentsOf:)` to ride on.
    public func proxiedMedia(path: String) async -> MediaFetch {
        await client.fetchProxiedMedia(path: path)
    }

    /// A URL `AVPlayer` can open for a preview's `src` — see the client's note for why this is
    /// two cases rather than one.
    public func playableMediaURL(path: String, mime: String?) async -> URL? {
        await client.playableMediaURL(path: path, mime: mime)
    }

    /// Fetch a page of bookmarks. Same cursor contract as `fetchHighlights`, and the
    /// same row shape — hence the shared `HighlightsPage`.
    ///
    /// Newest-first by *message* id: the order is when each line was said, not when it was
    /// saved. Bookmarking something from last spring files it under last spring.
    public func fetchBookmarks(before: Int? = nil) async -> HighlightsPage? {
        let page = await client.fetchBookmarks(before: before)
        // Every row in this feed is saved by definition, so fold the page into the id set:
        // it's the one place a bookmark whose buffer was never loaded can become known. Without
        // this, jumping from the list to the message would offer "Save Message" for something
        // already saved.
        //
        // One mutation, not one per row: `store.apply` publishes a whole `ChatState`, so a
        // page of `bookmark-updated` frames would wake every screen 50 times over to say one
        // thing.
        store.noteBookmarked(ids: (page?.items ?? []).map(\.message.id))
        store.noteRedactions(from: (page?.items ?? []).map(\.message))
        return page
    }

    /// Run one page of a message search. `raw` is the user's whole input, filter grammar and
    /// all (`from:nick in:#channel on:network words`); `before` is the previous page's
    /// `nextBefore` cursor, nil for the first page.
    ///
    /// Returns nil for "couldn't ask or wasn't answered" and an empty page for "no matches" —
    /// the caller renders those differently, and collapsing them would let an offline search
    /// claim the user has never said the word they're looking for. A query with nothing to
    /// search on is neither: there is no question to ask, so it's an empty page.
    ///
    /// The `on:` token is resolved here rather than in the client because this is where the
    /// roster lives. A name that matches no network drops the filter instead of failing the
    /// search: `on:` is being typed a character at a time, and every prefix of a real network
    /// name would otherwise be a search that returns nothing.
    public func searchMessages(_ raw: String, before: Int? = nil) async -> FeedAnswer {
        let query = SearchQuery.parse(raw)
        guard !query.isEmpty else { return .page(HighlightsPage(items: [], nextBefore: nil)) }
        // Lowest id wins, rather than whichever the dictionary happens to yield first. Two
        // networks can legitimately share a name — two connections to the same server, or two
        // user-named entries that collide — and `networks` is a dictionary, whose iteration
        // order is unspecified and free to differ between two calls. That's not merely untidy:
        // page one and page two of the SAME search are two calls, so an unstable pick would
        // append rows from a different network than the page they're extending.
        let networkId = query.network.isEmpty
            ? nil
            : store.state.networks.values
                // A network we hold no name for matches no `on:` filter — it can't, and
                // guessing would point the search at an arbitrary network (#136).
                .filter { $0.name?.caseInsensitiveCompare(query.network) == .orderedSame }
                .min(by: { $0.id < $1.id })?.id
        let answer = await client.search(query, networkId: networkId, before: before)
        // Search rows carry the same `bookmarked` flag as any other message row, and this is
        // the only place a saved line the user has never opened can become known — same
        // reasoning as `fetchBookmarks`, and the same single mutation rather than one per row.
        let items = answer.page?.items ?? []
        store.noteBookmarked(ids: items.filter(\.message.bookmarked).map(\.message.id))
        store.noteRedactions(from: items.map(\.message))
        return answer
    }

    /// Whether `messageId` is saved — what the message action sheet reads to decide between
    /// "Save Message" and "Remove Bookmark". See `ChatState.bookmarkedIds`.
    ///
    /// False for a saved message this session has never loaded. That's by design (the set is
    /// bounded by what's been seen) and is why callers that already *know* the answer — the
    /// Bookmarks list, where every row is saved — use `setBookmark` directly rather than
    /// toggling against this.
    public func isBookmarked(_ messageId: Int) -> Bool { state.isBookmarked(messageId) }

    /// Save or unsave a message outright.
    ///
    /// Deliberately sends and waits: the server fans a `bookmark-updated` back to every device,
    /// and a save it refuses (a message the account doesn't own) produces no echo at all — so
    /// flipping local state here would show a bookmark that doesn't exist.
    /// Returns false when the verb couldn't be put on the wire at all. Nothing retries it, so
    /// a caller that has already removed the row from a list must not treat that as done —
    /// see the Bookmarks list's swipe.
    @discardableResult
    public func setBookmark(messageId: Int, saved: Bool) -> Bool {
        canWrite && client.setBookmark(messageId: messageId, saved: saved)
    }

    /// Ask the network to delete a stored line (lurker#1013): ours, or anyone's where we hold
    /// channel status — the network decides. Nothing changes here: the deletion arrives as a
    /// `message-redacted` frame, a refusal as an error line in the buffer. False when there was
    /// no socket to carry it.
    @discardableResult
    public func redact(messageId: Int, reason: String? = nil) -> Bool {
        canWrite && sendRedact(messageId, reason)
    }

    /// Every deletion's way onto the socket — through `redactSeam` when a test has set one.
    private func sendRedact(_ messageId: Int, _ reason: String?) -> Bool {
        if let redactSeam { return redactSeam(messageId, reason) }
        return client.redact(messageId: messageId, reason: reason)
    }

    /// Test seam: stands in for the socket a `redact` verb goes out on — message id, reason.
    var redactSeam: ((Int, String?) -> Bool)?

    /// Whether a write the user made can reach the server now (`ChatState.socketWritable`). Asked
    /// before every user write that reports its fate (sweep L02…L53), because the send's own answer
    /// can't see two windows:
    /// - a reconnect's new socket takes writes before its upgrade succeeds — deliberately, for the
    ///   connect burst — and loses them if the attempt fails;
    /// - airplane mode flips `reachable` while the old socket still reads `.connected`.
    private var canWrite: Bool { store.state.socketWritable }

    /// React with `value` on a line in `key`'s buffer, or take ours back when it's already there
    /// (iOS #183).
    ///
    /// The direction comes from the store as it stands, like the web's `toggle`: a chip is drawn
    /// from the same map, so tapping a lit one takes it back. Never optimistic — the network's
    /// echo is what lights a reaction up (see `LurkerClient.react`). False when the value can't
    /// go out at all — the line or the network can't take it in that direction
    /// (`ChatState.canToggleReaction`: irc.so refuses a take-back, lurker#1101) — or there's no
    /// socket to carry it.
    @discardableResult
    public func toggleReaction(_ value: String, on message: Message, in key: BufferKey) -> Bool {
        let state = store.state
        guard Reactions.isValidValue(value),
              state.canToggleReaction(value, on: message, target: key.target, networkId: key.networkId)
        else { return false }
        return sendReact(message.id, value, remove: state.isOwnReaction(value, messageId: message.id))
    }

    /// Every reaction's way onto the socket — through `reactSeam` when a test has set one.
    private func sendReact(_ messageId: Int, _ value: String, remove: Bool) -> Bool {
        if let reactSeam { return reactSeam(messageId, value, remove) }
        return client.react(messageId: messageId, value: value, remove: remove)
    }

    /// Test seam: stands in for the socket a `react` verb goes out on — message id, value, remove.
    var reactSeam: ((Int, String, Bool) -> Bool)?

    /// Upload a prepared file and return the stored object's URL for the composer to paste
    /// (#14). The caller has already picked the file and — for video — compressed it to fit
    /// the instance cap; this layer only speaks to the server. `onProgress` reports the
    /// device→server leg as a 0…1 fraction; `onServerProgress` reports the two legs only the
    /// server can see, over the WS this session already holds (#47). Feed both into an
    /// `UploadProgress` rather than rendering them separately — it is what knows which leg
    /// the readout should be naming. UIKit-free by design: the picker and the video transcode
    /// live in the app target, so this package stays platform-light.
    public func upload(
        fileURL: URL,
        filename: String,
        mime: String,
        progressToken: String,
        onProgress: @escaping @Sendable (Double) -> Void,
        onServerProgress: @escaping @Sendable (UploadServerProgress) -> Void
    ) async -> Result<UploadResponse, UploadError> {
        do {
            let response = try await client.upload(
                fileURL: fileURL, filename: filename, mime: mime,
                progressToken: progressToken, onProgress: onProgress,
                onServerProgress: onServerProgress
            )
            return .success(response)
        } catch let error as UploadError {
            return .failure(error)
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
    }

    /// One page of the account's upload history (#138). `before` is the previous page's last
    /// row id; nil for the first. The starred view ignores it and arrives whole — see
    /// `UploadsRequest`.
    public func fetchUploads(
        filter: UploadsFilter,
        before: Int? = nil,
        limit: Int
    ) async -> UploadsPage? {
        await client.fetchUploads(filter: filter, before: before, limit: limit)
    }

    /// Star or unstar an upload. Nil on success, else a sentence to show the user.
    ///
    /// Server-side rather than a device preference, deliberately: the same starred gifs should
    /// be at hand on every device the account is signed in on.
    public func setUploadFavorite(id: Int, favorite: Bool) async -> String? {
        await client.setUploadFavorite(id: id, favorite: favorite)
    }

    /// Destroy an upload's stored bytes and drop its row. Nil on success, else the server's own
    /// reason. Only ever called for a row whose `canDelete` is set.
    public func deleteUpload(id: Int) async -> String? {
        await client.deleteUpload(id: id)
    }

    /// Take an upload off the list and leave its file alone (lurker#1289). Nil on success, else
    /// the server's own reason.
    public func forgetUpload(id: Int) async -> String? {
        await client.forgetUpload(id: id)
    }

    /// What the UI should do after a line of input — almost always nothing. `/msg` and `/query`
    /// to a channel ask the composer's owner to switch to it. To a nick they ask nothing of the
    /// screen: the DM opens once its row exists (`openAndShow`), which a screen switching at once
    /// would race (iOS #201). `/join` goes through `requestJoin`, which opens the channel once
    /// we're in it.
    public enum SendOutcome: Equatable, Sendable {
        case none
        case activate(BufferKey)
        /// `/whois` — open this person's profile. Carries the network because a profile is
        /// about a person *on a connection*, and the buffer the command was typed in is the
        /// only thing that knows which one.
        case showProfile(networkId: Int, nick: String)
    }

    /// Which composer line each outstanding `send-result` is answering — see
    /// `UnsentCorrelator`, where the rules live and can be tested.
    private var unsent = UnsentCorrelator()

    /// Take back the line the server refused for `key`, if one is waiting (#128).
    ///
    /// Read-and-clear: once it is in a composer, the composer owns it. The caller decides whether
    /// there is room for it — this does not know what is already typed.
    public func takeUnsent(_ key: BufferKey) -> UnsentLine? { store.takeUnsentLine(key) }

    // MARK: - Drafts (iOS #188)

    /// Edits the server hasn't heard yet, and which buffer is composing — see `DraftSync`.
    private var draftSync = DraftSync()
    /// The debounced flush per buffer (`BufferKey.id`): each edit re-arms its buffer's.
    private var draftFlushes: [String: Task<Void, Never>] = [:]
    /// The socket (`LurkerClient.socketGeneration`) whose `draft-snapshot` arrived last. A write
    /// to any other — one still connecting, or a forced reconnect's replacement, which swaps the
    /// socket with no close in between — is one that socket's snapshot can't have seen.
    ///
    /// ⚠ Not `snapshotSinceOpen`: that turns on at frame 1, and the server built frame 2 in the
    /// same turn, before reading anything we send — so a write between the two is still unseen.
    private var draftSnapshotSocket: Int?

    /// The draft `key`'s composer should show: this device's unflushed edit, else the server's.
    public func draft(for key: BufferKey) -> ComposerDraft? {
        draftSync.local(key.id) ?? store.state.drafts[key.id]
    }

    /// Whether a server write to `key`'s draft is being held off — an edit here the server hasn't
    /// heard, or a composition in flight. The composer asks before letting one repaint it.
    public func isDraftProtected(_ key: BufferKey) -> Bool { draftSync.isProtected(key.id) }

    /// The composer for `key` changed — its text, its reply, or whether an IME is composing.
    /// Goes to the server after `Drafts.flushDelay` of quiet; a composition holds it until it ends.
    public func editDraft(_ key: BufferKey, _ draft: ComposerDraft, composing: Bool = false) {
        guard Drafts.syncs(key) else { return }
        draftSync.edit(key, draft, composing: composing)
        scheduleDraftFlush(key)
    }

    /// Send `key`'s draft now if it has an edit waiting — leaving the buffer, leaving the field,
    /// a send. Ends its composition first: the field is done with it.
    public func flushDraft(_ key: BufferKey) {
        if draftSync.composing == key.id { _ = draftSync.endComposition() }
        sendDraft(key.id)
    }

    private func scheduleDraftFlush(_ key: BufferKey) {
        let id = key.id
        draftFlushes.removeValue(forKey: id)?.cancel()
        // `endComposition` re-arms it. Until then the edit stays waiting, and protected.
        guard !draftSync.defersFlush(id) else { return }
        draftFlushes[id] = Task { [weak self] in
            try? await Task.sleep(for: Drafts.flushDelay)
            guard !Task.isCancelled, let self else { return }
            draftFlushes[id] = nil
            sendDraft(id)
        }
    }

    private func sendDraft(_ id: String) {
        draftFlushes.removeValue(forKey: id)?.cancel()
        guard let edit = draftSync.take(id) else { return }
        deliver(edit)
    }

    /// Put a taken edit in the store and on the socket. Returns false when there was no socket.
    @discardableResult
    private func deliver(_ edit: DraftSync.Edit) -> Bool {
        guard let networkId = edit.key.networkId else { return true }
        // Into the store whether or not it reaches the server: the pencil and the next visit read
        // it from there.
        store.setDraft(edit.key, edit.draft)
        let sent = client.saveDraft(
            networkId: networkId, target: edit.key.target, draft: edit.draft,
            // Settled when the write completes. A failure (the socket died under it) waits for
            // the reconnect's snapshot — unless a newer edit has gone out since.
            onComplete: { [weak self] ok in
                Task { @MainActor in self?.draftSync.completed(seq: edit.seq, ok: ok) }
            }
        )
        // ⚠ No socket, so it waits — protected from the next snapshot, which would otherwise put
        // the server's older copy back over it, and sent once that snapshot gives it a socket.
        guard sent else {
            draftSync.restore(edit)
            return false
        }
        // Recorded before the completion can run: that hops to the main actor, which this holds.
        draftSync.sending(edit)
        if draftSnapshotSocket != client.socketGeneration {
            // ⚠⚠ The server builds this socket's `draft-snapshot` before it reads this write, so
            // that snapshot holds the OLDER draft, and folding it would repaint the composer with
            // it. Never echoed back to us either.
            draftSync.sentBeforeSnapshot(edit)
        }
        return true
    }

    /// Everything waiting, now. `sendDraft` puts back whatever found no socket.
    private func flushAllDrafts() {
        for id in draftSync.flushableIds { sendDraft(id) }
    }

    private func dropDraft(_ key: BufferKey) {
        draftFlushes.removeValue(forKey: key.id)?.cancel()
        draftSync.drop(key.id)
    }

    private func dropDraftsForMissingNetworks() {
        let live = Set(store.state.networks.keys)
        let doomed = draftFlushes.keys.filter { id in
            guard let networkId = Int(id.prefix { $0 != ":" }) else { return false }
            return !live.contains(networkId)
        }
        for id in doomed { draftFlushes.removeValue(forKey: id)?.cancel() }
        draftSync.dropNetworks(keeping: live)
    }

    private func resetDrafts() {
        for task in draftFlushes.values { task.cancel() }
        draftFlushes.removeAll()
        draftSync.reset()
    }

    /// Hand a line back to the buffer it was typed in, and nudge whatever screen is showing it.
    ///
    /// ⚠ The one place a refusal becomes a restore, so the two ways to learn of one — the ack
    /// saying no, and the socket refusing to carry the verb at all — cannot drift apart.
    private func refuse(_ clientId: String) {
        guard let origin = unsent.resolve(clientId: clientId, ok: false) else { return }
        store.holdUnsent(origin.key, text: origin.line, reply: origin.reply)
        onSendRefused?(origin.key)
    }

    /// Handle a line of composer input from `key`'s buffer: a plain message goes to the
    /// current target; a slash command is parsed (`CommandParser`) and its effects carried
    /// out. Returns the UI follow-up, if any.
    ///
    /// `reply` is the composer's pending reply (iOS #184). A plain line or a `/me` goes out as it
    /// (`Replies.consumes`); any other command leaves it unused, and the caller keeps it pending.
    /// A refusal gives it back with the line.
    @discardableResult
    public func send(_ key: BufferKey, text: String, reply: PendingReply? = nil) -> SendOutcome {
        let reply = Replies.consumes(text) ? reply : nil
        // The ignore rules go in because two commands read them: `/ignore` prints the listing
        // and `/unignore <n>` resolves a number against it. Handed to the parser rather than
        // fetched by it, so the whole command vocabulary stays pure and testable — this is the
        // only place that knows where the rules live. The set itself, not a listing built from
        // it: only those two verbs materialize one, and this runs on every line typed.
        switch CommandParser.parse(
            text,
            networkId: key.networkId,
            target: key.target,
            // Nil until the connect burst has finished, because until then an empty set is
            // indistinguishable from an account with no rules — and both `/ignore` and
            // `/unignore` would answer that difference out loud ("ignore list is empty", "no
            // ignore with mask bob") for an account with a dozen of them. `backlogComplete` is
            // the latch that says the burst is done, and it isn't cleared by a drop, so a
            // reconnect doesn't take the answer away again.
            ignores: store.state.backlogComplete ? store.state.ignores : nil,
            // Same latch, same reason: `/relay` with no arguments is a claim about which bots are
            // marked, and an empty set mid-burst would answer "none" for a network that has some.
            relayBots: store.state.backlogComplete ? store.state.relayBots : nil,
            // `/category` finds a name, or finds it taken, in these. Nil until the server has
            // sent them, which a server that predates categories never does: its silence is
            // not an empty list, and a receipt there would be for nothing.
            categories: store.state.categoriesKnown ? store.state.categories : nil,
            // `/quiet` and the mode shortcuts read the network's vocabulary; nil until its burst
            // ends, which the parser reads as unknown rather than as the RFC defaults.
            modeSpec: key.networkId.flatMap { store.state.networks[$0]?.modeSpec },
            // Whether `/part &local` names a channel or gives a reason: a buffer by that name on
            // this network says channel.
            hasBuffer: { name in store.state.buffers[BufferKey(networkId: key.networkId, target: name).id] != nil }
        ) {
        case .message(let body):
            // ⚠⚠ The Bool matters. `LurkerClient.send` returns false when there is no socket at
            // all, and there is no queue behind it — the verb went NOWHERE, so no `send-result`
            // can ever come back for it. Without this the line vanished exactly as it did before
            // #128, in the window the ConnectionBanner is pointing at. The ack path covers a live
            // socket the cell refuses on; this covers not reaching the cell.
            let id = unsent.track(key, line: text, reply: reply)
            if !canWrite || !client.sendMessage(
                networkId: key.networkId, target: key.target, text: body, clientId: id,
                replyTo: reply?.messageId)
            {
                refuse(id)
            }
            return .none
        case .notCommand:
            // System-buffer input with no network to send to — the web's own nudge, rather
            // than dropping the one write the user made deliberately.
            store.appendLocal(key, text: "Not a command — type /commands to see what you can run here.")
            return .none
        case .command(let effects):
            return run(effects, in: key, line: text, reply: reply)
        }
    }

    /// Carry out a command's effects in order against `key`'s buffer, returning the last UI
    /// follow-up (an `activate`, for `/msg` to a channel). Wire effects run on `key`'s network, `away`/
    /// `back` too, which the server may widen to every network (lurker#994); `info` prints a
    /// local line.
    private func run(
        _ effects: [CommandEffect], in key: BufferKey, line: String, reply: PendingReply? = nil
    ) -> SendOutcome {
        let networkId = key.networkId
        var outcome: SendOutcome = .none
        // One correlator for the whole line, minted on first use so a command that puts nothing
        // on the wire (`/ignore`, `/commands`) records no in-flight entry to leak.
        var lineId: String?
        func correlator() -> String {
            if let lineId { return lineId }
            let id = unsent.track(key, line: line, reply: reply)
            lineId = id
            return id
        }
        // Any wire effect that went nowhere refuses the whole line — see the note in `send`.
        // Recorded rather than acted on inline so the remaining effects still run: a command that
        // is half machinery should not stop halfway because one send found no socket.
        var wentNowhere = false
        // Every wire effect goes through here, and goes out only if it can (`canWrite`). The message
        // verbs mint their correlator before sending, since it rides the verb; the rest — `/topic`,
        // `/nick`, `/part`, `/away` — have no `send-result`, so theirs is minted only for a failure,
        // to carry the line back. Before sweep L02 those were dropped without a word.
        let writable = canWrite
        func wire(_ send: () -> Bool) {
            guard !(writable && send()) else { return }
            _ = correlator()
            wentNowhere = true
        }
        for effect in effects {
            switch effect {
            case .send(let target, let text):
                let clientId = correlator()
                wire {
                    sendMessageSeam?(target, text)
                        ?? client.sendMessage(networkId: networkId, target: target, text: text, clientId: clientId)
                }
            case .action(let target, let text):
                // A `/me` can be the reply — `reply` is nil for every other command (see `send`).
                let clientId = correlator()
                wire {
                    client.sendAction(
                        networkId: networkId, target: target, text: text, clientId: clientId,
                        replyTo: target == key.target ? reply?.messageId : nil)
                }
            case .notice(let target, let text):
                let clientId = correlator()
                wire { client.sendNotice(networkId: networkId, target: target, text: text, clientId: clientId) }
            case .raw(let line):
                wire {
                    guard sendRawSeam?(line) ?? client.sendRaw(networkId: networkId, line: line) else { return false }
                    if let networkId, let verb = Self.rawVerb(line) {
                        let now = Date()
                        let pending = live(rawCommandOrigins[Self.rawCommandKey(networkId, verb)] ?? [], now: now)
                        rawCommandOrigins[Self.rawCommandKey(networkId, verb)] = pending + [(key, now)]
                    }
                    return true
                }
            case .showProfile(let who):
                // Nothing goes out here — the screen asks when it opens. A `/whois` typed in
                // the system buffer has no connection to ask on and is silently no-op'd, the
                // same as every other network-scoped effect there.
                if let networkId { outcome = .showProfile(networkId: networkId, nick: who) }
            case .join(let channel, let joinKey):
                // The one join path: it opens the channel once we're in it, and says why when we
                // aren't (#57). Typed in a buffer on that network, so opening it is what `/join`
                // means. Not after a send in the same line went nowhere (`/cycle`'s part): the line
                // is coming back to the composer, and a join notice on top would say it twice.
                if let networkId, !wentNowhere {
                    requestJoin(networkId: networkId, channel: channel, key: joinKey, opens: true)
                }
            case .part(let channel, let reason):
                wire { client.part(networkId: networkId, channel: channel, reason: reason) }
            case .close(let target):
                // As `closeBuffer` does: a `/close` stands down a pending open for that buffer.
                _ = pendingOpens.closing(BufferKey(networkId: networkId, target: target))
                // The server log can't be closed: nothing goes out, so there's nothing to hand back.
                switch BufferKind.of(networkId: networkId, target: target) {
                case .server, .system: break
                default: wire { client.closeBuffer(networkId: networkId, target: target) }
                }
            case .clear(let target, let undo):
                // Nothing is written locally, deliberately. The server picks the exact boundary
                // id (the current tail) and fans a `buffer-cleared` back to every device
                // including this one, so the marker this screen draws is always the
                // authoritative one — an optimistic local clear would have to guess the id and
                // would be wrong for anything that landed in between.
                wire { client.clearBuffer(networkId: networkId, target: target, undo: undo) }
            case .away(let message, let all):
                wire { client.setAway(message, networkId: networkId, all: all) }
            case .back(let all):
                wire { client.setBack(networkId: networkId, all: all) }
            case .ctcp(let target, let type, let args):
                wire {
                    client.sendCTCP(
                        networkId: networkId, target: target, issuingTarget: key.target, ctcpType: type, args: args)
                }
            case .activate(let target):
                guard let networkId else { break }
                let to = BufferKey(networkId: networkId, target: target)
                if wentNowhere {
                    // `/msg … hi`'s line went nowhere: it is coming back to this composer to be
                    // sent again, and going anywhere would take the user away from it — a channel
                    // as much as a nick.
                } else if ChannelName.isChannelTarget(target) {
                    // A channel: switch at once, as before #201. `open-buffer` JOINs only a `#`
                    // channel and mints no row for the rest, so there is no row to wait for.
                    client.openBuffer(networkId: networkId, target: target, countBy: historyCountBy)
                    outcome = .activate(to)
                } else {
                    // A nick: mint/hydrate the DM row and switch to it once it's here. A brand-new
                    // /query target isn't in `state.buffers` yet, so the destination screen's own
                    // hydrate wouldn't fire — this `open-buffer` is what brings the row (and its
                    // backlog) into being, and going there before it lands bounces off a settled
                    // roster (iOS #201). See `openAndShow`.
                    //
                    // An `open-buffer` that couldn't go out refuses a bare `/query`, as a send that
                    // went nowhere does — it comes back to the composer. Minted here because
                    // nothing else in a bare `/query` would have. Never `/msg bob hi`'s: its line
                    // already went, and handing it back would have it sent twice — so say why
                    // the screen stayed put instead, as Send Message does.
                    if !openThenShow(to) {
                        if lineId == nil {
                            _ = correlator()
                            wentNowhere = true
                        } else {
                            sayDmNotConnected(to)
                        }
                    }
                }
            case .addIgnore(let scope, let rule, let receipt):
                // `scope`, not `networkId`: nil is a global rule, which is the default and the
                // one an unqualified `/ignore bob` makes. Nothing is written locally — the
                // rule arrives on the server's `ignore-list-updated` fan-out, the same path a
                // rule made on the web takes to get here.
                report(client.addIgnore(networkId: scope, rule: rule), receipt, in: key)
            case .removeIgnore(let scope, let id, let mask, let receipt):
                report(client.removeIgnore(networkId: scope, id: id, mask: mask), receipt, in: key)
            case .setRelayBot(let relayNetworkId, let nick, let marked, let pattern, let receipt):
                // The effect's own network, not the buffer's — they're the same today (the parser
                // takes it from this buffer), but a mark is *about* a connection rather than sent
                // on one, and reading it off `key` here would quietly make that untrue the first
                // time anything issues one from somewhere else.
                report(
                    client.setRelayBot(
                        networkId: relayNetworkId, nick: nick, marked: marked, pattern: pattern
                    ),
                    receipt,
                    in: key
                )
            case .category(let write, let receipt):
                report(writeCategory(write), receipt, in: key)
            case .dccChat(let nick, let passive):
                dcc(in: key) { [weak self] networkId in
                    await self?.openDccChat(networkId: networkId, nick: nick, passive: passive) ?? nil
                }
            case .dccCloseChat(let nick):
                dcc(in: key) { [weak self] networkId in
                    await self?.closeDccChat(networkId: networkId, nick: nick) ?? nil
                }
            case .connect:
                lifecycle(.connect, in: key)
            case .disconnect(let reason):
                lifecycle(.disconnect, in: key, reason: reason)
            case .reconnect:
                lifecycle(.reconnect, in: key)
            case .react(let value):
                react(value, in: key)
            case .delete(let reason):
                delete(reason: reason, in: key)
            case .info(let text):
                store.appendLocal(key, text: text)
            }
        }
        if wentNowhere, let lineId { refuse(lineId) }
        return outcome
    }

    /// `/react` (iOS #183): the value on the last line someone else said here. Nothing prints on
    /// success — the chip lighting up when the network echoes it is the answer, and a refusal
    /// is silence there too, the same as a tap on the sheet.
    private func react(_ value: String, in key: BufferKey) {
        let state = store.state
        guard state.tagSupport(networkId: key.networkId).canAddReaction, Reactions.isConversation(key.target) else {
            store.appendLocal(key, text: "this network can't carry reactions right now")
            return
        }
        // Parked on a jump's slice (#42), the newest lines held aren't the conversation's newest,
        // and "the last thing someone said" would land on a line from whenever the jump went.
        if state.buffers[key.id]?.hasMoreNewer == true {
            store.appendLocal(key, text: "jump back to the latest messages to react with /react")
            return
        }
        switch Reactions.commandTarget(in: heldAsShown(key, state: state)) {
        case .failure(let refusal):
            store.appendLocal(key, text: refusal.text)
        case .success(let line):
            if state.isOwnReaction(value, messageId: line.id) {
                store.appendLocal(key, text: "you already reacted \(value) to \(line.nick ?? "that")")
                return
            }
            if !sendReact(line.id, value, remove: false) {
                store.appendLocal(key, text: "not connected — the reaction wasn't sent")
            }
        }
    }

    /// `/delete [reason]` (lurker#1013): your most recent line here, no confirm — typing the
    /// command is the ask. Nothing prints on success: the row blanks when the network's REDACT
    /// comes back, and a refusal lands here as an error line. The web's `runDelete`.
    private func delete(reason: String?, in key: BufferKey) {
        let state = store.state
        guard state.tagSupport(networkId: key.networkId).canRedact, Reactions.isConversation(key.target) else {
            store.appendLocal(key, text: "this network can't delete messages")
            return
        }
        // As for `/react`: on a jump's slice the newest line held isn't your newest.
        if state.buffers[key.id]?.hasMoreNewer == true {
            store.appendLocal(key, text: "jump back to the latest messages to delete with /delete")
            return
        }
        switch Redactions.commandTarget(in: heldAsShown(key, state: state)) {
        case .failure(let refusal):
            store.appendLocal(key, text: refusal.text)
        case .success(let line):
            if !sendRedact(line.id, reason) {
                store.appendLocal(key, text: "not connected — the message wasn't deleted")
            }
        }
    }

    /// The buffer's held rows as the screen shows them where it matters to a command: a line
    /// deleted while held reads as deleted (`Redactions.presenting`), so `/react` and `/delete`
    /// never land on one. The stored rows carry no mark of their own — see `ChatState.redactions`.
    ///
    /// And in the order the screen shows them (`MessageOrder`, lurker#1290): "the last line" is
    /// the last one on screen, not the newest id, which after a filled gap is a line said
    /// earlier and shown higher up.
    ///
    /// And only the rows the screen shows. A line above the `/clear` marker and a line an ignore
    /// rule hides are both still held, and a command typed at the screen must not land on one:
    /// `/delete` with nothing said since a clear would otherwise take back a line the reader
    /// can't see, and `/react` could answer someone they ignore. The marker counts even while
    /// the screen is showing cleared history (`RowOptions.showsClearedHistory`, view state this
    /// doesn't see): the command then says there is nothing here, which is the safe way to be
    /// wrong. The same filters `ConversationBuild.make` runs; a hard hide added there belongs
    /// here too.
    private func heldAsShown(_ key: BufferKey, state: ChatState) -> [Message] {
        let buffer = state.buffers[key.id]
        let cleared = buffer?.clearedAt == nil ? 0 : max(0, buffer?.clearedBeforeId ?? 0)
        let ordered = MessageOrder.byTime(state.messages[key.id] ?? [])
        return Redactions.presenting(
            state.ignores.visible(
                cleared > 0 ? ordered.filter { $0.id == 0 || $0.id > cleared } : ordered,
                networkId: key.networkId,
                target: key.target
            ),
            redactions: key.networkId == nil ? [:] : state.redactions
        )
    }

    /// Run one of the REST connection verbs on `key`'s network and print its refusal, if any,
    /// into the buffer the command was typed in (#152).
    ///
    /// Nothing on success, on purpose. These answer `{ok:true}` the moment the server has told
    /// its connection manager, and the transition arrives separately as `state` events: the
    /// title's light and the buffer list's section header move on their own, and the server
    /// buffer narrates "Connecting to …" and "Disconnected" itself. A receipt here would be the
    /// app's own word for something the server hasn't done yet — the reason the networks
    /// screen applies nothing optimistically, and the silence the web's `/quit` keeps.
    ///
    /// Not routed through `report`: that one gates on the *socket*, because the verbs it
    /// covers go nowhere without one. These go over HTTP and answer for themselves.
    ///
    /// The failure line names the action rather than the command — `/quit` is an alias of
    /// `/disconnect`, and "/disconnect failed" under a line that said `/quit` reads as the
    /// app answering a different question.
    private func lifecycle(_ action: NetworkAction, in key: BufferKey, reason: String? = nil) {
        guard let networkId = key.networkId else { return }
        Task { [weak self] in
            guard let self, let refusal = await perform(action, on: networkId, reason: reason) else {
                return
            }
            store.appendLocal(key, text: "\(action.rawValue.capitalized) failed: \(refusal)")
        }
    }

    /// Run a `/dcc` verb on `key`'s network and print its refusal, if any, where it was typed.
    ///
    /// Silent on success, like `lifecycle` and for the same reason: the server narrates the chat
    /// itself, in the `=nick` buffer — "Offered a DCC chat…", "connected", "closed" — and a
    /// receipt here would be the app's own word for something that hasn't happened yet.
    private func dcc(in key: BufferKey, _ verb: @escaping (Int) async -> String?) {
        guard let networkId = key.networkId else { return }
        Task { [weak self] in
            guard let refusal = await verb(networkId), let self else { return }
            store.appendLocal(key, text: "/dcc failed: \(refusal)")
        }
    }

    /// Offer a DCC chat to `nick`, or accept the one they offered (lurker#270). Nil on success, a
    /// message otherwise.
    ///
    /// On success the app is taken to the chat's `=nick` buffer through `onBufferOpened` — at
    /// once if the row exists, else as soon as the server mints it (see `PendingOpens`).
    public func openDccChat(networkId: Int, nick: String, passive: Bool = false) async -> String? {
        // The newest ask to be taken somewhere: what was waiting before it stands down (#201).
        supersedeLandings()
        // Taken before the request goes out, so a later open, a close or a sign-out that lands
        // while it's in flight can make its reply stale — see `PendingOpens`.
        let ticket = pendingOpens.begin(DccChat.key(networkId: networkId, nick: nick))
        if let refusal = await client.openDccChat(networkId: networkId, nick: nick, passive: passive) {
            return refusal
        }
        pendingOpens.opened(ticket, now: Date())
        settlePendingOpen()
        return nil
    }

    /// End a DCC chat with `nick`, cancel our offer to them, or decline theirs. Nil on success.
    ///
    /// ⚠ A chat being closed stops being waited for — and so does one whose open is still in
    /// flight — BEFORE the request goes out. The server writes its "Cancelled…" notice into
    /// `=nick` as it acts, which mints the row, and that frame usually beats the HTTP reply; a wait
    /// still standing then would take the user into the chat they were ending. A refused close
    /// ended nothing, so it puts the wait back.
    public func closeDccChat(networkId: Int, nick: String) async -> String? {
        let mark = pendingOpens.closing(DccChat.key(networkId: networkId, nick: nick))
        let refusal = await client.closeDccChat(networkId: networkId, nick: nick)
        if refusal != nil { pendingOpens.closeRefused(mark) }
        return refusal
    }

    /// Print a command's receipt, or say why there isn't one.
    ///
    /// `sent` is what `LurkerClient.send` returned. It is necessary and **not sufficient**: it
    /// only says a socket object was there to hand the frame to, and a dropped socket isn't
    /// nil'd — `handleClose` reports the closure and leaves the task assigned, so a write into
    /// a connection that died while backgrounded returns true. `state.connection` is the flag
    /// that actually knows, because it's driven by the open/closed frames themselves.
    ///
    /// Nothing queues these verbs, so anything short of both being true means it went nowhere
    /// and will not be retried — and a receipt printed anyway is the app's own word for
    /// something that didn't happen. The failure line says what to do about it.
    private func report(_ sent: Bool, _ receipt: String, in key: BufferKey) {
        let delivered = sent && store.state.connection == .connected
        store.appendLocal(
            key,
            text: delivered ? receipt : "Not sent — you're not connected. Try again once you're back."
        )
    }

    /// Page older history for a buffer (scroll-up). Uses the oldest held message id as an
    /// exclusive cursor; no-ops if nothing older exists, nothing is held yet, or a page is
    /// already in flight.
    /// Returns whether a page is ON ITS WAY — not whether this particular call sent one.
    ///
    /// ⚠⚠ A page already in flight counts. The caller asks so it can show a spinner instead of
    /// an empty state, and "someone already asked" is a yes to that question. Reading it as
    /// "did I just send one" flashed "No messages yet" over a buffer whose page was in the air:
    /// any second apply before the reply landed — a filtered live message, a read-state frame —
    /// re-asked, got false, and resolved the placeholder to empty.
    /// Whether an older page for `key` is in the air — what a screen shows a spinner for at
    /// the far end of a list the filters thinned (lurker-ios#246 follow-up).
    public func isLoadingOlder(_ key: BufferKey) -> Bool { loadingOlder.contains(key.id) }

    @discardableResult
    public func loadOlder(_ key: BufferKey, showingClearedHistory: Bool = false) -> Bool {
        if loadingOlder.contains(key.id) { return true }
        guard let buffer = store.state.buffers[key.id], buffer.hasMoreOlder,
              let oldest = store.state.messages[key.id]?.first(where: { $0.id != 0 })?.id
        else { return false }
        // ⚠⚠ Never page past a `/clear` boundary (#121) — see `olderPageCouldBeVisible`, which
        // holds the rule (and the reason) where it can be tested.
        guard buffer.olderPageCouldBeVisible(
            oldestHeldId: oldest, showingClearedHistory: showingClearedHistory)
        else { return false }
        loadingOlder.insert(key.id)
        client.loadOlder(networkId: key.networkId, target: key.target, before: oldest, countBy: historyCountBy)
        return true
    }

    /// Page newer history for a detached buffer (scroll-down, #45). Uses the newest held
    /// message id as an exclusive cursor; no-ops unless the buffer is detached (an `around`
    /// slice below the tail), something is held to page from, and no page is already in flight.
    /// The reply appends; reaching the tail (`hasMoreNewer: false`) re-attaches the buffer to
    /// live. This is how a jump-to-first-unread reader walks forward to the present.
    public func loadNewer(_ key: BufferKey) {
        guard !loadingNewer.contains(key.id),
              let buffer = store.state.buffers[key.id], buffer.hasMoreNewer,
              let newest = store.state.messages[key.id]?.last(where: { $0.id != 0 })?.id
        else { return }
        loadingNewer.insert(key.id)
        client.loadNewer(networkId: key.networkId, target: key.target, after: newest, countBy: historyCountBy)
    }

    /// Fetch a history slice centered on `anchorId` — the message a jump lands on (#42). The
    /// reply (`history` mode `around`) replaces the buffer's slice with the anchor in the
    /// middle; the screen scrolls to it once it lands. Distinct from `loadOlder`: this
    /// hydrates a buffer *around* a target rather than paging the tail, so it isn't gated on
    /// what's already held.
    public func loadAround(_ key: BufferKey, anchorId: Int) {
        client.loadAround(
            networkId: key.networkId, target: key.target, anchorId: anchorId, countBy: historyCountBy
        )
    }

    /// Re-attach a detached buffer to the live tail (#42) — the "return to live" a jump-to-
    /// latest tap makes after a jump parked the screen on an older `around` slice. The reply
    /// replaces the slice with the latest and clears the buffer's detached flag.
    public func loadLatest(_ key: BufferKey) {
        client.loadLatest(networkId: key.networkId, target: key.target, countBy: historyCountBy)
    }

    /// Mark a buffer read up to its latest loaded message. Server-authoritative and
    /// MAX-clamped, and deduped here, so calling it on every state change while viewing a
    /// buffer is cheap. The `read-state` echo updates the counts.
    ///
    /// ⚠ Recorded only once it has gone out. A mark with no socket goes nowhere, and recording it
    /// anyway had the dedupe skip the same id after the reconnect — the pointer never moved, on
    /// this device's badge or anyone else's (sweep L23).
    public func markRead(_ key: BufferKey) {
        guard canWrite,
              let latest = store.state.messages[key.id]?.compactMap({ $0.id != 0 ? $0.id : nil }).max(),
              latest > (lastMarked[key.id] ?? 0)
        else { return }
        if client.markRead(networkId: key.networkId, target: key.target, messageId: latest) {
            lastMarked[key.id] = latest
        }
    }

    public func markAllRead() {
        client.markAllRead()
    }

    // MARK: - Networks (#11)

    /// The account's networks as editable configuration. Nil is "couldn't ask", never "none".
    public func networkConfigs() async -> [NetworkConfig]? {
        await client.networkConfigs()
    }

    /// The networks this instance recommends, and whether users may add anything else.
    /// Nil is "couldn't ask" — the picker still has the bundled catalogue.
    public func networkPresets() async -> NetworkPresets? {
        await client.networkPresets()
    }

    /// Create a network. The server connects it immediately on success.
    ///
    /// The roster is re-read afterwards because nothing else will name the new network: it
    /// reaches this client over the socket, and neither the `snapshot` nor any live frame
    /// carries a network's name.
    public func createNetwork(_ draft: NetworkDraft) async -> NetworkSaveResult {
        let result = await client.createNetwork(draft)
        // `savedWithoutDetail` re-reads the roster itself, at the point that knows the write
        // landed — so only the ordinary success needs one here.
        if case .saved = result { await client.refreshNetworks() }
        return result
    }

    /// Edit a network. Takes effect on its next connection — an established one keeps what it
    /// registered with — so a caller that changed the nick or host owes the user that fact.
    public func updateNetwork(id: Int, draft: NetworkDraft) async -> NetworkSaveResult {
        let result = await client.updateNetwork(id: id, draft: draft)
        // `savedWithoutDetail` re-reads the roster itself, at the point that knows the write
        // landed — so only the ordinary success needs one here.
        if case .saved = result { await client.refreshNetworks() }
        return result
    }

    /// Attach a client certificate to a network (#459) — generate one, or import a pair —
    /// replacing any it had. Written immediately; used from the network's next connection.
    public func attachCertificate(networkId: Int, _ source: CertificateSource) async -> CertificateResult {
        await client.attachCertificate(networkId: networkId, source)
    }

    public func removeCertificate(networkId: Int) async -> CertificateResult {
        await client.removeCertificate(networkId: networkId)
    }

    /// The network's key and certificate as one PEM file, for keeping or for another client.
    public func exportCertificate(networkId: Int) async -> CertificateExport {
        await client.exportCertificate(networkId: networkId)
    }

    /// Start, stop, restart or delete a network. Nil on success, a message otherwise.
    ///
    /// One entry for the four verbs whoever issues them — the networks screen's menu, the
    /// server buffer's sheet, a slash command — so an action maps to its REST call in one
    /// place instead of a switch per surface.
    ///
    /// None of the connection verbs reports the resulting state: the server acknowledges the
    /// instruction, and the transition arrives separately as `state` events. A caller that
    /// wanted to show "Connecting…" should read the network's state, not this return value.
    /// `reason` is the quit message, read by `disconnect` alone.
    public func perform(_ action: NetworkAction, on id: Int, reason: String? = nil) async -> String? {
        switch action {
        case .connect:
            return await client.connectNetwork(id: id)
        case .disconnect:
            return await client.disconnectNetwork(id: id, reason: reason)
        case .reconnect:
            return await client.reconnectNetwork(id: id)
        case .delete:
            // Everything under it goes too. The roster is re-read on success because nothing
            // else will retract the network: no frame carries a removal.
            let error = await client.deleteNetwork(id: id)
            if error == nil { await client.refreshNetworks() }
            return error
        }
    }

    // MARK: - Channel controls (lurker#727)

    /// Why a channel change didn't go out — or might not have.
    public struct ChannelSaveFailure: Equatable, Sendable {
        /// What to tell the user.
        public let message: String
        /// True when nothing can have reached IRC: the server refused before sending. False when
        /// the answer simply never came, and the change may well have gone out.
        public let certainlyUnsent: Bool
    }

    /// Set a channel's topic. Nil when it went out.
    ///
    /// "Went out" is all the answer can say: a refusal (482 under `+t`) arrives as the channel's
    /// `error` row, and the topic itself changes when the `topic` line comes back.
    public func setTopic(_ key: BufferKey, topic: String) async -> ChannelSaveFailure? {
        guard let networkId = key.networkId else { return ChannelSaveFailure(message: "Not connected.", certainlyUnsent: true) }
        return Self.saveFailure(await client.setTopic(networkId: networkId, channel: key.target, topic: topic))
    }

    /// Send mode changes to a channel, as the fewest MODE lines the network allows. Nil when they
    /// went out — the same "only that" as `setTopic`.
    public func setChannelModes(_ key: BufferKey, changes: [OutgoingModeChange]) async -> ChannelSaveFailure? {
        guard let networkId = key.networkId else { return ChannelSaveFailure(message: "Not connected.", certainlyUnsent: true) }
        return Self.saveFailure(
            await client.setChannelModes(networkId: networkId, channel: key.target, changes: changes)
        )
    }

    nonisolated static func saveFailure(_ reply: VerbReply) -> ChannelSaveFailure? {
        guard let message = saveError(reply) else { return nil }
        let unknown = reply.error == "no-answer" || reply.error == "connection-lost"
        return ChannelSaveFailure(message: message, certainlyUnsent: !unknown)
    }

    /// Fetch one of a channel's lists — `b`, `e`, `I`, or `q` where it's a list.
    public func fetchModeList(_ key: BufferKey, letter: String) async -> ModeListResult {
        guard let networkId = key.networkId else { return .failed("Not connected.") }
        let reply = await client.fetchModeList(networkId: networkId, channel: key.target, letter: letter)
        if reply.ok, let entries = reply.entries { return .entries(entries) }
        // Nothing to ask yet, or the socket took the answer with it: worth asking again once
        // the link is back, which a refusal isn't.
        if reply.error == "not-connected" || reply.error == "connection-lost" { return .offline }
        return .failed(Self.listError(reply))
    }

    /// The key the server holds for a channel, read fresh from the network config — the only
    /// place a key reaches this client. Nil when there's none, or the read failed.
    public func storedChannelKey(_ key: BufferKey) async -> String? {
        guard let networkId = key.networkId,
              let config = await client.networkConfigs()?.first(where: { $0.id == networkId })
        else { return nil }
        return config.key(for: key.target)
    }

    nonisolated static func saveError(_ reply: VerbReply) -> String? {
        if reply.ok { return nil }
        switch reply.error {
        case "not-connected": return "Not connected."
        case "no-answer": return "The server didn't answer."
        case "connection-lost": return "The connection dropped before the server answered."
        case let error?: return "Couldn't save (\(error))."
        case nil: return "Couldn't save."
        }
    }

    nonisolated static func listError(_ reply: VerbReply) -> String {
        switch reply.error {
        case "refused":
            if reply.numeric == "482" { return "Only channel operators can see this list." }
            return "The server refused: \(reply.text ?? reply.numeric ?? "no reason given")"
        case "not-connected": return "Not connected."
        // The server's own wait ran out, or ours did: nobody said anything.
        case "no-reply", "no-answer", nil: return "The server didn't answer."
        case "account-paused": return "This account is paused, so nothing can be fetched."
        case let error?: return "Couldn't load the list (\(error))."
        }
    }

    /// Re-read the roster (`GET /api/networks`) into the store: names, order, and whether the
    /// admin's allowlist blocks each host.
    ///
    /// For a screen that wants the roster's *current* word before offering to connect a
    /// network — the server buffer's sheet — rather than the copy read when the socket last
    /// opened. The networks screen re-reads on every appearance for the same reason; without
    /// this the two could disagree about an allowlist change for the life of the socket.
    public func refreshNetworks() async {
        await client.refreshNetworks()
    }

    /// Emit a `typing` signal for `key`. Buffers with nobody on the other end — the system
    /// buffer, a `:server:` log — are dropped by the client, which owns that guard for every
    /// conversation-only verb (see `LurkerClient.setTyping`).
    ///
    /// Gated on `chat.send_typing_notifications` here rather than at the call site: this is a
    /// privacy switch, and a gate you have to remember to apply isn't one. The web enforces
    /// the same setting purely client-side (`MessageInput.vue:544`) — `ircManager.typing` does
    /// no gating of its own — so honoring it here is the whole mechanism, not half of one.
    public func setTyping(_ key: BufferKey, signal: TypingSignal) {
        guard store.state.settings.bool("chat.send_typing_notifications", default: true) else { return }
        client.setTyping(networkId: key.networkId, target: key.target, signal: signal)
    }

    /// Write settings (#65). The server validates, stores, and fans a `settings` frame back to
    /// every device — this one included — so the store updates from that echo rather than
    /// optimistically here: one path for "a setting changed", whatever caused it, and a
    /// rejected write simply never lands instead of needing to be rolled back.
    ///
    /// Returns the server's own error message on failure, nil on success. Also nil, with nothing
    /// applied, when the session that asked ended while the write was out: its screen is gone, and its
    /// reply must not reach the next session.
    public func updateSettings(_ changes: [String: SettingValue]) async -> String? {
        await client.updateSettings(changes)
    }

    /// Join a channel: the one path every join takes — the composer's `/join`, the Join Channel
    /// sheet, a channel on someone's profile, a parted row's Join (#57).
    ///
    /// A join is a request the server can refuse, forward, or never answer, so nothing moves until
    /// it does. `channel-joined` opens the channel when `opens` asked for that. A refusal, or no
    /// answer within `PendingJoins.timeout`, comes back as a `JoinNotice`. A 470 forward's part for
    /// the asked-for name is dropped quietly, the forwarded channel arriving as its own row. A
    /// channel we're already in opens at once.
    ///
    /// ⚠ Not sent unless this device, this app's socket and the network are all connected: the
    /// server drops a JOIN for a network that's down without a word, so the user hears it here.
    public func requestJoin(networkId: Int, channel: String, key joinKey: String? = nil, opens: Bool) {
        let name = channel.trimmingCharacters(in: .whitespacesAndNewlines)
        // A list (`/join #a,#b`) is one JOIN as typed, but each channel in it is answered, and so
        // tracked, on its own. Only the first opens: there's one screen to land on.
        let keys = PendingJoins.channels(in: name).map { BufferKey(networkId: networkId, target: $0) }
        guard let first = keys.first else { return }
        let toJoin = keys.filter { store.state.buffers[$0.id]?.joined != true }
        // Already in the first: it opens now, before anything is asked of the connection. A joined
        // row outlives a socket drop, and opening it needs nothing sent.
        if opens, let row = store.state.buffers[first.id], row.joined {
            supersedeLandings()
            onJoinOpened?(row.key)
        }
        // ⚠ All three, not just the network's row — see `canWrite`.
        let network = store.state.networks[networkId]
        // A join that will open is the newest ask to be taken somewhere (iOS #201) — before it is
        // sent, so one that can't be still stands the older ones down (see `openThenShow`).
        if opens, toJoin.contains(first) { supersedeLandings() }
        guard store.state.canWrite(networkId: networkId), client.joinChannel(networkId: networkId, channel: name, key: joinKey) else {
            // Nothing to say when every channel was already open: that was `/join` for a channel
            // you're in, and it opened.
            if !toJoin.isEmpty {
                onJoinNotice?(.notConnected(channel: name, network: network?.displayName ?? "the network"))
            }
            return
        }
        // Sent for channels we're already in too, because `/cycle` joins right behind its own part
        // while the row still reads joined. That rejoin isn't tracked: its own part would read as
        // a forward. A refused one shows as the parted row it leaves.
        for (index, key) in keys.enumerated() where toJoin.contains(key) {
            pendingJoins.request(key, opens: opens && index == 0, now: Date())
        }
        guard !toJoin.isEmpty else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(PendingJoins.timeout))
            guard let self else { return }
            for outcome in self.pendingJoins.expire(now: Date()) { self.settle(outcome) }
        }
    }

    /// Act on what became of a join this device asked for.
    private func settle(_ outcome: PendingJoins.Outcome) {
        switch outcome {
        case .joined(let key, let opens):
            // The stored row's key, so the screen that opens is the one the server named.
            if opens { onJoinOpened?(store.state.buffer(for: key).key) }
        case .refused(let key, let reason):
            onJoinNotice?(.refused(channel: key.target, reason: reason))
        case .timedOut(let key):
            onJoinNotice?(.noResponse(channel: key.target))
        }
    }

    /// Close a buffer (part a channel / drop a DM) and remove its row immediately.
    ///
    /// False, with the row and its draft left alone, when the close couldn't go out. Removing the
    /// row anyway left the channel joined and the draft unsent, and the reconnect's snapshot put
    /// the row straight back with no account of why (sweep L16) — so the caller says so instead.
    @discardableResult
    public func closeBuffer(_ key: BufferKey) -> Bool {
        // A close stands down a wait for the same buffer: a DM closed while its open is pending
        // would otherwise be minted again by the late backlog and taken back into (iOS #201).
        // Whether or not the close goes out — the user has said they're done with it.
        _ = pendingOpens.closing(key)
        guard canWrite, client.closeBuffer(networkId: key.networkId, target: key.target) else { return false }
        dropDraft(key)
        store.removeBuffer(key)
        return true
    }

    /// The networks the user is on, unordered.
    ///
    /// ⚠ Unordered, so it is only good for a lookup by id — which is its one remaining caller
    /// (`BufferInfoViewController`, resolving a buffer's network name). Anything that *lists*
    /// networks wants `BufferOrder.networks`, which puts them in the order the user arranged
    /// them in; the buffer list, the join sheet and the networks screen all do.
    public var networks: [Network] { Array(store.state.networks.values) }

    // MARK: - Favorites (the Friends/Contacts successor)

    /// The global favorites list, in the user's order. The UI splits it by kind (DMs →
    /// Friends, channels → Favorites) and reads presence live off `state`.
    public var favorites: [FavoriteEntry] { store.state.favorites }

    /// Fired after every `favorites-changed` fold — the connect-burst seed included, which
    /// makes the first firing proof the socket is live AND the server speaks favorites.
    /// The app hangs its one-shot local→server favorites migration off exactly that.
    public var onFavoritesSynced: (() -> Void)?

    /// Favorite/unfavorite a buffer. No local mutation — the UI updates when the server's
    /// `favorites-changed` echo folds in, same as every other server-authoritative list.
    public func favoriteBuffer(networkId: Int, target: String) {
        client.favoriteBuffer(networkId: networkId, target: target)
    }

    public func unfavoriteBuffer(networkId: Int, target: String) {
        client.unfavoriteBuffer(networkId: networkId, target: target)
    }

    /// `/back` from a control rather than the composer — the away strip's Back (#135), on the
    /// network the strip is showing, scoped as a typed `/back` is (lurker#994). No local
    /// mutation: the strip comes down when the server's `away-state` echo folds in, on every
    /// device at once. False when it went nowhere.
    @discardableResult
    public func setBack(networkId: Int?) -> Bool {
        canWrite && client.setBack(networkId: networkId, all: nil)
    }

    /// Let `nick` through our caller ID (+g) on this network (lurker#1184): `ACCEPT nick`, which
    /// is what `/accept nick` sends. The server's reply, if any, lands in the server log. One nick
    /// only, since the line is raw: a comma would accept a list, a leading `-` take someone off,
    /// `*` list them; a `=bob` DCC chat is bob. False when it didn't go: the network can't be
    /// written to, or the nick isn't one.
    @discardableResult
    public func acceptCaller(networkId: Int, nick: String) -> Bool {
        let nick = DccChat.peer(nick.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !nick.isEmpty, !nick.hasPrefix("-"),
              !nick.contains(where: { $0.isWhitespace || $0 == "," || $0 == "*" }),
              store.state.canWrite(networkId: networkId)
        else { return false }
        let line = "ACCEPT \(nick)"
        return sendRawSeam?(line) ?? client.sendRaw(networkId: networkId, line: line)
    }

    /// Ask the network who `nick` is (#12) — what the profile screen sends on open, and what
    /// its Refresh does.
    ///
    /// Always re-asks rather than trusting the cache: presence, idle time and channel list go
    /// stale within minutes, so the cached reply is there to render *immediately* while this
    /// round trip is out, not to save it.
    ///
    /// ⚠⚠ The two guards are not interchangeable and both are load-bearing (lurker#818):
    /// - skipping while a lookup for this exact nick is already out keeps a reopen from
    ///   spamming the server, **without** leaving a failed lookup un-retryable — a `not_found`
    ///   frees the slot on arrival like any other answer;
    /// - claiming the slot only when the send returns true keeps a WHOIS that never left the
    ///   socket from wedging that nick forever, since no reply is coming to free it.
    ///
    /// There is deliberately no timeout. A server that answers ERR_NOSUCHNICK and then sends
    /// no RPL_ENDOFWHOIS produces no signal at all (see `WhoisResult.isNotFound`), and such a
    /// lookup stays pending — the same behaviour the web has. Worth revisiting with evidence
    /// of a server that does it, not before.
    /// ⚠ Trimmed first, and the trimmed nick is what's both sent and keyed. Two reasons, and
    /// the second outlives the first:
    /// - `WHOIS " "` draws ERR_NONICKNAMEGIVEN, which irc-framework doesn't map at all — so no
    ///   `whois_result` ever arrives and, with no timeout, that slot is claimed for good;
    /// - keying on the padded form while the server answers with the bare one means the reply
    ///   frees a slot nobody claimed, and the claimed one is never freed. Same wedge, reachable
    ///   without any malformed input at all.
    ///
    /// `setNickNote` trims for the first reason too; both entry points here now agree.
    ///
    /// ⚠⚠ And a `=bob` DCC chat buffer name becomes bob. This goes out as a `raw` line, which
    /// skips every `=` guard the server has — by design, since it is what `/quote` uses — so a
    /// caller handing over the buffer's target would put `WHOIS =bob` on the wire. Normalized
    /// here, at the one door every profile goes through, rather than trusted to each screen.
    public func requestWhois(networkId: Int, nick: String) {
        let nick = DccChat.peer(nick.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !nick.isEmpty, !store.state.isWhoisPending(networkId: networkId, nick: nick)
        else { return }
        if client.sendRaw(networkId: networkId, line: "WHOIS \(nick)") {
            store.markWhoisPending(networkId: networkId, nick: nick)
        }
    }

    /// Write or clear the note about a nick (#12). No local mutation — the note appears when
    /// the server's `nick-note-updated` echo folds in, like every other server-authoritative
    /// list here. An empty `note` deletes it.
    ///
    /// ⚠ A `=bob` DCC chat is a conversation with bob, so its note IS bob's note. The server
    /// stores whatever nick it is handed, so without this a note written from the chat would be
    /// filed under `=bob` — a second note about the same person that the DM with bob never shows.
    ///
    /// False when it went nowhere: the editor stays open with what was typed (sweep L14).
    @discardableResult
    public func setNickNote(networkId: Int, nick: String, note: String) -> Bool {
        canWrite && client.setNickNote(networkId: networkId, nick: DccChat.peer(nick), note: note)
    }

    /// Put a buffer, or a network, on a rung of the notification ladder (lurker#359, Mobile
    /// lurker#1087). No local mutation: the rung moves when the server's echoes fold in.
    ///
    /// ⚠⚠ The plan is made from the state as it is NOW, at the tap — not from whatever a menu
    /// or a sheet read when it was drawn. A rung is a target, not a toggle of what was on
    /// screen: built at open time, "Highlights only" picked after another device turned "All
    /// messages" on would leave the flag standing (web #1136). That is why this takes the rung
    /// and the scope and nothing a caller could have computed earlier.
    ///
    /// False when any step went nowhere. It stops at the first one that did: the steps are
    /// ordered remove-then-add, so stopping leaves at most a missing rule, and carrying on past
    /// a remove that never left would add a second rule beside the first. True when there was
    /// nothing to do.
    ///
    /// ⚠ One change at a time per buffer, and the last pick wins. A plan is made from state the
    /// server has confirmed, and a second pick made before the first one's echoes land would
    /// plan against state that is about to change: Muted then All messages, tapped quickly,
    /// sent the mute rule and then only the flag, leaving a channel that reads "All messages"
    /// while the rule silences it. So while a pick is on its way, a later one for the same
    /// buffer is kept rather than sent, and goes out once the first has settled.
    ///
    /// Settled means there is nothing left to send to reach it — the flag AND the rule, not
    /// merely the rung reading right, which it can after the first of two echoes — or
    /// `notifySettleWindow` has passed (the server refused it, or an echo was lost).
    @discardableResult
    public func setNotifyRung(
        _ rung: NotifyRung, for scope: NotifyLadder.Scope, now: Date = Date()
    ) -> Bool {
        if var pending = pendingNotify[scope] {
            if !notifyPickSettled(pending, for: scope, now: now) {
                // Refused rather than kept when it could not be sent anyway: a kept pick has
                // already been answered "true", and nothing would say it was lost.
                guard canWrite else { return false }
                pending.next = rung
                pendingNotify[scope] = pending
                // No frame may arrive to settle the first pick (the server refused it, or the
                // account is quiet), so the window's end is scheduled, not waited for.
                let wait = pending.deadline.timeIntervalSince(now)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, wait)))
                    self?.settleNotifyPicks()
                }
                return true
            }
            pendingNotify[scope] = nil
        }
        let steps = store.state.notifyPlan(to: rung, for: scope, now: now)
        guard !steps.isEmpty else { return true }
        guard canWrite else { return false }
        guard steps.allSatisfy(sendNotifyStep) else { return false }
        pendingNotify[scope] = PendingNotify(
            rung: rung, deadline: now.addingTimeInterval(Self.notifySettleWindow))
        return true
    }

    /// After every frame, and at the end of a kept pick's window: retire the picks that have
    /// settled, and send what was picked while they were on their way.
    func settleNotifyPicks(now: Date = Date()) {
        guard !pendingNotify.isEmpty else { return }
        for (scope, pending) in pendingNotify where notifyPickSettled(pending, for: scope, now: now) {
            pendingNotify[scope] = nil
            if let next = pending.next { setNotifyRung(next, for: scope, now: now) }
        }
    }

    private func notifyPickSettled(_ pending: PendingNotify, for scope: NotifyLadder.Scope, now: Date) -> Bool {
        now >= pending.deadline || store.state.notifyPlan(to: pending.rung, for: scope, now: now).isEmpty
    }

    private struct PendingNotify {
        let rung: NotifyRung
        let deadline: Date
        /// Picked while this one was on its way; only the latest is kept.
        var next: NotifyRung?
    }

    /// The pick still on its way for each buffer — see `setNotifyRung`.
    private var pendingNotify: [NotifyLadder.Scope: PendingNotify] = [:]
    /// How long a pick may wait for its echoes before another is allowed regardless.
    static let notifySettleWindow: TimeInterval = 3

    /// Every ladder step's way onto the socket — through `notifyStepSeam` when a test has set one.
    private func sendNotifyStep(_ step: NotifyLadder.Step) -> Bool {
        if let notifyStepSeam { return notifyStepSeam(step) }
        switch step {
        case .setNotifyAlways(let networkId, let target, let notifyAlways):
            return client.setChannelNotifyAlways(
                networkId: networkId, target: target, notifyAlways: notifyAlways
            )
        case .removeRule(let id, let scope):
            return client.removeIgnore(networkId: scope, id: id, mask: nil)
        case .addRule(let networkId, let rule):
            return client.addIgnore(networkId: networkId, rule: rule)
        }
    }

    /// Test seam: stands in for the socket, answering whether the step "went out".
    var notifyStepSeam: ((NotifyLadder.Step) -> Bool)?

    /// Rewrite the global order — pass the FULL permuted bufferId list (see LurkerClient).
    /// False when it went nowhere, and then no echo is coming to settle a drop (sweep L29).
    @discardableResult
    public func reorderFavorites(bufferIds: [Int]) -> Bool {
        canWrite && client.reorderFavorites(bufferIds: bufferIds)
    }

    // MARK: - Categories and folding (lurker#1531, lurker#1432)

    /// One change to the user's categories. Nothing changes here until the server's
    /// `categories-changed` lands. False when it went nowhere, and then nothing is coming.
    @discardableResult
    public func writeCategory(_ write: CategoryWrite) -> Bool {
        guard canWrite else { return false }
        // The buffer's id rides along when the store has one, as the web sends it.
        let key: BufferKey? = switch write {
        case .create(_, let placing): placing
        case .place(let key, _): key
        default: nil
        }
        return client.writeCategory(write, bufferId: key.flatMap { store.state.buffers[$0.id]?.bufferId })
    }

    /// Fold a category to its header or open it. Drawn at once, as the web does, so the tap
    /// doesn't wait on the round trip; the server's echo settles it. False when it went
    /// nowhere, and then nothing moves.
    @discardableResult
    public func setCategoryCollapsed(id: Int, collapsed: Bool) -> Bool {
        guard canWrite, client.setCategoryCollapsed(id: id, collapsed: collapsed) else { return false }
        var categories = store.state.categories
        guard let index = categories.firstIndex(where: { $0.id == id }) else { return true }
        categories[index].collapsed = collapsed
        store.apply(.categoriesChanged(categories, sections: .unstated))
        return true
    }

    /// The same for Friends or Favorites.
    @discardableResult
    public func setSectionCollapsed(_ section: SidebarSection, collapsed: Bool) -> Bool {
        guard canWrite, client.setSectionCollapsed(section, collapsed: collapsed) else { return false }
        let folds = SectionFolds(
            friends: section == .friends ? collapsed : nil,
            favorites: section == .favorites ? collapsed : nil
        )
        store.apply(.categoriesChanged(store.state.categories, sections: folds))
        return true
    }

    /// The same for a network.
    @discardableResult
    public func setNetworkCollapsed(networkId: Int, collapsed: Bool) -> Bool {
        guard canWrite, client.setNetworkCollapsed(networkId: networkId, collapsed: collapsed) else { return false }
        store.apply(.networkCollapsedChanged(networkId: networkId, collapsed: collapsed))
        return true
    }

    public func clearError() { store.clearError() }

    // MARK: - App lifecycle (fed by the SceneDelegate)

    /// Back on screen: a socket that died in the background often hasn't fired its failure
    /// yet (the connection is suspended while backgrounded), so the status can still read
    /// Connected over a dead socket. Reconnect if we're disconnected OR were backgrounded
    /// long enough that the socket may be stale; a brief app-switch leaves a healthy
    /// socket alone.
    ///
    /// Returns whether the socket was kept: `true` means nothing in `state` is about to be
    /// replaced by a reconnect's burst, so a caller may treat the counts as current (the
    /// app-badge re-assert does, #134). `false` when a reconnect was kicked — the state is
    /// a pre-background leftover until the burst lands — or there is no session.
    @discardableResult
    public func enterForeground() -> Bool {
        isForeground = true
        // A server that was down while the phone stayed online gets asked again here (#218).
        retryPendingRevokes()
        guard session == .loggedIn else { return false }
        // Tell the server we're looking, so it stops pushing (#490). Sent before the
        // reconnect check below because the common case is a LIVE socket — we're back and
        // nothing needs reopening — and that path returns early. A new socket re-asserts
        // presence itself, so sending here too is at worst a duplicate the server folds.
        client.setPresence(true)
        let stale = backgroundedAt.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false
        if store.state.connection == .connected, !stale { return true }
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        doReconnect(force: true)
        return false
    }

    /// `onFlush` fires once the presence frame is on the wire — the app holds a
    /// background-task assertion until then, because this frame is sent in the one window
    /// where iOS is actively trying to suspend us. Always called, including when there was
    /// nothing to send, so the caller can't leak the assertion.
    public func enterBackground(onFlush: (@Sendable () -> Void)? = nil) {
        isForeground = false
        backgroundedAt = Date()
        // The moment that makes push work: until the server hears this it believes a
        // client is watching and suppresses every notification. The socket usually
        // survives backgrounding for a while, so waiting for it to drop would mean up to
        // ~60s of silence (the server pings every 30s and reaps on the second miss).
        //
        // Not covered here: a force-quit or a tunnel, where nothing gets sent and that
        // reaper IS the backstop. That gap is real and known — see #490.
        guard session == .loggedIn else {
            onFlush?()
            return
        }
        // Drafts too, the composing one included: the app may not come back, and what was being
        // typed should be waiting on every other device.
        let edits = takeDraftsForBackground()
        guard !edits.isEmpty else {
            client.setPresence(false, onFlush: onFlush)
            return
        }
        // ⚠ Over HTTP, never the socket — the route the web's `pagehide` beacon uses, for the
        // same reason. This is exactly the moment a socket is likeliest to be dead without
        // anyone knowing: it takes the write, the write fails after we're suspended, and the
        // draft reaches nobody. The background assertion is held until the server answers.
        //
        // ⚠ `onFlush` waits for BOTH: it ends the app's background assertion, and the presence
        // frame is what turns push back on — suspended with it still queued, the server stays
        // quiet until it reaps the socket.
        Task { [weak self] in
            guard let self else {
                onFlush?()
                return
            }
            async let saved = client.flushDrafts(edits.map { ($0.key, $0.draft) })
            await withCheckedContinuation { (sent: CheckedContinuation<Void, Never>) in
                self.client.setPresence(false) { sent.resume() }
            }
            if await saved {
                for edit in edits { draftSync.settle(edit) }
            }
            onFlush?()
        }
    }

    /// Every waiting edit, composing or not, into the store and kept waiting — until the HTTP
    /// flush settles it, or the next connect's snapshot sends it, should that flush not make it.
    private func takeDraftsForBackground() -> [DraftSync.Edit] {
        for task in draftFlushes.values { task.cancel() }
        draftFlushes.removeAll()
        let edits = draftSync.takeAll()
        for edit in edits {
            store.setDraft(edit.key, edit.draft)
            draftSync.restore(edit)
        }
        return edits
    }

    /// The OS's network path came or went. Fed in from the app (which owns the
    /// `NWPathMonitor`) for the same reason foreground/background is — it keeps this
    /// package off the `Network` framework, whose `NWPath` types would also have to share
    /// a namespace with our own `Network` model.
    ///
    /// Regaining a path also short-circuits the backoff: the reason we were waiting just
    /// went away, and a user who reconnects to wifi shouldn't watch a 30s timer run down.
    public func setReachable(_ reachable: Bool) {
        let was = store.state.reachable
        store.setReachable(reachable)
        // Signed in or not: the case this is for is a sign-out made offline (#218).
        if reachable, !was { retryPendingRevokes() }
        guard reachable, !was, session == .loggedIn, isForeground else { return }
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        doReconnect(force: false)
    }

    // MARK: - Revokes owed (#218)

    /// Tokens with a revoke request out now, so a launch and a reachability change (or the
    /// sign-out's own attempt) don't send the same one twice.
    private(set) var revoking: Set<String> = []

    /// Tokens a retry trigger (a foreground, the network coming back) skipped because their
    /// request was already out. If that request then fails, the trigger is replayed at once —
    /// the moment it stood for (the network is back) has already happened, and nothing else may
    /// come along to ask again.
    private var retryWanted: Set<String> = []

    /// How long an owed revoke is asked for. A server unreachable for a month is taken to be
    /// gone; without a bound, every launch would ask every dead address forever.
    static let revokeRetryWindow: TimeInterval = 30 * 24 * 60 * 60

    /// Ask again for every revoke this device still owes: on launch, on every foreground, and
    /// whenever the network comes back. Never the live session's token — a pending entry can't
    /// name it, but revoking it would sign the user out from under themselves, so it's checked
    /// rather than assumed.
    func retryPendingRevokes(now: Date = Date()) {
        // Almost always empty — checked before `sendRevoke`'s Keychain read of the live session.
        for pending in sessions.pendingRevokes() {
            guard !revoking.contains(pending.token) else {
                retryWanted.insert(pending.token)
                continue
            }
            sendRevoke(pending, now: now)
        }
    }

    /// One owed revoke: dropped if it has outlived `revokeRetryWindow`, otherwise sent. The one
    /// door every revoke request goes through, so the live-session check covers the first try and
    /// every replay alike.
    private func sendRevoke(_ pending: PendingRevoke, now: Date = Date()) {
        guard pending.token != (client.currentSession?.token ?? sessions.load()?.token) else { return }
        guard now.timeIntervalSince(pending.since) < Self.revokeRetryWindow else {
            sessions.removePendingRevoke(token: pending.token)
            return
        }
        revoking.insert(pending.token)
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.client.revoke(server: pending.server, token: pending.token)
            self.revokeFinished(pending, outcome)
        }
    }

    /// ⚠⚠ A wanted replay sends THIS token again, never every owed one. Re-running
    /// `retryPendingRevokes` here marked each other token still out as wanted — a trigger it never
    /// got — and two failing tokens then re-marked each other forever: a request loop for as long
    /// as the app runs, tight when offline makes each fail at once. A normal launch set it off,
    /// with two owed: the launch retry is still out when the scene's activation calls
    /// `enterForeground`.
    private func revokeFinished(_ pending: PendingRevoke, _ outcome: LurkerClient.RevokeOutcome) {
        revoking.remove(pending.token)
        let wanted = retryWanted.remove(pending.token) != nil
        if outcome == .done {
            sessions.removePendingRevoke(token: pending.token)
        } else if wanted {
            sendRevoke(pending)
        }
    }

    // MARK: - Session restore

    /// On launch, re-arm from a Keychain-persisted session if one exists. Optimistic: go
    /// `loggedIn` before connecting, so a stale token's 401 (fired during `start()`) lands
    /// afterward and deterministically wins the bounce back to sign-in rather than racing a
    /// `loggedIn` that arrives later.
    private func restoreSession() {
        retryPendingRevokes()
        // A session from the password sign-in this app had before OAuth isn't restored:
        // everyone signs in again once, through the approval page.
        if let legacy = sessions.takeLegacySession() {
            LurkerClient.endPasswordSession(server: legacy.server, token: legacy.token)
        }
        guard let saved = sessions.load() else {
            sessionSubject.value = .loggedOut
            return
        }
        // A session persisted before the transport policy (#29) can name a server the
        // policy now rejects — a non-local http:// address the old blanket ATS exemption
        // allowed. Restoring it would go loggedIn and then spin ATS-blocked reconnects
        // forever. Bounce to sign-in with the same copy login would give, and drop the
        // session: its token belongs to a server we can no longer talk to. The server
        // field still prefills from preferences, so the address stays visible to fix.
        if let reason = ServerAddress.rejection(of: ServerAddress.normalize(saved.server)) {
            sessions.clear()
            statusSubject.value = reason
            sessionSubject.value = .loggedOut
            return
        }
        sessionSubject.value = .loggedIn
        client.restore(server: saved.server, token: saved.token)
        Task { await loadConfig() }
        store.setSocketOpening()
        Task { await client.start() }
    }

    // MARK: - Frame routing

    /// Kick off preview resolution for the messages a frame carries.
    ///
    /// ⚠⚠ The ONLY place previews are requested. Rendering a row must never trigger a fetch.
    ///
    /// The first version asked from `cellForRowAt`, which meant every scroll into history
    /// started fetches that grew rows under the reader and forced the table to reload to
    /// remeasure. QA felt it as "scrolling up, image links snap into existence later and mess
    /// up the scroll position". Slack and Discord don't have this problem because an unfurl is
    /// part of the message record — it arrives WITH the message, so scrollback is laid out
    /// correctly on first paint. Priming at ingest buys the same property.
    ///
    /// Fire-and-forget: a history page must not wait on the internet before it can be read.
    private func primePreviews(_ frame: ServerFrame) {
        // The instance flag gates everything: a stored `true` from another instance must not
        // start priming against one that has the feature off.
        guard features.linkPreviews else { return }
        let wantMedia = store.state.settings.bool("chat.inline_media.enabled", default: false)
        let wantPages = store.state.settings.bool("chat.link_previews.enabled", default: false)

        // ⚠⚠ Recorded BEFORE the "both off" return, which is where it used to sit — and the
        // ordering is a bug rather than a detail. Turning previews off never updated the record,
        // so the stored value stayed at the last ON state; turning them back on then compared
        // equal and skipped the rescan entirely, and every message already loaded stayed bare
        // until something else re-ingested it. Off-then-on is exactly how somebody tries a
        // setting out.
        if case .settingsBootstrap = frame { recordToggles(wantMedia, wantPages) }
        if case .settingsChanged = frame { recordToggles(wantMedia, wantPages) }
        if case .settingsValues = frame { recordToggles(wantMedia, wantPages) }

        guard wantMedia || wantPages else { return }

        // Carried as (networkId, target, messages) rather than as bare text, because both
        // filters below need to know which buffer a line came from — an ignore rule can be
        // scoped to a network, and whether a target is a DM is part of what a rule matches.
        let groups: [(networkId: Int?, target: String, messages: [Message])]
        switch frame {
        case .backlog(let buffer, let messages, _, _, _):
            groups = [(buffer.networkId, buffer.target, messages)]
        case .history(let networkId, let target, let events, _, _, _, _, _):
            groups = [(networkId, target, events)]
        case .live(let networkId, let target, let message):
            groups = [(networkId, target, [message])]
        // ⚠ A settings change has to re-prime what's ALREADY loaded. Priming is ingest-driven,
        // and turning a toggle on doesn't re-ingest anything — so without this the fix shows
        // previews only for messages that arrive afterwards, which reads as the setting being
        // broken. Exactly the "I turned it on and nothing happened" report.
        //
        // ⚠⚠ Gated on the two preview toggles actually MOVING, because this branch re-scans
        // every message in every buffer synchronously on the main actor and `state.messages` has
        // no cap — it grows with every scroll-up page. Measured on device: 30 buffers x 2,000
        // messages is ~330ms, x10,000 is ~1.5 SECONDS of parse + regex + ignore evaluation.
        //
        // And it fired far more often than "a preview toggle changed": the switch keys on the
        // frame CASE and never looked at which setting moved, `updateSettings` applies its own
        // HTTP reply as `.settingsValues` while the server also echoes `.settingsChanged` (so
        // one toggle is two full walks), and a reconnect re-fetches settings — which
        // `enterForeground` triggers after any background longer than 30 seconds. Pocketing the
        // phone for half a minute cost a full rescan of every message ever loaded.
        case .settingsBootstrap, .settingsChanged, .settingsValues:
            // `recordToggles` above already compared and stored; it answers whether this frame
            // actually moved a preview setting.
            guard togglesJustChanged else { return }
            primeLoadedBuffers()
            return
        default: return
        }

        // The type filter and the ignore veto both live in `PreviewSelection`, not here — see
        // its `urls(in:networkId:target:ignores:…)`. What is left in this function is the list
        // of frames priming listens to, which is the part that genuinely belongs to routing.
        let ignores = store.state.ignores
        let urls = groups.flatMap {
            PreviewSelection.urls(
                in: $0.messages, networkId: $0.networkId, target: $0.target, ignores: ignores,
                inlineMedia: wantMedia, linkPreviews: wantPages
            )
        }
        linkPreviews.request(urls)
    }

    /// The two preview settings, as one comparable value. See `lastPreviewToggles`.
    private struct PreviewToggles: Equatable {
        let media: Bool
        let pages: Bool
    }

    /// What the preview toggles were when a settings frame last carried them, so an unrelated
    /// setting — or a reconnect's re-fetch — doesn't buy a full rescan.
    private var lastPreviewToggles: PreviewToggles?
    /// Whether the frame being handled actually moved one of them.
    private var togglesJustChanged = false

    private func recordToggles(_ media: Bool, _ pages: Bool) {
        let toggles = PreviewToggles(media: media, pages: pages)
        togglesJustChanged = lastPreviewToggles != toggles
        lastPreviewToggles = toggles
    }

    /// Re-prime every message already in the store.
    ///
    /// Two callers, and they are the two ways the answer can change after the messages arrived:
    /// a preview toggle moving, and the instance feature flag turning out to be on. The second
    /// is what makes `loadConfig` safe to detach — arriving late is handled rather than raced.
    ///
    /// ⚠ Walked by BUFFER rather than over `state.messages.values`, because that dictionary is
    /// keyed by an id string with the network folded out of it, and the ignore check needs it.
    private func primeLoadedBuffers() {
        guard features.linkPreviews else { return }
        let wantMedia = store.state.settings.bool("chat.inline_media.enabled", default: false)
        let wantPages = store.state.settings.bool("chat.link_previews.enabled", default: false)
        guard wantMedia || wantPages else { return }

        let ignores = store.state.ignores
        let urls = store.state.buffers.values.flatMap { buffer in
            PreviewSelection.urls(
                // As shown (lurker#1013): a deleted line's URL isn't on screen and isn't asked for.
                in: Redactions.presenting(
                    store.state.messages[buffer.key.id] ?? [],
                    redactions: buffer.networkId == nil ? [:] : store.state.redactions
                ),
                networkId: buffer.networkId, target: buffer.target, ignores: ignores,
                inlineMedia: wantMedia, linkPreviews: wantPages
            )
        }
        linkPreviews.request(urls)
    }

    /// Internal rather than private so a test can feed a frame through the same path the socket
    /// does.
    func handle(_ frame: ServerFrame) {
        // Last, whatever the frame was: an echo is what settles a notification pick.
        defer { settleNotifyPicks() }
        // Read before the store moves: a came-online is a transition, and after `apply` the prior
        // state is gone.
        let cameOnline = StatusNotification.cameOnline(frame, before: store.state)
        // Likewise a repeat: after `apply` every line is one the store holds.
        var repeatsLine = false
        if case .live(let networkId, let target, let message) = frame {
            repeatsLine = store.state.alreadyHolds(message, key: BufferKey(networkId: networkId, target: target).id)
        }
        switch frame {
        case .settingsBootstrap, .settingsChanged, .settingsValues:
            store.apply(frame)
            // Persist after folding, not from the frame: a `settingsChanged` patch carries only
            // what moved, so the cache has to mirror the merged result rather than the delta.
            settingsCache.save(store.state.settings.values)
            if case .settingsBootstrap = frame { syncTimeZone() }
        case .unauthorized:
            onAuthLost()
        case .incompatible(let incompatibility):
            // A 426 is newer than any `/api/config` read already out, so none of those may clear it.
            configReads.supersedeInFlight()
            onIncompatible(incompatibility)
        case .socketOpen:
            // A socket that opens after the server was found not to take this build (its config
            // answered first) is closed rather than used.
            guard store.state.connection.incompatibility == nil else {
                client.dropSocket()
                return
            }
            // A new socket asks every read mark again. The drop clears them too, but a foreground
            // reconnect can replace a socket that died without saying so, and its close is never
            // heard — a mark lost on it would be deduped for good (sweep L23).
            lastMarked.removeAll()
            store.apply(frame)
            reconnectAttempt = 0 // a clean connection resets the backoff
        case .socketClosed:
            loadingOlder.removeAll() // in-flight history pages won't get a reply now
            loadingNewer.removeAll()
            // ⚠⚠ Dropped WITHOUT restoring, and that is a choice between two bad outcomes. A send
            // the socket died under may or may not have reached IRC — the ACK is what would have
            // told us, and it is exactly what is not coming. Restoring risks the user sending the
            // same line twice, to a channel, with no way to take it back; not restoring risks
            // losing a line they can see was never delivered. Duplicate-in-public is the worse
            // one, and it is the call the web makes too.
            unsent.abandonAll()
            // …and no join sent down that socket will be answered either. Dropped quietly: the
            // banner already names the outage, and a "No response" for each would only pile up
            // behind it (#57).
            pendingJoins.removeAll()
            // Nor will a notification pick's echo come. A kept pick is dropped with it: sent
            // on reconnect it would be planned from state the snapshot is about to replace,
            // and could add a second rule beside one the dead socket did deliver.
            pendingNotify.removeAll()
            // And the read marks are asked again. One written into a socket that had died without
            // saying so was recorded as sent, and the dedupe would skip it for good (sweep L23).
            // The server MAX-clamps, so a mark that did land costs one redundant write.
            lastMarked.removeAll()
            store.apply(frame)
            onSocketDropped()
        case .channelJoined(let networkId, let target):
            // Applied first, so the row the user is taken to is the one this frame made.
            store.apply(frame)
            if let outcome = pendingJoins.joined(BufferKey(networkId: networkId, target: target)) {
                settle(outcome)
            }
        case .joinError(let networkId, let target, let reason):
            store.apply(frame)
            let key = BufferKey(networkId: networkId, target: target)
            if let outcome = pendingJoins.refused(key, reason: reason) { settle(outcome) }
        case .channelParted(let networkId, let target):
            // A 470 forward parts the name we asked for: the join was answered, under another name.
            store.apply(frame)
            pendingJoins.parted(BufferKey(networkId: networkId, target: target))
        case .history(let networkId, let target, _, let mode, _, _, _, _):
            // The page in flight is done — clear the set that requested this mode so the next
            // scroll can page again. Only `before` arms `loadingOlder` and only `after` arms
            // `loadingNewer`; `around`/`latest` are one-shots tracked by the screen, not here.
            let id = BufferKey(networkId: networkId, target: target).id
            switch mode {
            case .before: loadingOlder.remove(id)
            case .after: loadingNewer.remove(id)
            case .around, .latest: break
            }
            store.apply(frame)
        case .bufferRenamed(let networkId, let from, let to, _, let merged, _):
            // Rekey this model's own per-buffer bookkeeping alongside the
            // store's. An in-flight page flag left under the dead key would
            // never clear (nothing but a socket drop resets it) and would
            // block scroll-paging in the renamed buffer forever. On a merge
            // the mark dedupe takes the max of both sides so a stale absorbed
            // mark can't suppress a legitimate markRead.
            let fromKey = BufferKey(networkId: networkId, target: from)
            let toKey = BufferKey(networkId: networkId, target: to)
            if loadingOlder.remove(fromKey.id) != nil { loadingOlder.insert(toKey.id) }
            if loadingNewer.remove(fromKey.id) != nil { loadingNewer.insert(toKey.id) }
            // A line still awaiting its ack was addressed to the old key — see `rekey`.
            unsent.rekey(from: fromKey, to: toKey)
            // …and so was a draft edit still waiting to go out. Its flush has to name the buffer
            // as it's called now.
            // Read before the store applies the frame: whether the survivor already has a draft
            // the server holds, which the merge keeps over anything the absorbed buffer had.
            let draftWasDue = draftFlushes.removeValue(forKey: fromKey.id).map { $0.cancel() } != nil
            let survivorHasDraft = store.state.drafts[fromKey.id] != nil
            if draftSync.rekey(from: fromKey, to: toKey, survivorHasDraft: survivorHasDraft) {
                draftFlushes.removeValue(forKey: toKey.id)?.cancel()
            }
            if draftWasDue { scheduleDraftFlush(toKey) }
            let fromMark = lastMarked.removeValue(forKey: fromKey.id)
            if let fromMark {
                lastMarked[toKey.id] = merged ? max(fromMark, lastMarked[toKey.id] ?? 0) : fromMark
            }
            onBufferRenamed?(fromKey, toKey)
            store.apply(frame)
        case .sendResult(let clientId, let ok, _):
            // ⚠⚠ The whole point of `clientId`. Give the line back to the composer it was typed
            // in, and say nothing: the `ConnectionBanner` is already naming the outage, and the
            // failures that need words of their own arrive as bare `error` frames alongside this
            // (see the reducer's note). The composer refilling IS the signal.
            //
            // ⚠ `resolve` forgets the entry on either verdict — see its note.
            // ⚠ Through `refuse`, not a second copy of it. That function calls itself the one
            // place a refusal becomes a restore, and this handler having its own hold-and-nudge
            // made that untrue the moment it was written — exactly the drift between the ack path
            // and the no-socket path the comment there warns about.
            if ok {
                _ = unsent.resolve(clientId: clientId, ok: true) // nothing to give back; forget it
            } else if let clientId {
                refuse(clientId)
            }
            store.apply(frame)
        case .draftSnapshot(let entries):
            // The server's drafts, except where this device has written something it hasn't
            // heard yet — newer by definition. That includes what went to this socket before the
            // snapshot was built. Then all of it goes out on this one.
            draftSnapshotSocket = client.socketGeneration
            draftSync.requeueAwaitingSnapshot()
            store.seedDrafts(entries, keeping: draftSync.protectedIds)
            flushAllDrafts()
        case .draftUpdated(let entry):
            // Another device's write. Dropped while this one has an edit on the way (it'll land
            // after, and last write wins) or an IME is composing in that buffer.
            guard !draftSync.isProtected(entry.key.id) else { break }
            draftSync.superseded(entry.key.id)
            store.apply(frame)
        case .bufferClosed(let networkId, let target):
            dropDraft(BufferKey(networkId: networkId, target: target))
            store.apply(frame)
        case .networks:
            // The roster is authoritative for which networks exist, and the fold drops the rest —
            // their drafts included. An edit waiting for one would otherwise put it back.
            store.apply(frame)
            dropDraftsForMissingNetworks()
        case .favoritesChanged:
            // Apply FIRST, announce after — a hook reading `favorites` must see
            // the state this frame proved, not the one before it.
            store.apply(frame)
            onFavoritesSynced?()
        case .snapshot:
            // Lines held from before the socket opened are a resume: a reaction made or taken
            // back on one of them while we were away reached no socket of ours, and the resume
            // ships only new rows. Ask what stands now. A fresh connect holds nothing, and every
            // backlog that follows carries its own. Asked before applying, so the ids are the
            // ones that were on screen.
            client.syncReactions(messageIds: store.state.reactionSyncIds())
            store.apply(frame)
            refreshRosterIfAnyNetworkIsNameless()
        case .networkState:
            store.apply(frame)
            refreshRosterIfAnyNetworkIsNameless()
        default:
            store.apply(frame)
        }

        settlePendingOpen()

        // ⚠⚠ AFTER `store.apply`, never before. `primePreviews` reads the settings out of the
        // store to decide whether either feature is on — so running it first meant a
        // `settingsChanged` frame was evaluated against the OLD values, the guard returned
        // early, and turning a toggle on primed nothing at all. The fix for "I enabled it and
        // nothing happened" was itself inert until this moved.
        //
        // It also means the message frames prime against a store that already holds them, which
        // is the more obviously correct order even though those read their texts from the frame.
        primePreviews(frame)

        switch frame {
        case .live(let networkId, let target, let message):
            if !message.replay {
                channelEventsSubject.send(.line(BufferKey(networkId: networkId, target: target), message))
            }
            noteUnknownCommand(networkId: networkId, message)
            // Not for a line already held — the store dropped it, and the alert went with it.
            if !repeatsLine, let notification = StatusNotification.make(
                networkId: networkId, target: target, message: message, settings: store.state.settings
            ) {
                onNotify?(notification)
            }
        case .snapshot:
            channelEventsSubject.send(.resynced)
            // Like `/api/config`, re-read on every connect: a set uploaded or deleted on the web
            // while this socket was down sent its `avatar-sets-changed` to nobody here.
            refreshAvatarSets()
        case .avatarSetsChanged:
            refreshAvatarSets()
        case .peerPresence:
            if let cameOnline { onNotify?(cameOnline) }
        case .invited(let networkId, let channel, let from, let userhost):
            guard store.state.buffers[BufferKey(networkId: networkId, target: channel).id]?.joined != true,
                  // Someone ignored outright doesn't get to put an alert in front of us; their
                  // invitation is still in the system buffer. There's no INVITES level, so only
                  // a whole-identity rule counts — scoped to the channel they invited us to.
                  !store.state.ignores.isIgnored(
                      networkId: networkId, nick: from, userhost: userhost, channel: channel
                  )
            else { break }
            onInvited?(networkId, channel, from)
        case .callerIdBlocked(let networkId, let from):
            onCallerIdBlocked?(networkId, from)
        default:
            break
        }
    }

    /// A 421 for a command this device sent raw: say so where it was typed. The server's own
    /// line goes to the network's server log, which isn't where anyone is looking when
    /// `/frobnicate` in a channel seems to do nothing. A 421 for a line sent from another device
    /// matches nothing here (past `unknownCommandWindow`), and that device says so itself.
    func noteUnknownCommand(networkId: Int?, _ message: Message, now: Date = Date()) {
        guard let networkId, let verb = message.unknownCommand else { return }
        let rawKey = Self.rawCommandKey(networkId, verb)
        var pending = live(rawCommandOrigins[rawKey] ?? [], now: now)
        let origin = pending.isEmpty ? nil : pending.removeFirst()
        rawCommandOrigins[rawKey] = pending.isEmpty ? nil : pending
        guard let origin,
              // Typed in the server log: the server's own line is already right there.
              origin.key.target != Buffer.serverTarget(networkId),
              // Closed since: a line for a buffer that's gone would sit in the side table unseen.
              store.state.buffers[origin.key.id] != nil
        else { return }
        store.appendLocal(origin.key, text: "Unknown command: /\(verb.lowercased())")
    }

    /// `origins` without the ones too old to be answered now.
    private func live(
        _ origins: [(key: BufferKey, sentAt: Date)], now: Date
    ) -> [(key: BufferKey, sentAt: Date)] {
        origins.filter { now.timeIntervalSince($0.sentAt) <= Self.unknownCommandWindow }
    }

    /// The command of a raw line: its first word, past any IRCv3 tag block (`@label=x`) or
    /// source prefix (`:me`) that `/raw` let the user type in front of it.
    static func rawVerb(_ line: String) -> String? {
        line.split(separator: " ")
            .first { !$0.hasPrefix("@") && !$0.hasPrefix(":") }
            .map(String.init)
    }

    /// IRC verbs are case-insensitive, and the ircd echoes one in whatever case it likes.
    private static func rawCommandKey(_ networkId: Int, _ verb: String) -> String {
        "\(networkId) \(verb.uppercased())"
    }

    /// Whether a roster re-read is already in flight. Without it a burst of `state` events
    /// for one unnamed network would fire a GET each.
    private var rosterRefreshInFlight = false

    /// Re-read `GET /api/networks` when the store holds a network we have no name for (#136).
    ///
    /// ⚠⚠ The snapshot names every network the account has and names none of them: network
    /// names live only in the REST roster, which runs once on connect and is deliberately
    /// skipped on reconnect. So a network the roster doesn't hold — one added from another
    /// client since we connected, one created here whose `state` event beat the create's own
    /// re-read, or every one of them after a roster fetch that failed — lands nameless and,
    /// before this, stayed that way for the life of the app.
    ///
    /// Keyed on a nil name rather than on "did the fetch fail", because the second question
    /// misses every case but the last. Costs nothing in the ordinary case: the roster already
    /// holds each id, so this asks nothing.
    ///
    /// Terminating without a retry bound, because the re-read is authoritative over
    /// membership: it either names the network or removes it. Either way there is no nameless
    /// network left to trigger another.
    private func refreshRosterIfAnyNetworkIsNameless() {
        guard !rosterRefreshInFlight,
              store.state.networks.values.contains(where: { $0.name == nil })
        else { return }
        rosterRefreshInFlight = true
        Task {
            await client.refreshNetworks()
            rosterRefreshInFlight = false
        }
    }

    // MARK: - Reconnect

    /// A drop while signed-in + foregrounded schedules a backed-off reconnect — unless the server
    /// can't take this build (#17), when every attempt would be refused.
    private func onSocketDropped() {
        guard session == .loggedIn, isForeground, store.state.connection.incompatibility == nil
        else { return }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return } // one attempt already in flight
        let wait = backoff(reconnectAttempt)
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.doReconnect(force: false)
        }
    }

    /// The single reconnect path. `force` reconnects even when the status reads Connected
    /// (the stale-socket case); otherwise a scheduled attempt bails if the connection came
    /// back meanwhile, so a pending timer can't tear down a good socket.
    private func doReconnect(force: Bool) {
        guard session == .loggedIn, isForeground else { return }
        // A server that can't take this build would refuse the socket, so ask it again instead;
        // `loadConfig` reconnects if the answer has changed (#17).
        if store.state.connection.incompatibility != nil {
            Task { await loadConfig() }
            // ⚠ And check the token, which nothing else does while there's no socket. Without it, an
            // app revoked in Settings would sit on "Update the app to connect" instead of signing out.
            Task { await client.checkToken() }
            return
        }
        if !force, store.state.connection == .connected { return }
        // Every attempt re-reads the config, not only while it's unanswered: it carries the
        // server's version, which moves exactly when a deploy drops the socket. See `loadConfig`.
        Task { await loadConfig() }
        reconnectSocket()
    }

    /// Open a new socket in place of the old one, resuming from the last event. The one door every
    /// reconnect goes through, so user writes wait for the new socket (`ChatState.socketOpening`) —
    /// a forced one included, which replaces a stale socket while the state still reads `.connected`.
    func reconnectSocket() {
        store.setSocketOpening()
        client.reconnect(since: store.state.maxEventId)
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
    }

    /// The token expired or was revoked elsewhere. Drop the (already-dead) session without
    /// a revoke round-trip and bounce to sign-in with an explanation.
    private func onAuthLost() {
        guard session != .loggedOut else { return } // handle the first 401, ignore the rest
        cancelReconnect()
        client.close()
        sessions.clear()
        // Kept in step with logout(): the device token and relay endpoint go too. There's no
        // session left to deregister them with — the server drops them with the token.
        resetPush()
        // The next account's preferences are not this one's — and a privacy switch in
        // particular must not carry across users. Both this and the deliberate sign-out clear
        // it, because either can be followed by someone else signing in on this phone.
        settingsCache.clear()
        resetTimeZoneSync()
        // Previews carry the same hazard the settings cache does, plus two more: the metadata
        // is the previous account's reading history, and the `asked` set would suppress
        // re-resolution against a DIFFERENT instance — whose signed proxy tokens wouldn't verify
        // anyway, so every image would 403. Both of these were dead code until now.
        linkPreviews.reset()
        onPreviewCachesCleared?()
        // ⚠ Kept in step with `logout()` deliberately. This path had drifted — it dropped the
        // preview caches but left `features` asserting the departing instance's answer, so a
        // 401-bounce followed by signing in elsewhere primed against a flag nobody had checked.
        // The two teardowns lead to the same screen and must leave the same state behind.
        client.clearMediaCache()
        client.clearStagedMedia()
        features = InstanceFeatures()
        // The departing account's sets, for the same reason as `features` (lurker#607) — and a read
        // of them still out, which would otherwise land in the next account's session.
        avatarSetsSubject.send(.none)
        uploadedSetReads.supersedeInFlight()
        manifestReads.supersedeInFlight()
        lastPreviewToggles = nil
        store.reset()
        // ⚠ The correlator holds the TEXT of every unanswered send, so it is account data and
        // goes with the rest of it. Neither teardown path emits `.socketClosed` — `close()`
        // cancels the socket without firing its handler, and a 401 arrives as `.unauthorized` —
        // so the abandon that path does would never run here.
        unsent.abandonAll()
        // Drafts are account data too, and a timer left armed would flush into the next session.
        resetDrafts()
        // A raw line's origin names a buffer of this account; the next one's ids may reuse it.
        rawCommandOrigins.removeAll()
        // Joins too: a pending one names a channel the next account never asked for, and its timer
        // would otherwise toast "No response" over the sign-in screen (#57).
        pendingJoins.removeAll()
        // And notification picks: a kept one names this account's buffer.
        pendingNotify.removeAll()
        pendingOpens.cancel()
        loadingOlder.removeAll()
        loadingNewer.removeAll()
        lastMarked.removeAll()
        statusSubject.value = "Your session ended — please sign in again."
        sessionSubject.value = .loggedOut
    }

    /// 1s, 2s, 4s … capped at 30s.
    private func backoff(_ attempt: Int) -> Double {
        min(Self.baseBackoff * pow(2, Double(min(attempt, Self.maxShift))), Self.maxBackoff)
    }

    private static let baseBackoff: Double = 1
    private static let maxBackoff: Double = 30
    private static let maxShift = 5 // 1s << 5 = 32s, clamped to 30s
    private static let staleAfter: TimeInterval = 30
}
