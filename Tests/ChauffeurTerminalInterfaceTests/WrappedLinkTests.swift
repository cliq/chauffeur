import Foundation
import Testing
@testable import ChauffeurTerminalInterface

struct WrappedLinkTests {
    /// Claude Code's layout: an indented URL broken at the right edge, continued at the same indent.
    private let rows = [
        "  Open this link, which should start a link post:",
        "",
        "  https://www.reddit.com/r/Playden_PS5/submit/?type=LINK",
        "  &title=Play%20with&url=https%3A%2F%2Fplayden.club%2Fb",
        "  log%2Fplay.",
        "",
        "  If it opens the text composer anyway, paste the URL.",
    ]
    private let url = "https://www.reddit.com/r/Playden_PS5/submit/?type=LINK&title=Play%20with&url=https%3A%2F%2Fplayden.club%2Fblog%2Fplay"

    @Test func joinsAWrappedURLFromAnyOfItsRows() {
        #expect(WrappedLink.link(rows: rows, row: 2, column: 10, columns: 56) == url)
        #expect(WrappedLink.link(rows: rows, row: 3, column: 30, columns: 56) == url)
        #expect(WrappedLink.link(rows: rows, row: 4, column: 4, columns: 56) == url)
    }

    @Test func leavesOneRowURLsAndProseToGhostty() {
        #expect(WrappedLink.link(rows: ["see https://example.com/a here"], row: 0, column: 8, columns: 80) == nil)
        #expect(WrappedLink.link(rows: rows, row: 0, column: 4, columns: 56) == nil)
        #expect(WrappedLink.link(rows: rows, row: 6, column: 4, columns: 56) == nil)
        // The row isn't full, so the next row is not a continuation.
        #expect(WrappedLink.link(rows: rows, row: 2, column: 10, columns: 70) == nil)
    }

    @Test func aFullRowOfProseAboveIsNotPartOfTheURL() {
        let rows = ["word word word word", "https://example.com/a", "bc"]
        #expect(WrappedLink.link(rows: rows, row: 1, column: 3, columns: 21) == "https://example.com/abc")
        #expect(WrappedLink.link(rows: rows, row: 2, column: 0, columns: 21) == "https://example.com/abc")
    }

    @Test func proseBesideAWrappedURLStaysOut() {
        // A full row of prose ending in a word, then a URL at the start of the next row.
        let after = ["prose ends with hello", "https://example.com/a", "bc"]
        #expect(WrappedLink.link(rows: after, row: 1, column: 4, columns: 21) == "https://example.com/abc")
        #expect(WrappedLink.link(rows: after, row: 0, column: 18, columns: 21) == nil)
        // A whole URL that ends at the edge, then prose.
        let before = ["https://example.com/a", "  Read the docs"]
        #expect(WrappedLink.link(rows: before, row: 0, column: 10, columns: 21) == nil)
        #expect(WrappedLink.link(rows: before, row: 1, column: 3, columns: 21) == nil)
        // A continuation with URL punctuation is still joined when prose follows it.
        let tail = ["https://example.com/a", "  b/c then text"]
        #expect(WrappedLink.link(rows: tail, row: 0, column: 10, columns: 21) == "https://example.com/ab/c")
    }

    @Test func findsASchemeSplitAcrossRows() {
        let rows = [String(repeating: " ", count: 19) + "ht", "  tps://example.com/a", "  bc"]
        #expect(WrappedLink.link(rows: rows, row: 0, column: 19, columns: 21) == "https://example.com/abc")
        #expect(WrappedLink.link(rows: rows, row: 2, column: 2, columns: 21) == "https://example.com/abc")
    }

    @Test func dropsTrailingPunctuationAndUnopenedBrackets() {
        let rows = ["(see https://example.com/wiki/A_(b", ")_c)."]
        #expect(WrappedLink.link(rows: rows, row: 0, column: 10, columns: 34) == "https://example.com/wiki/A_(b)_c")
    }

    /// Claude Code's layout in a 117-column tmux pane: paths broken anywhere, continued at the list's indent.
    private let pathRows = [
        "  - Selected branch (patch selected, like homebrew in your screenshot): /private/tmp/claude-501/-Users-leolobato-Docu",
        "    ments-Projetos-Personal-ps5-prospero-disk/6A2D0B5D-CCCD-4AFF-9C6C-F76F78ED67F8/scratchpad/smaller-branch.png",
        "  - Nothing selected: /private/tmp/claude-501/-Users-leolobato-Documents-Projetos-Personal-ps5-prospero-disk/6A2D0B5D",
        "    -CCCD-4AFF-9C6C-F76F78ED67F8/scratchpad/smaller-explore.png",
        "  - B enlarged: /private/tmp/claude-501/-Users-leolobato-Documents-Projetos-Personal-ps5-prospero-disk/6A2D0B5D-CCCD-",
        "    4AFF-9C6C-F76F78ED67F8/scratchpad/smaller-slices-zoom.png",
    ]
    private let pathPrefix = "/private/tmp/claude-501/-Users-leolobato-Documents-Projetos-Personal-ps5-prospero-disk/6A2D0B5D-CCCD-4AFF-9C6C-F76F78ED67F8/scratchpad/"

