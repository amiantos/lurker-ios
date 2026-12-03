// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import Combine
import LurkerKit
import UIKit

/// The app's one screen: a buffer's messages, plus the input bar. Messages arrive two ways
/// and are treated identically: the slice the server sends in reply to our hydrate,
/// and live `irc` frames after that — including the echo of our own sends
/// (`self: true`), which is why there's no optimistic-bubble bookkeeping here.
///
/// This is a *detail* pushed onto the buffer list, which is the navigation stack's root — so
/// it gets the back button and the interactive pop for free (#49). Switching buffers replaces
/// this screen rather than stacking another on top of it (see `UINavigationController
/// .showBuffer`), so the stack is exactly two deep whenever a buffer is open, never more.
final class ChatViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let viewModel: ChatViewModel
    /// Readable from outside so navigation can tell "open this buffer" from "you're already
    /// in it" without rebuilding the screen to find out — see `showBuffer`. A `var` for one
    /// writer only: `handleBufferDisappeared` swaps it to follow a rename.
    private(set) var buffer: Buffer
    private var cancellables = Set<AnyCancellable>()

    private let tableView = UITableView()
    /// The floating "your connection is unhappy" capsule at the top — offline/connecting/
    /// reconnecting in words, the loud counterpart to the subtitle (#19).
    private let connectionBanner = ConnectionBanner()
    /// The empty/loading placeholder drawn behind an empty message list — the difference
    /// between "still fetching" and "genuinely nothing here", which a blank list conflates.
    private let placeholderView = StateView()
    private let composer = ComposerBar()
    private var composerBottom: NSLayoutConstraint!
    /// The in-flight upload readout above the composer (#14) — phase, progress, and a cancel.
    private let uploadStatus = UploadStatusView()
    /// Retained across the async pick→compress→upload flow (the picker delegates need it kept
    /// alive) and, by living in a single slot, it enforces one attachment at a time.
    private var attachmentPicker: AttachmentPicker?
    /// The colour editor while it's open — the composer's changes are mirrored into it.
    private weak var colorEditor: ColorEditorViewController?
    /// The running upload, so the status view's cancel can tear it down.
    private var uploadTask: Task<Void, Never>?
    /// The floating "back to the newest message" pill (see `JumpToLatestButton`), and the
    /// count it badges: messages that landed while the reader was up in history. Reset the
    /// moment they're back at the bottom, however they got there.
    private let jumpButton = JumpToLatestButton()
    /// A spinner at the far end of the list — the oldest loaded line's side — while an older
    /// page or the buffer's first backlog is in the air. A window the event filters thin to a
    /// few lines parks those lines at the bottom with nothing above them until the top-up
    /// lands; this says that the nothing is on its way, rather than that the buffer begins here.
    private lazy var olderSpinner: UIView = {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 44))
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        container.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        container.transform = Self.flip
        return container
    }()

    private var showsOlderSpinner = false {
        didSet {
            guard showsOlderSpinner != oldValue else { return }
            tableView.tableFooterView = showsOlderSpinner ? olderSpinner : nil
        }
    }

    /// Whether anything older is on its way: an older page the kit has in flight, or the first
    /// backlog of a buffer that hydrates on demand (its live stub is on screen while it waits).
    private func refreshOlderSpinner() {
        guard let current, !rows.isEmpty, let buffer = current.buffer else {
            showsOlderSpinner = false
            return
        }
        let paging = buffer.hasMoreOlder && viewModel.isLoadingOlder(self.buffer.key)
        let hydrating = self.buffer.kind.hydratesOnDemand && !buffer.hydrated
            && viewModel.state.connection == .connected
        showsOlderSpinner = paging || hydrating
    }
    /// The floating "unread messages ↑" banner under the nav bar (#45), shown when this buffer
    /// opened with unreads sitting above the reader. Tapping it lands on the unread divider —
    /// scrolling to it if it's loaded, else jumping an `around` slice centered on the read
    /// boundary — and reading forward from there after-pages down to live.
    private let unreadBanner = UnreadBanner()
    /// The position machine: every decision about where the list is and where it's going —
    /// the read boundary, the banner, the follow, the jumps, the paging. This screen measures
    /// the table for it (`LayoutFacts`) and performs what it asks; it decides nothing itself.
    /// Ported back from lurker-android with its tests (`ConversationScrollTests`).
    private let scroll: ConversationScroll
    /// The build on screen — what `rows` and `messages` were cut from, and what the machine's
    /// decisions are judged against.
    private var current: ConversationBuild?
    /// The frame counter the machine stamps builds with (`ReplyWatch.landedIn`).
    private var frameSeq = 0
    /// The last frame `apply` processed, reduced to what the machine reads of one — what a
    /// jump's request is asked against, never a fresh read of the store: the reply is
    /// recognised against the frame after it. Slim, so a resting screen pins no `ChatState`.
    private var lastFrame: ConversationScroll.Frame?
    /// The jump whose convergence this screen is running, if any.
    private var converging: ConversationScroll.Jump?
    private var convergePass = 0
    /// The completion pill strip and the context currently driving it (nil = nothing under
    /// the caret). The composer reports what *kind* of completion is live; this screen owns
    /// the candidates, because they come from state the bar never sees — the command table,
    /// the network's channels, this buffer's members.
    private var suggestions: SuggestionsView { composer.suggestions }
    private var activeCompletion: ComposerBar.Completion?
    /// How far the keyboard currently intrudes into the view, above the safe area — i.e.
    /// "is the keyboard actually up". The keyboard layout guide moves the composer; this
    /// only decides whether the breathing gap applies (see `keyboardWillChange`).
    private var keyboardOverlap: CGFloat = 0

    private var messages: [Message] = [] // filtered to what this buffer renders; drives anchoring + mark-read
    private var rows: [MessageRow] = [] // messages + dividers; what the table renders
    /// Who the store says is composing here, as of the last apply or tick (#61).
    private var typists: [String] = []
    /// The settings in force as of the last apply.
    ///
    /// Snapshotted in `apply` rather than read live inside `buildRows`, so every path that
    /// builds rows agrees on which state it's rendering. The sink is `.receive(on: .main)`, so
    /// `apply`'s argument is an instant behind `viewModel.state`; a live read would let one frame
    /// mix old messages with new consolidation rules, and would disagree with the dedupe
    /// predicate about which snapshot is authoritative.
    private var settings = Settings()
    /// Whether the connect burst has finished, as of the last apply — snapshotted like
    /// everything else this screen renders from, so the placeholder can't read it a frame
    /// ahead of the buffer it is describing.
    private var rosterSettled = false
    /// Who has spoken in this buffer and when, as of the last apply — what the `.smart` event
    /// tier (#63) judges churn against, what ranks a truncated summary's names, and what
    /// leads nick completion.
    ///
    /// Snapshotted like `settings` and `awayState` above, and for the same reason.
    private var speakers = SpeakerMap()
    /// Re-reads `typists` while anybody is typing.
    ///
    /// Needed because a typing entry's lease expires by the *clock*, not by a frame: the last
    /// thing a peer sends is `active`, and what happens next is nothing at all. Without a tick
    /// the line would sit there until some unrelated state change happened to redraw it. Runs
    /// only while someone is typing, so an idle buffer costs nothing.
    private var typingTicker: Timer?
    /// Our own outgoing composing state — decides *what* to send; this screen owns only the
    /// timer that asks it (see `OutgoingTyping`).
    private var outgoingTyping = OutgoingTyping()
    /// Fires once the draft has sat untouched long enough to downgrade `active` → `paused`.
    private var typingIdleTimer: Timer?
    /// Network names, for labelling system lines with the network they're about.
    private var networks: [Int: Network] = [:]
    /// Keeps the date-label observations removable (see `observeDateLabelInvalidation`).
    private var dateLabelObservers: [NSObjectProtocol] = []
    /// Lowercased nick → channel-mode glyph (`@`, `+`, …), for the author caption.
    ///
    /// Snapshotted per apply rather than looked up per row: `cellForRowAt` runs for every
    /// visible cell on every reload, and the glyph comes from the nicklist, not the message.
    /// Empty unless `look.nick.show_mode_prefix` is on — which it isn't by default — so the
    /// whole feature costs nothing until someone asks for it.
    private var modePrefixes: [String: MemberPrefix.Mark] = [:]
    /// Turns rows into cells. Stateless; kept as a property rather than made anew per row.
    private let listRenderer = MessageListRenderer()

    /// Colors known nicks mentioned in message bodies. Rebuilt only when this buffer's
    /// coloring set changes, since compiling the match regex is the costly part.
    private var nickHighlighter = NickHighlighter(nicks: [])
    private var highlighterNicks: [String] = []
    /// The snapshot burst during which this screen's one hydrate was sent, or nil if
    /// it hasn't asked (or its request has been voided). See `hydrateIfNeeded`.
    ///
    /// One optional rather than a bool plus a generation: two variables tracking one fact
    /// can disagree, and they did — a reset that cleared the bool but left the generation
    /// behind made the screen ask twice on the same burst and take two full backlogs for
    /// it.
    private var hydrateRequestedAtGeneration: Int?
    /// Whether the store has ever held a real row for this buffer. Latches true and never
    /// clears — see `handleBufferDisappeared`, which uses it to tell "the row hasn't arrived
    /// yet" from "the row was taken away".
    private var sawBufferRow = false
    /// Whether this buffer's row was hydrated the last time we looked, so `hydrateIfNeeded`
    /// can see a hydrated row become UN-hydrated — the rename-merge reset (§9.7), where the
    /// reduce wipes the slice because the survivor's history interleaved server-side. The
    /// row never goes absent there, so the absence re-arm can't catch it.
    private var sawHydrated = false

    /// How many runloops to re-scroll before settling. The first scroll usually lands the anchor
    /// already; a couple of extra passes correct the rare case where estimated off-screen heights
    /// left it slightly off.
    private static let jumpConvergePasses = 3

    init(viewModel: ChatViewModel, buffer: Buffer, jumpTo: Int? = nil) {
        self.viewModel = viewModel
        self.buffer = buffer
        self.scroll = ConversationScroll(kind: buffer.kind)
        super.init(nibName: nil, bundle: nil)
        scroll.trace = { [weak self] line in
            guard let self, ScrollTrace.shared.isEnabled else { return }
            ScrollTrace.shared.note(traceSource, line())
        }
        if let jumpTo { scroll.jumpTo(jumpTo) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not using storyboards") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        // No leading item: the navigation controller's own back button goes there, and the
        // buffer list it returns to is this screen's parent rather than a sheet it summons.
        //
        // The trailing items depend on whether this screen is beside the buffer list or on top
        // of it, which an iPhone Duo changes under a live conversation — so they're set per
        // layout rather than once. See `applyBarLayout`.
        applyBarLayout()
        registerForVerticalBarChanges { chat in chat.applyBarLayout() }

        tableView.dataSource = self
        tableView.delegate = self
        listRenderer.register(in: tableView)
        // Preview metadata landing changes row heights the same way an image landing does —
        // a row that had no attachment now has one. The store says WHICH addresses moved, so
        // this screen can tell whether any of them are on it (see `previewsResolved`); the store
        // is shared by every buffer, and most of what resolves belongs to another one.
        viewModel.linkPreviews.onUpdate = { [weak self] urls in self?.previewsResolved(urls) }
        // The list's own backdrop, not the screen's: the composer, pill and banners above it stay
        // on the system background.
        tableView.backgroundColor = listRenderer.listBackground
        tableView.allowsSelection = false
        tableView.separatorStyle = .none
        // The iMessage dismissal: drag down through the conversation and the keyboard
        // tracks the finger once it reaches it, rather than snapping away. The composer
        // rides along because it's constrained to `keyboardLayoutGuide` (below), which
        // follows the keyboard through the interactive part of the gesture — the old
        // notification-driven constant only ever heard about the endpoints.
        tableView.keyboardDismissMode = .interactive
        // Bottom-anchored: the table is flipped, each cell flipped back (`cellForRowAt`), and
        // row 0 is the NEWEST message. Offset zero is the tail, so opening at the bottom and
        // following live traffic cost nothing — no landing passes against estimated heights, no
        // insets arriving under a parked offset. The price is that every table coordinate reads
        // upside down: "top" of the content is the visual bottom. Everything that measures the
        // table goes through `distanceFromBottom`, `visibleContentRect` and `tableIndex(for:)`.
        //
        // Insets by hand, because the automatic ones would be applied to the table's own top
        // and bottom, which are the screen's bottom and top (`updateInsets`).
        tableView.transform = Self.flip
        tableView.contentInsetAdjustmentBehavior = .never
        // A status-bar tap would scroll to the newest line, which reads as a bug, not a feature.
        tableView.scrollsToTop = false
        placeholderView.transform = Self.flip
        tableView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tableView)

        // Floats over the conversation just under the nav bar; touches pass through to the
        // messages beneath it (see `ConnectionBanner`). It shares that slot with the unread
        // banner and wins it, so its comings and goings re-decide who's on screen.
        connectionBanner.translatesAutoresizingMaskIntoConstraints = false
        // Hopped to the next turn, not run inline: the banner's `update` is called from the
        // middle of `apply`, where `rows`/`dividerRow` have been rebuilt but the table hasn't
        // reloaded yet — deciding the unread banner against that mismatch reads visibility for
        // one row set with the indices of another.
        connectionBanner.onVisibilityChange = { [weak self] in
            DispatchQueue.main.async { self?.applyLayout() }
        }
        view.addSubview(connectionBanner)

        applyComposerChrome(ComposerChrome(ComposerChrome.Inputs(viewModel.state, buffer: buffer)))
        composer.onSend = { [weak self] text in self?.send(text) }
        // A grown composer reserves more space (via viewDidLayoutSubviews after this forces
        // the pass), and should carry the newest message up with it rather than letting the
        // growing field cover what you were just reading.
        composer.onHeightChange = { [weak self] in
            guard let self else { return }
            // Not while a reply holds the reader's place (lurker#1248): the address it put in
            // the draft can wrap the field, and `updateInsets` keeps the place across that.
            let wasNearBottom = followsTail && replyKeepsPlace == nil
            view.layoutIfNeeded()
            if wasNearBottom { scrollToBottom() }
        }
        composer.onDraftChange = { [weak self] draft in self?.draftChanged(draft) }
        composer.onEdit = { [weak self] in self?.saveDraft() }
        // Leaving the field is the end of an edit, as leaving the buffer is: the web's blur.
        composer.onEndEditing = { [weak self] in
            guard let self else { return }
            viewModel.flushDraft(buffer.key)
        }
        composer.onCancelReply = { [weak self] in self?.cancelReply() }
        composer.onBack = { [weak self] in
            guard let self else { return }
            // False when it couldn't reach the server — the kit asks both connection signals and
            // the send. Nothing retries a Back, so say so, or the strip staying put reads as a
            // Back that ignored you.
            if viewModel.setBack(networkId: buffer.key.networkId) { return }
            showNotice("Not connected — you're still away")
        }
        composer.onAttach = { [weak self] in self?.attach(from: $0) }
        composer.canAttach = { [weak self] in self.map { $0.takesUploads && !$0.isUploadBusy } ?? false }
        composer.onEditColor = { [weak self] in self?.presentColorEditor() }
        // Asked, so an editor dismissed without Done (a notification tap) uncovers it too: the
        // reference is weak, and the editor goes with its presentation.
        composer.isCovered = { [weak self] in self?.colorEditor?.viewIfLoaded?.window != nil }
        composer.onExternalChange = { [weak self] in
            guard let self, let colorEditor else { return }
            colorEditor.adopt(composer.attributedDraft, selection: composer.draftSelection)
        }
        composer.onPasteImage = { [weak self] data, mime, name in
            self?.uploadPastedImage(data: data, mime: mime, filename: name)
        }
        composer.translatesAutoresizingMaskIntoConstraints = false
        // Every buffer composes — the system buffer too, as the app's command console
        // (#355 on the web; commands themselves are #10 here) — but only a conversation takes
        // files and colour, so elsewhere the send button is only a send button.
        composer.offersMenu = takesUploads
        view.addSubview(composer)

        uploadStatus.onCancel = { [weak self] in self?.cancelUpload() }
        uploadStatus.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(uploadStatus)

        // No system scroll-edge effects on the flipped table. UIKit binds the bar at the
        // screen's top to a scroll view's TOP edge effect, but this table's top edge is the
        // screen's bottom, and the effect view it adds is a subview of the table, so it flips
        // with it: the plate it drew covered every visible row, a grey blur over the whole
        // conversation. Measured with the real screen in the simulator: on iOS 26.0 on iPhone
        // and iPad alike, and on iPadOS 27 whenever the conversation sits beside the buffer
        // list, where the automatic style resolves to the hard one (hiding the sidebar made it
        // go away, which is what the report described). Nothing is lost at the screen's top:
        // the bar is glass pills over the rows, and the rows ran crisp under the status bar
        // before and after. The composer's element-container interaction on that same edge
        // (a soft fade under it) rode the same geometry and was not the cause — removing it
        // alone left the plate — so it's gone with the effect rather than left declaring an
        // edge that isn't there. The bottom edge is hidden too, so a future driver of it (a
        // toolbar, another split layout) can't bring the plate back from the other end; if a
        // fade under either bar is wanted, it has to be drawn in the table's own coordinates.
        tableView.topEdgeEffect.isHidden = true
        tableView.bottomEdgeEffect.isHidden = true

        jumpButton.onTap = { [weak self] in self?.jumpToLatest() }
        jumpButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(jumpButton)

        unreadBanner.onTap = { [weak self] in self?.jumpToFirstUnread() }
        unreadBanner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(unreadBanner)

        // In-app notifications in the status row (exploration).
        composer.onToastTap = { [weak self] notification in self?.open(notification) }
        composer.canShowToasts = { [weak self] in self?.isUncovered ?? false }
        composer.onNoticeOverflow = { [weak self] message in self?.floatNotice(message) }
        // The highlight count goes where the highlights are.
        composer.onHighlightCountTap = { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(toastCenterChanged(_:)), name: ToastCenter.didChange, object: nil
        )

        composer.onCompletion = { [weak self] completion in
            self?.activeCompletion = completion
            self?.updateSuggestions()
        }
        // A pick means different things per context: a command inserts its verb, a channel
        // or nick argument inserts that value, a nick being typed inserts the nick with its
        // addressing suffix. The composer owns each insertion; this only routes to it.
        suggestions.onPick = { [weak self] suggestion in
            guard let self else { return }
            // First, so `activeCompletion` below is about the word the chip was offered for.
            composer.prepareForPick()
            switch activeCompletion {
            case .command: composer.completeCommand(name: suggestion.value)
            case .channelArg, .nickArg: composer.completeArgument(value: suggestion.value)
            case .mention:
                composer.completeMention(with: suggestion.value, punctuation: addressPunctuation)
            case nil: break
            }
        }
        // A hardware Tab (lurker-android#63): the strip's nick ranking, deep enough to cycle.
        composer.tabSource = { [weak self] in
            guard let self else { return nil }
            return ComposerBar.TabSource(
                // No cap: Tab cycles every match, as the web's does. The pills' limit is a display's.
                nicks: { [weak self] query in self?.nickCandidates(matching: query, limit: .max) ?? [] },
                channels: { [weak self] in self?.tabChannels() ?? [] },
                punctuation: addressPunctuation
            )
        }

        // To the keyboard layout guide, not the safe area: at rest the guide's top *is*
        // the safe-area bottom, and with the keyboard up (or mid-drag — see
        // `keyboardDismissMode` above) it's the keyboard's top edge. One anchor covers
        // every position; the notifications below only add the breathing gap.
        composerBottom = composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        NSLayoutConstraint.activate([
            // Full height, under everything. The conversation scrolls beneath the glass
            // navigation bar at the top and the floating composer at the bottom, and off into
            // both safe areas — `updateInsets` reserves the composer's height and the bar's
            // as insets so the newest message still clears the one and the oldest the other.
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            // Centered just below the nav bar — the safe-area top sits right under it, so
            // the capsule drops into the gap between the bar and the conversation.
            //
            // ⚠ The safe area horizontally too, matching the buffer list's own banner. The iPhone
            // Duo's side rail is an inset on this view, so centring on `view` would put the
            // capsule off the column's centre — and before the split opted out of the sidebar's
            // glass, the sidebar tiled over this view's leading edge the same way. Every
            // floating control below uses the same guide for the same reason.
            connectionBanner.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            connectionBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            connectionBanner.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16
            ),
            connectionBanner.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16
            ),

            composer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composerBottom,

            // Above the composer so it clears the newest message's landing zone, on the
            // trailing edge where Messages and Slack put theirs. Anchored to the composer,
            // so the keyboard carries both up together.
            //
            // ⚠ To the composer's MARGINS, not the view's edge: that's what lines it up over
            // the send button, which sits inside them. The margins include the safe area, so
            // they move in wherever the screen's edge isn't usable — the iPhone Duo's side rail,
            // a notched phone in landscape — and the view's edge doesn't. Pinned to the view,
            // the button sat under the Duo's rail, off the end of the composer.
            jumpButton.trailingAnchor.constraint(equalTo: composer.layoutMarginsGuide.trailingAnchor),
            jumpButton.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -12),

            // Up at the top, where it's pointing — the connection banner's slot, which the two
            // take turns in (see `applyLayout`). Down at the bottom, up at the top: each
            // control sits on the edge it takes you to, and neither covers the newest message.
            unreadBanner.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            unreadBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            unreadBanner.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16
            ),
            unreadBanner.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16
            ),

            // Centered just above the composer, riding it up with the keyboard.
            uploadStatus.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            uploadStatus.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16
            ),
            uploadStatus.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16
            ),
            uploadStatus.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -8),
        ])

        observeKeyboard()
        observeDateLabelInvalidation()
        observeAppearanceInvalidation()
        addEdgeSwipes()

        // Whatever was half-written here last time, on this device or another (iOS #188) —
        // before the subscription, whose first value is this same stored copy.
        lastSeenDraft = viewModel.state.drafts[buffer.key.id]
        showDraft(viewModel.draft(for: buffer.key))

        subscribeToState()
        apply(viewModel.state)
    }

    /// (Re)build the state subscription. A method rather than `viewDidLoad` inline because a
    /// rename invalidates it: the predicate below captures this buffer's key BY VALUE, so after
    /// the key changes every update for the renamed buffer compares old-key slots — nil on both
    /// sides, equal, dropped — and the screen freezes. Following a rename means tearing this
    /// down and capturing the new key (see `handleBufferDisappeared`).
    private func subscribeToState() {
        cancellables.removeAll()
        // Re-render when this buffer's messages or the error change — a frame for some
        // other channel shouldn't reload this screen. The title's status also depends
        // on the socket, the network path, and this buffer's network, so those count too.
        //
        // `buffers[key]` is in here for hydration, not for rendering: a shell arriving for
        // an empty buffer changes no messages, and dropping it as a duplicate would mean
        // never noticing we still owe this buffer a hydrate.
        //
        // `networks` is compared whole rather than just this buffer's. The system buffer
        // has no network of its own, but its lines are labelled with the names of *other*
        // networks — and a name arrives later than the network does (the WS snapshot
        // creates it as "network", the REST roster fills the real name in without changing
        // the count). Anything narrower drops that update and leaves the labels wrong.
        let key = buffer.key.id
        let bufferKey = buffer.key
        // Captured by value like the keys above: the predicate outlives this call, and it
        // needs nothing from `self` that can change.
        let thisBuffer = buffer
        viewModel.statePublisher
            .removeDuplicates { old, new in
                // One instant for both sides, so the comparison can't disagree with itself
                // because a lease happened to lapse between the two reads.
                let now = Date()
                return old.messages[key] == new.messages[key]
                    && old.buffers[key] == new.buffers[key]
                    // Not about *this* buffer's contents, and that's exactly why it has to
                    // be here. When the buffer is absent, every field above is nil on both
                    // sides, so the update that flips the roster to settled — the burst's
                    // terminal frame — is identical by this predicate and gets dropped.
                    // `handleBufferDisappeared` then never learns that absence has become
                    // provable, and a screen opened BY KEY onto a closed buffer sits on
                    // "Loading messages…" forever. The absent case is the one that needs
                    // this update most, and it was the one guaranteed not to receive it.
                    && old.rosterSettled == new.rosterSettled
                    // Same reasoning as `rosterSettled`: `hydrateIfNeeded` re-arms on this,
                    // so filtering it out would hide the very update that lets a screen
                    // recover from a request lost with a replaced socket. Anything this
                    // screen makes a decision from has to be compared here.
                    && old.burstGeneration == new.burstGeneration
                    && old.error == new.error
                    && old.connection == new.connection
                    && old.reachable == new.reachable
                    // Also how an away/back change reaches the list (#68): the away state
                    // hangs off `Network`, so comparing networks whole covers it. Worth
                    // knowing before narrowing this arm — presence markers are exactly the
                    // kind of state that changes with nothing else changing alongside it,
                    // which is the trap typing and the mode glyph both fell into.
                    && old.networks == new.networks
                    // Settings reshape the rows (consolidation on/off, its name cap) and
                    // arrive on their own, from another device or the bootstrap fetch — the
                    // same trap typing hit: leave it out and a change made on the web does
                    // nothing here until some unrelated frame happens to redraw (#65).
                    && old.settings == new.settings
                    // The author's mode glyph comes from the nicklist, so an op/deop changes
                    // what's on screen with no message alongside it — the same trap again.
                    //
                    // Compared as the DERIVED glyph map rather than as `members`, for the same
                    // reason typing compares its rendered list: `Member` carries `away`, and
                    // with away-notify on a busy channel that flips constantly. Comparing
                    // members outright would run a full rebuild — consolidation over all of
                    // history, a reload, the anchor restore — every time anyone stepped away.
                    // The map is empty (and both sides equal) while the setting is off, which
                    // is the default, so this costs nothing until someone turns it on.
                    && Self.modePrefixes(for: old, buffer: thisBuffer)
                        == Self.modePrefixes(for: new, buffer: thisBuffer)
                    // Ignore rules decide which of `messages` actually renders and which of
                    // them highlight, and they arrive on their own from another device — the
                    // same trap settings and typing hit. Without this an `/ignore` typed in a
                    // browser changes nothing on screen until the next message happens to
                    // arrive, and the `/unignore` that should bring lines back does nothing
                    // visible at all. (`===` is the right test — see `IgnoreSet`.)
                    && old.ignores === new.ignores
                    // Under the `smart` tier (#63) the speaker map decides which events render
                    // at all, and a `history` reply can re-seed it without changing a message
                    // — the same trap as the rest of this list. The map is empty and equal on
                    // both sides until something seeds it, so this costs nothing at `all`.
                    && old.speakers[key] == new.speakers[key]
                    // Relay marks decide who a bot's lines are attributed to, and they arrive
                    // from another device on their own — same trap, same shape. Without this,
                    // marking a bridge in a browser leaves the phone showing the bot's nick and
                    // its raw envelope until the next line happens to land. (`===` is the right
                    // test — see `RelayBotSet`.)
                    && old.relayBots === new.relayBots
                    // Display names and avatars (lurker#1203) arrive on their own, as a profile
                    // changes — same trap, same shape, same pointer test (see `UserMetadataSet`).
                    && old.userMetadata === new.userMetadata
                    // A DCC chat's session opens and ends with nothing else changing — the
                    // light and the field both read it (lurker#270).
                    && old.dccChatSession(bufferKey) == new.dccChatSession(bufferKey)
                    // Reactions ride beside the rows, not on them (iOS #183), so a `reaction`
                    // frame changes what's on screen with no message changing — the same trap
                    // again. Compared as this buffer's revision: one integer, and a reaction in
                    // another buffer doesn't redraw this one.
                    && old.reactionsRevision(for: bufferKey) == new.reactionsRevision(for: bufferKey)
                    // A deletion (lurker#1013) bumps that revision for the buffer holding the
                    // line — but a reply here can quote a parent this slice doesn't hold, and a
                    // reply being written can answer one. The map only changes when a line is
                    // deleted, so comparing it is cheap.
                    && old.redactions == new.redactions
                    // Whether the chips can be tapped moves with the network's state (compared
                    // above) and its `react-support`, which `networks` covers too.
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in self?.apply(state) }
            .store(in: &cancellables)
        // The draft another device wrote (iOS #188). Its own subscription for the reason the
        // title's is below: it moves the composer and nothing else.
        viewModel.statePublisher
            .map { $0.drafts[key] }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] draft in self?.storedDraftChanged(draft) }
            .store(in: &cancellables)
        // The prompt and the away strip (#135). Their own subscription for the title's reason —
        // they move the composer and nothing else, and an op or a `/away` shouldn't cost a full
        // `apply` — and for one of their own: ⚠⚠ the strip changes the composer's height, whose
        // handler scrolls to the last row. Inside `apply` that ran between `buildRows` and
        // the reload, with a fresh away/back divider in `rows` the table didn't have yet, and
        // scrolled to a row past its end.
        //
        // Two dedupes. The first compares the raw inputs, which costs next to nothing when they
        // haven't moved — an unchanged nicklist is the same storage, and `==` on that is O(1).
        // Only what gets past it searches the nicklist, and the second drops what changed
        // nothing we show: someone else's away-notify flip moves the list, not our modes.
        viewModel.statePublisher
            .map { ComposerChrome.Inputs($0, buffer: thisBuffer) }
            .removeDuplicates()
            .map { ComposerChrome($0) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] chrome in self?.applyComposerChrome(chrome) }
            .store(in: &cancellables)
        // A DM's subtitle says whether the peer is there, and that turns over with nothing
        // else changing — the trap typing fell into. It moves the title and nothing else, so
        // it gets its own subscription rather than a place in the gate above: letting it
        // through there would run a full `apply` (filtering, consolidation, a reload) to
        // change one line of the nav bar.
        viewModel.statePublisher
            .removeDuplicates { old, new in
                Self.titlePeer(for: old, buffer: thisBuffer) == Self.titlePeer(for: new, buffer: thisBuffer)
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in self?.updateTitle(state) }
            .store(in: &cancellables)
        // Typing turns over with nothing else changing, and now touches only the composer's
        // status row — so its own subscription, kept out of the `apply` gate above, whose every
        // pass is consolidation and a table reload. Compared as the rendered list: a peer
        // re-sends `active` every ~3s with a fresh lease, which changes nothing on screen.
        viewModel.statePublisher
            .map { $0.typists(in: bufferKey) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] current in self?.showTypists(current) }
            .store(in: &cancellables)
        // The back button's count is about every OTHER buffer, which is exactly what the gate
        // above filters out — so it gets its own, on the one number it shows.
        viewModel.statePublisher
            .map { Self.backCount($0, excluding: bufferKey) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] count in self?.otherHighlights = count }
            .store(in: &cancellables)
        // The tile sets (lurker#607) are REST-fed and beside the store, so their arrival — a
        // manifest read, a set uploaded on the web — is a redraw the gate above can't see. Only
        // the rows' pictures change, so a reload rather than an `apply`, and only while the
        // column is drawn at all.
        viewModel.avatarSetsPublisher
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, CompactDensity.avatarsOn(settings) else { return }
                refreshAvatarSpec(viewModel.state)
                holdingLine("avatar sets") { self.tableView.reloadData() }
            }
            .store(in: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // We're now looking at this buffer — mark it read up to the latest loaded message.
        // Gated on the read boundary being latched, for the reason spelled out in `apply`:
        // marking read is what destroys the record of where the reader left off, so it can't
        // run before that record has been taken. The next `apply` picks it up.
        if scroll.marksRead { viewModel.markRead(buffer.key) }
        // …and it's now the buffer you're reading — see `recordVisit`.
        if !isResting { recordVisit() }
        // An error that landed before we had a window — or while a sheet was covering us —
        // has nothing else coming to re-trigger it.
        surface(viewModel.state.error)
        // Whichever chat screen is on top owns the nudge. Claimed on APPEAR rather than once at
        // setup, so a push hands it to the new screen and a pop hands it back — and a refusal
        // landing while a different buffer was in front still finds a live composer here.
        viewModel.onSendRefused = { [weak self] key in
            guard let self, key == self.buffer.key else { return }
            self.restoreRefusedSend()
        }
        // …and a line that came home while this screen did not exist, or was buried under
        // another, has nothing coming to announce it. The hold is drained here instead.
        restoreRefusedSend()
    }

    /// Put a refused line back in the composer, if one is waiting for this buffer (#128).
    ///
    /// ⚠⚠ Never over the top of something the user has since written. The line is theirs either
    /// way, and the one in front of them is the one they can see; clobbering it to recover the
    /// older one would lose a message to save a message. The hold stays put in that case — it is
    /// drained on a later appear, when the field is free.
    private func restoreRefusedSend() {
        // Not while a reply is pending either (iOS #184): one started on your own line or in a DM
        // leaves the field empty, and the restored line would go out as THAT reply rather than
        // the one it was sent as. It waits for the next free moment, like a line held behind text.
        guard composer.isEmpty, pendingReply == nil, let line = viewModel.takeUnsent(buffer.key) else { return }
        // A restore is never typing, and the composer takes it as the channel's picture.
        endTyping()
        composer.restore(line.text)
        // With the reply it went out as, if any.
        pendingReply = line.reply
        // It's the draft now, and straight to the server — a restore isn't an edit the composer
        // reports, and leaving it on the debounce could lose what we just got back.
        saveDraft()
        viewModel.flushDraft(buffer.key)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Leaving with a half-written draft shouldn't leave the channel thinking you're still
        // mid-sentence for the next 30 seconds. Unconditional: this applies however you left,
        // including a buffer swap.
        endTyping()
        // …and what was typed goes to the server now, not half a second after you've gone.
        //
        // ⚠ Not mid-composition: flushing would close the marker on a word the IME still holds.
        // The field leaving the window resigns it, UIKit commits the marked text, and that edit
        // arrives the ordinary way — with `onEndEditing` behind it to flush what was committed.
        if !composer.isComposing { viewModel.flushDraft(buffer.key) }
    }

    /// The split this screen was shown in, kept past the moment it leaves: by
    /// `viewDidDisappear` it has no parent, so `splitViewController` is already nil — which
    /// is what silently disabled the back-out below until it was measured.
    private weak var owningSplit: BufferSplitViewController?

    /// Record this buffer as the one you're reading: where a relaunch should land (#49).
    ///
    /// Done on appear rather than on the pick, so the launch buffer counts too and a buffer
    /// reached any other way can't slip past the bookkeeping. The one pick that *doesn't*
    /// reappear is choosing the system buffer while the column is already resting on it —
    /// `BufferSplitViewController.showBuffer` calls this itself for that one.
    ///
    /// Never for the screen the column merely *rests* on (see `isResting`): side by side that
    /// one appears whenever nothing is picked, and recording it would make a buffer nobody
    /// opened the relaunch target, which a later launch at compact width then opens instead of
    /// the list.
    func recordVisit() {
        UserPreferences.standard.recordLastBuffer(buffer.key)
    }

    /// Whether this is the system buffer the conversation column shows when nothing is picked,
    /// rather than a buffer anyone opened. Opening it on purpose makes it the selection, which
    /// is what tells the two apart.
    private var isResting: Bool {
        buffer.kind == .system && owningSplit?.selection?.id != buffer.key.id
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let split = splitViewController as? BufferSplitViewController { owningSplit = split }
    }

    /// By now this screen has the navigation controller it's showing in — which a collapse or
    /// expand changes, and which the column search's jump has to go through.
    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        wireColumnSearch()
    }

    /// Backing out to the list means the *list* is where you were, not this buffer. Without
    /// this the restore target could only ever be a chat screen: leave a conversation on
    /// purpose, quit, and the next launch shoves you straight back into it, which is the one
    /// move a home screen is supposed to make unnecessary. And the split has to hear it too, or
    /// it goes on believing this buffer is open: it would put it back on the next collapse and
    /// mark its row on the next expand.
    ///
    /// ⚠ Not `viewWillDisappear`: from inside that a collapse or expand — this screen being
    /// moved between the split's two navigation controllers — looks like leaving, and it runs
    /// for a swipe-back released below threshold. By `viewDidDisappear` a move has already
    /// handed this screen its new navigation controller, so `navigationController == nil`
    /// means it really is gone.
    ///
    /// Gone isn't enough on its own, though: a buffer *swap* (`/msg`, a notification tap, a
    /// highlight) removes this screen too. The split's selection tells them apart — a swap has
    /// already moved it to the new buffer, while a back-out leaves it on this one, and a
    /// `showBufferList` (this buffer vanished) has already cleared it.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A collapse or expand moves this screen between the two navigation controllers in
        // two steps, and between them it has no parent while the selection still names it —
        // this method's exact test for a back-out. Measured not to land there, but nothing
        // promises the ordering, so the split says when it's the one doing the moving.
        guard navigationController == nil, let split = owningSplit, !split.isRearranging else { return }
        let selected = split.selection
        guard selected == nil || selected?.id == buffer.key.id else { return }
        UserPreferences.standard.forgetLastBuffer()
        split.clearSelection()
    }

    deinit {
        // Timers hold this screen alive until they fire; a buffer swap replaces it, so without
        // this a `repeats: true` ticker would keep an off-screen controller (and its state
        // subscription) resident until someone stopped typing.
        typingTicker?.invalidate()
        typingIdleTimer?.invalidate()
        // Block-based observers aren't auto-removed the way the selector-based ones are.
        dateLabelObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Rebuild the nick highlighter when this buffer's coloring set changes — the channel's
    /// members (or the DM peer), minus our own nick, which a self-mention leaves in the body
    /// color rather than a palette color, matching the web.
    private func refreshHighlighter(_ state: ChatState) {
        let ownNick = buffer.networkId.flatMap { networks[$0]?.nick }?.lowercased()
        let candidates: [String]
        switch buffer.kind {
        case .channel: candidates = (state.members[buffer.key.id] ?? []).map(\.nick)
        case .dm: candidates = [buffer.target]
        // The peer, not the buffer name: `=bob` never appears in a line, bob does.
        case .dcc: candidates = [DccChat.peer(buffer.target)]
        default: candidates = []
        }
        let names = ownNick.map { own in candidates.filter { $0.lowercased() != own } } ?? candidates
        guard names != highlighterNicks else { return }
        highlighterNicks = names
        nickHighlighter = NickHighlighter(nicks: names)
    }

    /// What the title calls this buffer.
    private var displayName: String {
        buffer.displayName(networkName: buffer.networkId.flatMap { networks[$0]?.name })
    }

    /// What the composer shows that comes from state rather than from typing: the prompt and
    /// whether you're away (#135). Built from `Inputs` only once they've changed — see the
    /// subscription for why it's two steps.
    private struct ComposerChrome: Equatable {
        var nick: String?
        /// Ours alone, not the nicklist: `Member` carries `away`, and holding the list would let
        /// every away-notify flip in a busy channel through to the composer.
        var ownModes: [String]
        /// The network's PREFIX, which says what `ownModes` look like (lurker-ios#191).
        var prefix: [PrefixMode]?
        var dccSession: Bool?
        var away: AwayState?

        /// What the chrome is made from, as cheap to compare on every frame as it can be. The
        /// nicklist is held whole, unsearched, because comparing it is O(1) while its storage
        /// is unchanged and searching it is O(n) every time.
        struct Inputs: Equatable {
            var nick: String?
            var members: [Member]?
            var prefix: [PrefixMode]?
            var dccSession: Bool?
            var away: AwayState?

            init(_ state: ChatState, buffer: Buffer) {
                prefix = buffer.networkId.flatMap { state.networks[$0]?.modeSpec?.prefix }
                nick = ConversationBuild.ownNick(for: state, key: buffer.key)
                members = buffer.kind == .channel ? state.members[buffer.key.id] : nil
                dccSession = buffer.kind == .dcc ? state.dccChatSession(buffer.key) : nil
                // ⚠ Not `awayState(for:)`, which leaves out the server log on purpose: that's
                // about where a divider is noise. This is whether you're away, and you are in
                // every buffer on the network — the server log included, where `/back` is as
                // likely to be typed.
                away = buffer.networkId.flatMap { state.networks[$0]?.away }
            }
        }

        init(_ inputs: Inputs) {
            nick = inputs.nick
            ownModes = inputs.members?.member(named: inputs.nick ?? "")?.modes ?? []
            prefix = inputs.prefix
            dccSession = inputs.dccSession
            away = inputs.away
        }
    }

    private func applyComposerChrome(_ chrome: ComposerChrome) {
        composer.placeholder = Self.composerPlaceholder(chrome, buffer: buffer)
        composer.showAway(chrome.away)
    }

    /// What the empty field says: who you'll be speaking as — your nick on this network, with
    /// your rank in a channel (`> @amiantos`), the prompt irssi and WeeChat put beside their input
    /// line (#135). The title already names the conversation and the network, so the field
    /// doesn't repeat either; what it adds is the thing that changes under you, a `/nick` or a
    /// collision's `amiantos_`. The rank is shown whatever `look.nick.show_mode_prefix` says:
    /// that setting decorates other people's lines, and this is you. Before the network has
    /// told us a nick there's nothing true to say, so it says "Message". The system buffer is
    /// the app's own command console, so it invites one.
    ///
    /// A DCC chat isn't spoken over the network, so it names the chat instead — and when it has
    /// no session, the field is the one place always in view to say so before a line is typed
    /// into nothing. The web puts the same sentence in its status bar.
    private static func composerPlaceholder(_ chrome: ComposerChrome, buffer: Buffer) -> String {
        guard buffer.networkId != nil else { return "Type a command…" }
        if buffer.kind == .dcc {
            guard chrome.dccSession == false else { return "DCC Chat" }
            return "Not connected — /dcc chat \(DccChat.peer(buffer.target))"
        }
        guard let nick = chrome.nick, !nick.isEmpty else { return "Message" }
        // The network's own glyph (its PREFIX), the one your own lines and the nicklist show — the
        // prompt disagreeing with them about you would be the stranger mistake. Behind a `> `, the
        // shell's prompt mark, so the slab's lower row reads as the input and the name as who's at it
        // rather than as a line someone wrote. Only before the name: the other placeholders are
        // sentences ("Not connected — …"), which the mark would turn into someone's line. And only
        // in the placeholder: the cue is for the resting field, and typing replaces the whole thing.
        return promptMark + MemberPrefix.of(chrome.ownModes, prefix: chrome.prefix) + nick
    }

    /// The prompt mark before your name in the empty field. Visual punctuation: `ComposerBar` keeps
    /// it out of what VoiceOver says.
    static let promptMark = "> "

    /// Leave this screen when the buffer it is showing isn't open any more.
    ///
    /// `ChatState` drops buffer rows in four places, and all of them should take the reader
    /// off a buffer screen: `buffer-closed` (another device closed it), `removeBuffer` (this
    /// device did), `pruneToBurst` (a reconnect revealed a close we slept through), and
    /// `reset()` on sign-out — which is handled by SceneDelegate instead, see below.
    ///
    /// Absence alone is not the trigger, because absence is also the normal state early on:
    /// `state.buffer(for:)` synthesizes an empty row so a screen reached by *key* can exist
    /// before its `backlog` frame lands, and popping on that would bounce every cold launch
    /// back to the list. It takes one of the two proofs in the guard below.
    ///
    /// Returns true when `apply` should stop — which is broader than "it popped". It is also
    /// true when this screen is on its way out by some other route: a sign-out that
    /// SceneDelegate is already handling, or a pop already in flight. In every one of those
    /// cases the rest of `apply` would read `state.messages[key]`, find it empty, and repaint
    /// the screen blank on the way out, so the caller wants to stop regardless of who is
    /// doing the leaving.
    private func handleBufferDisappeared(_ state: ChatState) -> Bool {
        guard state.buffers[buffer.key.id] != nil else {
            // Not gone — MOVED. A rename keeps the buffer's id and changes its key, and the
            // id index still knows where it went. Follow it: swap the held copy, rebuild the
            // subscription (its predicate captured the old key by value — left alone, every
            // update for the renamed buffer would compare empty old-key slots and drop as a
            // duplicate), and let this apply pass carry on under the new name. The title
            // refreshes for free — `updateTitle` runs every apply and reads `buffer`.
            //
            // The other direction needs no code: a viewer sitting in the ABSORBED buffer of
            // a merge holds the same lowercased key the survivor now occupies, so its row
            // never disappears — the survivor's state simply arrives under it.
            if let id = buffer.bufferId, let newKey = state.keysById[id],
                let moved = state.buffers[newKey]
            {
                let previous = buffer.key
                buffer = moved
                sawBufferRow = true
                subscribeToState()
                // The split names its selection by key too, and everything it decides from
                // here compares against it — the back-out check below, which conversation a
                // collapse carries onto the stack, which row is marked. Left on the old key,
                // folding a Duo after a rename would drop the conversation you're reading.
                let split = (splitViewController as? BufferSplitViewController) ?? owningSplit
                split?.followRename(from: previous, to: moved.key)
                return false
            }
            // Two ways to know the buffer isn't coming:
            //
            //  - We held a row and it was taken away (a close, live or reconciled).
            //  - We never held one, but the roster is settled — so the server has now
            //    listed everything it has and this key wasn't in it (§4.3, lurker #635).
            //
            // The second is the whole point of `backlog-complete`, and without it this
            // screen still spins forever on exactly the case commit 2 is about: arriving
            // BY KEY (launch restore, notification tap) at a buffer that was closed while
            // the phone was away. `sawBufferRow` never becomes true there, because the row
            // never existed on this run.
            // ⚠⚠ A SERVER LOG's absence is not evidence of a close. It can't be closed —
            // the row's menu and the server both refuse — so a missing row means "no row
            // yet", which the buffer list now makes reachable: it offers a network's log
            // whether or not one has arrived. Without this exemption, opening that row popped
            // straight back to the list, because `sawBufferRow` is false and the roster is
            // settled. Its row landing later fills the screen in on the ordinary path.
            //
            // Still gated on the NETWORK existing: deleting a network really does take its
            // log with it, and a reader sitting on the log of a network that is gone should
            // be shown the door like anyone else.
            if buffer.kind == .server, let networkId = buffer.networkId,
               state.networks[networkId] != nil {
                return false
            }
            guard sawBufferRow || state.rosterSettled else { return false }
            // Sign-out empties `buffers` too, via `store.reset()`. Leave that case entirely
            // to SceneDelegate, which swaps the whole stack for the login screen — popping
            // here as well would run two stack transitions at once. `logout()` sets
            // `sessionSubject.value` synchronously *before* the state sink is delivered on
            // main, so this reads the new session, not the stale one.
            guard viewModel.session == .loggedIn else { return true }
            // Already on the way out (a pop in flight, or the list is showing) — don't
            // stack a second one.
            guard navigationController?.topViewController === self else { return true }
            // Sheets are presented by the navigation controller, so popping this screen
            // doesn't take them with it — a nick list or buffer-info sheet would be left
            // stranded over the buffer list, still bound to a buffer that no longer exists.
            // (This is what `showMemberList`'s "nothing replaces this screen" reasoning
            // assumed couldn't happen; it can now.) Same guard SceneDelegate uses.
            navigationController?.dismiss(animated: false)
            // The split handles both layouts: collapsed it pops to the list, side by side it
            // clears the selection, which drops the column to the system buffer and un-marks
            // the row that just vanished.
            (splitViewController as? BufferSplitViewController)?.showBufferList()
            return true
        }
        sawBufferRow = true
        // Learn the id the moment the row states one. The held copy is often born
        // without it — launch restore and notification taps SYNTHESIZE a buffer
        // from its key before any id-carrying frame has arrived — and the follow
        // above can only chase an id it holds.
        if buffer.bufferId == nil { buffer.bufferId = state.buffers[buffer.key.id]?.bufferId }
        return false
    }

    private func apply(_ state: ChatState) {
        if handleBufferDisappeared(state) { return }
        networks = state.networks
        refreshHighlighter(state)
        hydrateIfNeeded(state)
        frameSeq += 1
        let frame = ConversationScroll.Frame(state, key: buffer.key)
        lastFrame = frame
        // Every frame, in order: the machine watches for the replies it's waiting on, asks for
        // the fetches a jump or a re-attach needs, and latches the read boundary — before the
        // mark below, so the value latched is the server's and never our own mark
        // (`ConversationScroll.onFrame`). A live line moves the boundary to the tail only while
        // the screen is being SEEN: the scene in the foreground and active, and no sheet over
        // the conversation (`presentedViewController` answers for the ancestors too). Stricter
        // than the mark below's `view.window != nil`, which stays true while the phone is locked
        // with the socket alive: the pointer may move for those lines, the divider waits.
        let reading = view.window?.windowScene?.activationState == .foregroundActive
            && presentedViewController == nil
        let step = scroll.onFrame(frame, seq: frameSeq, reading: reading)
        if let anchor = step.loadAround { viewModel.loadAround(buffer.key, anchorId: anchor) }
        if step.loadLatest { viewModel.loadLatest(buffer.key) }
        // A reply being written to a line that was just deleted (lurker#1013) can go nowhere now.
        // The draft's words stay, the `alice: ` Reply put there included; only the reply link goes
        // — the web's rule. Not `cancelReply()`, which is the ✕ and takes the address back out.
        if let reply = pendingReply, state.redactions[reply.messageId] != nil { pendingReply = nil }

        let oldLastId = messages.last(where: { $0.id != 0 })?.id
        let wasNearBottom = followsTail
        let oldContentHeight = tableView.contentSize.height
        // Remember the line at the top of the viewport and exactly where it sits, *before*
        // the rows change under us. If this turns out to be a history prepend, we put that
        // same line back in the same place — which pins scroll position precisely, where the
        // old "shift by the content-height delta" could only approximate it (off-screen rows
        // self-size from an estimate, and consolidation can reshape the run at the boundary).
        // Captured against the rows the table is still showing, so before the build below.
        let landing = scroll.landingPending
        let anchors = landing ? [] : visibleAnchors()
        let rowsStep = buildRows(from: state, wasNearBottom: wasNearBottom)
        let newLastId = current?.visible.last(where: { $0.id != 0 })?.id
        // The density keys and the avatar column reshape every row (lurker#1186, lurker#1203).
        if settings != current?.settings { measuredHeights.removeAll() }
        settings = current?.settings ?? Settings()
        speakers = current?.speakers ?? SpeakerMap()
        refreshAvatarSpec(state)
        rosterSettled = state.rosterSettled
        modePrefixes = Self.modePrefixes(for: state, buffer: buffer)
        updateTitle(state)
        // A strip left open across new traffic re-ranks live: whoever just spoke is now
        // the most recent speaker, and a leaver stops being offered.
        updateSuggestions()
        surface(state.error)
        // Connection trouble spelled out (#19) — the loud counterpart to the subtitle —
        // and, behind an empty list, whether we're still loading or genuinely have nothing.
        connectionBanner.update(ConnectionBannerState.of(reachable: state.reachable, connection: state.connection))
        // New traffic arrived while we're on screen → keep it marked read. Never before the
        // boundary is latched (`ConversationScroll.marksRead`). Offline the kit sends nothing
        // and records nothing (sweep L23); coming back online is a state change, so this runs
        // again then.
        if view.window != nil, scroll.marksRead { viewModel.markRead(buffer.key) }

        if landing {
            // A landing is pending — an initial open, a jump to an anchor (#42), or a re-attach
            // to the tail. Don't auto-scroll here; `landIfNeeded` does the placement once the
            // rows and a height exist.
            trace("apply: reload under a pending landing")
            tableView.reloadData()
        } else if rowsStep.follow {
            tableView.reloadData()
            scrollToBottom()
        } else {
            // Anywhere but the live bottom — up in history, or reading forward through a
            // detached slice — whatever changed (older pages prepended, newer pages appended,
            // live traffic appended, a run re-consolidated), the line being read goes back
            // exactly where it was: a bare reload re-estimates off-screen row heights and
            // shoves the viewport around, and that shove — on *appends*, not just prepends —
            // is what made the list lurch mid-read.
            //
            // In the flipped table it is the START that shoves — newer rows land under the
            // offset, and rows vanishing at the newest end pull it the other way — while an
            // older page lands at the far end and moves nothing. So the height-delta fallback
            // is for a start that changed: the newest held id moved, either way. Not for a
            // prepend or a far-end shrink, where the offset is already correct.
            let startChanged = oldLastId != newLastId
            trace("apply: hold startChanged=\(startChanged) anchors=\(anchors.count)")
            UIView.performWithoutAnimation {
                tableView.reloadData()
                tableView.layoutIfNeeded()
                // The reader's line back exactly (`restorePosition`), or approximated when none
                // of the captured anchors survived.
                if !restorePosition(anchoredTo: anchors), startChanged {
                    tableView.contentOffset.y += tableView.contentSize.height - oldContentHeight
                }
                clampToContent()
            }
        }
        // Below the reload, and forcing a layout, because the question it asks is about
        // MEASURED content: whether what we just drew fills the viewport. The two branches
        // above that don't already lay out synchronously would otherwise leave `contentSize`
        // reporting the previous pass's rows.
        tableView.layoutIfNeeded()
        // Keyed off the BUILT rows, not the raw messages — `hasMessages` means "any
        // renderable line is already on screen", and since the `none` event tier (#666)
        // those two can disagree. A quiet channel whose only stored rows are joins and mode
        // changes has messages but builds to nothing; reading the raw list there reports
        // content, suppresses the placeholder, and leaves the reader on a completely blank
        // screen with no empty-state and no spinner.
        //
        // The top-up runs first and reports whether it asked for more, so a window filtered
        // down to nothing says "Loading messages…" rather than claiming the buffer is empty
        // while a page is on its way to prove otherwise.
        let toppingUp = topUpIfUnscrollable()
        updatePlaceholder(
            hasMessages: !rows.isEmpty,
            known: state.buffers[buffer.key.id],
            forceLoading: toppingUp
        )
        // After the landing, not before: the first apply reaches here with the offset
        // still at the top, and the pill would flash in for the frame before
        // `landIfNeeded` parks the buffer at its newest message.
        landIfNeeded()
        applyLayout()
        refreshOlderSpinner()
    }

    /// Build the rows for `state` under the machine's options and hand them to it, until it
    /// is happy with what they were built under — the `/clear` reveal (or its retirement)
    /// changes the options from inside `onRows`, and rows built before that are stale. Twice
    /// at most: the reveal flips once. Installs the build as what's on screen.
    @discardableResult
    private func buildRows(from state: ChatState, wasNearBottom: Bool) -> ConversationScroll.RowsStep {
        var built = ConversationBuild.make(
            state: state, key: buffer.key, kind: buffer.kind, options: scroll.options, seq: frameSeq
        )
        var step = scroll.onRows(built, wasNearBottom: wasNearBottom)
        if step.optionsChanged {
            built = ConversationBuild.make(
                state: state, key: buffer.key, kind: buffer.kind, options: scroll.options, seq: frameSeq
            )
            step = scroll.onRows(built, wasNearBottom: wasNearBottom)
        }
        current = built
        messages = built.visible
        rows = built.rows
        return step
    }

    /// Rebuild from the last frame under the machine's CURRENT options — for the steps that
    /// change them outside a frame (a jump's exemption, jump-to-latest putting a `/clear`
    /// back). A landing judges its build by its options, so one made under old ones would
    /// only ever make it wait for the next unrelated frame.
    private func rebuildRowsIfOptionsChanged() {
        guard current?.options != scroll.options else { return }
        // The reader's line stays put across the reload, as it does in `apply`: a jump that
        // can't land yet (its slice in flight, or no socket to ask over) must not shove the
        // viewport in the meantime.
        let anchors = visibleAnchors()
        buildRows(from: viewModel.state, wasNearBottom: isNearBottom)
        UIView.performWithoutAnimation {
            tableView.reloadData()
            tableView.layoutIfNeeded()
            restorePosition(anchoredTo: anchors)
            clampToContent()
        }
    }


    /// Layout passes this turn of the run loop. A pass that invalidates its own view runs again
    /// before the loop turns, so a feedback loop sends this climbing; the explicit
    /// `layoutIfNeeded` calls on this screen add a pass each, which is why the line is written
    /// at a count no burst of them reaches, and why the stop is left to UIKit's own detector
    /// (`HangDiagnostics`), which counts one view and is calibrated for it.
    private var layoutPassesThisTurn = 0
    /// Passes in one turn that earn a line, and every multiple after: the watchdog's report of
    /// the hang names nothing of ours, and UIKit's stop names views but no numbers.
    private static let layoutPassesLogged = 50

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        countLayoutPass()
        // The composer's height is only real after layout, so its reservation is set here —
        // every pass, which also catches rotation and Dynamic Type. Setting a scroll view's
        // contentInset doesn't invalidate this view's layout, so there's no feedback loop.
        updateInsets()
        // Extend the interactive-dismiss zone up past the composer: the drag should engage
        // when the finger reaches the *bar*, the way Messages' does, not only once it
        // touches the keyboard itself. Recomputed here because the bar grows with its text.
        view.keyboardLayoutGuide.keyboardDismissPadding = composer.bounds.height + Self.keyboardGap
        // The other half of the landing: this is where an already-hydrated buffer finally gets
        // a height to scroll within.
        landIfNeeded()
        // And the other half of the top-up, for the same reason: "does the content fill the
        // viewport" is unanswerable until there is a viewport, and a buffer whose first apply
        // beat layout would otherwise sit thinned-out and unscrollable with nothing scheduled
        // to notice. Also covers the viewport *growing* later — a rotation, or the keyboard
        // going away. Free when there's nothing to do: `loadOlder` no-ops without
        // `hasMoreOlder`, and once the content overflows this stops asking.
        topUpIfUnscrollable()
    }

    /// The reset is queued on the first pass of a turn and runs when the loop next turns —
    /// which a feedback loop never lets happen, so the count climbs. The line it writes is
    /// the geometry the loop is fighting over, which the crash report can't carry; it goes to
    /// the diagnostics folder, so it survives the stop and ships with the rest.
    private func countLayoutPass() {
        layoutPassesThisTurn += 1
        if layoutPassesThisTurn == 1 {
            DispatchQueue.main.async { [weak self] in self?.layoutPassesThisTurn = 0 }
        }
        guard layoutPassesThisTurn >= Self.layoutPassesLogged,
              layoutPassesThisTurn % Self.layoutPassesLogged == 0
        else { return }
        let geometry = "passes=\(layoutPassesThisTurn) view=\(view.bounds.size) safe=\(view.safeAreaInsets)"
            + " composer=\(composer.frame) keyboard=\(keyboardOverlap) inset=\(tableView.contentInset)"
            + " offset=\(tableView.contentOffset.y) content=\(tableView.contentSize.height)"
            + " rows=\(rows.count) window=\(view.window != nil) tracking=\(tableView.isTracking)"
        NSLog("[hang] layout loop on the conversation: %@", geometry)
        HangDiagnostics.shared.note("conversation layout loop \(geometry)")
        trace("layout loop \(geometry)")
    }

    /// The landing. Asks the machine what's pending against the build on screen and performs
    /// it: parking the tail, or a jump's convergence. A jump needs a viewport to scroll within,
    /// which can arrive after the rows do — so both `apply` and `viewDidLayoutSubviews` ask.
    ///
    /// The tail landing used to be the hard part: a top-anchored table parks its last row
    /// against estimated heights and pre-window insets, and held the landing open over several
    /// passes until a fresh one found it still parked. The flipped table's tail is offset zero,
    /// so it lands in one pass and only the insets have to keep it there (`updateInsets`).
    private func landIfNeeded() {
        guard let current, view.window != nil, tableView.bounds.height > 0 else { return }
        switch scroll.landing(current) {
        case .idle, .wait:
            return
        case .converge(let jump):
            converging = jump
            convergePass = 0
            converge(jump)
        case .atTail:
            // Exact in one pass: the flipped table's offset zero IS the newest row's bottom edge,
            // whatever the row heights turn out to be. The insets that arrive later keep it
            // there (`updateInsets`).
            scrollToBottom()
            trace("tail landed")
            settleTailLanding()
        }
    }

    /// The tail landing is over: tell the machine, and ask it about the layout it was holding
    /// off on — paging a short buffer whose top is in reach, and the pills — rather than waiting
    /// for the next tick, which a reader who never scrolls never makes.
    private func settleTailLanding() {
        scroll.landedAtTail()
        applyLayout()
    }

    /// Scroll the jump's target to the middle of the viewport (clamped near an edge — a recent
    /// target with little below it lands lower than centre, as centred as it can be),
    /// re-checking over a couple of runloops.
    ///
    /// It re-resolves the row by message *id* every pass rather than caching an index, so a
    /// row rebuild between passes (a live message, a read-state update) can't slide the scroll
    /// onto the wrong message; and the jump stays *pending* in the machine until the last pass,
    /// so an intervening `apply` reloads without stealing the scroll to the bottom. Off-screen
    /// rows self-size from an estimate, so a lone scroll can land approximately — a couple of
    /// passes correct as real heights render — then it flashes and releases the jump.
    private func converge(_ jump: ConversationScroll.Jump) {
        guard scroll.isCurrent(jump), let current else { return } // superseded / torn down
        guard let index = scroll.jumpTargetRow(current) else { return finishConverge(jump, interrupted: false) }
        rideStartedAt = nil
        tableView.scrollToRow(at: tableIndex(for: index), at: .middle, animated: false)
        convergePass += 1
        trace("converge pass \(convergePass) row=\(index) offset=\(Int(tableView.contentOffset.y))")
        guard convergePass < Self.jumpConvergePasses else { return finishConverge(jump, interrupted: false) }
        DispatchQueue.main.async { [weak self] in self?.converge(jump) }
    }

    /// Release the jump and pulse the landed-on row — the same row `converge` targeted (the
    /// first unread for a jump-to-unread, else the anchor), resolved once more through the
    /// machine before its state is cleared. A vanished target lands at the bottom; a drag mid-
    /// convergence leaves the reader where they are.
    private func finishConverge(_ jump: ConversationScroll.Jump, interrupted: Bool) {
        guard let current else { return }
        if converging === jump { converging = nil }
        switch scroll.finishJump(jump, current: current, interrupted: interrupted) {
        case .flash(let row):
            flashRow(rows[row].anchorId.map(FlashTarget.message) ?? .row(row))
        case .atTail:
            landIfNeeded()
        case .release:
            break
        }
        // The banner and the pill answer to the jump having released — the divider the jump
        // landed beside is seen now, or the reader is up in history on purpose.
        applyLayout()
    }

    /// A jump the machine just took: rows under its exemption, its fetch (if the message isn't
    /// held) and its landing (if it is). Asked of the last frame the screen processed, never a
    /// fresh read of the store: the reply is recognised against the frame after it.
    private func startJump() {
        rebuildRowsIfOptionsChanged()
        if let frame = lastFrame, let anchor = scroll.requestAround(frame) {
            viewModel.loadAround(buffer.key, anchorId: anchor)
        }
        landIfNeeded()
        // Down now rather than when the target lands: the `around` fetch can take a moment and
        // the tap has to be acknowledged. The pending jump is what keeps the banner down until
        // the jump releases.
        applyLayout()
    }


    /// A warm pulse behind the row, fading out — the "here it is" after a jump. The wash reuses
    /// the highlight color and fades to clear (these cells never carry a fill).
    ///
    /// `cellForRow` is nil for a row that hasn't rendered yet, which is exactly the frame after
    /// a jump scroll — so retry across a couple of runloops rather than silently skipping the
    /// glow (the bug where a jump landed with no pulse).
    /// What a flash is aimed at: a message (re-resolved to its row on every try, since a live
    /// line arriving between tries shifts every table index in the flipped table), or a row
    /// that carries no id.
    private enum FlashTarget {
        case message(Int)
        case row(Int)
    }

    private func flashRow(_ target: FlashTarget, retries: Int = 3) {
        let row: Int?
        switch target {
        case .message(let id): row = current?.rowIndex(containing: id)
        case .row(let index): row = rows.indices.contains(index) ? index : nil
        }
        guard let row else { return }
        let path = tableIndex(for: row)
        trace("flash row=\(row) cell=\(tableView.cellForRow(at: path) != nil) offset=\(Int(tableView.contentOffset.y))")
        guard let cell = tableView.cellForRow(at: path) else {
            guard retries > 0 else { return }
            DispatchQueue.main.async { [weak self] in self?.flashRow(target, retries: retries - 1) }
            return
        }
        cell.contentView.backgroundColor = Palette.highlightBubble
        UIView.animate(withDuration: 1.2, delay: 0.5, options: [.curveEaseOut]) {
            cell.contentView.backgroundColor = .clear
        }
    }

    /// Pull the offset back inside the content.
    ///
    /// A scroll view will hold an offset past the end of its content indefinitely and only
    /// clamps it once a touch starts a scroll — so an offset put there by arithmetic reads
    /// as an empty buffer that snaps into place the moment you poke it. Anything that moves
    /// the offset by computing it, rather than by asking the table to scroll somewhere, has
    /// to land back in range itself.
    private func clampToContent() {
        // Any write to the offset stops the pill's ride where it stands and nothing settles it
        // (see `rideStartedAt`), so mid-ride the clamp finishes the trip instead.
        if ridingToLatest { return scrollToBottom() }
        let insets = tableView.adjustedContentInset
        let minY = -insets.top
        let maxY = max(minY, tableView.contentSize.height + insets.bottom - tableView.bounds.height)
        // Both ends: in the flipped table the start is where arithmetic overshoots when rows
        // vanish at the newest end, and an offset past it is a blank band under the composer.
        tableView.contentOffset.y = min(max(tableView.contentOffset.y, minY), maxY)
    }

    /// Ask for history once the socket is up.
    ///
    /// Channel and DM buffers arrive as shells (`events: []`) and aren't read until the
    /// client asks. This screen is also the *launch* screen, so it can exist before there's a
    /// socket to ask over — that's the case this covers.
    ///
    /// Asks with `{type:'history', mode:'latest'}`, not `open-buffer`. Both answer with the
    /// buffer's newest slice, but `open-buffer` is a WRITE: it reopens a closed row and now
    /// announces that to every one of the user's devices. Hydrating through it meant merely
    /// *opening a screen* reopened a buffer everywhere — and, since the server's
    /// paused-account gate correctly classes writes as writes, meant a paused account could
    /// never read its own history at all: `account paused`, then this screen on
    /// "Loading messages…" forever.
    ///
    /// The system buffer and `:server:` logs are excluded (`BufferKind.hydratesOnDemand`)
    /// because they already ship their real backlog in the burst — there is no shell to fill.
    private func hydrateIfNeeded(_ state: ChatState) {
        guard buffer.kind.hydratesOnDemand else { return }
        // A pending jump hydrates via an `around` slice centered on the target (see
        // `ConversationScroll.requestAround`), not the latest backlog — asking for both would
        // double-fetch and the latest slice would fight the jump. Once the around slice lands
        // the buffer reads hydrated, so this stays a no-op afterwards.
        guard !scroll.jumpPending else { return }
        guard state.connection == .connected else {
            // A reconnect resyncs buffers as shells, so ask again on the next one. Kept as
            // a fast path only — it fires when a drop is actually reported, which it isn't
            // when a close arrives after the socket was already replaced. The burst check
            // below is the one that always fires.
            hydrateRequestedAtGeneration = nil
            return
        }
        // The row went away, so whatever we asked for is void — re-arm.
        //
        // The request used to clear ONLY on disconnect, which assumed the row could
        // never vanish underneath a live socket. Roster reconciliation broke that: a
        // burst that doesn't name this buffer drops the row and its messages, and
        // anything that re-materializes it — a live event, a later frame — brings it
        // back as an unhydrated shell. With the flag still latched, this would decline
        // to ask ever again over that connection, and the screen sat on "Loading
        // messages…" permanently *without* popping, because by then a row exists again.
        //
        // Keyed on the row being ABSENT rather than merely unhydrated: unhydrated is
        // also the normal state between sending the hydrate and its reply landing, and
        // re-arming there would fire a fresh request on every state update until it did.
        // The absence is reliably observed — the sink's dedupe compares `buffers[key]`,
        // so nil↔shell always gets delivered.
        if state.buffers[buffer.key.id] == nil { hydrateRequestedAtGeneration = nil }
        // A row PRESENT but newly un-hydrated is the other void: a rename-merge wiped the
        // slice (the survivor's history interleaved server-side, so the reduce de-hydrates
        // rather than guess — see `bufferRenamed`). Keyed on the hydrated→unhydrated
        // TRANSITION, not on the unhydrated state: unhydrated is also the normal window
        // between sending the hydrate and its reply, and re-arming there would fire a fresh
        // request on every state update until the reply landed. Catches both seats of a
        // merge — the follower lands on the de-hydrated survivor, and a viewer sitting in
        // the ABSORBED buffer watches the same key flip under them without any rekey.
        if let known = state.buffers[buffer.key.id] {
            if known.hydrated {
                sawHydrated = true
            } else if sawHydrated {
                sawHydrated = false
                hydrateRequestedAtGeneration = nil
            }
        }
        // A new burst voids a request made during the previous one.
        //
        // The socket can die and be replaced with `connection` never leaving `.connected`
        // (`handleClose` drops a close that lands after the replacement, so a stale close
        // can't clobber a live socket). A request written to the dying socket is lost with
        // no state change to notice, so the `notConnected` reset above never fires and
        // this screen waits forever for a reply that cannot arrive. Observed exactly that
        // way: `-> open-buffer` (the hydrate request of the day), socket shutdown one line
        // later, then a second burst, and
        // `conn=connected` throughout.
        //
        // The burst is the reliable signal — a reconnect always produces one, and it means
        // the server is re-sending everything, which is precisely when anything asked over
        // the old socket becomes void.
        if let asked = hydrateRequestedAtGeneration, asked != state.burstGeneration {
            hydrateRequestedAtGeneration = nil
        }
        guard hydrateRequestedAtGeneration == nil,
              let known = state.buffers[buffer.key.id],
              !known.hydrated
        else { return }
        hydrateRequestedAtGeneration = state.burstGeneration
        // `known.key`, not `buffer.key`: this screen's key can carry a casing the server
        // doesn't store. `state.buffers` is keyed on `BufferKey.id`, which lowercases, so the
        // guard above matches a canonically-cased row even when our own target differs — the
        // join flow synthesizes a screen from the TYPED name before any row exists, and the
        // row then arrives with the network's casing (`#idlerpg` typed, `#idleRPG` stored).
        // The server folds this too, but only a client that never had a stale key is actually
        // safe against an older one.
        viewModel.hydrate(known.key)
    }


    /// The placeholder currently installed, so a fresh `apply` on every live message
    /// doesn't rebuild the same `StateView` and reassign `backgroundView` unchanged.
    private var shownPlaceholder: BufferPlaceholder?

    /// Show a loading spinner or an empty-state placeholder behind an empty message list,
    /// or nothing when there are messages. Set as the table's `backgroundView`, so it sits
    /// behind the cells and the table hides it the instant there's a row to draw.
    /// Pull older history when what's loaded doesn't fill the screen but more exists.
    ///
    /// Paging is driven by scrolling, and a table whose content fits inside its viewport cannot
    /// scroll — so a window the filters have thinned out is a dead end: nothing can fire
    /// `loadOlder`, and it stays that way for the life of the screen even though the server has
    /// plenty more. An ignored sender who dominates a channel reaches this easily; so does the
    /// `.none` tier in a channel whose recent traffic is all joins, and so does `.smart` (#63),
    /// which is the worse case of the two — `.none` at least has a page unit the server can
    /// count in (`HistoryCountBy.chat`), while nothing lets a server size a page for a filter
    /// that turns on who spoke recently.
    ///
    /// So the filters that can thin the view have to re-arm paging themselves, exactly as
    /// `FeedPaging.settle` does for the history feeds. `loadOlder` is guarded
    /// against re-entry and reads the RAW store list for its cursor, so calling it here is
    /// safe and correctly paged however little of that list is visible.
    ///
    /// **Measured, not counted.** The condition is "the reader cannot scroll", and an empty row
    /// list is only the extreme case of it: three surviving lines in a full-height viewport are
    /// just as stuck, and were left stuck by the `rows.isEmpty` test this replaces. Requires a
    /// laid-out table — see the call site.
    ///
    /// Gated on the raw list being non-empty: with genuinely nothing loaded this is an
    /// un-hydrated buffer, which `hydrateIfNeeded` owns. Returns whether a page was requested,
    /// so the caller can show the spinner instead of an empty state while it lands.
    ///
    /// Reads the store directly rather than taking a snapshot, because its other caller is a
    /// layout pass with no state in hand. Reading the newest is the right answer either way:
    /// this decides whether to make a REQUEST, and a request is judged against what the server
    /// has told us most recently, not against the frame that happened to trigger a redraw.
    @discardableResult
    private func topUpIfUnscrollable() -> Bool {
        guard !canScroll, let current,
              scroll.wantsTopUp(current, online: ConversationScroll.mayWrite(viewModel.state))
        else { return false }
        // Report what `loadOlder` actually did, not what we asked it to. It refuses to page
        // past a `/clear` boundary (#121), and claiming a page was on its way would pin
        // "Loading messages…" over a buffer where nothing is coming.
        return viewModel.loadOlder(buffer.key, showingClearedHistory: scroll.options.showsClearedHistory)
    }

    /// Whether the table has more content than viewport to show it in — i.e. whether a scroll,
    /// and so the paging it drives, is possible at all. Insets count: the composer and the
    /// navigation bar eat into the height a row can occupy, so the scrollable region is what's
    /// left between them, which is exactly what `adjustedContentInset` describes.
    private var canScroll: Bool {
        let visible = tableView.bounds.height
            - tableView.adjustedContentInset.top - tableView.adjustedContentInset.bottom
        // No height yet — the first apply can precede layout. Fall back to the row count, which
        // is the case this test grew out of: an empty list is unscrollable at any height, and
        // anything finer is a question only a laid-out table can answer. `viewDidLayoutSubviews`
        // asks it again the moment there IS a height.
        guard visible > 0 else { return !rows.isEmpty }
        return tableView.contentSize.height > visible
    }

    private func updatePlaceholder(hasMessages: Bool, known: Buffer?, forceLoading: Bool = false) {
        let placeholder = forceLoading ? .loading : BufferPlaceholder.of(
            hasMessages: hasMessages,
            hydrated: known?.hydrated ?? false,
            hydratesOnDemand: buffer.kind.hydratesOnDemand,
            bufferExists: known != nil,
            // The snapshot's, not `viewModel.state`'s: `known` above comes from the state
            // this pass is rendering, and reading one field a frame ahead of the rest is how
            // a settled buffer flaps back to "Loading messages…" for a frame.
            rosterSettled: rosterSettled
        )
        guard placeholder != shownPlaceholder else { return }
        shownPlaceholder = placeholder
        switch placeholder {
        case .none:
            tableView.backgroundView = nil
        case .loading:
            placeholderView.configure(.init(title: "Loading messages…", isLoading: true))
            tableView.backgroundView = placeholderView
        case .empty:
            placeholderView.configure(emptyStateModel)
            tableView.backgroundView = placeholderView
        }
    }

    /// The empty-state copy, per buffer kind — a just-joined channel and a fresh DM are
    /// different invitations, and the system/server buffers aren't conversations at all.
    private var emptyStateModel: StateView.Model {
        switch buffer.kind {
        case .channel:
            return .init(symbol: "text.bubble", title: "No messages yet",
                         subtitle: "Messages in \(buffer.target) will show up here.")
        case .dm:
            return .init(symbol: "text.bubble", title: "No messages yet",
                         subtitle: "Say hello to \(buffer.target).")
        case .dcc:
            return .init(symbol: "text.bubble", title: "No messages yet",
                         subtitle: "A direct chat with \(DccChat.peer(buffer.target)).")
        case .server:
            return .init(symbol: "server.rack", title: "Nothing from the server yet")
        case .system:
            return .init(symbol: "sparkles", title: "Welcome to Lurker",
                         subtitle: "Run /commands to see what you can do.")
        }
    }

    /// The title, and the status in the subtitle under it.
    ///
    /// Runs on every apply, which is also what keeps it right across a rename (`buffer` is
    /// swapped under it) and when a network's name arrives after the network did (#136) — and
    /// on its own when a DM peer's presence moves (see `subscribeToState`).
    private func updateTitle(_ state: ChatState) {
        let status = buffer.kind == .dcc
            // A DCC chat's light is its own session, never the network's (lurker#270) — see
            // `ofDccChat`.
            ? StatusLight.ofDccChat(
                reachable: state.reachable,
                connection: state.connection,
                live: state.dccChatSession(buffer.key)
            )
            : StatusLight.of(
                reachable: state.reachable,
                connection: state.connection,
                network: buffer.networkId.flatMap { state.networks[$0]?.state }
            )
        // Exploration: no title in the nav bar — where you are and how the connection is doing
        // sit in the composer's status row instead, and the top of the screen goes back to the
        // conversation.
        if navigationItem.title != nil { navigationItem.title = nil }
        if navigationItem.subtitle != nil { navigationItem.subtitle = nil }
        let peer = Self.titlePeer(for: state, buffer: buffer)
        let connection: String? = switch status {
        case .good: nil
        case .warn: "(Connecting…)"
        case .bad: "(Offline)"
        }
        // A DM peer's presence, only when it's news — "Online" is the expected case.
        let presence: String? = switch peer {
        case .away?: "Away"
        case .offline?: "Offline"
        case .online?, .unknown?, nil: nil
        }
        composer.showLocation(ComposerBar.Location(
            name: statusLocation,
            connection: connection,
            detail: status == .good ? presence : nil
        ))
    }

    /// "#lurker" — the network is left off for room; just the network for a server buffer.
    private var statusLocation: String {
        switch buffer.kind {
        case .channel, .dm: return buffer.target
        case .dcc: return "DCC/" + buffer.target
        case .server, .system: return displayName
        }
    }

    /// A DM's peer presence for the subtitle (#55): whether the person is there, which the
    /// network's own state can't say. `rowPresence`, the buffer list's reading, so the title
    /// and the DM's row never disagree — and it waits out a reconnect the same way.
    private static func titlePeer(for state: ChatState, buffer: Buffer) -> FriendPresence? {
        guard buffer.kind == .dm, let networkId = buffer.networkId else { return nil }
        return state.rowPresence(networkId: networkId, nick: buffer.target)
    }

    /// The channel-mode glyph for each current member, keyed by lowercased nick.
    ///
    /// Empty — and free — unless `look.nick.show_mode_prefix` is on, and only for channels: a
    /// DM has no modes, and the server buffer has no members. Members only, deliberately:
    /// backlog from someone who has since left gets no glyph rather than a guessed one, which
    /// is what the web does. A member holding no modes is left out entirely, so the lookup
    /// falls through to "" for them too.
    private static func modePrefixes(for state: ChatState, buffer: Buffer) -> [String: MemberPrefix.Mark] {
        guard buffer.kind == .channel,
              state.settings.bool("look.nick.show_mode_prefix", default: false)
        else { return [:] }
        // The network's own PREFIX: its symbols, its ranks (lurker-ios#191).
        let prefix = buffer.networkId.flatMap { state.networks[$0]?.modeSpec?.prefix }
        var prefixes: [String: MemberPrefix.Mark] = [:]
        for member in state.members[buffer.key.id] ?? [] {
            if let mark = MemberPrefix.mark(member.modes, prefix: prefix) { prefixes[member.nick.lowercased()] = mark }
        }
        return prefixes
    }

    /// Our own nick on this buffer's network, or nil where there isn't one — the system buffer
    /// belongs to no network. Held on `Network`, so it follows a `/nick` without this screen
    /// having to watch for the event.

    // MARK: - Scroll anchoring across a history prepend

    /// The line at the top of the viewport and how far its top sits from the viewport's
    /// top edge, captured from the *current* layout. Restoring both after a reload pins the
    /// reading position, whatever the rows above re-estimate or re-consolidate to.
    /// Every anchorable visible row and where it sits, top-down — the first entry is the line
    /// being read, the rest are fallbacks.
    ///
    /// It returns a list rather than just the top row because the anchor can be one of the
    /// rows that just went away. A history prepend can only *add* above the viewport, but an
    /// ignore rule arriving from another device removes rows anywhere in the loaded window,
    /// the anchor included — and with no anchor and no prepend the old code adjusted nothing
    /// while the content above the viewport shrank, silently relocating the reader into a
    /// different part of the conversation. Restoring against the first row that survived
    /// keeps them where they were, and the second-choice row is usually inches from the first.
    private func visibleAnchors() -> [(id: Int, offset: CGFloat)] {
        // In the flipped table the content's start is the screen's bottom: this edge is where
        // the composer covers the rows, and the line being read is the one with the LARGEST y.
        let coveredEdge = tableView.contentOffset.y + tableView.adjustedContentInset.top
        let barEdge = tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom
        guard let visible = tableView.indexPathsForVisibleRows?.sorted(by: >) else { return [] }
        var anchors: [(id: Int, offset: CGFloat)] = []
        for indexPath in visible {
            let row = logicalRow(for: indexPath)
            guard rows.indices.contains(row), let id = rows[row].anchorId else { continue }
            let frame = tableView.rectForRow(at: indexPath)
            // Rows behind the composer or the bar aren't being read and make poor anchors —
            // the first one still showing is the line the reader is on. Its VISUAL top is the
            // frame's far edge; anchoring the near one would let a row that grows (a preview
            // landing) push its first line up behind the bar.
            guard frame.maxY > coveredEdge, frame.minY < barEdge else { continue }
            anchors.append((id, frame.maxY - tableView.contentOffset.y))
        }
        return anchors
    }

    /// Put the reader's line back where it was, using the first of `anchors` that still has a
    /// row. Answers whether one did — a caller with a fallback (see `apply`'s height delta) needs
    /// to know that none survived, rather than being told the position is fine when nothing moved.
    ///
    /// ⚠ The table must already have laid out: this reads `rectForRow`, which describes the rows
    /// the last layout pass measured, not the ones just handed to `reloadRows`.
    @discardableResult
    private func restorePosition(anchoredTo anchors: [(id: Int, offset: CGFloat)]) -> Bool {
        // The first captured line that still has a row — see `visibleAnchors`.
        let survivor = anchors.lazy
            .compactMap { anchor in
                self.current?.rowIndex(containing: anchor.id).map { ($0, anchor.offset) }
            }
            .first
        // The reader's line is being placed, here or by the caller's fallback: not a ride.
        rideStartedAt = nil
        guard let (index, offset) = survivor else {
            trace("restore: no anchor survived of \(anchors.count)")
            return false
        }
        let before = tableView.contentOffset.y
        tableView.contentOffset.y = tableView.rectForRow(at: tableIndex(for: index)).maxY - offset
        clampToContent()
        trace("restore: row=\(index) moved=\(Int(tableView.contentOffset.y - before))")
        return true
    }

    /// How far the newest message sits below the viewport's bottom edge (0 when parked at the
    /// tail). In the flipped table that's the offset past the content's start, inset included:
    /// `updateInsets` reserves the composer — and, with the keyboard up, the keyboard as well —
    /// at the start, so the tail is `-inset.top`, and leaving the inset out would make this
    /// report `inset` where the doc line promises 0. With a keyboard on screen that is 400pt of
    /// slack: "near the bottom" would quietly mean "within 80 + inset", and a reader a third of
    /// a screen up in history would still count as parked at the tail.
    private var distanceFromBottom: CGFloat {
        tableView.contentOffset.y + tableView.adjustedContentInset.top
    }

    /// How far the oldest loaded row sits above the viewport's top edge — the flipped table's
    /// far end, where the next older page would land.
    private var distanceFromTop: CGFloat {
        tableView.contentSize.height + tableView.adjustedContentInset.bottom
            - tableView.contentOffset.y - tableView.bounds.height
    }

    /// Within ~80pt of the bottom — treated as "following the conversation".
    private var isNearBottom: Bool { distanceFromBottom < 80 }

    /// When `jumpToLatest`'s animated ride set off, until it settles or something else places
    /// the list (lurker-ios#270).
    ///
    /// ⚠⚠ Mid-ride the list is far from the tail by distance, and anything that keeps the
    /// reader's line would take it for a reader up in history: `apply` on the next frame (the
    /// read-state the jump itself earns is one), a preview landing on a row the ride just showed.
    /// Putting their line back is a direct write to `contentOffset`, which stops the animation
    /// where it stands, and `scrollViewDidEndScrollingAnimation` is never told. The pill's tap
    /// then stopped short of the tail and it took a second one.
    ///
    /// A time rather than a flag, so a ride UIKit dropped without a word can't leave the screen
    /// believing in it: the animation is done well inside `rideLimit`.
    private var rideStartedAt: CFTimeInterval?
    private static let rideLimit: CFTimeInterval = 1

    private var ridingToLatest: Bool {
        guard !tableView.isTracking else { return false }
        return rideStartedAt.map { CACurrentMediaTime() - $0 < Self.rideLimit } ?? false
    }

    /// At the tail, or on the way there by the pill's ride: what a change that can move rows
    /// asks before choosing between following the tail and holding the reader's line.
    private var followsTail: Bool { isNearBottom || ridingToLatest }

    // MARK: - UITableViewDelegate (pagination + the jump pill)

    /// The reader has taken hold of the list. The machine decides what that releases
    /// (`ConversationScroll.onUserDrag`): the screen's own opening landing, when it's still
    /// waiting for rows to park, and a converging jump, whose
    /// chain is finished here, interrupted. Never a jump or a re-attach still waiting on its
    /// fetch: those are the reader's own request, and a pending jump is the only way its state
    /// clears.
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // The reader's finger outranks the ride.
        rideStartedAt = nil
        if scroll.onUserDrag(), let jump = converging {
            finishConverge(jump, interrupted: true)
        }
    }

    /// A drag that ends without a fling settles here; one with a fling settles in
    /// `scrollViewDidEndDecelerating`. Both have to flush, or a preview that arrived mid-gesture
    /// waits for the row to leave the screen and come back.
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { flushPendingPreviewReload() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        decelerationEndedAt = CACurrentMediaTime()
        flushPendingPreviewReload()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        applyLayout()
    }

    /// The settle after `jumpToLatest`'s animated scroll. The target is exact now (offset zero),
    /// so this only pins it against an inset that moved during the ride. Only for a ride: the
    /// jump is the one animated scroll this screen makes, but not the only one UIKit can (a
    /// VoiceOver page scroll, Page Up on a hardware keyboard), and those end where they end.
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        // A ride UIKit dropped without a word leaves its time behind: past the limit it's stale,
        // and this is somebody else's scroll ending.
        let ours = rideStartedAt.map { CACurrentMediaTime() - $0 < Self.rideLimit } ?? false
        trace("ride: settled ours=\(ours)")
        rideStartedAt = nil
        guard ours else { return }
        scrollToBottom()
    }

    /// What the table's geometry says, in the machine's terms. Read from the LAYOUT MODEL
    /// (`rectForRow`, `contentOffset`, `contentSize`) rather than from realized cells, because
    /// the two disagree at exactly the moment that matters: a scroll delegate fires
    /// synchronously from inside the offset change, *before* the table re-lays out, so the
    /// visible cells there still describe the previous offset (see `dividerFrame`).
    private var layoutFacts: LayoutFacts {
        LayoutFacts(
            nearBottom: isNearBottom,
            pagesOlder: distanceFromTop < 300,
            pagesNewer: distanceFromBottom < 300,
            dividerVisible: isDividerVisible,
            dividerAbove: isDividerAboveViewport
        )
    }

    /// A measured layout, handed to the machine: the two floating controls (the jump-to-latest
    /// pill in the bottom-trailing corner and the unread banner under the nav bar) and the
    /// paging it wants. Runs on every apply and every scroll tick — and after a jump releases,
    /// a keyboard parks the list, or the connection banner takes or yields the banner's slot.
    private func applyLayout() {
        guard let current else { return }
        let facts = layoutFacts
        let step = scroll.onLayout(
            facts, current: current, detached: isDetached,
            connectionBannerShown: connectionBanner.isVisible,
            online: ConversationScroll.mayWrite(viewModel.state)
        )
        trace(facts, step)
        jumpButton.setVisible(step.pills.showsLatest, animated: true)
        jumpButton.setNewCount(step.pills.newCount)
        unreadBanner.setVisible(step.pills.showsUnread, animated: true)
        // The view model guards both against re-entry and against there being nothing more,
        // so asking on every tick is safe.
        if step.loadOlder {
            viewModel.loadOlder(buffer.key, showingClearedHistory: scroll.options.showsClearedHistory)
        }
        if step.loadNewer { viewModel.loadNewer(buffer.key) }
        refreshOlderSpinner()
    }


    /// The buffer is showing an `around` slice below the live tail (#42): live events are held
    /// back, and the jump-to-latest pill re-attaches rather than just scrolling.
    private var isDetached: Bool { viewModel.state.buffers[buffer.key.id]?.hasMoreNewer == true }

    // MARK: - Typing (#61)

    /// Start ticking while someone is typing, stop when nobody is.
    private func updateTypingTicker() {
        guard !typists.isEmpty else {
            typingTicker?.invalidate()
            typingTicker = nil
            return
        }
        guard typingTicker == nil else { return }
        // One second is well inside the shortest lease (6s), so the line never lingers
        // visibly past its welcome, and it's coarse enough to be free.
        //
        // `.common` rather than `scheduledTimer`'s default mode: the run loop switches to
        // tracking while the table is being dragged, and a default-mode timer simply stops
        // firing for the duration — so a reader scrolling through history would watch the
        // typing line hang there, un-expired, until they lifted their finger.
        let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshTypists()
        }
        RunLoop.main.add(ticker, forMode: .common)
        typingTicker = ticker
    }

    /// Re-read the typists and redraw only if the list actually changed — for most ticks
    /// nothing has, and this costs a dictionary lookup and a comparison.
    private func refreshTypists() {
        let current = viewModel.state.typists(in: buffer.key)
        guard current != typists else { return }
        showTypists(current)
    }

    /// Who's typing, in the composer's status row (#61) — not the list, so it stays visible at
    /// any scroll position and never adds or removes a row. One label: no `apply`, no reload.
    private func showTypists(_ current: [String]) {
        typists = current
        composer.showTyping(current)
        updateTypingTicker()
    }

    /// The draft changed — tell the network, and re-arm the idle downgrade.
    private func draftChanged(_ draft: String) {
        emitTyping(outgoingTyping.draftChanged(to: draft, at: Date()))
        typingIdleTimer?.invalidate()
        typingIdleTimer = nil
        // Nothing to downgrade if we aren't claiming to type in the first place.
        guard outgoingTyping.isSignalling else { return }
        // `.common` for the same reason as the ticker: scrolling the conversation with a
        // half-written draft must not hold the `paused` downgrade open indefinitely.
        let idle = Timer(timeInterval: OutgoingTyping.idle, repeats: false) { [weak self] _ in
            guard let self else { return }
            typingIdleTimer = nil
            // The draft captured here is the latest one: any change re-arms this timer.
            emitTyping(outgoingTyping.idled(draft: draft, at: Date()))
        }
        RunLoop.main.add(idle, forMode: .common)
        typingIdleTimer = idle
    }

    /// Stop claiming to type — on send, and on leaving the buffer. Silent when we weren't.
    private func endTyping() {
        typingIdleTimer?.invalidate()
        typingIdleTimer = nil
        emitTyping(outgoingTyping.ended())
    }

    private func emitTyping(_ signal: TypingSignal?) {
        guard let signal else { return }
        // The `chat.send_typing_notifications` privacy gate lives in `setTyping` itself, at
        // the single point every tag leaves through. `OutgoingTyping` still advances its state
        // while suppressed, so it believes it said things it didn't — harmless both ways:
        // nothing goes out while the switch is off, and turning it on mid-draft costs at most
        // one refresh window (3s) before the next `active`.
        viewModel.setTyping(buffer.key, signal: signal)
    }

    /// The pill's tap, and a send's from a detached slice. Ride back down animated — it's a
    /// distance covered, not a teleport — and `scrollViewDidEndScrollingAnimation` pins the
    /// tail. A change that lands mid-ride finishes the trip at once instead (`followsTail`): a
    /// cut to the tail, where it used to strand the list short of it. When detached, there's no tail on screen to ride to:
    /// re-attach by fetching the latest slice (#42) and land at its bottom once it arrives.
    /// Both branches can put a `/clear` back (#121), which is a rebuild.
    private func jumpToLatest() {
        let choice = scroll.jumpToLatest(hasRows: !rows.isEmpty, detached: isDetached)
        rebuildRowsIfOptionsChanged()
        switch choice {
        case .nothing:
            return
        case .reattach:
            // A converging chain belongs to the jump this cancelled; its next pass sees so.
            if let frame = lastFrame, scroll.requestLatest(frame) {
                viewModel.loadLatest(buffer.key)
            }
        case .scrollDown:
            guard !rows.isEmpty else { return }
            // Already there: an animated set to the same offset animates nothing and reports
            // nothing, so there is no ride to wait out.
            if distanceFromBottom > 0.5 {
                rideStartedAt = CACurrentMediaTime()
                trace("ride: start distance=\(Int(distanceFromBottom))")
                tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: true)
            } else {
                scrollToBottom()
            }
        }
        applyLayout()
    }


    // MARK: - Jump to first unread (#45)

    /// The row the unread divider sits at, cached once per build (`ConversationBuild`): read on
    /// every scroll tick, and on a large-unread channel `rows` runs to thousands of entries.
    private var dividerRow: Int? { current?.dividerRow }


    /// Where the divider sits in content coordinates, or nil if there's nothing to place.
    ///
    /// Read from the table's LAYOUT MODEL (`rectForRow`) rather than from its realized cells
    /// (`indexPathsForVisibleRows`), because the two disagree at exactly the moment that
    /// matters. `applyLayout` runs from `scrollViewDidScroll`, and a scroll delegate
    /// fires synchronously from inside the offset change, *before* the table re-lays out — so
    /// the visible cells there are still the ones from the previous offset. The landing scroll
    /// (`scrollToBottom`, from a top-pinned table) is the worst case: the offset is already at
    /// the tail while the cells still say row 0, which read the divider as on screen (retiring
    /// the banner for good via `dividerSeen`) and as not-above (so no banner that pass) — and
    /// whether a correcting pass followed came down to whether `scrollToBottom`'s second
    /// `scrollToRow` happened to move the offset at all. That was the rest of the hit-or-miss.
    /// Row rects don't depend on the offset, and `bounds.origin` IS the new offset, so this is
    /// accurate the instant the delegate fires.
    ///
    /// Nil while the table's row count hasn't caught up with `rows` (an apply rebuilds them
    /// before the reload), where `rectForRow` would answer for a row set we're not asking about.
    private var dividerFrame: CGRect? {
        // Only once the table's row set is the one `rows` describes (an apply rebuilds them
        // before the reload): the mapped index is meaningless against a different count.
        guard let row = dividerRow, tableView.bounds.height > 0,
              rows.count == tableView.numberOfRows(inSection: 0)
        else { return nil }
        let frame = tableView.rectForRow(at: tableIndex(for: row))
        guard !frame.isEmpty else { return nil }
        // The label and its padding, without the group gap the marker carries either side
        // (lurker#1238): at a wide gap, the empty space under "New messages" peeking in at the
        // top edge isn't the reader having reached it. The gap ABOVE the marker is at the
        // frame's far end in the flipped table.
        let gaps = MessageListMarker.gaps(
            MessageRenderer.CompactSpacing(CompactDensity(settings: settings), traits: traitCollection)
        )
        return frame.inset(by: UIEdgeInsets(top: gaps.below, left: 0, bottom: gaps.above, right: 0))
    }

    /// The content the reader can actually see — the table runs under the nav bar and the
    /// composer, and the rows behind those aren't "on screen" for the purposes below.
    private var visibleContentRect: CGRect {
        tableView.bounds.inset(by: tableView.adjustedContentInset)
    }

    /// Whether the unread divider is currently on screen — the reader has reached (or is at)
    /// their first unread, so the unread banner has done its job and should retire.
    private var isDividerVisible: Bool {
        guard let frame = dividerFrame else { return false }
        return frame.intersects(visibleContentRect)
    }

    /// Whether the divider sits *above* the viewport — the unreads are up there, which is the
    /// only arrangement the banner's up-chevron describes truthfully.
    ///
    /// "Off screen" isn't enough on its own. The divider is latched at the read boundary for this
    /// screen's whole life, so scrolling up past it into older history leaves it off screen
    /// *below* the viewport — and a banner promising unread above would then scroll you down.
    private var isDividerAboveViewport: Bool {
        guard let frame = dividerFrame else { return false }
        // Visually above is older, which the flipped table lays out past the viewport's far end.
        return frame.minY >= visibleContentRect.maxY
    }

    /// The banner's tap: jump to the first unread message, always via the #42 jump — never a
    /// raw scroll. On a channel with a large unread count the first unread is thousands of
    /// churny, self-sizing rows above the tail (or not loaded at all), and a single
    /// `scrollToRow` against estimated heights there simply doesn't land. The machine anchors
    /// the fetch on the read boundary and the landing on the first unread rendered row
    /// (`ConversationScroll.jumpToFirstUnread`).
    private func jumpToFirstUnread() {
        guard scroll.jumpToFirstUnread() else { return }
        startJump()
    }


    /// A failed send (`send-result` ok:false) or a server `error` frame lands in
    /// `state.error`; surface it rather than losing it silently. Comprehensive error /
    /// empty / loading states across every screen are #19 — this is the send-failure
    /// case the composer must never swallow.
    ///
    /// Presented from whatever is actually on top, not from `self`. The highlights sheet is
    /// presented by the *navigation controller*, so our own `presentedViewController` reads
    /// nil while it covers the screen — presenting on `self` there is dropped by UIKit, and
    /// since only the alert's OK clears `state.error`, the error would stick and its own
    /// repeat would then be swallowed as a duplicate.
    private func surface(_ error: String?) {
        guard let error, let root = view.window?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        // Already showing one, or the sheet is mid-dismiss and can't present — either way
        // `viewDidAppear` and the next state change both retry.
        guard !(top is UIAlertController), !top.isBeingDismissed else { return }
        let alert = UIAlertController(title: nil, message: error, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.viewModel.clearError()
        })
        top.present(alert, animated: true)
    }

    /// Park the newest message at the bottom: the flipped table's start, exact whatever the
    /// row heights turn out to be. (The top-anchored table had to scroll twice against
    /// estimated heights and still opened a scroll above the newest message.)
    private func scrollToBottom() {
        // Where a ride was going, so it's over: a non-animated set stops the animation too.
        rideStartedAt = nil
        tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false)
    }

    private func send(_ text: String) {
        // Before the send, not after: the line itself is the end of composing, and a `done`
        // trailing it would be a second, redundant tag. `composer.clear()` below re-enters
        // `draftChanged` with an empty field, which is a no-op once this has run.
        endTyping()
        if isDetached {
            // A detached slice holds live traffic out of the log, so the line just sent isn't
            // loaded and no amount of scrolling will reach it — and `apply` excludes detached
            // buffers from the pill's badge, so it wouldn't count it either. Left alone
            // this reads as a failed send. Re-attach instead, which is what the browser does
            // (`sendScroll.ts`) and what the setting's own shared description promises: sending
            // from a jumped-to point returns you to the live conversation either way. The
            // setting has no say here — it is about keeping a place in a conversation, and this
            // is a place the conversation isn't.
            jumpToLatest()
        } else if !keepsPositionWhileReading {
            // Carry the reader down to their own line, the way the browser's composer always
            // has (#628) — unless they asked to keep their place. The echo lands a moment
            // later, over the socket; scrolling to the current tail now is what makes `apply`'s
            // `wasNearBottom` true when it does, so the new bubble is followed rather than
            // counted on the pill.
            scrollToBottom()
        }
        // ⚠⚠ Cleared and flushed BEFORE the line goes to the view model, not after. Sending can
        // take the user somewhere inside that call — `/query` to a DM we hold, `/join` to a
        // channel we're in — and cleared after, the screen on its way out saved the command as
        // this buffer's draft, which syncs to every device (#188, #201). A line refused inside the
        // call comes back into this cleared field, and never travels with a switch: one that went
        // nowhere goes nowhere (see `ChatViewModel.run`).
        //
        // The reply is taken for the send first, and a spent one cleared BEFORE the composer: the
        // clear saves the draft, and the flush below sends it, so clearing it after left an empty
        // draft on the server still carrying the reply this line used up. Spent if the line went
        // out as it — a plain line or a `/me`. Any other command leaves it pending, as the web
        // does. A refusal brings it back with the line (`restoreRefusedSend`), as it always has.
        let reply = pendingReply
        if Replies.consumes(text) { pendingReply = nil }
        composer.clear()
        // Emptied on the server now, not on the debounce: a quick close or a switch to another
        // device would otherwise find the line just sent still waiting there.
        viewModel.flushDraft(buffer.key)
        let outcome = viewModel.send(buffer.key, text: text, reply: reply)
        // The field is free again, so anything still waiting can come back — see
        // `restoreRefusedSend`. Without this a second refused line sat in the queue until the
        // screen next appeared, which for someone staying in one conversation is never.
        restoreRefusedSend()
        // `/msg`/`/query` to a channel asked us to switch to it.
        if case .activate(let key) = outcome { navigate(to: key) }
        // `/whois` — open the profile rather than leaving the numerics in the server buffer as
        // the only answer.
        if case .showProfile(let networkId, let who) = outcome {
            // ⚠ The keyboard is ALWAYS up here — the command was just typed, and
            // `composer.clear()` blanks the field without resigning it. A `.medium()` detent is
            // about keyboard height, so the sheet would land behind it. Same call
            // `messageLongPressed` makes, for the same reason, in the case where it's optional.
            composer.resignFirstResponder()
            showProfile(networkId: networkId, nick: who)
        }
    }

    /// Say something that didn't work, in the composer's status row — this screen's one place
    /// for passing news (exploration). Screens without a composer still float a `ToastView`.
    func showNotice(_ message: String) {
        guard composer.fitsAsNotice(message) else { return floatNotice(message) }
        composer.showToast(.notice(message))
    }

    /// A notice too long for the one-line row, floated above the composer where it can wrap.
    private func floatNotice(_ message: String) {
        ToastView.show(
            message, symbol: "exclamationmark.circle", over: view, above: composer.topAnchor,
            hold: ToastView.readingHoldSeconds
        )
    }

    /// Whether this screen is showing `key` right now — what keeps a notification for it from
    /// toasting, since its line is arriving in plain view.
    func showsBuffer(_ key: BufferKey) -> Bool {
        // By `id`, which folds case: `#Lurker` and `#lurker` are one conversation.
        key.id == buffer.key.id && isUncovered
    }

    @objc private func toastCenterChanged(_ note: Notification) {
        // Not into a row a sheet is covering: it would expire there unseen.
        guard isUncovered,
              let notification = note.userInfo?[ToastCenter.toastKey] as? StatusNotification
        else { return }
        composer.showToast(.notification(notification))
        ToastCenter.shared.didShow()
    }

    /// Go to a notification's line.
    private func open(_ notification: StatusNotification) {
        navigationController?.showNotification(notification, viewModel: viewModel)
    }

    /// Switch to a channel — what `/msg` and `/query` to one ask for. The target may not be in
    /// state yet, which is what `buffer(for:)` synthesizes for.
    private func navigate(to key: BufferKey) {
        guard key != buffer.key else { return }
        navigationController?.showBuffer(
            viewModel.state.buffer(for: key), viewModel: viewModel, animated: true
        )
    }

    /// Someone's profile, on its own sheet — the `/whois` and message-action route in. The two
    /// sheet-borne routes push instead, so the profile arrives inside the list you came from.
    ///
    /// Medium first like its siblings: it's a glance about a person in the conversation behind
    /// it, so it leaves that conversation on screen.
    private func showProfile(networkId: Int, nick: String) {
        guard !isCovered else { return }
        let profile = UserProfileViewController(viewModel: viewModel, networkId: networkId, nick: nick)
        let sheet = UINavigationController(rootViewController: profile)
        sheet.sheetPresentationController?.prefersGrabberVisible = true
        sheet.sheetPresentationController?.detents = [.medium(), .large()]
        present(sheet, animated: true)
    }

    // MARK: - Diagnostics trace (#137)

    /// A line of the machine's trace, stamped with this buffer. Free when the trace is off:
    /// `ScrollTrace` drops it before it's built.
    private func trace(_ line: @autoclosure () -> String) {
        guard ScrollTrace.shared.isEnabled else { return }
        ScrollTrace.shared.note(traceSource, line())
    }

    /// What this buffer is called in the trace: an ordinal the trace hands out, never the key —
    /// a key names the channel or the DM peer, and the file is for handing to someone else.
    private var traceSource: String { ScrollTrace.shared.label(for: buffer.key.id) }

    /// The geometry a layout pass was judged on and what came of it — deduped on its body, so
    /// a scroll's hundred ticks that change nothing write nothing.
    private func trace(_ facts: LayoutFacts, _ step: ConversationScroll.LayoutStep) {
        guard ScrollTrace.shared.isEnabled else { return }
        // No raw distance in here: it moves on every tick, and a key that moves every tick
        // dedupes nothing. The facts carry the thresholds it matters against.
        let body = "layout near=\(facts.nearBottom) divVisible=\(facts.dividerVisible) divAbove=\(facts.dividerAbove)"
            + " older=\(facts.pagesOlder) newer=\(facts.pagesNewer)"
            + " divRow=\(dividerRow.map(String.init) ?? "-") rows=\(rows.count) table=\(tableView.numberOfRows(inSection: 0))"
            + " seen=\(scroll.dividerSeen) landing=\(scroll.landingPending) jump=\(scroll.jumpPending)"
            + " -> latest=\(step.pills.showsLatest) unread=\(step.pills.showsUnread) badge=\(step.pills.newCount)"
        guard body != lastTraceBody else { return }
        lastTraceBody = body
        ScrollTrace.shared.note(traceSource, body + " distance=\(Int(distanceFromBottom))")
    }

    private var lastTraceBody = ""

    // MARK: - Attachments (#14)

    /// Whether an attachment is mid-flight — either being staged by the picker (`preparing`,
    /// before `uploadTask` exists) or actively compressing/uploading. Gates every entry point
    /// so a second pick or paste can't start atop the first.
    private var isUploadBusy: Bool { uploadTask != nil || attachmentPicker != nil }

    /// Whether this buffer takes uploads at all: the conversations — channels, DMs and DCC chats.
    /// Not a server log or the Lurker buffer, which take commands, not files. One rule for every
    /// place it's asked — the send menu, a pasted image, Add to Message and where a finished link
    /// lands — so a buffer can't be offered by one and refused by another. (Android's
    /// `UploadTargets`.)
    var takesUploads: Bool {
        switch buffer.kind {
        case .channel, .dm, .dcc: true
        case .server, .system: false
        }
    }

    /// A source picked from the send menu: run the picker and, on a pick, the upload. One at a
    /// time — the status readout and `viewModel.upload`'s single-flight both assume it.
    private func attach(from source: ComposerBar.AttachSource) {
        guard takesUploads, !isUploadBusy else { return }
        switch source {
        case .photoLibrary: pick { $0.pickFromPhotoLibrary(completion: $1) }
        case .camera: pick { $0.takePhoto(completion: $1) }
        case .files: pick { $0.pickFromFiles(completion: $1) }
        }
    }

    /// Edit Color: the draft full screen. The composer mirrors it as it's edited — so it saves and
    /// syncs as typing does — and anything that changes the composer meanwhile goes back in.
    private func presentColorEditor() {
        let editor = ColorEditorViewController(
            text: composer.attributedDraft, selection: composer.draftSelection, typing: composer.typingColors)
        editor.onChange = { [weak self] result in
            self?.composer.replaceDraft(result.text, selection: result.selection, typing: result.typing)
        }
        editor.onSelect = { [weak self] result in
            self?.composer.mirrorSelection(result.selection, typing: result.typing)
        }
        editor.onDone = { [weak self, weak editor] result in
            self?.composer.replaceDraft(result.text, selection: result.selection, typing: result.typing)
            self?.endColorEditing()
            editor?.dismiss(animated: true)
        }
        editor.onSend = { [weak self, weak editor] result in
            self?.composer.replaceDraft(result.text, selection: result.selection, typing: nil)
            self?.endColorEditing()
            // After the dismissal: a send can present (a refusal, a confirm) or switch buffers.
            editor?.dismiss(animated: true) { self?.composer.send() }
        }
        colorEditor = editor
        let sheet = UINavigationController(rootViewController: editor)
        sheet.modalPresentationStyle = .fullScreen
        present(sheet, animated: true)
    }

    private func endColorEditing() {
        colorEditor = nil
    }

    /// Build the picker and start it — but only once a source is actually chosen. Setting
    /// `attachmentPicker` HERE, not before presenting the sheet, means a dismissed sheet
    /// (Cancel, or an iPad outside-tap that fires no handler) never leaves `attachmentPicker`
    /// set — which would wedge `isUploadBusy` true and disable attaching for the session.
    private func pick(
        _ start: (AttachmentPicker, @escaping (Result<[AttachmentPicker.Source], AttachmentPicker.PickError>) -> Void) -> Void
    ) {
        guard !isUploadBusy else { return }
        let picker = AttachmentPicker(presenter: self)
        attachmentPicker = picker
        start(picker) { [weak self] in self?.handlePick($0) }
    }

    private func handlePick(_ result: Result<[AttachmentPicker.Source], AttachmentPicker.PickError>) {
        attachmentPicker = nil
        switch result {
        case .success(let sources):
            beginUpload(sources)
        case .failure(.cancelled):
            // A cancel never raised the "Preparing…" readout (it's shown only once an item is
            // committed), but dismiss defensively in case staging began then bailed.
            uploadStatus.dismiss()
        case .failure(.failed(let message)):
            uploadStatus.dismiss()
            presentUploadAlert(message)
        }
    }

    /// Upload an image pasted into the composer (#14). Reuses the whole pick→upload path by
    /// staging the pasteboard bytes to a temp file, so it flows through the same progress,
    /// URL-insert, and cleanup — including the shrink, which a big screenshot can use.
    private func uploadPastedImage(data: Data, mime: String, filename: String) {
        guard !isUploadBusy else { return }
        let ext = (filename as NSString).pathExtension.isEmpty ? "png" : (filename as NSString).pathExtension
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lurker-paste-\(UUID().uuidString).\(ext)")
        do {
            try data.write(to: url)
        } catch {
            presentUploadAlert("Couldn't read the pasted image.")
            return
        }
        beginUpload([.ready(AttachmentPicker.Picked(url: url, filename: filename, mime: mime, isVideo: false))])
    }

    /// A mutable `UploadProgress` the upload's two progress callbacks share. They fire from
    /// two different places — `URLSession`'s delegate queue and the WS — and each hops to the
    /// main actor before touching this; that isolation is what makes the box safe to capture
    /// in the `@Sendable` closures the client takes, and what serializes the two streams
    /// against each other without a lock.
    ///
    /// `@MainActor` is stated rather than inherited. The target's `SWIFT_DEFAULT_ACTOR_ISOLATION`
    /// would supply it anyway, but a nested type does NOT pick up its enclosing type's
    /// isolation, so a reader checking this one's safety would be reasoning about the wrong
    /// mechanism — and it silently becomes a data race if that project-wide setting ever moves.
    @MainActor
    private final class UploadProgressBox {
        var value = UploadProgress()
        /// Cleared once this file is done. Its progress callbacks hop to the main actor, so
        /// one enqueued just before the upload returned can run *after* the next file has
        /// claimed the readout — stamping "1/3 · Uploading… 99%" over a file 2 that is already
        /// underway, until the next real tick corrects it.
        var isCurrent = true
    }

    /// Where a completed upload lands, and where a failure is a `case`, not an exception.
    private enum UploadOutcome {
        case inserted(String)
        case failed(UploadError)
        case cancelled
    }

    /// Upload a pick, one file at a time, inserting each URL as it lands.
    ///
    /// Sequential rather than concurrent: each upload is its own request (the server takes one
    /// file per `POST`), the readout can only narrate one at a time, and a phone pushing five
    /// videos at once would just make all five slower.
    ///
    /// Each source is staged to disk *here*, immediately before its own upload, and deleted
    /// immediately after — so peak temp usage is one file however many were picked. It also
    /// puts the copying inside `uploadTask`, which is what makes cancel work during the long
    /// silent stretch of an iCloud download.
    private func beginUpload(_ sources: [AttachmentPicker.Source]) {
        guard !sources.isEmpty else { return }
        uploadStatus.present(.preparing, in: .init(index: 1, count: sources.count))
        // Strong `self`: the upload must run to completion even if the user leaves this buffer
        // mid-flight (which replaces the root VC). Setting `uploadTask = nil` below breaks the
        // resulting retain cycle, so this VC is released the moment the upload ends.
        uploadTask = Task {
            var uploaded = 0
            var failures: [UploadError] = []
            var orphaned: [String] = []
            var unreadable = 0
            var unreadableReason: String?
            var cancelled = false

            files: for (index, source) in sources.enumerated() {
                // Checked between files, not during one: neither `loadFileRepresentation` nor
                // a `FileManager` copy is cancellable, so a cancel mid-copy costs the rest of
                // that one file and stops everything after it.
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                let batch = UploadStatusView.Batch(index: index + 1, count: sources.count)
                self.uploadStatus.update(.preparing, in: batch)
                // Labelled, because an unlabelled `break` in here would leave the switch and
                // not the loop — and the compiler would then have to prove `item` initialized
                // on a path that never assigns it.
                let item: AttachmentPicker.Picked
                switch await AttachmentPicker.stage(source) {
                case .success(let staged):
                    item = staged
                case .failure(.cancelled):
                    // The staging itself was cancelled — that's the user, not a bad file.
                    cancelled = true
                    break files
                case .failure(.failed(let reason)):
                    // Couldn't even get the bytes: counted, so the summary can say the batch
                    // was smaller than the pick rather than letting a file quietly vanish —
                    // and quoted, because "No space left on device" is something the user can
                    // act on where "couldn't be read" is something to shrug at.
                    unreadable += 1
                    if unreadableReason == nil { unreadableReason = reason }
                    continue files
                }
                // Cancelled while that file was being copied. A document copy can't be
                // interrupted, so it lands anyway — and `performUpload` would then redraw an
                // image, or start a compression pass, before its own cancellation check
                // turned it back. Stop here instead, and delete the copy that check would
                // otherwise have been responsible for.
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: item.url)
                    cancelled = true
                    break files
                }
                let outcome = await self.performUpload(
                    item,
                    token: UUID().uuidString,
                    batch: batch
                )
                switch outcome {
                case .inserted(let url):
                    uploaded += 1
                    // Deliver to whatever buffer is on screen NOW: the user may have switched
                    // away since starting the upload, and the link should land where their
                    // cursor is, not in a torn-down composer (this is what the web client does
                    // too). Inserted as each one lands rather than in a batch at the end, so a
                    // long pick fills the composer as it goes instead of all at once.
                    //
                    // There may be no buffer on screen at all now that the list is a place you
                    // can back out to (#49) — and a successful upload whose link goes nowhere,
                    // silently, is the worst of the outcomes. Hold it for the clipboard below.
                    //
                    // A server log on screen takes commands, not files: the link goes to the
                    // clipboard there too.
                    if let chat = Self.activeChat(), chat.takesUploads {
                        // Only the first URL claims the caret and the keyboard; the rest of a
                        // long run append at the end, so they don't cut a caption in half or
                        // shove the keyboard back up minutes later.
                        chat.composer.insert(url, atCaret: uploaded == 1)
                    } else {
                        orphaned.append(url)
                    }
                case .failed(let error):
                    failures.append(error)
                case .cancelled:
                    cancelled = true
                }
                // One bad file doesn't condemn the rest — but a dead session, a broken
                // transport, or the same refusal twice running will fail every remaining one
                // identically, and slowly.
                if cancelled || UploadBatch.shouldStop(after: failures) { break files }
            }

            self.uploadTask = nil
            self.uploadStatus.dismiss()

            // ONE alert for the whole run, assembled from whatever it has to say. Presenting
            // two in a row would silently lose the second — UIKit refuses a presentation while
            // one is already in progress — and a stack of them over a buffer list would be a
            // wall to dismiss either way.
            var title = "Upload finished"
            var sentences: [String] = []
            if let summary = UploadBatch.summary(
                picked: sources.count, uploaded: uploaded, failures: failures,
                unreadable: unreadable, unreadableReason: unreadableReason, cancelled: cancelled
            ) {
                // "Upload failed" is a lie when four of five worked.
                title = uploaded > 0 ? "Upload incomplete" : "Upload failed"
                sentences.append(summary)
            }
            if !orphaned.isEmpty {
                // One clipboard write too: each would clobber the last.
                UIPasteboard.general.string = orphaned.joined(separator: " ")
                sentences.append(
                    orphaned.count == 1
                        ? "The link is on your clipboard."
                        : "\(orphaned.count) links are on your clipboard."
                )
            }
            if !sentences.isEmpty {
                Self.presentAlert(title: title, message: sentences.joined(separator: " "))
            }
        }
    }

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    /// The ChatViewController currently on screen, if any. Exactly one is ever in the stack
    /// and it's on top of the buffer list, so it's the nav's top VC — resolved from the active
    /// window rather than `self`, so it finds the CURRENT buffer even when the originating VC
    /// is offscreen. Nil when the user has backed out to the list and no buffer is open.
    ///
    /// ⚠ The window's root is a split view, so the navigation-controller cast fails
    /// for every window — silently: an upload's link stops reaching the composer that asked
    /// for it and lands on the clipboard behind an alert instead.
    static func activeChat() -> ChatViewController? {
        let root = keyWindow()?.rootViewController
        if let split = root as? BufferSplitViewController { return split.currentChat }
        return (root as? UINavigationController)?.topViewController as? ChatViewController
    }

    /// The frontmost presented VC, for presenting over whatever is currently up (a sheet, the
    /// buffer list). Mirrors `surface(_:)`'s reasoning: presenting on a covered or offscreen
    /// `self` is silently dropped by UIKit.
    private static func topMostViewController() -> UIViewController? {
        guard var top = keyWindow()?.rootViewController else { return nil }
        while let presented = top.presentedViewController { top = presented }
        return top
    }

    /// Compress a video or redraw an image (`ImageConverter`), then upload, reporting each
    /// phase to the status view. Returns an
    /// outcome rather than throwing so `beginUpload`'s completion stays a flat switch, and
    /// treats a cancel as its own case so a user-initiated stop never pops an error alert.
    private func performUpload(
        _ picked: AttachmentPicker.Picked,
        token: String,
        batch: UploadStatusView.Batch
    ) async -> UploadOutcome {
        // The picker's copy and any on-device derivative (transcode / image redraw) are ours to
        // clean up on every exit.
        defer { try? FileManager.default.removeItem(at: picked.url) }
        var fileURL = picked.url
        var filename = picked.filename
        var mime = picked.mime
        var derivedTemp: URL?
        defer { if let derivedTemp { try? FileManager.default.removeItem(at: derivedTemp) } }
        // Declared up here rather than at the upload call, so the compression leg shares its
        // staleness gate. `isCurrent` is cleared once this file is done, whichever leg it
        // reached.
        let progress = UploadProgressBox()
        defer { progress.isCurrent = false }

        if picked.isVideo {
            uploadStatus.update(.compressing(0), in: batch)
            do {
                // The server's advertised cap, read now rather than when this screen was
                // built: it is refreshed on every reconnect (#149).
                let prepared = try await VideoCompressor.prepare(
                    source: picked.url, maxBytes: viewModel.uploadCapBytes
                ) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        // Same staleness gate as the upload legs: a tick landing after this
                        // file is done would stamp its position over the next one's readout.
                        guard progress.isCurrent else { return }
                        self?.uploadStatus.update(.compressing(fraction), in: batch)
                    }
                }
                if prepared.isTemporary {
                    derivedTemp = prepared.url
                    fileURL = prepared.url
                    filename = (filename as NSString).deletingPathExtension + ".mp4"
                    mime = "video/mp4"
                }
            } catch is CancellationError {
                return .cancelled
            } catch let error as UploadError {
                return .failed(error)
            } catch {
                return .failed(.compressionFailed(error.localizedDescription))
            }
        } else if let converted = await ImageConverter.prepare(
            // Read now, like the cap: it is refreshed on every reconnect (#155).
            source: fileURL, maxStaticImageDimension: viewModel.maxStaticImageDimension
        ) {
            // Pixels the server would have thrown away, or a HEIC its libheif can't decode —
            // either way, a smaller ordinary image goes up in its place.
            derivedTemp = converted.url
            fileURL = converted.url
            filename = (filename as NSString).deletingPathExtension + "." + converted.format.fileExtension
            mime = converted.format.mime
        }

        if Task.isCancelled { return .cancelled }
        uploadStatus.update(.uploading(0), in: batch)
        // Both legs fold into one value, on the main actor, because they arrive from two
        // different places — `URLSession`'s delegate queue and the WS — and only their
        // combination knows which leg the readout should be naming.
        let result = await viewModel.upload(
            fileURL: fileURL,
            filename: filename,
            mime: mime,
            progressToken: token,
            onProgress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard progress.isCurrent else { return }
                    progress.value.apply(deviceFraction: fraction)
                    self?.uploadStatus.update(UploadStatusView.Phase(progress.value), in: batch)
                }
            },
            onServerProgress: { [weak self] frame in
                Task { @MainActor [weak self] in
                    guard progress.isCurrent else { return }
                    progress.value.apply(server: frame)
                    self?.uploadStatus.update(UploadStatusView.Phase(progress.value), in: batch)
                }
            }
        )
        if Task.isCancelled { return .cancelled }
        switch result {
        case .success(let response): return .inserted(response.url)
        case .failure(let error): return .failed(error)
        }
    }

    /// Cancel button on the status view. Cancels the task — the upload leg and a photo-library
    /// copy both abort promptly, an in-progress transcode is abandoned at the next await — and
    /// switches the readout to "Stopping…" rather than hiding it.
    ///
    /// It used to dismiss immediately so the tap felt instant, which was a lie of a beat:
    /// `uploadTask` stays non-nil until the current file actually unwinds, and `isUploadBusy`
    /// with it, so attaching and paste-to-upload are inert for that whole stretch. Hiding
    /// the readout left nothing on screen to explain why. The task's own unwind dismisses it.
    private func cancelUpload() {
        uploadTask?.cancel()
        uploadStatus.update(.stopping)
    }

    private func presentUploadAlert(_ message: String) {
        Self.presentAlert(title: "Upload failed", message: message)
    }

    /// Top-most, not `self`: an upload outlives the buffer it started in — the user can back
    /// out to the list or open a sheet — and presenting on a covered or offscreen `self` is
    /// silently dropped by UIKit.
    private static func presentAlert(title: String, message: String) {
        guard let top = topMostViewController() else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        top.present(alert, animated: true)
    }

    /// Recompute the pill strip for the completion under the caret: command chips from the
    /// table, channel chips from this network's buffers, or nick chips ranked the web
    /// client's way (`NickCompletion`) — capped at four, best nearest the field (the strip
    /// reverses the list; see its doc).
    private func updateSuggestions() {
        switch activeCompletion {
        case .command(let query):
            suggestions.show(CommandRegistry.matching(query).map { Suggestion.command($0) })
        case .channelArg(let query):
            suggestions.show(channelCandidates(matching: query).map { Suggestion.channel($0) })
        case .nickArg(let query), .mention(let query):
            suggestions.show(nickRows(matching: query, limit: 10).map { Suggestion.nick($0.nick, displayName: $0.displayName) })
        case nil:
            suggestions.show([])
        }
    }

    /// What a hardware Tab completes a `#…` against: this network's channels, the one you're in
    /// first, then the rest alphabetically. ⚠ The web ranks the rest by how recently you visited
    /// them; the app keeps no recency list, so alphabetical is the honest second key.
    /// `TabCompletion` does the prefix filtering.
    private func tabChannels() -> [String] {
        let others = viewModel.state.buffers.values
            .filter { $0.networkId == buffer.networkId && $0.kind == .channel && $0.key.id != buffer.key.id }
            .map(\.target)
            .sorted { $0.lowercased() < $1.lowercased() }
        return (buffer.kind == .channel ? [buffer.target] : []) + others
    }

    /// Channels on this buffer's network whose name matches `query`, best-effort. Both sides
    /// are compared with a leading channel sigil stripped, so `/join li` still finds
    /// `#linux` — the `#` the user hasn't typed yet shouldn't hide it.
    private func channelCandidates(matching query: String, limit: Int = 4) -> [String] {
        let needle = ChannelName.fold(query)
        return viewModel.state.buffers.values
            .filter { $0.networkId == buffer.networkId && $0.kind == .channel }
            .map(\.target)
            .filter { ChannelName.fold($0).hasPrefix(needle) }
            .sorted { $0.lowercased() < $1.lowercased() }
            .prefix(limit)
            .map { $0 }
    }

    /// The strip's four, or Tab's deeper list (`limit`) — one ranking, so Tab's first pick is the
    /// strip's best.
    private func nickCandidates(matching query: String, limit: Int = 4) -> [String] {
        nickRows(matching: query, limit: limit).map(\.nick)
    }

    /// The candidates with the display name each wears or matched on (lurker#1203), for the chip.
    /// The name source is the store's `plainDisplayName`, which answers nil when the setting is
    /// off — so the matcher is the old nick-only one then, as on the web.
    private func nickRows(matching query: String, limit: Int) -> [NickCompletion.Candidate] {
        let state = viewModel.state
        let networkId = buffer.networkId
        return NickCompletion.rows(
            speakers: speakers,
            members: state.visibleMembers(in: buffer.key),
            selfNick: networkId.flatMap { networks[$0]?.nick },
            query: query,
            isChannel: buffer.kind == .channel,
            limit: limit,
            ignores: state.ignores,
            networkId: networkId,
            channel: buffer.target,
            displayName: { state.plainDisplayName(networkId: networkId, nick: $0) }
        )
    }

    // MARK: - Navigation

    /// Swipe in from the right edge for the nick list — a shortcut to the overflow menu's
    /// "Members", not the only way in.
    ///
    /// The **left** edge is no longer ours. It used to open the buffer list, which was free
    /// to claim while this screen was the navigation stack's root; now the list is the root
    /// and this is pushed on top, so that edge belongs to the system's interactive pop —
    /// which goes to the same place, and is the gesture people already try.
    private func addEdgeSwipes() {
        func edgeSwipe(_ edge: UIRectEdge, _ action: Selector) -> UIGestureRecognizer {
            let swipe = UIScreenEdgePanGestureRecognizer(target: self, action: action)
            swipe.edges = edge
            view.addGestureRecognizer(swipe)
            return swipe
        }
        let membersEdge = edgeSwipe(.right, #selector(swipedFromRight))

        // Long press anywhere on a row for its actions (#60). On the table rather than on a cell,
        // so it costs nothing per row and survives reuse — and so whatever draws a message next
        // doesn't have to remember to attach it. `MessageTextView` refuses its own long presses,
        // which is what lets this one through over a message body.
        tableView.addGestureRecognizer(
            UILongPressGestureRecognizer(target: self, action: #selector(messageLongPressed))
        )

        // Swipe a line toward the trailing edge to reply to it (lurker#1248) — Discord's and
        // Telegram's gesture, on the table for the same reasons as the long press. Toward the
        // trailing edge rather than the leading one because the leading edge is the navigation
        // stack's interactive pop, which a drag that way would fight along the whole left side.
        // The right edge's members swipe keeps its priority: an edge pan fails at once for a
        // touch that didn't land on the edge, so a swipe starting anywhere else waits for nothing.
        //
        // The table's own pan waits for this one to fail. Without that the two race from the same
        // touch, and a horizontal drag that the scroll happened to claim first scrolls nothing
        // while the row stays put. The recognizer fails on the first move that isn't a swipe,
        // so a scroll waits one touch-move at most — see `SwipeToReplyRecognizer`.
        let swipe = SwipeToReplyRecognizer(target: self, action: #selector(messageSwiped))
        swipe.sign = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 : -1
        swipe.delegate = self
        swipe.onTouchDown = { [weak self] point in
            guard let self else { return }
            // A finger on the list stops the pill's ride, drag or no drag, and takes it over.
            rideStartedAt = nil
            swipeTouchedAt = CACurrentMediaTime()
            swipeTouched = nil
            guard let indexPath = tableView.indexPathForRow(at: point) else { return }
            let row = logicalRow(for: indexPath)
            if rows.indices.contains(row) { swipeTouched = rows[row].message }
        }
        swipe.require(toFail: membersEdge)
        tableView.panGestureRecognizer.require(toFail: swipe)
        tableView.addGestureRecognizer(swipe)
    }

    @objc private func swipedFromRight(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        guard recognizer.state == .began else { return }
        showMemberList()
    }


    /// What the info button opens: this buffer's own info, not a picker for a different one.
    /// Medium-height first, like the nick list — it's a glance about the conversation
    /// behind it, so it leaves that conversation on screen.
    private func showBufferInfo() {
        guard !isCovered else { return }
        let info = BufferInfoViewController(viewModel: viewModel, buffer: buffer)
        // Runs after this sheet has finished dismissing, so `showMemberList`'s guard sees a
        // clear screen.
        info.onShowMembers = { [weak self] in self?.showMemberList() }
        info.onSearchBuffer = { [weak self] scope in
            guard let self else { return }
            showSearch(viewModel: viewModel, seed: scope)
        }
        let sheet = UINavigationController(rootViewController: info)
        // Full height from the start, like Activity and the other views: no half-way stop.
        sheet.sheetPresentationController?.prefersGrabberVisible = true
        present(sheet, animated: true)
    }

    /// The nick list. Presented from `self`, unlike the buffer switcher: nothing here
    /// replaces this screen, so there's no VC about to be deallocated under the sheet.
    private func showMemberList() {
        guard !isCovered else { return }
        let members = MemberListViewController(viewModel: viewModel, buffer: buffer)
        let sheet = UINavigationController(rootViewController: members)
        sheet.sheetPresentationController?.prefersGrabberVisible = true
        // Medium first: a nick list is a glance, and half-height keeps the conversation
        // you're reading it against on screen behind it.
        sheet.sheetPresentationController?.detents = [.medium(), .large()]
        present(sheet, animated: true)
    }

    // MARK: - Actions

    /// Whether this screen sits beside the buffer list rather than on top of it — an iPad, or an
    /// iPhone Duo opened up.
    ///
    /// Pushed in by `BufferSplitViewController`, as the list's `marksOpenBuffer` is, and for the
    /// same reason: `isCollapsed` still answers for the layout being left while a transition
    /// runs. Not the iOS 26 `splitViewControllerLayoutEnvironment` trait either — measured on an
    /// iPad collapsing, every screen in the split went on reading `.expanded`.
    var isBesideList = false {
        didSet {
            applyBarLayout()
            if isViewLoaded { showHighlightCount() }
        }
    }

    /// The layout the bar was last fitted to, so re-asserting the same one doesn't replace the
    /// items — which would close a menu one of them is showing.
    private var barLayout: BarLayout?

    private struct BarLayout: Equatable {
        var besideList: Bool
        var rail: Bool
    }

    /// Fit the bar to the layout.
    ///
    /// **On top of the list** (every iPhone, a folded Duo, an iPad in Slide Over): Info plus
    /// the views menu, as ever — Search, Highlights, Bookmarks and Uploads behind one "…",
    /// because this screen is all there is and its bar is phone-width.
    ///
    /// **Beside the list**: the views come out of the menu as buttons of their own, and search
    /// becomes a field at the bar's trailing edge — the column with the room, and the macOS
    /// toolbar arrangement Apple asks split views on iPad to follow (Mail puts Compose over the
    /// message, not in the sidebar). The sidebar sheds its copies of all of it in the same
    /// layout (`BufferListViewController.applyBarLayout`), so nothing appears twice on screen.
    /// Where the bar runs short UIKit folds the leading-most of these into an overflow menu of
    /// its own — measured on an iPad mini in portrait, all four fit until the field opens.
    ///
    /// **In a vertical rail** (an iPhone Duo) the menu opens out on top of the list too: the
    /// rail runs the height of the display, with room for every entry as a button. Search is a
    /// button there, opening the same sheet the menu row does.
    private func applyBarLayout() {
        let layout = BarLayout(besideList: isBesideList, rail: traitCollection.hasVerticalBar)
        guard layout != barLayout else { return }
        barLayout = layout
        // First element is the trailing-most. Info sits nearest the field and the edge on all
        // three, since it's the one item that's about THIS buffer rather than a view over all.
        let views = [uploadsItem, bookmarksItem, highlightsItem]
        navigationItem.rightBarButtonItems = layout.besideList ? [infoItem] + views
            : layout.rail ? [infoItem] + views + [searchItem]
            : [overflowItem, infoItem]
        applyColumnSearch()
    }

    /// Highlights waiting in other buffers, at the end of the status row: the web's #636 chip,
    /// which rides its back button. The same total as the app-icon badge, less this buffer's own,
    /// which are on screen. Not beside the list, where the rows themselves show it.
    ///
    /// In the row rather than on the back button: iOS 26 drops a badge on a back button, a
    /// replacement button loses swipe-back, and a count written into the list's back-button title
    /// flashed or went missing as the push built the button.
    private var otherHighlights = 0 {
        didSet { if otherHighlights != oldValue { showHighlightCount() } }
    }

    private func showHighlightCount() {
        composer.showHighlightCount(isBesideList ? 0 : otherHighlights)
    }

    private static func backCount(_ state: ChatState, excluding key: BufferKey) -> Int {
        // `off` is the buffer list's "color is the only cue" mode — a number is exactly what it
        // turns down, so the count goes too, as the web's chip does.
        guard state.settings.string("look.buffer_list.unread_display", default: "full") != "off" else { return 0 }
        return state.totalHighlights - (state.buffers[key.id]?.highlights ?? 0)
    }

    /// This buffer's info sheet: its members, its settings, and searching just this buffer.
    ///
    /// Next to the menu rather than inside it: the sheet holds the member list and this buffer's
    /// settings, and it used to be one tap on the title — burying it a level down would have
    /// made the most-used sheet on this screen the slowest to reach.
    private lazy var infoItem: UIBarButtonItem = {
        let item = UIBarButtonItem(
            image: UIImage(systemName: "info.circle"),
            primaryAction: UIAction { [weak self] _ in self?.afterColumnSearch { $0.showBufferInfo() } }
        )
        item.accessibilityLabel = "Info"
        item.accessibilityHint = "Shows this buffer's info and settings"
        return item
    }()

    // The views as buttons, beside the list or in a vertical rail (`applyBarLayout`). Each ends a
    // column search first — see `afterColumnSearch`.

    /// Search as a button — on top of the list in a vertical rail, where there's no field.
    private lazy var searchItem = AppView.search.barItem { [weak self] in
        self?.afterColumnSearch { $0.showSearch(viewModel: $0.viewModel) }
    }
    private lazy var highlightsItem = AppView.highlights.barItem { [weak self] in
        self?.afterColumnSearch { $0.showHighlights(viewModel: $0.viewModel) }
    }
    private lazy var bookmarksItem = AppView.bookmarks.barItem { [weak self] in
        self?.afterColumnSearch { $0.showBookmarks(viewModel: $0.viewModel) }
    }
    /// A file picked in the browser goes into THIS composer, as from the menu — see
    /// `overflowItem`.
    private lazy var uploadsItem = AppView.uploads.barItem { [weak self] in
        self?.afterColumnSearch { $0.showUploadsHere() }
    }

    /// Browsing uploads works from any buffer; Add to Message only where a link may land.
    private func showUploadsHere() {
        guard takesUploads else { return showUploads(viewModel: viewModel) }
        showUploads(viewModel: viewModel) { [weak self] url in
            self?.composer.insert(url)
        }
    }

    // MARK: - Search (beside the list)

    /// Point the column search's results at the navigation controller this screen is in now.
    /// Re-wired rather than wired once: collapsing and expanding moves this screen between the
    /// split's two navigation controllers, and a jump has to go through the current one.
    ///
    /// Closes first: a jump replaces this screen, which is what presents the results.
    private func wireColumnSearch() {
        guard isBesideList, let navigationController else { return }
        navigationController.wireSearchResults(columnSearchResults, viewModel: viewModel, closesFirst: true) {
            [weak self] in
            self?.endColumnSearch()
        }
    }

    /// The results for the column's own search field, and the field. Built with the first
    /// beside-the-list layout — on iPad, every conversation — because the field has to be in the
    /// bar to be tapped. Neither loads anything until search is opened: the results fetch from
    /// their `viewDidLoad`.
    private lazy var columnSearchResults = MessageSearchViewController(
        viewModel: viewModel, presentation: .resultsController
    )

    private lazy var columnSearch = columnSearchResults.makeHostedSearchController()

    /// Take the column search down at once, without its animation. Returns whether there was one
    /// up.
    ///
    /// For whatever is about to replace this screen, or present over it. With this screen
    /// defining the presentation context, an open search is presented BY it: a sheet asked for
    /// meanwhile is refused as "already presenting", and swapping the screen out tears the
    /// search from the window mid-presentation. Unanimated so the dismissal can't still be
    /// running when that happens.
    @discardableResult
    func endColumnSearch() -> Bool {
        guard let search = navigationItem.searchController, search.isActive else { return false }
        UIView.performWithoutAnimation { search.isActive = false }
        return true
    }

    /// Run `action` once the column search is out of the way, so this screen can present again.
    ///
    /// ⚠ After the dismissal's transition completes, not a turn later: measured on iPad, a
    /// Highlights sheet asked for on the next runloop turn was still refused — unanimated or not,
    /// the dismissal hadn't finished.
    private func afterColumnSearch(_ action: @escaping (ChatViewController) -> Void) {
        let search = navigationItem.searchController
        guard endColumnSearch() else { return action(self) }
        let run = { [weak self] in
            guard let self else { return }
            action(self)
        }
        if let coordinator = search?.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in run() }
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    /// Carry the search field while beside the list; drop it on top of one.
    ///
    /// This screen's rather than the list's because of where the results land. The list's field
    /// can be drawn over here (`searchBarPlacementAllowsExternalIntegration`), but its results
    /// are still presented by the list — measured on iPad, a 320pt strip of results in the
    /// sidebar beside the field you're typing into. Owned here, with this screen defining the
    /// presentation context, they cover the conversation column instead.
    ///
    /// On top of the list the field goes: the phone's bar has no room for it, and search is in
    /// the "…" menu, as a sheet with its own bottom field.
    private func applyColumnSearch() {
        if isBesideList {
            definesPresentationContext = true
            navigationItem.searchController = columnSearch
            navigationItem.preferredSearchBarPlacement = .integrated
            // A Duo is `.phone`, and on a phone an integrated field may be folded into the
            // toolbar — this screen's bottom edge is the composer, so keep it in the bar.
            navigationItem.searchBarPlacementAllowsToolbarIntegration = false
            wireColumnSearch()
            return
        }
        // Nothing to take down if the field was never built.
        guard navigationItem.searchController != nil else { return }
        // Taken down before it's removed, and removed a turn later: this runs as the split
        // collapses, and pulling a search controller out from under its own dismissal mid-
        // transition is the shape of a UIKit crash NetNewsWire hit on a split changing layout.
        if columnSearch.isActive {
            columnSearch.isActive = false
            DispatchQueue.main.async { [weak self] in
                guard let self, !isBesideList else { return }
                navigationItem.searchController = nil
                definesPresentationContext = false
            }
            return
        }
        navigationItem.searchController = nil
        definesPresentationContext = false
    }

    /// The views menu, opposite the back button: the surfaces you *look at*, as against the
    /// buffer you're in. Search, Highlights, Bookmarks and Uploads — the set the desktop client
    /// keeps in its bottom toolbar (#49), now complete.
    ///
    /// Nothing account-scoped lives here. Sign-out sits in the buffer list's own menu,
    /// where the things that outlast the buffer you happen to be reading belong.
    ///
    /// **Members is deliberately not here.** It describes *this channel*, which is what the
    /// buffer-info sheet behind the info button is for — and that sheet already lists it. A
    /// second door to the same room, one that had to be conditioned on `buffer.kind` because
    /// a DM has nobody to list, only made this menu's contents depend on which buffer you
    /// happened to open. Everything left is app-scoped and present on every buffer, so the
    /// menu is now the same menu everywhere. The right-edge swipe remains as the shortcut.
    ///
    /// A bare "…" means "there's a menu here" on iOS, so nothing in it fires on tap.
    private lazy var overflowItem: UIBarButtonItem = {
        let actions: [UIMenuElement] = [
            // Unscoped, like everything else in this menu. Searching *this* buffer is a fact
            // about this buffer, so it lives in the buffer-info sheet behind the info button,
            // where the per-buffer things are — see `BufferInfoViewController`.
            AppView.search.action { [weak self] in
                guard let self else { return }
                showSearch(viewModel: viewModel)
            },
            AppView.highlights.action { [weak self] in
                guard let self else { return }
                showHighlights(viewModel: viewModel)
            },
            AppView.bookmarks.action { [weak self] in
                guard let self else { return }
                showBookmarks(viewModel: viewModel)
            },
            // The one entry here that can act on the buffer behind it: a file picked in the
            // browser goes into THIS composer. That's the whole reason the screen is worth
            // having on a phone, and it's why the closure is passed from here and not from the
            // buffer list, which has no composer to insert into.
            AppView.uploads.action { [weak self] in self?.showUploadsHere() },
        ]
        // Built once, not deferred: nothing in here varies at all now, let alone per press.
        // (The deferral this used to need was for Join, whose networks come and go; that's
        // the buffer sheet's "+" now, and a form rather than a menu.)
        let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: actions))
        item.accessibilityLabel = "More"
        return item
    }()

    // MARK: - Date-label invalidation

    /// Redraw when the meaning of a date label changes out from under it.
    ///
    /// `MessageRenderer.dayLabel` formats relatively ("Today", "Yesterday") and the result is
    /// baked into a cell at `cellForRowAt`. Nothing else invalidates it, so both of these are
    /// buffers-left-open cases that no unrelated state change would come along to fix — and a
    /// quiet buffer is exactly the one that gets no such change:
    ///
    /// - `NSCalendarDayChanged` — local midnight, or a time-zone change moving that boundary.
    ///   Past it, yesterday's divider would go on claiming to be "Today".
    /// - `NSLocale.currentLocaleDidChange` — a region change, after which the label should be
    ///   in the new locale's words. The formatter tracks it (`.autoupdatingCurrent`); this is
    ///   what gets the new string onto the screen.
    ///
    /// The rows themselves don't change — a divider carries an absolute `Date` — so this is a
    /// redraw, not a rebuild.
    ///
    /// Block-based rather than the selector form its keyboard neighbours use, because neither
    /// notification is guaranteed to be posted on the main thread and `queue: .main` is what
    /// makes the redraw safe. That form isn't auto-removed on dealloc, hence the tokens.
    private func observeDateLabelInvalidation() {
        dateLabelObservers = [Notification.Name.NSCalendarDayChanged, NSLocale.currentLocaleDidChangeNotification]
            .map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    holdingLine("day labels") { self.tableView.reloadData() }
                }
            }
    }

    /// Redraw when the appearance flips, for the one thing in a row that can't follow it.
    ///
    /// Same shape as the date labels above and for the same reason — a value baked into a cell
    /// at `cellForRowAt` that no unrelated state change would come along to correct — but with a
    /// different trigger. Nearly every color in the list is stored *unresolved* and re-resolves
    /// itself as the text draws; the typing row's keyboard symbol can't, because tinting an
    /// image is a draw and the grey goes into its pixels (`MessageRenderer.typingGlyph`). Left
    /// alone, flipping to dark while someone is typing leaves a light-mode glyph on the dark
    /// list until the row next rebuilds — and a quiet buffer with one steady typist is exactly
    /// the case that produces no rebuild, since the typing predicate compares nick lists and a
    /// list that hasn't changed doesn't reload.
    private func observeAppearanceInvalidation() {
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            // Every height is different under a new type size; the colours alone wouldn't be.
            self.measuredHeights.removeAll()
            self.holdingLine("appearance") { self.tableView.reloadData() }
        }
    }

    // MARK: - Keyboard

    private func observeKeyboard() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillChange),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillHide),
            name: UIResponder.keyboardWillHideNotification, object: nil
        )
    }

    /// The gap the composer keeps above the keyboard, so the capsule doesn't sit flush on
    /// the key row the way Messages never does. Only applied when the keyboard is actually
    /// up — at rest the composer sits on the safe-area edge with no extra gap.
    private static let keyboardGap: CGFloat = 8

    /// The guide tracks the keyboard's actual edge — appearance, height changes, and the
    /// interactive drag the notifications never hear about — so this no longer moves the
    /// composer. It reads the frame only to learn whether a docked keyboard is up, applies
    /// the gap accordingly, and keeps the newest message above the arriving keyboard.
    @objc private func keyboardWillChange(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboardOverlap = max(0, view.bounds.maxY - frame.minY - view.safeAreaInsets.bottom)
        composerBottom.constant = keyboardOverlap > 0 ? -Self.keyboardGap : 0
        // Asked before the layout pass below, which changes the table's bottom inset and so
        // changes the answer: measured against the reservation in force right now, this is
        // "is the reader at the tail as things currently stand", which is what decides whether
        // the keyboard should carry them. Note this notification also fires for frame changes
        // with the keyboard already up (emoji keyboard, predictive bar) — same question, and
        // the same answer is wanted there.
        let keepsPosition = keepsPositionWhileReading
        let distance = distanceFromBottom
        // `layoutIfNeeded` moves the composer to its new position and, in the same pass,
        // runs `viewDidLayoutSubviews` → `updateInsets` against that fresh frame. So
        // the inset isn't recomputed here — doing it before layout would read the old frame.
        view.layoutIfNeeded()
        // Everything below is for the keyboard's ARRIVAL. This notification also fires at
        // the tail of a dismissal with the end frame off-screen — and scrolling there
        // yanks a reader who dragged the keyboard away mid-history back to the bottom.
        guard keyboardOverlap > 0 else { return clampToContent() }
        // A keyboard raised by a Reply keeps the reader's place: the line they pointed at is the
        // context, and carrying them to the bottom loses it. The keeping itself is `updateInsets`'s,
        // where the reservation actually grows — the composer rides the keyboard guide, which
        // moves in its own layout pass — so there's nothing to do here but not carry them.
        if let line = replyKeepsPlace {
            trace("keyboard: reply hold line=\(line) distance=\(Int(distance))")
            applyLayout()
            return
        }
        trace("keyboard: \(keepsPosition ? "stays" : "carried to bottom") distance=\(Int(distance))")
        // `chat.keep_position_on_send` (#628) is written as a rule about sending, but on a
        // phone this is where it's felt: raising the keyboard to reply is what takes a reader
        // out of the history they were reading, well before they've typed anything. A reader
        // already following the live tail is still carried down — the keyboard would otherwise
        // cover the newest messages, which is the whole reason this scroll exists.
        guard !keepsPosition else { return }
        scrollToBottom()
        // The keyboard's arrival just parked the conversation at the bottom, so the jump
        // pill goes with it — stated here rather than left to the scroll's delegate tick,
        // which doesn't fire when the offset was already close enough to need no change.
        applyLayout()
    }

    /// Whether this screen should leave the reader where they are rather than carrying them to
    /// the newest message — `chat.keep_position_on_send` turned on, and the reader actually up
    /// in history rather than parked at the tail (where there's nothing to preserve).
    ///
    /// Inverted at the call sites, which read as "carry them down unless…". The setting is
    /// server-stored and shared with the browser, so the phone and the desktop can't disagree
    /// about the rule; what they differ on is where it bites, which is why this is a property
    /// here and a send-time test on the web.
    private var keepsPositionWhileReading: Bool {
        settings.bool("chat.keep_position_on_send", default: false) && !isNearBottom
    }

    /// The punctuation a nick picks up when it is completed — or Replied to — at the head of a
    /// line, per `input.completion.nick_suffix` (#133).
    ///
    /// Read off the store rather than this screen's `settings` copy, which is a snapshot taken
    /// in `apply(_:)`. That copy is current only because the dedupe predicate in
    /// `subscribeToState` happens to compare `settings` — a list that exists to keep this
    /// screen from rebuilding, has been narrowed twice already for exactly that reason, and
    /// says nothing about this. Settings is a sheet presented OVER this screen, so it is alive
    /// while the value changes; going to the store makes the freshness true by construction
    /// instead of by a neighbouring optimization's current shape.
    private var addressPunctuation: String {
        NickCompletion.addressPunctuation(viewModel.state.settings)
    }

    /// Where the line with `id` sits in the table's content, or nil when no row shows it.
    private func rowRect(of id: Int) -> CGRect? {
        guard let row = current?.rowIndex(containing: id) else { return nil }
        return tableView.rectForRow(at: tableIndex(for: row))
    }

    /// Whether any of `rect` is on screen between the composer's reservation and the bar's.
    private func isOnScreen(_ rect: CGRect) -> Bool {
        let insets = tableView.adjustedContentInset
        let nearEdge = tableView.contentOffset.y + insets.top
        let farEdge = tableView.contentOffset.y + tableView.bounds.height - insets.bottom
        return rect.maxY > nearEdge && rect.minY < farEdge
    }

    /// Scroll `rect` back under the bar when it sits past it — the least scroll that shows the
    /// whole of it, and none when it's already in view. In the flipped table a row's far edge is
    /// its `maxY`, and the viewport's is the bar's.
    private func reveal(_ rect: CGRect) {
        let farEdge = tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom
        guard rect.maxY > farEdge else { return }
        rideStartedAt = nil
        tableView.contentOffset.y += rect.maxY - farEdge
        clampToContent()
    }

    @objc private func keyboardWillHide() {
        replyKeepsPlace = nil
        keyboardOverlap = 0
        composerBottom.constant = 0
        view.layoutIfNeeded() // re-runs updateInsets via viewDidLayoutSubviews
        // The composer's reservation just shrank. At the bottom that can strand the offset
        // past the new maximum — held there indefinitely, per `clampToContent` — while
        // mid-history it's a no-op. Never a scroll: position survives the dismissal.
        clampToContent()
    }

    /// The table's insets, by hand (`contentInsetAdjustmentBehavior` is off): the composer's
    /// reservation — and the keyboard's, which the composer rides — at the content's START,
    /// which is the flipped table's top and the screen's bottom; the navigation bar's at the
    /// far end. A reader parked at the tail stays parked: a scroll view doesn't move its offset
    /// for a manual inset change, so the start is re-pinned when it was the position before.
    private func updateInsets() {
        // Never under a finger: the interactive keyboard dismiss lays out on every frame of the
        // drag, and pinning the offset inside it would cancel the rubber band each time.
        let still = !tableView.isTracking && !tableView.isDragging
        let distance = distanceFromBottom
        let atTail = distance <= 0.5 && still
        // A live reply's line (lurker#1248), and whether it's in view as things stand — asked
        // before the change, because that is what decides whether it should still be after.
        let held = still ? replyKeepsPlace.flatMap(rowRect(of:)) : nil
        let heldOnScreen = held.map(isOnScreen) ?? false
        let reserved = max(0, view.bounds.maxY - composer.frame.minY)
        let bar = view.safeAreaInsets.top
        if tableView.contentInset.top != reserved || tableView.contentInset.bottom != bar {
            tableView.contentInset = UIEdgeInsets(top: reserved, left: 0, bottom: bar, right: 0)
            tableView.verticalScrollIndicatorInsets = tableView.contentInset
            if atTail {
                scrollToBottom()
                // At the tail too: a reply to an older line up near the bar, with the keyboard
                // arriving, would otherwise push that line behind it.
                if let held, heldOnScreen { reveal(held) }
            } else if let held {
                // While a reply is live the rows keep their place relative to the composer, the
                // way Discord's list rides up with the keyboard: the reservation grows HERE, not
                // in the keyboard notification (the composer rides the keyboard guide, which
                // moves in its own layout pass), and left where they were on the screen the
                // keyboard would cover the line. A line that was in view stays in view — pushed
                // under the bar, it's brought back; one the reader had already scrolled past is
                // left there, so a later keyboard change (the emoji keyboard, the predictive
                // bar) never yanks them back to it.
                rideStartedAt = nil
                tableView.contentOffset.y = distance - tableView.adjustedContentInset.top
                clampToContent()
                if heldOnScreen { reveal(held) }
            }
        }
    }

    // MARK: - Per-message actions (#60)

    /// Long press a message → the actions sheet (`MessageActionsViewController`).
    ///
    /// A plain gesture recognizer rather than `contextMenuConfigurationForRowAt`, because a peek is
    /// a picture of the list and this list is rebuilt (`reloadData`) on every arriving message —
    /// see the sheet's own note for what that cost. The gesture is on the table, not the cell, so
    /// it survives cell reuse for free and doesn't have to be re-attached by whatever draws a row.
    ///
    /// Which actions a line offers is `MessageActions`' call, not this screen's: it lives in
    /// LurkerKit so the answer is unit-testable without a view controller, and so a second
    /// message-list style can't drift from this one — neither of them owns the menu.
    @objc private func messageLongPressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        // A sheet already up (the nick list, buffer info) means this press is somebody's
        // mis-tap through a dimmed screen, not a request for a second sheet.
        guard !isCovered
        else { return }
        let point = recognizer.location(in: tableView)
        guard let indexPath = tableView.indexPathForRow(at: point) else { return }
        let row = logicalRow(for: indexPath)
        guard rows.indices.contains(row) else { return }

        // A press that lands on a URL is about the URL — the line around it isn't what the finger
        // was on. Asked of the cell, which is the only thing that knows where its body sits.
        //
        // Hit-tested before the row is resolved to a message, not after: a row can render text
        // without standing for a single message — a consolidated run of topic changes, say — and
        // a URL in one of those is still a URL you can act on. Gating this on a message first made
        // long press do nothing at all there, while a plain tap opened the link.
        let cell = tableView.cellForRow(at: indexPath) as? MessageBodyHosting
        let message = rows[row].message
        // A press on a reaction chip is about the reactions: show who gave what, which is the
        // one thing a tap on a chip can't (it toggles yours).
        if let cell, let message, cell.reactionChip(at: recognizer.location(in: cell)) {
            composer.resignFirstResponder()
            haptic.impactOccurred()
            showReactions(for: message)
            return
        }
        let url = cell.flatMap { $0.linkURL(at: recognizer.location(in: $0)) }

        // The scope is read here, at press time, so the sheet's Save/Remove label reflects the
        // store as of the press rather than whenever the row was last drawn. It's then carried
        // to `runMessageAction` rather than re-read there — see that method.
        let scope = MessageActionScope(
            networkId: buffer.key.networkId,
            isBookmarked: message.map { viewModel.isBookmarked($0.id) } ?? false,
            target: buffer.key.target,
            support: viewModel.state.tagSupport(networkId: buffer.key.networkId),
            moderating: viewModel.state.moderates(in: buffer.key)
        )
        let subject = url.map(MessageActionsViewController.Subject.link)
            ?? message.map { .message($0, scope: scope) }
        guard let subject, let sheet = MessageActionsViewController(subject: subject) else { return }

        // The keyboard would otherwise stay up over the sheet. Every other sheet here opens at
        // `.medium()` and stays partly visible above it, but this one is sized to two or three
        // rows — shorter than the keyboard — so it can land entirely behind it, which is the
        // common case: mid-draft, keyboard up, long-press a line to reply to it.
        composer.resignFirstResponder()

        // The press has no other visible effect at the moment it fires — the row doesn't lift the
        // way a peek did — so the tap is what confirms it registered, before the sheet animates in.
        haptic.impactOccurred()
        sheet.onRun = { [weak self] key in
            guard let self else { return }
            if let url {
                runLinkAction(key, on: url)
            } else if let message {
                runMessageAction(key, on: message, scope: scope)
            }
        }
        present(sheet, animated: true)
    }

    /// Open / Copy / Share, for a press that landed on a link.
    private func runLinkAction(_ key: MessageActionKey, on url: URL) {
        MessageActions.run(
            key, on: url,
            context: LinkActionContext(
                open: { UIApplication.shared.openExternal($0) },
                copy: { UIPasteboard.general.url = $0 },
                share: { [weak self] url in self?.share(url) }
            )
        )
    }

    /// The system share sheet. Anchored to the composer on a regular-width layout, where a
    /// popover needs somewhere to point — an unanchored one is a runtime trap on iPad, not a
    /// cosmetic issue.
    private func share(_ url: URL) {
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = composer
        share.popoverPresentationController?.sourceRect = composer.bounds
        present(share, animated: true)
    }

    /// The platform half of the two actions: the composer, and the pasteboard. Called after the
    /// sheet has finished dismissing, which is what lets Reply raise the keyboard.
    /// `scope` is the one the SHEET WAS BUILT WITH, deliberately — not a fresh reading.
    ///
    /// It's what titled the row, and honoring it is what makes the button mean what it says.
    /// Re-reading here looks more current and is worse: a `bookmark-updated` echo from another
    /// device landing between the long press and the tap would invert the action, so a row
    /// reading "Save Message" sends an unsave. The user acted on what was on screen.
    private func runMessageAction(_ key: MessageActionKey, on message: Message, scope: MessageActionScope) {
        // The line as it stands NOW, not as the sheet was built: deleted under the sheet
        // (lurker#1013), it has no words to copy, answer or react to, and `run`'s own gate then
        // refuses those — while Save/Remove Bookmark still does what the row said.
        let message = Redactions.presenting([message], redactions: viewModel.state.redactions).first ?? message
        MessageActions.run(
            key, on: message, scope: scope,
            context: MessageActionContext(
                reply: { [weak self] message in self?.reply(to: message) },
                copy: { UIPasteboard.general.string = $0 },
                setBookmark: { [weak self] id, saved in
                    // Nothing changes on screen until the server's echo, so a save that went
                    // nowhere has to say so or it reads as a tap that missed (sweep L53).
                    guard let self else { return }
                    if viewModel.setBookmark(messageId: id, saved: saved) { return }
                    showNotice("Not connected — bookmark unchanged")
                },
                showProfile: { [weak self] nick in
                    // Safe to present straight away: the action sheet runs this from its own
                    // dismissal completion ("dismiss first, act second"), so nothing is on
                    // screen to refuse a second presentation.
                    guard let self, let networkId = buffer.networkId else { return }
                    showProfile(networkId: networkId, nick: nick)
                },
                react: { [weak self] message in self?.showReactions(for: message) },
                delete: { [weak self] message in self?.confirmDelete(of: message) }
            )
        )
    }

    /// Delete a line (lurker#1013): not undoable, so one confirm — the web's wording. Nothing
    /// changes on screen here: the row blanks when the network's REDACT comes back as a
    /// `message-redacted` frame, and a refusal lands in the buffer as an error line. A send that
    /// found no socket says so, as a bookmark's does (sweep L53).
    private func confirmDelete(of message: Message) {
        let alert = UIAlertController(
            title: "Delete this message?", message: "This can't be undone.", preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            guard let self else { return }
            if viewModel.redact(messageId: message.id) { return }
            showNotice("Not connected — message not deleted")
        })
        present(alert, animated: true)
    }

    /// Re-measure the visible rows' heights without reloading them — a chip row wrapped onto a
    /// different number of lines than the cell was measured with. Coalesced to one pass a runloop.
    private var remeasureQueued = false
    private func remeasureRows() {
        guard !remeasureQueued else { return }
        remeasureQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            remeasureQueued = false
            // A chip row above the reader growing a line moves their line down by it — the
            // lurch `apply` holds against, by another door.
            holdingLine("remeasure") { self.tableView.performBatchUpdates(nil) }
        }
    }

    /// Whether a sheet is up over this screen — ours, or one the navigation controller presented
    /// (the nick list, buffer info, a message's actions). A press or a drag that lands then is
    /// through a dimmed screen, not a request for a second sheet; and a second presentation while
    /// one is up is a runtime complaint. One answer for every gate that asks.
    private var isCovered: Bool {
        presentedViewController != nil || navigationController?.presentedViewController != nil
    }

    // MARK: - Swipe to reply (lurker#1248)

    /// The line a swipe took hold of, from `gestureRecognizerShouldBegin` to its end, and the
    /// table row it was on then. The row is looked up again per move (`swipedCell`): a line
    /// arriving mid-drag reloads the table and the table is newest-first, so the index the swipe
    /// started on belongs to a newer line a moment later — one the Reply gate never looked at.
    private var swipingRow: (message: Message, startedAt: IndexPath)?
    /// The line under the finger when it landed, and whether the list was still moving — read
    /// at the touch-down (`SwipeToReplyRecognizer.onTouchDown`), before any move: a line arriving
    /// between the touch and the slop reloads the newest-first table, and the point the finger
    /// landed on then names a neighbour. Nil for a touch on no line.
    private var swipeTouched: Message?
    private var swipeTouchedAt: CFTimeInterval = 0
    /// When the list last came to rest from a fling. A touch that lands within a beat of it
    /// — or stops it — is the reader catching the list, and never a swipe: the stop happens on
    /// the touch-down, in whichever order UIKit tells the table's pan and this one.
    private var decelerationEndedAt: CFTimeInterval = -1
    /// Whether the drag is past `swipeReach` — the haptic fires on the way out, once per crossing.
    private var swipeCrossed = false
    /// What the swiped row is showing, for a cell that replaces it mid-drag (a reload under a
    /// still finger recycles the cell; the replacement would sit home with no arrow).
    private var swipeShown: (offset: CGFloat, progress: CGFloat)?
    /// The screen's one medium tap — the swipe's crossing, a long press, a chip press.
    private let haptic = UIImpactFeedbackGenerator(style: .medium)
    /// How far the row travels before a release replies: about a thumb's width, Discord's reach.
    /// Past it the row keeps following the finger at a third of the pace: it has already said yes.
    private static let swipeReach: CGFloat = 64

    /// The cell showing the swiped line right now, by the line's id (the same re-resolution
    /// `flashRow` makes). The row it started on is tried first: nothing has reloaded in the common
    /// case, and the scan is over every hydrated row.
    private func swipedCell() -> CompactCell? {
        guard let swiping = swipingRow else { return nil }
        let started = logicalRow(for: swiping.startedAt)
        let row: Int?
        if rows.indices.contains(started), rows[started].message?.id == swiping.message.id {
            row = started
        } else {
            row = current?.rowIndex(containing: swiping.message.id)
        }
        // The jump's resolver also answers with a consolidated run that SPANS the id — a line
        // hidden mid-drag; its summary takes no Reply and must not slide.
        guard let row, rows[row].message?.id == swiping.message.id else { return nil }
        return tableView.cellForRow(at: tableIndex(for: row)) as? CompactCell
    }

    /// The swiped line's cell, for a swipe in progress — as a reload has just rebuilt it.
    private func swipedCell(in cell: UITableViewCell, at row: Int) -> CompactCell? {
        guard let swiping = swipingRow, rows.indices.contains(row),
              rows[row].message?.id == swiping.message.id
        else { return nil }
        return cell as? CompactCell
    }

    /// The row and the arrow where the finger is, and the haptic on the way past the reach.
    private func followSwipe(_ recognizer: SwipeToReplyRecognizer) {
        let reach = Self.swipeReach
        let travel = max(recognizer.translation(in: tableView).x * recognizer.sign, 0)
        // The crossing is tracked whether or not the row is on screen to show it (a reload
        // mid-drag can scroll it out), so a release decides on where the finger IS.
        let crossed = travel >= reach
        if crossed != swipeCrossed {
            swipeCrossed = crossed
            if crossed { haptic.impactOccurred() }
        }
        let offset = travel <= reach ? travel : reach + (travel - reach) / 3
        swipeShown = (offset * recognizer.sign, travel / reach)
        guard let cell = swipedCell(), let shown = swipeShown else { return }
        cell.showSwipe(offset: shown.offset, progress: shown.progress)
    }

    @objc private func messageSwiped(_ recognizer: SwipeToReplyRecognizer) {
        guard let swiping = swipingRow else { return }
        switch recognizer.state {
        case .began:
            swipeCrossed = false
            haptic.prepare()
            swipedCell()?.beginSwipe()
            // The move that began the pan is its first move — a fast flick's can already be past
            // the reach, with the lift the next event.
            followSwipe(recognizer)
        case .changed:
            followSwipe(recognizer)
        case .ended, .cancelled:
            // (A failed pan never reaches its action; `gestureRecognizerShouldBegin` drops what
            // a failed one left behind the next time it's asked.)
            let cell = swipedCell()
            swipingRow = nil
            swipeShown = nil
            cell?.settleSwipe(animated: true)
            // A release past the reach is the Reply the menu would have run — the same code, so
            // the composer ends up exactly as a tap on "Reply to alice" leaves it. The reach is
            // read off the final translation, not the last move: a drag that crossed and came
            // back lifts under it. A cancel (a call, the app backgrounding) replies to nothing,
            // however far the row had gone.
            let travel = max(recognizer.translation(in: tableView).x * recognizer.sign, 0)
            if recognizer.state == .ended, travel >= Self.swipeReach { reply(to: swiping.message) }
        default:
            break
        }
    }

    // MARK: - Replies (iOS #184)

    /// The reply this buffer's composer is writing, shown above the field. The next plain line
    /// or `/me` goes out as it. Lives with the composer whose draft it belongs to.
    ///
    /// Part of the draft (iOS #188), so it syncs and comes back with the text.
    /// The line a Reply was started on (lurker#1248), while the reply is live: the keyboard it
    /// raises, and the strip, grow the composer's reservation, and `updateInsets` keeps the
    /// reader's place across that instead of leaving the rows where they were on the screen —
    /// so the line stays in view rather than going under the keyboard. The keyboard arriving
    /// doesn't carry the reader down either (`keyboardWillChange`). Set by `reply(to:)`; ends
    /// with the pending reply (cancelled or sent) or the keyboard, whichever goes first — a reply
    /// that only addressed a nick has nothing pending, and its hold lasts the keyboard's session.
    private var replyKeepsPlace: Int?

    private var pendingReply: PendingReply? {
        didSet {
            guard oldValue != pendingReply else { return }
            if pendingReply == nil { replyKeepsPlace = nil }
            composer.showReply(pendingReply)
            saveDraft()
        }
    }

    /// Reply on a line — the web's `onReply`. A line the server stamped gets a real reply, pending
    /// above the composer. In a channel the composer also addresses its author, which is what a
    /// client without replies sees (and what the quote hides for us). On your own line, or in a
    /// DM, there's nobody to address: the tag is all it is, so it needs the network to carry one
    /// right now — re-checked here, at the tap, because the sheet was built before it.
    ///
    /// ⚠ Unlike the web, a channel reply needs its tag to go out too (`canReply`) before it's
    /// PENDING: the strip says "Replying to alice", and on a network that can't carry the tag right
    /// now that would be a promise the server then quietly breaks with a plain line. The address
    /// still goes in, which is all a reply there can be.
    private func reply(to message: Message) {
        guard let nick = message.nick, !nick.isEmpty else { return }
        let target = buffer.key.target
        let unaddressed = message.isSelf || Replies.isPrivate(target)
        let started = Replies.replyable(message, target: target)
            && viewModel.state.canReply(networkId: buffer.key.networkId)
        // Reply again to the same author in a channel: the address in the draft is still the one
        // the first Reply put there, so a cancel may still take it back.
        let keepsAddress = started && !unaddressed && pendingReply?.addressed == true
            && NickCompletion.sameNick(pendingReply?.nick ?? "", nick)
        // Any other pending reply goes first, with the `nick: ` its Reply put in the draft — or
        // the next line would go out still addressed to them, or as a reply to their line while
        // addressed to someone else. (The web leaves `bob: alice: ` here; this doesn't.)
        if pendingReply != nil, !keepsAddress { cancelReply() }
        // Before anything grows the composer — the strip, the keyboard this raises — and AFTER
        // the old reply went, since its going ends a hold: this one keeps the reader's place
        // (`updateInsets`). Not cleared on the way out — the keyboard notification isn't reliably
        // posted inside `becomeFirstResponder`, and a hold that ended with this call let the
        // carry through. It ends with the reply.
        replyKeepsPlace = message.id
        if started { pendingReply = Replies.pending(for: message, addressed: keepsAddress) }
        if !unaddressed {
            let inserted = composer.address(nick, punctuation: addressPunctuation)
            if inserted, started { pendingReply?.addressed = true }
        } else if started {
            composer.becomeFirstResponder()
        }
    }

    /// The bar's × (or Escape): drop the pending reply, and take back the `nick: ` its Reply put
    /// in the draft — only if the Reply put it there; one the user typed stays.
    private func cancelReply() {
        guard let reply = pendingReply else { return }
        pendingReply = nil
        if reply.addressed { composer.removeAddress(reply.nick, punctuation: addressPunctuation) }
    }

    /// Escape cancels a pending reply. Always registered, and switched by `canPerformAction`
    /// instead: UIKit caches a responder's `keyCommands`, so a list that grew when a reply started
    /// wasn't reliably seen until something else refreshed it. Unable to perform, the command
    /// stands aside and Escape does whatever it otherwise would.
    override var keyCommands: [UIKeyCommand]? {
        let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapePressed))
        escape.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [escape]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(escapePressed) { return pendingReply != nil }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func escapePressed() { cancelReply() }

    // MARK: - Draft (iOS #188)

    /// Set while the screen puts a draft in the composer itself — opening the buffer, or another
    /// device's write — so the reply that comes with it isn't saved straight back as an edit.
    private var isShowingDraft = false
    /// The stored draft as this screen last saw it, so only a change to it repaints the field.
    private var lastSeenDraft: ComposerDraft?

    /// Fill the composer with a draft: its text and its reply. Nil empties both.
    private func showDraft(_ draft: ComposerDraft?) {
        isShowingDraft = true
        defer { isShowingDraft = false }
        let draft = draft ?? ComposerDraft()
        if composer.text != draft.body {
            // What the channel was told about is gone: another device's draft replaced it, and a
            // `paused` would describe text nobody is writing. (Android's ComposerState.restore.)
            endTyping()
            composer.restore(draft.body)
        }
        pendingReply = draft.reply
    }

    /// The composer changed — save it as this buffer's draft.
    private func saveDraft() {
        guard !isShowingDraft else { return }
        viewModel.editDraft(
            buffer.key,
            ComposerDraft(body: composer.text, reply: pendingReply),
            composing: composer.isComposing
        )
    }

    /// The stored draft changed — another device's write, a snapshot, or this screen's own
    /// flush coming back (which matches the field, and changes nothing).
    ///
    /// ⚠⚠ Never over an edit of the user's the server hasn't heard, nor mid-composition — the
    /// view model drops those writes, and this asks it rather than trusting the store's copy,
    /// which the drop never touched. A write that lands between your pauses does repaint: last
    /// write wins, as on the web.
    private func storedDraftChanged(_ draft: ComposerDraft?) {
        guard draft != lastSeenDraft else { return }
        lastSeenDraft = draft
        guard !viewModel.isDraftProtected(buffer.key) else { return }
        showDraft(draft)
    }

    /// Jump to a reply's quoted line, in this buffer — a tap on the quote. Through the same jump
    /// a highlight takes (#42): straight there when it's loaded, an `around` slice when it isn't.
    private func jumpToMessage(_ id: Int) {
        scroll.jumpTo(id)
        startJump()
    }

    /// The reaction sheet for a line (iOS #183): who reacted with what, and a way to add yours.
    private func showReactions(for message: Message) {
        guard !isCovered else { return }
        present(
            ReactionSheetViewController(
                viewModel: viewModel, message: message,
                networkId: buffer.key.networkId, target: buffer.key.target
            ),
            animated: true
        )
    }

    /// What the rows need to draw reaction chips. Read from the store at draw time — the
    /// screen's dedupe lets a reaction through on `reactionsRevision`, so this is current.
    private var reactionContext: ReactionContext {
        let networkId = buffer.key.networkId
        let target = buffer.key.target
        return ReactionContext(
            groups: { [weak self] message in
                guard let self, Reactions.canCarry(message, networkId: networkId) else { return [] }
                return viewModel.state.reactionGroups(for: message.id)
            },
            canToggle: { [weak self] message in
                // Once per row: the group already says whether it's ours.
                let support = self?.viewModel.state.tagSupport(networkId: networkId) ?? .nothing
                return { group in Reactions.canToggle(mine: group.mine, on: message, target: target, support: support) }
            },
            showsAdd: { message in Reactions.lineTakes(message, target: target) },
            onToggle: { [weak self] message, value in
                guard let self else { return }
                // The chip doesn't move until the network echoes it, so the tap is acknowledged
                // here — and a send that went nowhere says so the same way, rather than nothing.
                if viewModel.toggleReaction(value, on: message, in: buffer.key) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            },
            onOpen: { [weak self] message in self?.showReactions(for: message) },
            onHeightChange: { [weak self] in self?.remeasureRows() }
        )
    }

    // MARK: - UITableViewDataSource

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    // MARK: - Measured heights survive a reload

    /// The height each row was last displayed at, by the row's identity. `reloadData` throws the
    /// table's own measurements away and re-estimates every row it isn't showing — and the
    /// reader's line is restored by summing the rects of the rows between the content's start
    /// and it, so an estimate there is a shove by exactly its error. The trace showed it: one
    /// live line appended, `restore … moved=-140`, the viewport jumping a hundred and forty
    /// points under a reader who had just landed on their first unread. Handing the table what
    /// it measured makes those sums exact for every row that has ever been on screen.
    private var measuredHeights: [String: CGFloat] = [:]

    /// A row's identity for the cache: its message, or which marker it is. A row that renders
    /// differently later (a preview landing) is re-measured when it's next displayed.
    private func heightKey(_ row: MessageRow) -> String {
        if let id = row.anchorId { return "m\(id)" }
        switch row {
        case .unreadDivider: return "unread"
        case .dateDivider(let day): return "d\(day.timeIntervalSince1970)"
        case .startOfHistory: return "start"
        case .clearedDivider: return "cleared"
        case .awayDivider: return "away"
        case .backDivider: return "back"
        case .typing: return "typing"
        case .bubble, .line, .consolidated: return "e\(rows.firstIndex(of: row) ?? -1)"
        }
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        let row = logicalRow(for: indexPath)
        guard rows.indices.contains(row) else { return }
        measuredHeights[heightKey(rows[row])] = cell.bounds.height
        // A swipe still under the finger, on a cell a reload just rebuilt for its line.
        if let shown = swipeShown, let swiped = swipedCell(in: cell, at: row) {
            swiped.beginSwipe()
            swiped.showSwipe(offset: shown.offset, progress: shown.progress)
        }
    }

    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        let row = logicalRow(for: indexPath)
        guard rows.indices.contains(row), let height = measuredHeights[heightKey(rows[row])] else {
            return Self.unmeasuredRowEstimate
        }
        return height
    }

    /// A compact line and its gap, roughly — only ever for a row that has never been on screen.
    private static let unmeasuredRowEstimate: CGFloat = 44

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = logicalRow(for: indexPath)
        let cell = listRenderer.cell(for: rows[row], at: row, in: tableView, context: listContext)
        // Flipped back inside the flipped table, so its content reads the right way up. Every
        // dequeue, since a reused cell keeps whatever transform it last had.
        cell.transform = Self.flip
        return cell
    }

    /// The vertical flip that makes the table bottom-anchored. Applied to the table, and undone
    /// on each cell and on the placeholder behind them.
    private static let flip = CGAffineTransform(scaleX: 1, y: -1)

    /// The table's row for a row of `rows`, and back: the table serves the newest first.
    private func tableIndex(for row: Int) -> IndexPath {
        IndexPath(row: rows.count - 1 - row, section: 0)
    }

    private func logicalRow(for indexPath: IndexPath) -> Int {
        rows.count - 1 - indexPath.row
    }

    /// What the renderer needs from this screen to draw a row.
    private var listContext: MessageListContext {
        MessageListContext(
            networkName: { [weak self] message in self?.networkName(for: message) },
            highlighter: nickHighlighter,
            modePrefixes: modePrefixes,
            settings: settings,
            traits: traitCollection,
            isStatusRow: { [weak self] index in self?.isStatusRow(index) ?? false },
            row: { [weak self] index in
                guard let self, rows.indices.contains(index) else { return nil }
                return rows[index]
            },
            revealedSpoilers: { [weak self] message in self?.revealedSpoilers[message.id] ?? [] },
            onToggleSpoiler: { [weak self] message, ordinal in
                self?.toggleSpoiler(message, ordinal: ordinal)
            },
            onOpenMedia: { [weak self] previews, at in
                self?.openMediaViewer(previews, at: at)
            },
            onJumpToReply: { [weak self] quote in self?.jumpToMessage(quote.id) },
            reactions: reactionContext,
            previews: previewContext,
            displayName: { [weak self] nick in
                guard let self else { return nil }
                return viewModel.state.displayName(networkId: buffer.networkId, nick: nick)
            },
            plainName: { [weak self] nick in
                guard let self else { return nil }
                return viewModel.state.plainDisplayName(networkId: buffer.networkId, nick: nick)
            },
            avatars: avatarSpec.map { spec in
                AvatarContext(
                    // The size follows the traits, which can change without an `apply` (Dynamic
                    // Type rebuilds the cells); cheap, the font metrics are cached.
                    size: NickAvatarView.size(
                        spacing: MessageRenderer.CompactSpacing(CompactDensity(settings: settings), traits: traitCollection),
                        traits: traitCollection
                    ),
                    model: viewModel,
                    spec: spec,
                    onTap: { [weak self] message in self?.avatarTapped(message) }
                )
            }
        )
    }

    /// What a row's tile is (lurker#607), or nil while `look.message.avatars` is off. Snapshotted
    /// per apply rather than built per row, like `modePrefixes`: the active set is resolved once
    /// (it walks every set) and the state it reads is the one the rows were built from.
    private var avatarSpec: ((Message) -> NickAvatarView.Spec)?

    private func refreshAvatarSpec(_ state: ChatState) {
        guard CompactDensity.avatarsOn(state.settings) else {
            avatarSpec = nil
            return
        }
        let active = viewModel.avatarSets.active(settings: state.settings)
        let stopChars = AvatarSets.stopChars(settings: state.settings)
        let networkId = buffer.networkId
        avatarSpec = { [weak self] message in
            NickAvatarView.spec(
                for: message, networkId: networkId, state: state, active: active, stopChars: stopChars,
                networkName: self?.networkName(for: message),
                // The list's own traits at the moment the row is built: the ink is read off a
                // dynamic colour, and `.current` is not the list's while a cell is configured.
                traits: self?.traitCollection ?? .current
            )
        }
    }

    /// A tap on a tile opens the profile (lurker#1203) — the one-tap "who is this"; the row's long
    /// press keeps the actions. The web's tile opens its nick menu, which the apps don't have. On a
    /// re-attributed relay line the profile is the bridge's, as the action sheet's is
    /// (`MessageActions.profileSubject`): the bot is the only real IRC entity in the line.
    private func avatarTapped(_ message: Message) {
        guard let networkId = buffer.networkId, let who = message.relayBot ?? message.nick, !who.isEmpty
        else { return }
        showProfile(networkId: networkId, nick: who)
    }

    /// Which spoilers the reader has opened, by message id and then by the spoiler's ordinal
    /// within that message.
    ///
    /// Lives here rather than on the cell because cells are recycled: a reveal stored on one
    /// would reappear on whatever message scrolled into its place. Keyed by message id rather
    /// than row index for the same reason in the other direction — backlog loading above shifts
    /// every index, and a reveal would slide onto a different line.
    ///
    /// Session-scoped and never pruned. A revealed spoiler is a few bytes against a buffer's
    /// worth of messages, and forgetting one because the reader scrolled away would re-hide
    /// something they had deliberately opened.
    private var revealedSpoilers: [Int: Set<Int>] = [:]

    /// Toggle, not just reveal: a second tap puts the box back. The web reveals one-way, on the
    /// reasoning that nobody expects to re-hide — but that's a consequence of its state living
    /// in a component instance, and having to store this explicitly makes taking it back free.
    private func toggleSpoiler(_ message: Message, ordinal: Int) {
        var opened = revealedSpoilers[message.id] ?? []
        if opened.contains(ordinal) { opened.remove(ordinal) } else { opened.insert(ordinal) }
        revealedSpoilers[message.id] = opened.isEmpty ? nil : opened

        // Redraw just this row. `reconfigureRows` re-runs `cellForRowAt` on the existing cell
        // without the fade `reloadRows` animates, and without releasing the cell — which on a
        // live buffer is what keeps the tap from shifting the content under the reader's thumb.
        // The height can't change: hidden and revealed are the same glyphs, only recoloured.
        guard let index = rows.firstIndex(where: { $0.message?.id == message.id }) else { return }
        tableView.reconfigureRows(at: [tableIndex(for: index)])

    }


    /// Show a message's pictures full-screen, positioned on the one that was tapped.
    ///
    /// ⚠ Presented from the screen rather than from the cell, which has no business knowing how
    /// to put a view controller on screen — the same split `onToggleSpoiler` uses.
    private func openMediaViewer(_ previews: [LinkPreview], at index: Int) {
        guard !previews.isEmpty else { return }
        present(
            MediaViewerController(previews: previews, startAt: index, model: viewModel),
            animated: true)
    }

    /// Link previews for this screen, or nil when both features are off.
    ///
    /// Nil rather than a context reporting `isEnabled == false`, so the default case — both
    /// settings off — can't reach any of the preview machinery at all, not even to be told no.
    private var previewContext: PreviewContext? {
        // ⚠⚠ ANDed with the instance feature flag, exactly as priming is. These settings are
        // server-side and NOT device-split, so a `true` stored against an instance that has
        // `LURKER_LINK_PREVIEWS` on travels to one that doesn't — where the routes aren't even
        // mounted and the settings rows are hidden. Priming already refuses that case; without
        // the same test here the render path and the fetch path disagree about whether the
        // feature exists, which is the defect class this feature keeps producing.
        guard viewModel.features.linkPreviews else { return nil }
        let inlineMedia = settings.bool("chat.inline_media.enabled", default: false)
        let linkPreviews = settings.bool("chat.link_previews.enabled", default: false)
        guard inlineMedia || linkPreviews else { return nil }
        return PreviewContext(
            store: viewModel.linkPreviews,
            model: viewModel,
            inlineMedia: inlineMedia,
            linkPreviews: linkPreviews
        )
    }

    /// URLs whose state has moved since the last reload — see `previewsResolved`. Held rather
    /// than acted on immediately so a run of answers costs one reload, and so a deferral (a
    /// gesture in progress) doesn't lose what it was going to redraw.
    private var movedPreviewUrls: Set<String> = []
    /// Whether a coalesced reload is already booked for this runloop turn.
    private var previewReloadScheduled = false

    /// Preview state moved for `urls` — somewhere, not necessarily here.
    ///
    /// ⚠⚠ Coalesced to ONE reload per runloop turn rather than run inline. The store answers per
    /// batch (deliberately — see its own note), so a priming burst of N URLs arrives as
    /// `ceil(N / 20)` separate calls, and each one used to rebuild every visible cell.
    ///
    /// ⚠ And deliberately no longer than that. A debounce long enough to merge *across* batches
    /// would have to exceed their 600ms pacing, which is precisely the delay the per-batch
    /// callback exists to avoid: the first batch's images would sit unpainted waiting for a
    /// window that keeps being pushed out by the next one. Same-turn coalescing is free; the real
    /// saving is refusing the reload altogether, which `reloadVisibleForPreviews` decides.
    private func previewsResolved(_ urls: Set<String>) {
        movedPreviewUrls.formUnion(urls)
        guard !previewReloadScheduled else { return }
        previewReloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            previewReloadScheduled = false
            reloadVisibleForPreviews()
        }
    }

    /// Re-lay-out the visible rows because preview METADATA arrived for something they show.
    ///
    /// A reload rather than a redraw: a row that had no attachment now has one, which changes
    /// its height, and a self-sizing cell only remeasures on reload. Confined to what's on
    /// screen — an off-screen row is measured correctly whenever it's dequeued.
    ///
    /// Note this fires for metadata only, never for image bytes. Because every attachment's
    /// height is fixed by its metadata, an image arriving can't change a height, so it's
    /// assigned straight into its view — see `MessageAttachmentsView.apply`.
    ///
    /// `withoutAnimation` because the alternative is every visible row crossfading whenever any
    /// one image finishes, which reads as the list glitching rather than as content arriving.
    private func reloadVisibleForPreviews() {
        // Never mid-gesture. Reloading rows out from under an active drag or a decelerating
        // fling remeasures self-sizing cells, the content size moves, and the in-flight scroll
        // animation resolves against the new geometry — which is what reset scroll to the bottom.
        //
        // ⚠ `movedPreviewUrls` is kept, not cleared: the URLs are still owed a redraw, and
        // `flushPendingPreviewReload` comes back for them when the list settles. A row already ON
        // SCREEN when metadata landed is not re-dequeued when the gesture ends, so dropping them
        // here left it bare until it left the viewport and returned.
        guard !tableView.isDragging, !tableView.isDecelerating else { return }
        guard let visible = tableView.indexPathsForVisibleRows, !visible.isEmpty else { return }

        // ⚠⚠ Does any of this belong to what is ON SCREEN? The store is shared by every buffer,
        // so without this test links resolving in one channel rebuilt the reader's view of
        // another — every `CompactCell` and every `MessageAttachmentsView` subtree discarded and
        // remade, a touch in progress on a link or an image cancelled, and the reader re-pinned
        // to the bottom, once per batch for the length of a connect burst. Parsing the URLs out
        // of a dozen visible rows costs a great deal less than rebuilding them.
        //
        // ⚠ And then only the rows that matched, not the screenful they sit in. A row nobody
        // resolved anything for cannot change height, so rebuilding it is the same waste at
        // smaller scale — and it is the scale that actually reaches the reader, since priming
        // runs outward from the frame they are looking at: their own buffer is what matches on
        // batch 1 of a burst, and a finger resting on one of its images would be thrown off by a
        // link resolving three rows away.
        let moved = movedPreviewUrls
        movedPreviewUrls = []
        guard !moved.isEmpty else { return }
        let affected = visible.filter { mentionsAny(of: moved, at: logicalRow(for: $0)) }
        guard !affected.isEmpty else { return }

        // Two ways to stay where you are, and which one applies is the reader's position.
        //
        // At the tail: a preview appearing grows the row, and `reloadRows` preserves
        // `contentOffset` — so the reader gets pushed up by however tall the attachment is and
        // the image they were waiting for lands off screen. Follow it down, as a live append does.
        //
        // ⚠ Anywhere else: the same growth happens ABOVE them, and offset-preservation moves the
        // line they are reading down the screen by exactly that much. That is the lurch #42
        // removed from `apply`, arriving by another door — so the same anchors answer it.
        holdingLine("previews \(affected.count)") { tableView.reloadRows(at: affected, with: .none) }
    }

    /// Run a change that can move row heights, keeping the reader where they were. Two ways to
    /// stay put, and which applies is the reader's position: at the tail, growth below the fold
    /// would push them up off the newest line, so follow it down as a live append does;
    /// anywhere else the same growth happens ABOVE them and offset-preservation moves the line
    /// they're reading down the screen by exactly that much — the lurch #42 removed from
    /// `apply`, so the same anchors answer it.
    private func holdingLine(_ what: @autoclosure () -> String, _ change: () -> Void) {
        let wasNearBottom = followsTail
        let anchors = wasNearBottom ? [] : visibleAnchors()
        var restored = false
        UIView.performWithoutAnimation {
            change()
            tableView.layoutIfNeeded()
            if !wasNearBottom { restored = restorePosition(anchoredTo: anchors) }
        }
        if wasNearBottom { scrollToBottom() }
        trace("\(what()): nearBottom=\(wasNearBottom) anchors=\(anchors.count) restored=\(restored)")
    }

    /// Whether the row at `index` shows any of `urls` — the test that decides whether a batch of
    /// resolutions has anything to do with this screen.
    ///
    /// Reads the addresses out of the message the same way the renderer does, through
    /// `PreviewSelection`, so the two can't disagree about what a row mentions. Rows that aren't
    /// messages, and every row at all when the feature is off, answer no for free.
    ///
    /// ⚠ Through `MessageRow.message`, which is exhaustive over the enum, rather than a switch of
    /// its own with a `default`. A new message-bearing row case would compile clean against the
    /// default and quietly answer "mentions nothing" — so its previews would never repaint while
    /// it was on screen, only once it had left the viewport and come back, which is the exact bug
    /// `flushPendingPreviewReload` exists to close.
    private func mentionsAny(of urls: Set<String>, at index: Int) -> Bool {
        guard let previews = previewContext, previews.isEnabled, rows.indices.contains(index)
        else { return false }
        guard let message = rows[index].message, PreviewSelection.isPreviewable(message.type)
        else { return false }
        return PreviewSelection.urls(
            in: message.text,
            inlineMedia: previews.inlineMedia,
            linkPreviews: previews.linkPreviews
        ).contains(where: urls.contains)
    }

    /// Run a deferred preview reload once scrolling stops.
    private func flushPendingPreviewReload() {
        guard !movedPreviewUrls.isEmpty else { return }
        reloadVisibleForPreviews()
    }

    /// Whether the row at `index` is status narration (see `MessageRow.isStatus`). Out-of-range
    /// reads as "not status", which is what gives the first and last rows their outer edge.
    private func isStatusRow(_ index: Int) -> Bool {
        rows.indices.contains(index) && rows[index].isStatus
    }

    /// What to call the network a nick-less line belongs to.
    ///
    /// Two sources, because two different lines need it: a system line is app-scoped and
    /// carries the network it's *about* in `originNetworkId`, while server text carries
    /// nothing and simply belongs to whichever server buffer we're looking at.
    private func networkName(for message: Message) -> String? {
        (message.originNetworkId ?? buffer.networkId).flatMap { networks[$0]?.name }
    }

}

