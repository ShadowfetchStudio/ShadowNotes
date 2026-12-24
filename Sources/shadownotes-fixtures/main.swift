import Foundation
import AppKit
import ShadowNotesCore
import ShadowNotesStorage

// shadownotes-fixtures — development tool, not shipped in the app.
// Builds synthetic workspaces (a small demo, or a large one for measurements) and reports real timings.
// It only ever writes into a new, empty folder that you name; it refuses the default ShadowNotes workspace.

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
shadownotes-fixtures — builds synthetic workspaces and measures them. Development tool.

  shadownotes-fixtures demo <new-workspace-dir>
  shadownotes-fixtures perf <new-workspace-dir> [--notes 10000] [--media 1000] [--board 1000] [--json <file>]
  shadownotes-fixtures import-large <workspace-dir> <file> [--json <file>]
  shadownotes-fixtures launch-time <ShadowNotes.app> <workspace-dir> [--runs 5] [--json <file>]

The workspace folder for demo and perf must not exist yet (or be empty). The default workspace is always refused.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("shadownotes-fixtures: \(message)\n".utf8))
    exit(1)
}

// MARK: - Helpers

func timed<T>(_ body: () throws -> T) rethrows -> (value: T, seconds: Double) {
    let start = DispatchTime.now().uptimeNanoseconds
    let value = try body()
    return (value, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000)
}

struct Spread { var median: Double; var p95: Double; var worst: Double }

func spread(_ samples: [Double]) -> Spread {
    let sorted = samples.sorted()
    guard !sorted.isEmpty else { return Spread(median: 0, p95: 0, worst: 0) }
    return Spread(median: sorted[sorted.count / 2], p95: sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))], worst: sorted[sorted.count - 1])
}

func peakMemoryMB() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1_048_576 // bytes on macOS
}

func machineDescription() -> [String: Any] {
    func sysctlString(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname(name, &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
    let info = ProcessInfo.processInfo
    return ["model": sysctlString("hw.model"), "chip": sysctlString("machdep.cpu.brand_string"), "cores": info.activeProcessorCount,
            "memoryGB": Int(info.physicalMemory / 1_073_741_824), "os": info.operatingSystemVersionString]
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(bound, 1))) }
}

func requireFreshWorkspace(_ path: String) -> URL {
    let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    if url.path == WorkspacePaths.default().root.standardizedFileURL.path { fail("refusing to write fixtures into the default ShadowNotes workspace.") }
    let existing = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    if !existing.isEmpty { fail("\(url.path) already has files in it. Name a new folder.") }
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return url
}

func writeJSON(_ object: [String: Any], to path: String?) {
    guard let path else { return }
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }
}

