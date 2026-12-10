// Copyright (c) 2026 Brad Root
// SPDX-License-Identifier: MPL-2.0

import XCTest
@testable import LurkerKit

/// Custom categories and folding end to end (lurker#1531, lurker#1432): the frames in, the state
/// they build, the messages out, and the `/category` verb.
@MainActor
final class CategoriesTests: XCTestCase {

    private func entry(_ id: Int, _ target: String, net: Int = 2) -> CategoryEntry {
        CategoryEntry(networkId: net, target: target, bufferId: id)
    }

    private let work = BufferCategory(
        id: 5, name: "Work", buffers: [CategoryEntry(networkId: 1, target: "#ops", bufferId: 11)]
    )
    private let side = BufferCategory(id: 6, name: "Side Projects", collapsed: true)

    // MARK: - Wire in

    func testCategoriesChangedParsesEveryCategoryInOrder() {
        let frame = FrameParser.parseWs(
            ##"{"kind":"categories-changed","categories":[{"id":5,"name":"Work","collapsed":false,"buffers":[{"networkId":2,"target":"#ops","bufferId":41},{"networkId":3,"target":"bob","bufferId":7}]},{"id":9,"name":"Empty","collapsed":true,"buffers":[]}],"sections":{"friends":{"collapsed":true},"favorites":{"collapsed":false}}}"##
        )
        guard case let .categoriesChanged(categories, sections) = frame else {
            return XCTFail("expected categoriesChanged, got \(frame)")
        }
        XCTAssertEqual(categories, [
            BufferCategory(id: 5, name: "Work", buffers: [entry(41, "#ops"), entry(7, "bob", net: 3)]),
            BufferCategory(id: 9, name: "Empty", collapsed: true),
        ])
        XCTAssertEqual(sections, SectionFolds(friends: true, favorites: false))
    }