    @Test func joinsAWrappedAbsolutePathFromAnyOfItsRows() {
        for (row, file) in [(0, "smaller-branch.png"), (2, "smaller-explore.png"), (4, "smaller-slices-zoom.png")] {
            #expect(WrappedLink.link(rows: pathRows, row: row, column: 90, columns: 117) == pathPrefix + file)
            #expect(WrappedLink.link(rows: pathRows, row: row + 1, column: 10, columns: 117) == pathPrefix + file)
        }
        // The label before the path is prose, not part of it.
        #expect(WrappedLink.link(rows: pathRows, row: 0, column: 6, columns: 117) == nil)
    }

    @Test func findsHomeAndDotPathsButNotURLSlashes() {
        #expect(WrappedLink.link(rows: ["see (~/Library/Applic", "  ation/x.md)."], row: 0, column: 8, columns: 21) == "~/Library/Application/x.md")
        #expect(WrappedLink.link(rows: ["open ../docs/building", "  .md:12 now"], row: 1, column: 3, columns: 21) == "../docs/building.md:12")
        #expect(WrappedLink.link(rows: ["https://example.com/a", "bc"], row: 1, column: 0, columns: 21) == "https://example.com/abc")
    }

    @Test func aSlashEndingTheProseAboveDoesNotStartALink() {
        // A URL keeps its scheme rather than becoming a path from the stray `/`.
        let url = ["Divide a by b: a /", "https://e.test/foo", "  bar"]
        #expect(WrappedLink.link(rows: url, row: 1, column: 8, columns: 18) == "https://e.test/foobar")
        // Tapping the stray `/` finds no `//tmp/file` link.
        let path = ["note ends with /", "  /tmp/file"]
        #expect(WrappedLink.link(rows: path, row: 0, column: 15, columns: 16) == nil)
    }

    @Test func aSchemeInsideAPathStaysPartOfIt() {
        let rows = ["/tmp/(mailto:abcdefgh", "  ijk.txt)"]
        #expect(WrappedLink.link(rows: rows, row: 0, column: 2, columns: 21) == "/tmp/(mailto:abcdefghijk.txt)")
    }

    @Test func aHomePathCanWrapStraightAfterItsPrefix() {
        let rows = ["read this file:  ~/", "   'notes/report.txt"]
        #expect(WrappedLink.link(rows: rows, row: 0, column: 17, columns: 19) == "~/'notes/report.txt")
    }

    @Test func aRowStartingWithAURLIsNeverAContinuation() {
        let rows = ["/" + String(repeating: "a", count: 19), "https://e.test/foo"]
        #expect(WrappedLink.link(rows: rows, row: 1, column: 8, columns: 20) == nil)
        #expect(WrappedLink.link(rows: rows, row: 0, column: 4, columns: 20) == nil)
    }

    @Test func aRejectedDotBeforeAPathDoesNotHideIt() {
        let rows = ["prose ends in end.", "   /tmp/abcdefghij", "  kl.md"]
        #expect(WrappedLink.link(rows: rows, row: 1, column: 6, columns: 18) == "/tmp/abcdefghijkl.md")
    }

    @Test func cellsACursorMoveSkippedCountAsIndentation() {
        let rows = ["/" + String(repeating: "a", count: 19), "\u{0}\u{0}tail.png"]
        #expect(WrappedLink.link(rows: rows, row: 0, column: 4, columns: 20) == "/" + String(repeating: "a", count: 19) + "tail.png")
    }

    @Test func leavesOneRowPathsAndRelativePathsToTheEngine() {
        #expect(WrappedLink.link(rows: ["  /tmp/a.png and more"], row: 0, column: 4, columns: 80) == nil)
        // `src` could be a word ending the row above, so a relative path is not rebuilt.
        let relative = ["see the file in a/src", "  /b.swift"]
        #expect(WrappedLink.link(rows: relative, row: 0, column: 18, columns: 21) == nil)
        #expect(WrappedLink.link(rows: relative, row: 1, column: 4, columns: 21) == nil)
    }
}