func option(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func text(_ kind: BlockKind, _ runs: [InlineRun], indent: Int = 0, checked: Bool = false) -> ContentBlock {
    ContentBlock(kind: kind, runs: runs, checked: checked, indent: indent)
}

// MARK: - Demo workspace

func buildDemo(at root: URL) throws {
    let store = try Store(root: root)
    defer { store.close() }
    let scratch = root.appendingPathComponent("Staging/fixture-sources", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }

    let studio = try store.createNotebook(name: "Lighthouse Radio (example)")
    let field = try store.createNotebook(name: "Field Recordings", parentID: studio.id)
    let reading = try store.createNotebook(name: "Reading List (example)")

    // Synthetic media.
    let coverURL = scratch.appendingPathComponent("harbor-at-dawn.png")
    try Generate.illustration(to: coverURL, hue: 0.08, label: "Harbor at dawn — generated example image")
    let duskURL = scratch.appendingPathComponent("dusk-over-the-point.png")
    try Generate.illustration(to: duskURL, hue: 0.62, label: "Dusk over the point — generated example image")
    let mossURL = scratch.appendingPathComponent("moss-and-slate.png")
    try Generate.illustration(to: mossURL, hue: 0.33, label: "Moss and slate — generated example image")
    let pdfURL = scratch.appendingPathComponent("Episode 12 run sheet.pdf")
    try Generate.pdf(to: pdfURL, title: "Episode 12 — Run Sheet", paragraphs: [
        "Cold open: thirty seconds of harbor ambience, then the bell buoy.",
        "Segment one: the keeper's logbook, read by a fictional guest named Odalys Venn.",
        "Segment two: listener letters about fog signals. All names in this document are invented.",
        "Close: tide times for the imaginary port of Saltmarrow.",
    ], pages: 3)
    let toneURL = scratch.appendingPathComponent("bell-buoy-test-tone.wav")
    try Generate.wav(to: toneURL, seconds: 4, frequency: 440)
    let csvURL = scratch.appendingPathComponent("tide-times-saltmarrow.csv")
    try Data("day,high,low\nMon,06:12,12:31\nTue,06:58,13:14\nWed,07:41,13:59\n".utf8).write(to: csvURL)
    let clipURL = scratch.appendingPathComponent("lamp-rotation-example.mov")
    var clip: Attachment?
    do { try Generate.video(to: clipURL, seconds: 4); clip = try store.importFile(at: clipURL) } catch { print("note: example video skipped (\(error))") }

    let cover = try store.importFile(at: coverURL), dusk = try store.importFile(at: duskURL), moss = try store.importFile(at: mossURL)
    let sheet = try store.importFile(at: pdfURL), tone = try store.importFile(at: toneURL), tides = try store.importFile(at: csvURL)

    let tideNote = try store.createNote(in: field.id, title: "Tide table notes", blocks: [
        ContentBlock(.paragraph, "Fictional reference note. Saltmarrow is not a real port."),
        ContentBlock(.heading2, "Rule of thumb"),
        ContentBlock(.paragraph, "Record at slack water: the hull slap drops away and the bell buoy carries further."),
        ContentBlock(kind: .file, attachmentID: tides.id),
    ], tags: ["example", "tides"])

    var planBlocks: [ContentBlock] = [
        text(.paragraph, [InlineRun("A fictional plan for an imaginary radio show. "), InlineRun("Everything here is example content", bold: true),
                          InlineRun(" — edit it, or delete the notebook.")]),
        ContentBlock(.heading1, "Episode 12 — The Keeper's Logbook"),
        text(.paragraph, [InlineRun("Working title, "), InlineRun("subject to change", italic: true), InlineRun(". Target length "),
                          InlineRun("24 minutes", highlight: true), InlineRun(". See the "),
                          InlineRun("tide table notes", link: ItemLink.url(for: tideNote.id)), InlineRun(" before booking the boat, and keep the file name pattern "),
                          InlineRun("ep12_take##.wav", code: true), InlineRun(".")]),
        ContentBlock(kind: .image, attachmentID: cover.id, caption: "Cover idea: the harbor at dawn (generated example image)",
                     altText: "An abstract landscape of layered hills under a pale sunrise", widthFraction: 0.9),
        ContentBlock(.heading2, "Segments"),
        ContentBlock(.numbered, "Cold open with harbor ambience"),
        ContentBlock(.numbered, "The logbook reading"),
        ContentBlock(.numbered, "Listener letters about fog signals"),
        ContentBlock(.heading2, "To do"),
        ContentBlock(.task, "Draft the cold open", checked: true),
        ContentBlock(.task, "Record the bell buoy at slack water"),
        ContentBlock(.task, "Clear the reading with the (fictional) archive"),
        ContentBlock(.heading2, "Ideas"),
        ContentBlock(.bullet, "Open on sound, not speech"),
        text(.bullet, [InlineRun("Layer two recordings")], indent: 1),
        text(.bullet, [InlineRun("Fade the bell under the first line")], indent: 1),
        ContentBlock(.bullet, "End on tomorrow's tide times"),
        ContentBlock(.quote, "The lamp does not hurry, and still the whole coast is lit."),
        ContentBlock(kind: .divider),
        ContentBlock(.heading2, "Schedule"),
        ContentBlock(kind: .table, table: [["Day", "Task", "Where"], ["Monday", "Record ambience", "North pier"], ["Wednesday", "Logbook reading", "Studio B"], ["Friday", "Edit and mix", "Studio B"]]),
        ContentBlock(.heading2, "Run sheet"),
        ContentBlock(kind: .pdf, attachmentID: sheet.id, caption: "Three-page example PDF with selectable text"),
        ContentBlock(.heading2, "Reference tone"),
        ContentBlock(kind: .audio, attachmentID: tone.id, caption: "Four seconds, 440 Hz"),
    ]
    if let clip {
        planBlocks.append(ContentBlock(.heading2, "Lamp rotation"))
        planBlocks.append(ContentBlock(kind: .video, attachmentID: clip.id, caption: "Generated example clip", widthFraction: 0.8))
    }
    planBlocks.append(contentsOf: [
        ContentBlock(.heading2, "Level check"),
        ContentBlock(kind: .code, language: "swift", code: "let peak = samples.map(abs).max() ?? 0\nlet headroom = 20 * log10(1.0 / max(peak, 0.000_01))\nprint(\"Headroom: \\(headroom.rounded()) dB\")"),
        ContentBlock(.heading2, "Links"),
        ContentBlock(kind: .link, url: "https://example.com/fog-signals", linkTitle: "Fog signals, a short history",
                     linkSummary: "Example link card. ShadowNotes only fetches a page's details when you ask it to."),
    ])
    let plan = try store.createNote(in: studio.id, title: "Episode 12 plan", blocks: planBlocks, tags: ["example", "radio", "planning"])
    store.setFavorite([plan.id], true)
    store.setPinned([plan.id], true)

    let small: [(String, UUID?, [String], [ContentBlock])] = [
        ("Guest wishlist", studio.id, ["example", "radio"], [ContentBlock(.bullet, "A retired (and entirely fictional) pilot-boat skipper"), ContentBlock(.bullet, "Someone who repairs foghorns")]),
        ("Microphone notes", field.id, ["example", "gear"], [ContentBlock(.paragraph, "The small diaphragm pair handles wind better with the foam and the fur together.")]),
        ("Books about lighthouses", reading.id, ["example", "reading"], [ContentBlock(.task, "The Lamp Room (invented title)"), ContentBlock(.task, "Signals in Fog (invented title)", checked: true)]),
        ("Sound of the week", field.id, ["example"], [ContentBlock(.paragraph, "Halyards tapping on a mast, recorded from the quay.")]),
        ("Loose thought", nil, [], [ContentBlock(.paragraph, "An unsorted idea waiting in the Inbox: what does a tide sound like from below the waterline?")]),
    ]
    for entry in small { _ = try store.createNote(in: entry.1, title: entry.0, blocks: entry.3, tags: entry.2) }

    // Boards.
    var mind = BoardTemplate.mindMap.document()
    if let first = mind.nodes.first {
        let image = BoardNode(kind: .image, x: first.x - 420, y: first.y + 180, width: 260, height: 170, attachmentID: dusk.id)
        mind.nodes.append(image)
        mind.edges.append(BoardEdge(from: first.id, to: image.id, label: "mood", directed: false))
    }
    let mindBoard = try store.createBoard(in: studio.id, title: "Season two mind map", document: mind)
    store.setFavorite([mindBoard.id], true)
    _ = try store.createBoard(in: studio.id, title: "Launch plan", document: BoardTemplate.projectPlan.document())
    var mood = BoardTemplate.moodBoard.document()
    mood.nodes.append(BoardNode(kind: .image, x: -340, y: -60, width: 300, height: 190, attachmentID: moss.id))
    mood.nodes.append(BoardNode(kind: .image, x: 20, y: -60, width: 300, height: 190, attachmentID: cover.id))
    mood.nodes.append(BoardNode(kind: .noteRef, x: 20, y: 170, width: 240, height: 80, text: "Episode 12 plan", targetItemID: plan.id))
    _ = try store.createBoard(in: studio.id, title: "Cover art mood board", document: mood)

    // A connected-agent entry that has never connected, with suggestions waiting. No handshake is recorded, because none happened.
    let created = try store.createAgentClient(AgentClient(name: "Example Agent", preset: .other, permission: .propose, notebookIDs: [studio.id]))
    let client = created.client
    _ = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .newNote, targetNotebookID: studio.id, payload: ProposalPayload(
        title: "Episode 13 ideas", blocks: [ContentBlock(.paragraph, "Three directions for the next (fictional) episode."), ContentBlock(.bullet, "Night watch: a whole episode after dark"),
                                            ContentBlock(.bullet, "The lens: how the light is bent"), ContentBlock(.bullet, "Letters from ships")],
        tags: ["example", "radio"], rationale: "Fixture suggestion, written by the fixtures tool rather than by a real agent.")))
    let current = try store.note(plan.id)
    let lastTask = current.blocks.last { $0.kind == .task }
    _ = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .editNote, targetItemID: plan.id, baseRevision: current.item.revision, payload: ProposalPayload(
        patch: [NotePatchOp(op: .insertAfter, blockID: lastTask?.id, blocks: [ContentBlock(.task, "Book the boat for Monday's ambience recording")]),
                NotePatchOp(op: .append, blocks: [ContentBlock(.paragraph, "Suggested addition: keep a spare windshield in the kit bag.")])],
        rationale: "Fixture suggestion: adds one task and one closing line.")))
    let board = try store.board(mindBoard.id)
    if let anchor = board.document.nodes.first {
        let idea = BoardNode(kind: .sticky, x: anchor.x + 380, y: anchor.y - 220, width: 190, height: 110, text: "Listener call-in night", color: "gold", provenance: .agent)
        _ = try store.submitProposal(Proposal(clientID: client.id, clientName: client.name, kind: .boardChanges, targetItemID: mindBoard.id, baseRevision: board.item.revision, payload: ProposalPayload(
            nodes: [idea], edges: [BoardEdge(from: anchor.id, to: idea.id, label: "idea")], anchorNodeID: anchor.id, rationale: "Fixture suggestion: one extra idea for the map.")))
    }
    store.flushIndex()
    let usage = store.storageUsage()
    print("demo workspace ready at \(root.path)")
    print("  notebooks \(store.notebooks().count), items \(store.items(in: .allNotes).count + store.items(in: .boards).count), attachments \(usage.attachmentCount), pending suggestions \(store.pendingProposalCount)")
}

