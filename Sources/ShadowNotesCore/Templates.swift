import Foundation

public enum BoardTemplate: String, CaseIterable, Identifiable, Sendable {
    case blank, mindMap, projectPlan, moodBoard, freeform
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .blank: return "Blank Board"
        case .mindMap: return "Mind Map"
        case .projectPlan: return "Project Plan"
        case .moodBoard: return "Mood Board"
        case .freeform: return "Freeform"
        }
    }
    public var summary: String {
        switch self {
        case .blank: return "An empty canvas."
        case .mindMap: return "A central idea with branches you can rename."
        case .projectPlan: return "Now, Next and Later sections with example tasks."
        case .moodBoard: return "Colored cards ready for images and references."
        case .freeform: return "A few loose cards and a connection to get started."
        }
    }
    public var symbol: String {
        switch self {
        case .blank: return "rectangle.dashed"
        case .mindMap: return "point.3.connected.trianglepath.dotted"
        case .projectPlan: return "rectangle.split.3x1"
        case .moodBoard: return "square.grid.2x2"
        case .freeform: return "scribble.variable"
        }
    }
    public var defaultTitle: String { self == .blank ? "" : label }

    /// Example content is editable and clearly generic; nothing here is user data.
    public func document() -> BoardDocument {
        switch self {
        case .blank:
            return BoardDocument()
        case .mindMap:
            let center = BoardNode(kind: .text, x: -110, y: -40, width: 220, height: 80, z: 10, text: "Central idea", color: "gold")
            let branchTitles = ["Why it matters", "Who it is for", "What it needs", "Open questions"]
            var nodes = [center], edges: [BoardEdge] = []
            for (i, title) in branchTitles.enumerated() {
                let angle = Double(i) / Double(branchTitles.count) * 2 * Double.pi - Double.pi / 4
                let n = BoardNode(kind: .text, x: cos(angle) * 300 - 95, y: sin(angle) * 220 - 34, width: 190, height: 68, z: i + 1, text: title)
                nodes.append(n)
                edges.append(BoardEdge(from: center.id, to: n.id, directed: false))
            }
            let leaf = BoardNode(kind: .sticky, x: cos(-Double.pi / 4) * 300 + 150, y: sin(-Double.pi / 4) * 220 - 150, width: 170, height: 90, z: 20, text: "Add a detail here", color: "sky")
            nodes.append(leaf)
            edges.append(BoardEdge(from: nodes[1].id, to: leaf.id, directed: false))
            return BoardDocument(nodes: nodes, edges: edges)
        case .projectPlan:
            var nodes: [BoardNode] = [], edges: [BoardEdge] = []
            let columns: [(String, String, [String])] = [
                ("Now", "gold", ["Define the goal", "List what is already known"]),
                ("Next", "sky", ["Draft the first version", "Ask for feedback"]),
                ("Later", "sage", ["Polish and share"]),
            ]
            var previousFirst: UUID?
            for (c, column) in columns.enumerated() {
                let x = Double(c) * 300 - 450
                nodes.append(BoardNode(kind: .frame, x: x, y: -200, width: 270, height: 400, z: 0, text: column.0, color: column.1))
                for (r, task) in column.2.enumerated() {
                    let n = BoardNode(kind: .checklist, x: x + 20, y: -150 + Double(r) * 130, width: 230, height: 110, z: 10 + r, text: task,
                                      checklist: [ChecklistEntry(text: "First step"), ChecklistEntry(text: "Second step")])
                    nodes.append(n)
                    if r == 0 {
                        if let previousFirst { edges.append(BoardEdge(from: previousFirst, to: n.id, label: "then", directed: true)) }
                        previousFirst = n.id
                    }
                }
            }
            return BoardDocument(nodes: nodes, edges: edges)
        case .moodBoard:
            var nodes: [BoardNode] = []
            let cards: [(String, String, Double, Double, Double, Double)] = [
                ("Drop an image here", "paper", -330, -220, 240, 180),
                ("Palette\nwarm gold · graphite · ivory", "gold", -70, -220, 220, 110),
                ("Texture", "sage", 170, -220, 180, 140),
                ("A phrase that sets the tone", "rose", -70, -90, 220, 120),
                ("Reference", "sky", -330, -20, 240, 130),
                ("Typography", "graphite", 170, -60, 180, 170),
            ]
            for (i, c) in cards.enumerated() {
                nodes.append(BoardNode(kind: .sticky, x: c.2, y: c.3, width: c.4, height: c.5, z: i, text: c.0, color: c.1))
            }
            return BoardDocument(nodes: nodes)
        case .freeform:
            let a = BoardNode(kind: .sticky, x: -260, y: -70, width: 190, height: 110, z: 1, text: "Start anywhere.\nDouble-click the canvas to add a card.", color: "gold")
            let b = BoardNode(kind: .text, x: 40, y: -120, width: 210, height: 80, z: 2, text: "Drag from a card's handle to connect ideas")
            let c = BoardNode(kind: .checklist, x: 60, y: 30, width: 220, height: 120, z: 3, text: "Things to try",
                              checklist: [ChecklistEntry(text: "Drop in a picture"), ChecklistEntry(text: "Group cards in a section")])
            return BoardDocument(nodes: [a, b, c], edges: [BoardEdge(from: a.id, to: b.id, label: "leads to", directed: true)])
        }
    }
}

