import Foundation

/// Cuts one reference recording into the pieces a SuperTonic voice is fitted to: single sentences
/// AND the longer passages they make up. Sentences teach the voice how lines start and end; the
/// passages teach it how it runs on.
public enum VoiceFitClips {
    public struct Piece: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let text: String
        public init(start: Double, end: Double, text: String) {
            self.start = start; self.end = end; self.text = text
        }
        public var seconds: Double { end - start }
    }

    /// Less speech than this gives a voice that is mostly the starting preset.
    public static let minimumSeconds = 8.0
    /// More than this adds time, not likeness.
    public static let maximumSeconds = 60.0
    static let shortestPiece = 1.2
    static let longestPassage = 8.0

    /// `words` in order, with their times. Pieces never cut inside a word: each edge sits in the
    /// middle of the gap between two words, at most `margin` away from the speech.
    public static func pieces(_ words: [AlignedWord], margin: Double = 0.15) -> [Piece] {
        let words = words.filter { !$0.w.trimmingCharacters(in: .whitespaces).isEmpty && $0.end > $0.start }
            .prefix { $0.end <= maximumSeconds }
        guard !words.isEmpty else { return [] }

        // Sentences, as index ranges.
        var sentences = [Range<Int>](), from = 0
        for (i, word) in words.enumerated() where endsSentence(word.w) || i == words.count - 1 {
            sentences.append(from ..< i + 1)
            from = i + 1
        }
        // Passages: neighbouring sentences while they stay under the limit.
        var passages = [Range<Int>]()
        for s in sentences {
            if let last = passages.last, words[s.upperBound - 1].end - words[last.lowerBound].start <= longestPassage {
                passages[passages.count - 1] = last.lowerBound ..< s.upperBound
            } else { passages.append(s) }
        }

        func piece(_ r: Range<Int>) -> Piece {
            let first = words[r.lowerBound], last = words[r.upperBound - 1]
            let before = r.lowerBound > 0 ? words[r.lowerBound - 1].end : 0
            let after = r.upperBound < words.count ? words[r.upperBound].start : last.end + 2 * margin
            return Piece(
                start: max(0, first.start - min(margin, max(0, first.start - before) / 2)),
                end: last.end + min(margin, max(0, after - last.end) / 2),
                text: words[r].map { $0.w.trimmingCharacters(in: .whitespaces) }.joined(separator: " "))
        }
        var out = passages.map(piece)
        for p in sentences.map(piece) where !out.contains(p) { out.append(p) }
        let usable = out.filter { $0.seconds >= shortestPiece }
        return usable.isEmpty ? out : usable
    }

    private static func endsSentence(_ word: String) -> Bool {
        let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: " \"'”’)"))
        return bare.last.map { ".!?…。！？".contains($0) } ?? false
    }
}
