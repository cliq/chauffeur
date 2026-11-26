import Foundation

/// Rebuilds a URL or file path that a program wrapped across rows itself.
///
/// Terminal engines only join rows the terminal soft-wrapped. Behind tmux, and in agents that break
/// long words onto an indented next row, a link arrives as separate rows and the engine's link
/// stops at the row's edge. A row that is full to the edge and ends in link characters continues
/// on the next row's first word, which may be indented.
public enum WrappedLink {
    /// Rows to look at on each side of the clicked one.
    public static let maximumRows = 20

    /// The URL or path under `column` of `rows[row]` when it spans more than one row, else nil.
    /// A path starts with `/`, `~/`, `./` or `../`; a relative path such as `src/a.swift` can't be
    /// told apart from a word that ends the row above, so it is left to the engine.
    ///
    /// Columns are taken as character offsets, so a row with wide characters before the link
    /// may miss it; the caller then keeps the engine's own link.
    public static func link(rows: [String], row: Int, column: Int, columns: Int) -> String? {
        // Cells a cursor move skipped over read as NUL; they are blank like spaces.
        let lines = rows.map {
            Array($0.replacingOccurrences(of: "\u{0}", with: " ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
        }
        guard lines.indices.contains(row), columns > 1, let clicked = run(in: lines[row], at: column) else { return nil }
        func isFull(_ index: Int) -> Bool { lines[index].count >= columns - 1 }
        func firstWord(_ index: Int) -> Range<Int>? {
            guard let start = lines[index].firstIndex(where: { !$0.isWhitespace }), let word = run(in: lines[index], at: start),
                  word.lowerBound == start else { return nil }
            return word
        }

        var segments = [(row: row, range: clicked)]
        while segments.count < maximumRows, let first = segments.first, first.row > 0, first.range == firstWord(first.row),
              continues(lines[first.row], first.range, full: isFull(first.row)),
              isFull(first.row - 1), let previous = run(in: lines[first.row - 1], at: lines[first.row - 1].count - 1),
              previous.upperBound == lines[first.row - 1].count {
            segments.insert((first.row - 1, previous), at: 0)
        }
        let clickedIndex = segments.count - 1
        while segments.count < 2 * maximumRows, let last = segments.last, last.row + 1 < lines.count,
              last.range.upperBound == lines[last.row].count, isFull(last.row), let next = firstWord(last.row + 1),
              continues(lines[last.row + 1], next, full: isFull(last.row + 1)) {
            segments.append((last.row + 1, next))
        }
        guard segments.count > 1 else { return nil }

        let parts = segments.map { String(lines[$0.row][$0.range]) }
        let joined = parts.joined()
        let clickedEnd = parts[...clickedIndex].reduce(0) { $0 + $1.utf16.count }
        // The link starts at the first scheme or path before the end of the clicked row, so a full
        // row of prose above it doesn't become part of it. A link starts a word or a row. The
        // joined text is all ASCII, so character and UTF-16 offsets agree.
        let characters = Array(joined)
        var boundaries = Set<Int>(), offsetSoFar = 0
        for part in parts { boundaries.insert(offsetSoFar); offsetSoFar += part.utf16.count }
        func startsWord(_ location: Int, after allowed: (Character) -> Bool) -> Bool {
            location == 0 || boundaries.contains(location) || allowed(characters[location - 1])
        }
        let text = joined as NSString
        let schemeStart = scheme.matches(in: joined, range: NSRange(location: 0, length: text.length)).first { match in
            match.range.location < clickedEnd && startsWord(match.range.location) { !($0.isLetter || $0.isNumber) }
        }?.range.location
        let pathStart = (0..<min(clickedEnd, characters.count)).first { location in
            isPathStart(characters, at: location, boundaries: boundaries) && startsWord(location) { "([{<'\"=".contains($0) }
        }
        guard let startOffset = [schemeStart, pathStart].compactMap({ $0 }).min() else { return nil }
        let start = joined.index(joined.startIndex, offsetBy: startOffset)
        let url = trimmed(String(joined[start...]))
        // A link that fits on one row is the engine's to find.
        var offset = 0
        let spanned = parts.filter { part in
            defer { offset += part.utf16.count }
            return offset + part.utf16.count > startOffset && offset < startOffset + url.utf16.count
        }
        guard spanned.count > 1 else { return nil }
        return url
    }

    private static let scheme = try! NSRegularExpression(
        pattern: "(?:https?|ftp|sftp|ssh|git|file|gemini|gopher|ipfs|ipns)://|mailto:|magnet:\\?", options: [.caseInsensitive]
    )

    /// Whether `/x`, `~/x`, `./x` or `../x` starts at `location`, looking past the clicked row so
    /// that the `//` of a URL never counts. A bare `/` that ends a row is taken as prose (`a /`
    /// above a URL or path), not the start of a path that wrapped straight after it; `~/`, `./`
    /// and `../` are paths even there.
    private static func isPathStart(_ characters: [Character], at location: Int, boundaries: Set<Int>) -> Bool {
        var slash = location
        if characters[location] == "~" {
            slash += 1
        } else if characters[location] == "." {
            slash += location + 1 < characters.count && characters[location + 1] == "." ? 2 : 1
        }
        guard slash + 1 < characters.count, characters[slash] == "/",
              slash > location || !boundaries.contains(slash + 1) else { return false }
        return characters[slash + 1] != "/"
    }

    /// Whether the first word of a row carries on a URL that filled the row above. A plain word
    /// followed by more text is prose after a URL that happened to end at the edge.
    private static func continues(_ line: [Character], _ word: Range<Int>, full: Bool) -> Bool {
        // A row that starts with a whole scheme starts a new URL.
        let text = String(line[word])
        guard scheme.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count))?.range.location != 0 else { return false }
        return full || word.upperBound == line.count || line[word].contains { !($0.isLetter || $0.isNumber) }
    }

    /// The run of URL characters in `line` that contains `index`.
    private static func run(in line: [Character], at index: Int) -> Range<Int>? {
        guard line.indices.contains(index), isURLCharacter(line[index]) else { return nil }
        var lower = index, upper = index + 1
        while lower > 0, isURLCharacter(line[lower - 1]) { lower -= 1 }
        while upper < line.count, isURLCharacter(line[upper]) { upper += 1 }
        return lower..<upper
    }

    private static func isURLCharacter(_ character: Character) -> Bool {
        guard character.isASCII, let scalar = character.unicodeScalars.first else { return false }
        return CharacterSet.alphanumerics.contains(scalar) || "-._~:/?#[]@!$&'()*+,;=%".contains(character)
    }

    /// Drops sentence punctuation after the URL and closing brackets it never opened.
    private static func trimmed(_ url: String) -> String {
        var url = url
        while let last = url.last {
            if ".,;:!?'".contains(last) {
                url.removeLast()
            } else if let opening = [")": "(", "]": "["][String(last)],
                      url.filter({ String($0) == opening }).count < url.filter({ $0 == last }).count {
                url.removeLast()
            } else {
                break
            }
        }
        return url
    }
}