    func testAFrameThatDoesNotStateASectionLeavesItUnstated() {
        // Absent is not "open": a default there would unfold a section the user folded.
        let bare = FrameParser.parseWs(##"{"kind":"categories-changed","categories":[]}"##)
        guard case let .categoriesChanged(categories, sections) = bare else {
            return XCTFail("expected categoriesChanged, got \(bare)")
        }
        XCTAssertTrue(categories.isEmpty)
        XCTAssertEqual(sections, .unstated)

        let half = FrameParser.parseWs(
            ##"{"kind":"categories-changed","categories":[],"sections":{"favorites":{"collapsed":true},"friends":{}}}"##
        )
        guard case let .categoriesChanged(_, halfSections) = half else {
            return XCTFail("expected categoriesChanged, got \(half)")
        }
        XCTAssertEqual(halfSections, SectionFolds(friends: nil, favorites: true))
    }

    func testACategoryWithoutAnIdIsNotKept() {
        let frame = FrameParser.parseWs(
            ##"{"kind":"categories-changed","categories":[{"name":"Ghost","buffers":[]},{"id":2,"name":"Real","buffers":[]}]}"##
        )
        guard case let .categoriesChanged(categories, _) = frame else {
            return XCTFail("expected categoriesChanged, got \(frame)")
        }
        XCTAssertEqual(categories.map(\.name), ["Real"])
    }

    func testARepeatedCategoryIdKeepsTheFirst() {
        let frame = FrameParser.parseWs(
            ##"{"kind":"categories-changed","categories":[{"id":2,"name":"One","buffers":[]},{"id":2,"name":"Two","buffers":[]}]}"##
        )
        guard case let .categoriesChanged(categories, _) = frame else {
            return XCTFail("expected categoriesChanged, got \(frame)")
        }
        XCTAssertEqual(categories.map(\.name), ["One"])
    }

    func testNetworkCollapsedChangedNeedsBothFields() {
        XCTAssertEqual(
            FrameParser.parseWs(##"{"kind":"network-collapsed-changed","networkId":4,"collapsed":true}"##),
            .networkCollapsedChanged(networkId: 4, collapsed: true)
        )
        XCTAssertEqual(
            FrameParser.parseWs(##"{"kind":"network-collapsed-changed","networkId":4}"##), .ignored
        )
        XCTAssertEqual(
            FrameParser.parseWs(##"{"kind":"network-collapsed-changed","collapsed":true}"##), .ignored
        )
    }

    // MARK: - Store

    func testCategoriesChangedReplacesWholesaleAndMarksThemKnown() {
        let store = LurkerStore()
        XCTAssertFalse(store.state.categoriesKnown, "an older server never says")
        store.apply(.categoriesChanged([work, side], sections: .unstated))
        XCTAssertEqual(store.state.categories.map(\.name), ["Work", "Side Projects"])
        XCTAssertTrue(store.state.categoriesKnown)
        // A later frame replaces: a delete and a reorder are the same frame.
        store.apply(.categoriesChanged([side], sections: .unstated))
        XCTAssertEqual(store.state.categories, [side])
        // An empty list is still the server speaking.
        store.apply(.categoriesChanged([], sections: .unstated))
        XCTAssertTrue(store.state.categories.isEmpty)
        XCTAssertTrue(store.state.categoriesKnown)
    }

    func testSectionFoldsFollowOnlyWhatAFrameStates() {
        let store = LurkerStore()
        store.apply(.categoriesChanged([], sections: SectionFolds(friends: true, favorites: true)))
        XCTAssertEqual(store.state.foldedSections, [.friends, .favorites])
        // Friends unstated: it stays folded while Favorites opens.
        store.apply(.categoriesChanged([], sections: SectionFolds(friends: nil, favorites: false)))
        XCTAssertEqual(store.state.foldedSections, [.friends])
        store.apply(.categoriesChanged([], sections: .unstated))
        XCTAssertEqual(store.state.foldedSections, [.friends])
    }

    func testCategoryLookups() {
        let store = LurkerStore()
        store.apply(.categoriesChanged([work, side], sections: .unstated))
        // Keyed as favorites are: the buffer key folds case.
        XCTAssertEqual(store.state.category(of: BufferKey(networkId: 1, target: "#OPS"))?.id, 5)
        XCTAssertNil(store.state.category(of: BufferKey(networkId: 2, target: "#ops")), "another network's #ops")
        XCTAssertEqual(store.state.category(named: "  side   projects ")?.id, 6)
        XCTAssertNil(store.state.category(named: "Side"))
    }

    func testACategoryEntryFollowsABufferRename() {
        let store = LurkerStore()
        store.apply(.categoriesChanged(
            [BufferCategory(id: 5, name: "People", buffers: [entry(41, "zed"), entry(7, "#alpha")])],
            sections: .unstated
        ))
        store.apply(.bufferRenamed(
            networkId: 2, from: "zed", to: "zed_", bufferId: 41, merged: false, mergedFromBufferId: nil
        ))
        XCTAssertEqual(store.state.categories[0].buffers.map(\.target), ["zed_", "#alpha"])
        XCTAssertEqual(store.state.categories[0].buffers.map(\.bufferId), [41, 7], "identity untouched")
    }

    func testTheSnapshotStatesEachNetworksFoldAndAFrameReplacesIt() {
        let store = LurkerStore()
        let folded = FrameParser.parseWs(
            ##"{"kind":"snapshot","networks":[{"networkId":2,"state":"connected","nick":"me","channels":[],"collapsed":true},{"networkId":3,"state":"connected","nick":"me","channels":[]}]}"##
        )
        XCTAssertFalse(store.state.networkFoldKnown)
        store.apply(folded)
        XCTAssertEqual(store.state.foldedNetworks, [2])
        XCTAssertTrue(store.state.networkFoldKnown)

        store.apply(.networkCollapsedChanged(networkId: 3, collapsed: true))
        store.apply(.networkCollapsedChanged(networkId: 2, collapsed: false))
        XCTAssertEqual(store.state.foldedNetworks, [3])

        // Opened on another device while this one was away: the next snapshot says so.
        let opened = FrameParser.parseWs(
            ##"{"kind":"snapshot","networks":[{"networkId":3,"state":"connected","nick":"me","channels":[],"collapsed":false}]}"##
        )
        store.apply(opened)
        XCTAssertTrue(store.state.foldedNetworks.isEmpty)
    }

    func testAServerThatPredatesTheFoldSaysNothingAboutIt() {
        let store = LurkerStore()
        store.apply(FrameParser.parseWs(
            ##"{"kind":"snapshot","networks":[{"networkId":2,"state":"connected","nick":"me","channels":[]}]}"##
        ))
        XCTAssertFalse(store.state.networkFoldKnown, "silence is not a statement that it's open")
        XCTAssertTrue(store.state.foldedNetworks.isEmpty)
    }

    // MARK: - The fold rule

    func testAFoldedGroupListsWhatIsNewAndWhereYouAre() {
        XCTAssertFalse(SidebarFold.listedWhenFolded(highlights: 0, unread: false, active: false))
        XCTAssertTrue(SidebarFold.listedWhenFolded(highlights: 0, unread: true, active: false))
        XCTAssertTrue(SidebarFold.listedWhenFolded(highlights: 0, unread: false, active: true))
        // A muted channel's plain unread is not `unread` here, but its highlight still lists it.
        XCTAssertTrue(SidebarFold.listedWhenFolded(highlights: 1, unread: false, active: false))
    }

    // MARK: - Wire out

    private func json(_ verb: [String: Any]) -> NSDictionary { verb as NSDictionary }

    func testCategoryVerbs() {
        let ops = BufferKey(networkId: 1, target: "#ops")
        XCTAssertEqual(
            json(CategoryWrite.create(name: "Work", placing: nil).verb()),
            ["type": "create-category", "name": "Work"]
        )
        // Made and filed in one step, the buffer's id beside its name.
        XCTAssertEqual(
            json(CategoryWrite.create(name: "Work", placing: ops).verb(bufferId: 11)),
            ["type": "create-category", "name": "Work", "networkId": 1, "target": "#ops", "bufferId": 11]
        )
        XCTAssertEqual(
            json(CategoryWrite.rename(id: 5, name: "Office").verb()),
            ["type": "rename-category", "id": 5, "name": "Office"]
        )
        XCTAssertEqual(json(CategoryWrite.delete(id: 5).verb()), ["type": "delete-category", "id": 5])
        XCTAssertEqual(
            json(CategoryWrite.reorder(ids: [6, 5]).verb()), ["type": "reorder-categories", "ids": [6, 5]]
        )
        XCTAssertEqual(
            json(CategoryWrite.place(ops, categoryId: 5).verb()),
            ["type": "set-buffer-category", "networkId": 1, "target": "#ops", "categoryId": 5]
        )
        XCTAssertEqual(
            json(CategoryWrite.reorderBuffers(categoryId: 5, bufferIds: [3, 1]).verb()),
            ["type": "reorder-category-buffers", "categoryId": 5, "bufferIds": [3, 1]]
        )
    }

    func testFoldVerbs() {
        XCTAssertEqual(
            json(FoldVerb.category(id: 5, collapsed: true)),
            ["type": "set-category-collapsed", "id": 5, "collapsed": true]
        )
        XCTAssertEqual(
            json(FoldVerb.section(.favorites, collapsed: false)),
            ["type": "set-section-collapsed", "section": "favorites", "collapsed": false]
        )
        XCTAssertEqual(
            json(FoldVerb.network(id: 3, collapsed: true)),
            ["type": "set-network-collapsed", "networkId": 3, "collapsed": true]
        )
    }

    func testTakingABufferOutSendsAnExplicitNull() throws {
        // `categoryId` missing is no command at all; null is the one that takes it out.
        let verb = CategoryWrite.place(BufferKey(networkId: 1, target: "#ops"), categoryId: nil).verb()
        let text = String(data: try JSONSerialization.data(withJSONObject: verb, options: .sortedKeys), encoding: .utf8)
        XCTAssertEqual(text, ##"{"categoryId":null,"networkId":1,"target":"#ops","type":"set-buffer-category"}"##)
    }

    // MARK: - Offline

    private func viewModel() -> ChatViewModel {
        let model = ChatViewModel(
            sessions: SessionStore(service: "chat.lurker.tests.categories"),
            settingsCache: SettingsCache(defaults: UserDefaults(suiteName: "chat.lurker.tests.categories")!)
        )
        model.handle(.socketOpen)
        model.handle(.snapshot(
            [NetworkSnapshot(
                id: 1, state: .connected, nick: "me",
                channels: [ChannelSnapshot(name: "#ops", topic: nil, members: [])]
            )],
            globalIgnores: [], uploadLimits: .unstated
        ))
        model.handle(.categoriesChanged([work, side], sections: .unstated))
        return model
    }

    /// No test has a socket, so every write here goes nowhere, and a fold that went nowhere must
    /// not be drawn: the next snapshot would undo it.
    func testAFoldThatWentNowhereMovesNothing() {
        let model = viewModel()
        XCTAssertFalse(model.setCategoryCollapsed(id: 5, collapsed: true))
        XCTAssertFalse(model.setSectionCollapsed(.friends, collapsed: true))
        XCTAssertFalse(model.setNetworkCollapsed(networkId: 1, collapsed: true))
        XCTAssertFalse(model.writeCategory(.delete(id: 5)))
        XCTAssertEqual(model.state.categories, [work, side])
        XCTAssertTrue(model.state.foldedSections.isEmpty)
        XCTAssertTrue(model.state.foldedNetworks.isEmpty)
    }

    // MARK: - /category arguments (the web's category.test.ts)

    func testListsWithNoArgumentsOrWhenAsked() {
        for line in ["", "  ", "list", "ls", "\n"] {
            XCTAssertEqual(CategoryArgs.parse(line), .list, "\(line.debugDescription)")
        }
    }

    func testAddsACategoryTheNameQuotedOrNot() {
        XCTAssertEqual(CategoryArgs.parse("add Work"), .add(name: "Work"))
        XCTAssertEqual(CategoryArgs.parse("add Side Projects"), .add(name: "Side Projects"))
        XCTAssertEqual(CategoryArgs.parse(##"new "Side Projects""##), .add(name: "Side Projects"))
        XCTAssertFailure(CategoryArgs.parse("add"))
        // Unquoted, the name is the line as typed: an apostrophe is a letter.
        XCTAssertEqual(CategoryArgs.parse("add  Mom's   Stuff"), .add(name: "Mom's Stuff"))
        XCTAssertEqual(CategoryArgs.parse("remove Mom's Stuff"), .remove(name: "Mom's Stuff"))
        XCTAssertEqual(CategoryArgs.parse("order Mom's Stuff 2"), .order(name: "Mom's Stuff", position: 2))
        XCTAssertEqual(
            CategoryArgs.parse(##"order "Side Projects" 2"##), .order(name: "Side Projects", position: 2)
        )
    }

    func testRenamesWithASpaceInEitherNameQuoted() {
        XCTAssertEqual(CategoryArgs.parse("rename Work Office"), .rename(name: "Work", to: "Office"))
        XCTAssertEqual(
            CategoryArgs.parse(##"rename "Side Projects" "Night Work""##),
            .rename(name: "Side Projects", to: "Night Work")
        )
        // Three bare words: which two are one name?
        XCTAssertFailure(CategoryArgs.parse("rename Side Projects Work"))
        XCTAssertFailure(CategoryArgs.parse("rename Work"))
    }

    func testRemovesUnderItsAliases() {
        for verb in ["remove", "rm", "del", "delete"] {
            XCTAssertEqual(CategoryArgs.parse("\(verb) Side Projects"), .remove(name: "Side Projects"))
        }
        XCTAssertFailure(CategoryArgs.parse("remove"))
    }

    func testOrdersACategoryToAPositionCountedFromOne() {
        XCTAssertEqual(CategoryArgs.parse("order Work 1"), .order(name: "Work", position: 1))
        XCTAssertEqual(CategoryArgs.parse("order Side Projects 3"), .order(name: "Side Projects", position: 3))
        for bad in ["order Work", "order Work 0", "order Work top", "order 2", "order Work 1.5", "order Work -1"] {
            XCTAssertFailure(CategoryArgs.parse(bad), bad)
        }
    }

    func testHandsMoveItsWordsAndUnmoveItsBuffer() {
        XCTAssertEqual(CategoryArgs.parse("move Work"), .move(words: ["Work"]))
        XCTAssertEqual(
            CategoryArgs.parse(##"move #ops "Side Projects""##), .move(words: ["#ops", "Side Projects"])
        )
        XCTAssertFailure(CategoryArgs.parse("move"))
        XCTAssertEqual(CategoryArgs.parse("unmove"), .unmove(buffer: nil))
        XCTAssertEqual(CategoryArgs.parse("unmove #ops"), .unmove(buffer: "#ops"))
        XCTAssertFailure(CategoryArgs.parse("unmove #ops #dev"))
    }

    func testErrorsOnASubcommandItDoesNotHave() {
        XCTAssertFailure(CategoryArgs.parse("frobnicate Work"))
    }

    func testSplitMove() {
        func known(_ names: String...) -> (String) -> Bool {
            { name in names.contains { $0.lowercased() == name.lowercased() } }
        }
        func split(_ words: [String], _ isCategory: (String) -> Bool) -> [String?] {
            let out = CategoryArgs.splitMove(words, isCategory: isCategory)
            return [out.buffer, out.category]
        }
        // One word is the category, for the current buffer. Unknown too: the caller says so.
        XCTAssertEqual(split(["Work"], known("Work")), [nil, "Work"])
        XCTAssertEqual(split(["Nope"], known()), [nil, "Nope"])
        // A buffer and a category.
        XCTAssertEqual(split(["#ops", "Work"], known("Work")), ["#ops", "Work"])
        XCTAssertEqual(split(["alice", "Side", "Projects"], known("Side Projects")), ["alice", "Side Projects"])
        // The words together, when that is a category.
        XCTAssertEqual(split(["side", "projects"], known("Side Projects", "projects")), [nil, "side projects"])
    }

    func testTheTokenizerReadsQuotesAndEscapes() {
        XCTAssertEqual(CategoryArgs.tokenize(##"a  "b c" d"##), ["a", "b c", "d"])
        XCTAssertEqual(CategoryArgs.tokenize(##"-x"a b""##), ["-xa b"], "a span joins its token")
        XCTAssertEqual(CategoryArgs.tokenize(##"a\ b \"c"##), ["a b", "\"c"])
        XCTAssertEqual(CategoryArgs.tokenize(##""" x"##), ["", "x"], "an empty quoted string is a token")
        XCTAssertEqual(CategoryArgs.tokenize(##""never closed"##), ["never closed"])
        XCTAssertEqual(CategoryArgs.tokenize("  "), [])
    }

    // MARK: - /category

    private func run(
        _ input: String,
        networkId: Int? = 1,
        target: String = "#chan",
        categories: [BufferCategory]? = nil,
        open: Set<String> = ["#ops", "#chan"]
    ) -> [CommandEffect] {
        guard case .command(let effects) = CommandParser.parse(
            input, networkId: networkId, target: target,
            categories: categories ?? [work, side],
            hasBuffer: { open.contains($0.lowercased()) }
        ) else {
            XCTFail("expected a command from \(input)")
            return []
        }
        return effects
    }

    private func info(_ effects: [CommandEffect], file: StaticString = #filePath, line: UInt = #line) -> String {
        guard case .info(let text) = effects.first, effects.count == 1 else {
            XCTFail("expected one line of text, got \(effects)", file: file, line: line)
            return ""
        }
        return text
    }

    func testListPrintsEveryCategoryAsOneBlock() {
        XCTAssertEqual(
            info(run("/category")),
            "categories (2):\n  Work  — #ops\n  Side Projects (folded)"
        )
        XCTAssertEqual(info(run("/cat list", categories: [])), "no categories yet. /category add <name>")
    }

    func testAddAsksForACategoryAndRefusesATakenName() {
        XCTAssertEqual(
            run("/category add Night Work"),
            [.category(.create(name: "Night Work", placing: nil), receipt: "added category Night Work.")]
        )
        XCTAssertEqual(info(run("/category add work")), "/category: there is already a category named \"Work\".")
        XCTAssertEqual(
            info(run("/category add " + String(repeating: "a", count: 65))),
            "/category: a name is 64 characters at most."
        )
        // Counted as the server counts: an emoji is two.
        XCTAssertEqual(
            info(run("/category add " + String(repeating: "🎉", count: 33))),
            "/category: a name is 64 characters at most."
        )
        XCTAssertEqual(run("/category add " + String(repeating: "🎉", count: 32)).count, 1)
    }

    func testRenameTakesItsOwnNameInAnotherCaseButNotAnothers() {
        XCTAssertEqual(
            run("/category rename work WORK"),
            [.category(.rename(id: 5, name: "WORK"), receipt: "renamed Work to WORK.")]
        )
        XCTAssertEqual(
            info(run(##"/category rename Work "side projects""##)),
            "/category: there is already a category named \"Side Projects\"."
        )
        XCTAssertEqual(info(run("/category rename Nope New")), "/category: no category named \"Nope\". /category list")
    }

    func testRemoveSaysWhereItsBuffersWent() {
        XCTAssertEqual(
            run("/category remove work"),
            [.category(.delete(id: 5), receipt: "removed category Work. Its buffer is back under its network.")]
        )
        XCTAssertEqual(
            run("/category rm Side Projects"),
            [.category(.delete(id: 6), receipt: "removed category Side Projects.")]
        )
    }

    func testOrderSendsTheWholeOrderAndClampsThePosition() {
        XCTAssertEqual(
            run("/category order Side Projects 1"),
            [.category(.reorder(ids: [6, 5]), receipt: "moved Side Projects to position 1.")]
        )
        XCTAssertEqual(
            run("/category order Work 9"),
            [.category(.reorder(ids: [6, 5]), receipt: "moved Work to position 2.")]
        )
    }

    func testMoveFilesTheCurrentBufferOrTheOneNamed() {
        let chan = BufferKey(networkId: 1, target: "#chan")
        XCTAssertEqual(
            run("/category move Side Projects"),
            [.category(.place(chan, categoryId: 6), receipt: "moved #chan to Side Projects.")]
        )
        XCTAssertEqual(
            run("/category move #chan work"),
            [.category(.place(chan, categoryId: 5), receipt: "moved #chan to Work.")]
        )
        XCTAssertEqual(info(run("/category move #ops Work")), "/category: #ops is already in Work.")
        XCTAssertEqual(
            info(run("/category move #nope Work")), "/category: no open buffer named #nope on this network."
        )
        XCTAssertEqual(
            info(run("/category move Nope")), "/category: no category named \"Nope\". /category add Nope"
        )
    }

    func testAServerBufferStaysWithItsNetwork() {
        XCTAssertEqual(
            info(run("/category move Work", target: ":server:1")),
            "/category: a server buffer stays with its network. Name a channel or a DM."
        )
    }

    func testUnmoveTakesABufferOutOfItsCategory() {
        XCTAssertEqual(
            run("/category unmove #ops"),
            [.category(
                .place(BufferKey(networkId: 1, target: "#ops"), categoryId: nil), receipt: "took #ops out of Work."
            )]
        )
        XCTAssertEqual(info(run("/category unmove")), "/category: #chan is not in a category.")
    }

    func testTheSystemBufferCanManageCategoriesButNotFileABuffer() {
        XCTAssertEqual(
            run("/category add Later", networkId: nil, target: ":system:"),
            [.category(.create(name: "Later", placing: nil), receipt: "added category Later.")]
        )
        XCTAssertEqual(
            info(run("/category move Work", networkId: nil, target: ":system:")),
            "/category: run this from a buffer on the network, not here."
        )
    }

    func testBeforeTheCategoriesArriveNothingIsClaimedAboutThem() {
        guard case .command(let effects) = CommandParser.parse(
            "/category add Work", networkId: 1, target: "#chan", categories: nil
        ) else { return XCTFail("expected a command") }
        XCTAssertTrue(info(effects).hasPrefix("Your categories haven't arrived."), info(effects))
        // A line that is wrong whatever the categories are still says so.
        guard case .command(let usage) = CommandParser.parse(
            "/category rename Work", networkId: 1, target: "#chan", categories: nil
        ) else { return XCTFail("expected a command") }
        XCTAssertTrue(info(usage).hasPrefix("/category: usage:"))
    }

    func testACommandThatWentNowhereWithholdsItsReceipt() {
        let model = viewModel()
        let ops = BufferKey(networkId: 1, target: "#ops")
        model.send(ops, text: "/category add Later")
        // The line `report` prints for a write that reached no socket, and not the receipt.
        XCTAssertEqual(
            model.state.messages[ops.id]?.last?.text,
            "Not sent — you're not connected. Try again once you're back."
        )
    }

    func testAServerThatNeverSentCategoriesGetsNoReceipt() {
        let model = ChatViewModel(
            sessions: SessionStore(service: "chat.lurker.tests.categories"),
            settingsCache: SettingsCache(defaults: UserDefaults(suiteName: "chat.lurker.tests.categories")!)
        )
        model.handle(.socketOpen)
        model.handle(.snapshot(
            [NetworkSnapshot(
                id: 1, state: .connected, nick: "me",
                channels: [ChannelSnapshot(name: "#ops", topic: nil, members: [])]
            )],
            globalIgnores: [], uploadLimits: .unstated
        ))
        model.handle(.backlogComplete)
        let ops = BufferKey(networkId: 1, target: "#ops")
        model.send(ops, text: "/category add Later")
        let said = model.state.messages[ops.id]?.last?.text ?? ""
        XCTAssertTrue(said.hasPrefix("Your categories haven't arrived."), said)
    }
}

private func XCTAssertFailure(
    _ parsed: CategoryArgs.Parsed, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
) {
    guard case .failure = parsed else {
        return XCTFail("expected a failure, got \(parsed) \(message)", file: file, line: line)
    }
}