/// Contents of the optional sample notebook. All of it is fictional and labelled as such.
public enum SampleContent {
    public static let notebookName = "Sample Notebook"

    public static func welcomeBlocks() -> [ContentBlock] {
        [
            ContentBlock(kind: .paragraph, runs: [InlineRun("This is an example note. Everything in the Sample Notebook is fictional — delete it whenever you like.")]),
            ContentBlock(.heading2, "Write"),
            ContentBlock(kind: .paragraph, runs: [
                InlineRun("Just type. Select text to make it "), InlineRun("bold", bold: true), InlineRun(", "),
                InlineRun("italic", italic: true), InlineRun(", "), InlineRun("highlighted", highlight: true),
                InlineRun(" or "), InlineRun("code", code: true), InlineRun("."),
            ]),
            ContentBlock(.bullet, "Type “- ” for a bullet, “1. ” for a numbered list, “[] ” for a checkbox"),
            ContentBlock(.bullet, "Type “# ” for a heading and “> ” for a quote"),
            ContentBlock(.heading2, "Add files"),
            ContentBlock(.paragraph, "Drag a picture, video, PDF or any file from Finder straight onto this page. Videos play right here."),
            ContentBlock(.heading2, "Think visually"),
            ContentBlock(.task, "Open the board called “Weekend Trip Ideas”", checked: false),
            ContentBlock(.task, "Press ⌥⌘N to start a board of your own", checked: false),
            ContentBlock(.task, "Read this note", checked: true),
        ]
    }

    public static func recipeBlocks() -> [ContentBlock] {
        [
            ContentBlock(kind: .quote, runs: [InlineRun("Fictional example recipe.", italic: true)]),
            ContentBlock(.heading2, "Ingredients"),
            ContentBlock(kind: .table, table: [["Ingredient", "Amount"], ["Lemons", "3"], ["Olive oil", "2 tbsp"], ["Pasta", "250 g"]]),
            ContentBlock(.heading2, "Steps"),
            ContentBlock(.numbered, "Boil the pasta until just tender."),
            ContentBlock(.numbered, "Zest and juice the lemons."),
            ContentBlock(.numbered, "Toss everything together with the oil."),
            ContentBlock(kind: .code, language: "text", code: "timer: 9 minutes\nserves: 2"),
        ]
    }

    public static func tripBoard(welcomeNoteID: UUID) -> BoardDocument {
        let hub = BoardNode(kind: .text, x: -100, y: -40, width: 200, height: 80, z: 5, text: "Weekend trip (example)", color: "gold")
        let coast = BoardNode(kind: .sticky, x: -420, y: -190, width: 190, height: 110, z: 1, text: "Coast\nSea air, long walk", color: "sky")
        let hills = BoardNode(kind: .sticky, x: 220, y: -200, width: 190, height: 110, z: 2, text: "Hills\nCabin with a fireplace", color: "sage")
        let pack = BoardNode(kind: .checklist, x: -400, y: 90, width: 220, height: 130, z: 3, text: "Pack",
                             checklist: [ChecklistEntry(text: "Walking shoes"), ChecklistEntry(text: "Thermos", done: true), ChecklistEntry(text: "Notebook")])
        let ref = BoardNode(kind: .noteRef, x: 200, y: 80, width: 220, height: 70, z: 4, text: "Welcome to ShadowNotes", targetItemID: welcomeNoteID)
        return BoardDocument(nodes: [hub, coast, hills, pack, ref], edges: [
            BoardEdge(from: hub.id, to: coast.id, label: "option", directed: true),
            BoardEdge(from: hub.id, to: hills.id, label: "option", directed: true),
            BoardEdge(from: hub.id, to: pack.id, directed: false),
            BoardEdge(from: hub.id, to: ref.id, label: "see also", directed: true),
        ])
    }
}