// MARK: - Measurements

let vocabulary = """
harbor lantern tide keeper signal buoy anchor quay ledger compass fathom mooring breakwater current estuary gale horizon jetty keel lighthouse \
mariner nautical oar pier rigging sextant tiller undertow vessel wharf beacon channel dock ebb fog gull halyard inlet knot lagoon mast narrows \
outfall pilot reef shoal trawl upwind voyage windward yawl archive broadcast cassette decibel episode feedback gain headphone interview jingle \
kilohertz limiter microphone narration overdub playback reverb script transcript volume waveform budget calendar deadline estimate forecast goal \
handoff iteration journal kickoff launch milestone notebook outline priority question review schedule template update version workshop almond \
basil cardamom dill espresso fennel ginger hazelnut juniper kale lemon mint nutmeg olive paprika quince rosemary saffron thyme vanilla walnut
""".split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)

func sentence(_ rng: inout SplitMix, words: Int) -> String {
    var parts: [String] = []
    for _ in 0..<words { parts.append(vocabulary[rng.below(vocabulary.count)]) }
    return parts.joined(separator: " ").capitalizedFirst + "."
}

extension String {
    var capitalizedFirst: String { isEmpty ? self : prefix(1).uppercased() + dropFirst() }
}

func runPerf(root: URL, notes: Int, media: Int, boardNodes: Int, jsonPath: String?) throws {
    var report: [String: Any] = ["machine": machineDescription(), "notes": notes, "media": media, "boardNodes": boardNodes]
    func note(_ key: String, _ value: Double, _ label: String, unit: String = "s") {
        report[key] = (value * 100_000).rounded() / 100_000
        let shown = unit == "s" ? (value >= 1 ? String(format: "%.2f s", value) : String(format: "%.2f ms", value * 1_000)) : String(format: "%.1f %@", value, unit)
        print("  \(label): \(shown)")
    }
    func noteSpread(_ key: String, _ samples: [Double], _ label: String) {
        let s = spread(samples)
        report[key] = ["medianMs": (s.median * 1_000_000).rounded() / 1_000, "p95Ms": (s.p95 * 1_000_000).rounded() / 1_000, "worstMs": (s.worst * 1_000_000).rounded() / 1_000, "samples": samples.count]
        print(String(format: "  %@: median %.2f ms, p95 %.2f ms, worst %.2f ms (%d runs)", label, s.median * 1_000, s.p95 * 1_000, s.worst * 1_000, samples.count))
    }

    var rng = SplitMix(seed: 20_261_224)
    var store = try Store(root: root)
    _ = try store.bootstrapIfNeeded(includeSample: false)
    var notebookIDs: [UUID] = []
    for index in 0..<20 { notebookIDs.append(try store.createNotebook(name: "Bench notebook \(index + 1)").id) }

    print("Creating \(notes) notes…")
    var noteIDs: [UUID] = []
    noteIDs.reserveCapacity(notes)
    let creation = try timed {
        for index in 0..<notes {
            var blocks: [ContentBlock] = [ContentBlock(.heading2, sentence(&rng, words: 3))]
            for _ in 0..<3 { blocks.append(ContentBlock(.paragraph, sentence(&rng, words: 18 + rng.below(14)))) }
            blocks.append(ContentBlock(.bullet, sentence(&rng, words: 6)))
            blocks.append(ContentBlock(.task, sentence(&rng, words: 5), checked: index % 3 == 0))
            if index == notes / 2 { blocks.append(ContentBlock(.paragraph, "Unique marker zqxjv\(index)needle appears in exactly one note.")) }
            let title = "Bench \(index) " + vocabulary[rng.below(vocabulary.count)] + " " + vocabulary[rng.below(vocabulary.count)]
            let item = try store.createNote(in: notebookIDs[index % notebookIDs.count], title: title, blocks: blocks, tags: index % 7 == 0 ? ["bench", "group\(index % 13)"] : [])
            noteIDs.append(item.id)
        }
    }
    note("createNotesSeconds", creation.seconds, "create \(notes) notes")
    note("createPerNoteMs", creation.seconds / Double(max(notes, 1)) * 1_000, "  per note", unit: "ms")
    note("indexFlushSeconds", timed { store.flushIndex() }.seconds, "flush the search index")

    if media > 0 {
        print("Importing \(media) media files…")
        let sources = root.appendingPathComponent("Staging/bench-sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let generation = try timed { for index in 0..<media { try Generate.tile(to: sources.appendingPathComponent("tile-\(index).png"), seed: UInt64(index + 1)) } }
        note("generateMediaSeconds", generation.seconds, "generate \(media) source images (not part of the app)")
        var attachments: [Attachment] = []
        var perImport: [Double] = []
        let importing = try timed {
            for index in 0..<media {
                let one = try timed { try store.importFile(at: sources.appendingPathComponent("tile-\(index).png")) }
                perImport.append(one.seconds)
                attachments.append(one.value)
            }
        }
        note("importMediaSeconds", importing.seconds, "import \(media) files (copy mode)")
        noteSpread("importPerFile", perImport, "  per file")
        let attaching = try timed {
            let stride = max(1, notes / media)
            for (index, attachment) in attachments.enumerated() {
                let id = noteIDs[min(noteIDs.count - 1, index * stride)]
                let current = try store.note(id)
                _ = try store.saveNote(id, blocks: current.blocks + [ContentBlock(kind: .image, attachmentID: attachment.id, caption: "Bench image \(index)")])
            }
        }
        note("attachMediaSeconds", attaching.seconds, "reference each file from a note")
        try? FileManager.default.removeItem(at: sources)
    }
    store.flushIndex()
    store.close()

    print("Reopening…")
    let reopen = try timed { try Store(root: root) }
    store = reopen.value
    note("reopenSeconds", reopen.seconds, "open the workspace (files already in the system cache)")
    note("integrityCheckSeconds", timed { _ = store.integrityProblem() }.seconds, "integrity check")
    note("countsSeconds", timed { _ = store.counts() }.seconds, "sidebar counts")
    let listing = timed { store.items(in: .allNotes, sort: .updated) }
    note("listAllNotesSeconds", listing.seconds, "list All Notes (\(listing.value.count) rows)")
    note("listNotebookSeconds", timed { _ = store.items(in: .notebook(notebookIDs[3]), sort: .updated) }.seconds, "list one notebook")
    note("tagsSeconds", timed { _ = store.tags() }.seconds, "tag list")

    print("Search…")
    let queries: [(String, String, SearchQuery)] = [
        ("searchCommonWord", "one common word", SearchQuery(text: "harbor")),
        ("searchTwoWords", "two words", SearchQuery(text: "harbor lantern")),
        ("searchPrefix", "a prefix while typing", SearchQuery(text: "lant")),
        ("searchRareToken", "a token in exactly one note", SearchQuery(text: "zqxjv\(notes / 2)needle")),
        ("searchWithTag", "word plus tag filter", SearchQuery(text: "tide", tag: "bench")),
        ("searchHasMedia", "word plus has-media filter", SearchQuery(text: "keeper", hasMedia: true)),
        ("searchNoHits", "no results", SearchQuery(text: "qqqzzzyx")),
    ]
    for (key, label, query) in queries {
        var samples: [Double] = [], hits = 0
        for _ in 0..<25 { let run = timed { store.search(query) }; samples.append(run.seconds); hits = run.value.count }
        noteSpread(key, samples, "search, \(label) (\(hits) shown)")
    }

    print("Notes…")
    var opens: [Double] = [], saves: [Double] = []
    for _ in 0..<300 { let id = noteIDs[rng.below(noteIDs.count)]; opens.append(try timed { try store.note(id) }.seconds) }
    noteSpread("openNote", opens, "open a note")
    for _ in 0..<200 {
        let id = noteIDs[rng.below(noteIDs.count)]
        let current = try store.note(id)
        let blocks = current.blocks + [ContentBlock(.paragraph, sentence(&rng, words: 9))]
        saves.append(try timed { try store.saveNote(id, blocks: blocks) }.seconds)
    }
    noteSpread("saveNote", saves, "save a note (what autosave costs)")
    let trashIDs = Array(noteIDs.suffix(100))
    note("trash100Seconds", timed { store.trashItems(trashIDs) }.seconds, "move 100 notes to the Trash")
    note("restore100Seconds", timed { store.restoreItems(trashIDs) }.seconds, "restore them")

    if boardNodes > 0 {
        print("Board…")
        var nodes: [BoardNode] = [], edges: [BoardEdge] = []
        let columns = Int(Double(boardNodes).squareRoot().rounded(.up))
        for index in 0..<boardNodes {
            nodes.append(BoardNode(kind: index % 9 == 0 ? .sticky : .text, x: Double(index % columns) * 260, y: Double(index / columns) * 150, text: sentence(&rng, words: 4)))
        }
        for index in 1..<boardNodes { edges.append(BoardEdge(from: nodes[(index - 1) / 2].id, to: nodes[index].id)) }
        for _ in 0..<(boardNodes / 2) { let a = rng.below(boardNodes), b = rng.below(boardNodes); if a != b { edges.append(BoardEdge(from: nodes[a].id, to: nodes[b].id, directed: false)) } }
        let created = try timed { try store.createBoard(in: notebookIDs[0], title: "Bench board", document: BoardDocument(nodes: nodes, edges: edges)) }
        note("createBoardSeconds", created.seconds, "create a board with \(nodes.count) cards and \(edges.count) connections")
        var loads: [Double] = [], moves: [Double] = []
        for _ in 0..<20 { loads.append(try timed { try store.board(created.value.id) }.seconds) }
        noteSpread("loadBoard", loads, "load that board")
        for step in 0..<50 {
            var moved = nodes[rng.below(nodes.count)]
            moved.x += Double(step)
            moves.append(try timed { try store.applyBoardChange(BoardChange(upsertNodes: [moved]), to: created.value.id) }.seconds)
        }
        noteSpread("moveBoardCard", moves, "save one moved card")
    }

    print("Backup…")
    let archive = root.deletingLastPathComponent().appendingPathComponent("bench-backup-\(UUID().uuidString.prefix(8)).shadownotes")
    let exported = try timed { try store.exportArchive(to: archive) }
    let archiveBytes = ((try? FileManager.default.attributesOfItem(atPath: archive.path))?[.size] as? NSNumber)?.doubleValue ?? 0
    note("backupSeconds", exported.seconds, "back up everything (\(exported.value.noteCount) notes, \(exported.value.attachmentCount) files)")
    note("backupMB", archiveBytes / 1_048_576, "  archive size", unit: "MB")
    let staging = root.deletingLastPathComponent().appendingPathComponent("bench-verify-\(UUID().uuidString.prefix(8))", isDirectory: true)
    note("verifyBackupSeconds", try timed { _ = try Store.verifyArchive(at: archive, staging: staging) }.seconds, "verify the archive's checksums")
    try? FileManager.default.removeItem(at: staging)
    try? FileManager.default.removeItem(at: archive)

    let usage = store.storageUsage()
    note("databaseMB", Double(usage.databaseBytes) / 1_048_576, "database size", unit: "MB")
    note("objectsMB", Double(usage.objectBytes) / 1_048_576, "attachment store size", unit: "MB")
    note("peakMemoryMB", peakMemoryMB(), "peak memory of this tool", unit: "MB")
    store.close()
    writeJSON(report, to: jsonPath)
}

func runImportLarge(root: URL, file: URL, jsonPath: String?) throws {
    if root.standardizedFileURL.path == WorkspacePaths.default().root.standardizedFileURL.path { fail("refusing to use the default ShadowNotes workspace.") }
    let store = try Store(root: root)
    defer { store.close() }
    let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.doubleValue ?? 0
    let before = peakMemoryMB()
    var lastShown = -1
    let run = try timed {
        try store.importFile(at: file, mode: .copy, progress: { fraction in
            let percent = Int(fraction * 10)
            if percent != lastShown { lastShown = percent; print("  \(percent * 10)%") }
        })
    }
    let after = peakMemoryMB()
    let megabytes = size / 1_048_576
    print(String(format: "imported %.0f MB in %.2f s (%.0f MB/s)", megabytes, run.seconds, megabytes / max(run.seconds, 0.000_1)))
    print(String(format: "peak memory of this process: %.0f MB before, %.0f MB after (the file is streamed, not loaded)", before, after))
    let resolved = store.resolve(run.value)
    let storedSize = resolved.url.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? NSNumber }?.doubleValue ?? -1
    print("stored copy size matches the source: \(storedSize == size)")
    let again = try timed { try store.importFile(at: file, mode: .copy) }
    print(String(format: "importing the same file again (deduplicated by content): %.2f s, same stored object: %@", again.seconds, again.value.sha256 == run.value.sha256 ? "yes" : "no"))
    let linked = try timed { try store.importFile(at: file, mode: .link) }
    print(String(format: "linking instead of copying: %.2f s", linked.seconds))
    writeJSON(["machine": machineDescription(), "fileMB": megabytes, "copySeconds": run.seconds, "copyMBPerSecond": megabytes / max(run.seconds, 0.000_1),
               "peakMemoryBeforeMB": before, "peakMemoryAfterMB": after, "storedSizeMatches": storedSize == size,
               "sameFileAgainSeconds": again.seconds, "deduplicated": again.value.sha256 == run.value.sha256, "linkSeconds": linked.seconds,
               "category": run.value.category.rawValue, "contentType": run.value.contentType], to: jsonPath)
}

