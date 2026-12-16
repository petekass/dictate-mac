import AppKit

// swiftc Dictate/Dictate/FocusedText.swift Tests/ClipboardChecks.swift -o /tmp/clipboard-check
@main
struct ClipboardChecks {
    @MainActor static func main() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        let empty = ClipboardSnapshot(board)
        precondition(empty != nil, "Empty pasteboard")
        board.setString("temporary", forType: .string)
        empty?.restore(board, ifUnchangedSince: board.changeCount)
        precondition(board.string(forType: .string) == nil)

        let first = NSPasteboardItem()
        first.setString("first", forType: .string)
        let rich = Data(#"{\rtf1 first}"#.utf8)
        first.setData(rich, forType: .rtf)
        let second = NSPasteboardItem()
        second.setString("file:///tmp/sample", forType: .fileURL)
        let image = Data([137, 80, 78, 71])
        second.setData(image, forType: .png)
        precondition(board.writeObjects([first, second]))
        guard let snapshot = ClipboardSnapshot(board) else { fatalError("Snapshot failed") }
        board.clearContents()
        board.setString("dictation", forType: .string)
        snapshot.restore(board, ifUnchangedSince: board.changeCount)
        let items = board.pasteboardItems ?? []
        precondition(items.count == 2)
        precondition(items[0].string(forType: .string) == "first")
        precondition(items[0].data(forType: .rtf) == rich)
        precondition(items[1].string(forType: .fileURL) == "file:///tmp/sample")
        precondition(items[1].data(forType: .png) == image)

        let previous = ClipboardSnapshot(board)
        board.clearContents()
        board.setString("temporary", forType: .string)
        let written = board.changeCount
        board.clearContents()
        board.setString("new user copy", forType: .string)
        previous?.restore(board, ifUnchangedSince: written)
        precondition(board.string(forType: .string) == "new user copy")
        print("Clipboard checks passed")
    }
}