extension ChatViewController: UIGestureRecognizerDelegate {
    /// The swipe to reply begins only on a line the actions menu would offer Reply on — the kit's
    /// one rule (`MessageActions.replyAction`), asked at the row the finger LANDED on. A line with
    /// no Reply doesn't move: a row that slid out and sprang back having done nothing would read
    /// as a gesture that missed, where a row that stays put reads as a row that has none.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let swipe = gestureRecognizer as? SwipeToReplyRecognizer else { return true }
        // Whatever a swipe that failed after this said yes (pre-empted by the members edge, say)
        // left behind: its action never ran to clear it.
        swipingRow = nil
        // The direction again, on the pan's own translation: the recognizer read it at its slop,
        // but a pan can begin on a move it never saw — see `SwipeToReplyRecognizer.slop`.
        let translation = swipe.translation(in: tableView)
        guard SwipeToReplyRecognizer.isSwipe(dx: translation.x, dy: translation.y, sign: swipe.sign) else { return false }
        // A sheet already up (the nick list, buffer info) means this drag is through a dimmed
        // screen, as for the long press. A touch that caught a moving list (the rest came within
        // a beat of it, or because of it) is the catch, whatever the finger did next.
        guard !isCovered, decelerationEndedAt < swipeTouchedAt - 0.1 else { return false }
        // The line the finger LANDED on, found again by id: a line arriving since reloaded the
        // newest-first table, and the point names a neighbour now. A line with no id (ephemeral)
        // couldn't be followed through a reload — and every line the menu's rule says yes to in a
        // channel is a stored one, so nothing real is refused.
        guard let touched = swipeTouched, touched.id != 0,
              let row = current?.rowIndex(containing: touched.id),
              rows.indices.contains(row), let message = rows[row].message, message.id == touched.id
        else { return false }
        let indexPath = tableIndex(for: row)
        guard tableView.cellForRow(at: indexPath) is CompactCell else { return false }
        let canReply = viewModel.state.canReply(networkId: buffer.key.networkId)
        guard MessageActions.replyAction(for: message, target: buffer.key.target, canReply: canReply) != nil
        else { return false }
        swipingRow = (message, indexPath)
        return true
    }
}