/// Time from asking the system to open the app until its first full-size window is on screen.
func runLaunchTime(app: URL, workspace: URL, runs: Int, jsonPath: String?) throws {
    guard let bundleID = Bundle(url: app)?.bundleIdentifier else { fail("\(app.path) is not an app bundle.") }
    var samples: [Double] = []
    for run in 1...max(1, runs) {
        let before = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-g", "-n", app.path, "--env", "SHADOWNOTES_WORKSPACE=\(workspace.path)", "--args",
                            "-ApplePersistenceIgnoreState", "YES", "-welcomeDismissed", "YES", "-showMenuBarIcon", "NO", "-agentsEnabled", "NO"]
        let start = DispatchTime.now().uptimeNanoseconds
        try opener.run()
        var pid: pid_t?, elapsed: Double?
        while Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 < 30 {
            if pid == nil { pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier).first { !before.contains($0) } }
            if let pid, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                let shown = windows.contains { window in
                    guard (window[kCGWindowOwnerPID as String] as? Int).map({ pid_t($0) }) == pid, (window[kCGWindowLayer as String] as? Int) == 0,
                          let bounds = window[kCGWindowBounds as String] as? [String: Any], let width = bounds["Width"] as? Double else { return false }
                    return width >= 500
                }
                if shown { elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9; break }
            }
            usleep(5_000)
        }
        opener.waitUntilExit()
        if let elapsed { samples.append(elapsed); print(String(format: "  run %d: %.0f ms to first window", run, elapsed * 1_000)) } else { print("  run \(run): no window within 30 s") }
        if let pid, let running = NSRunningApplication(processIdentifier: pid) {
            usleep(1_200_000) // let it settle so the next run is not measuring a quit in progress
            running.terminate()
            var waited = 0
            while !running.isTerminated, waited < 100 { usleep(50_000); waited += 1 }
        }
        usleep(400_000)
    }
    let s = spread(samples)
    print(String(format: "launch to first window: median %.0f ms, worst %.0f ms over %d runs", s.median * 1_000, s.worst * 1_000, samples.count))
    writeJSON(["machine": machineDescription(), "runsMs": samples.map { ($0 * 1_000).rounded() }, "medianMs": (s.median * 1_000).rounded(), "worstMs": (s.worst * 1_000).rounded()], to: jsonPath)
}

// MARK: - Entry

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { print(usage); exit(2) }
do {
    switch command {
    case "demo":
        guard arguments.count >= 2 else { fail("demo needs a folder.") }
        try buildDemo(at: requireFreshWorkspace(arguments[1]))
    case "perf":
        guard arguments.count >= 2 else { fail("perf needs a folder.") }
        try runPerf(root: requireFreshWorkspace(arguments[1]),
                    notes: option("--notes", in: arguments).flatMap(Int.init) ?? 10_000,
                    media: option("--media", in: arguments).flatMap(Int.init) ?? 1_000,
                    boardNodes: option("--board", in: arguments).flatMap(Int.init) ?? 1_000,
                    jsonPath: option("--json", in: arguments))
    case "import-large":
        guard arguments.count >= 3 else { fail("import-large needs a workspace folder and a file.") }
        try runImportLarge(root: URL(fileURLWithPath: arguments[1], isDirectory: true), file: URL(fileURLWithPath: arguments[2]), jsonPath: option("--json", in: arguments))
    case "launch-time":
        guard arguments.count >= 3 else { fail("launch-time needs the app and a workspace folder.") }
        try runLaunchTime(app: URL(fileURLWithPath: arguments[1]), workspace: URL(fileURLWithPath: arguments[2], isDirectory: true),
                          runs: option("--runs", in: arguments).flatMap(Int.init) ?? 5, jsonPath: option("--json", in: arguments))
    default:
        print(usage)
        exit(2)
    }
} catch {
    fail(String(describing: error))
}
