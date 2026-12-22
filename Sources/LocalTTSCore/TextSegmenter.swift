import Foundation
import NaturalLanguage

public enum TextSegmenter {
    public static func segment(_ text: String, maxSegmentCharacters: Int = 320) -> [SpeechSegment] {
        let limit = max(40, maxSegmentCharacters)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var segments: [SpeechSegment] = []
        var cursor = text.startIndex
        // Cache the UTF-16 offset as we advance instead of walking the prefix for every segment.
        var utf16Cursor = cursor
        var offset = 0

        func appendSegments(in range: Range<String.Index>) {
            var lower = range.lowerBound
            var upper = range.upperBound
            while lower < upper, text[lower].isWhitespace { text.formIndex(after: &lower) }
            while lower < upper {
                let last = text.index(before: upper)
                guard text[last].isWhitespace else { break }
                upper = last
            }
            while lower < upper {
                let limitIndex = text.index(lower, offsetBy: limit, limitedBy: upper) ?? upper
                var end = limitIndex == upper ? upper : splitPoint(in: text, from: lower, through: limitIndex)
                while lower < end, text[text.index(before: end)].isWhitespace { text.formIndex(before: &end) }
                let segment = text[lower..<end]
                offset += text[utf16Cursor..<lower].utf16.count
                let length = segment.utf16.count
                segments.append(SpeechSegment(
                    id: segments.count, text: String(segment), utf16Range: NSRange(location: offset, length: length)
                ))
                utf16Cursor = end
                offset += length
                lower = end
                while lower < upper, text[lower].isWhitespace { text.formIndex(after: &lower) }
            }
        }

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            if cursor < range.lowerBound { appendSegments(in: cursor..<range.lowerBound) }
            appendSegments(in: range)
            cursor = range.upperBound
            return true
        }
        if cursor < text.endIndex { appendSegments(in: cursor..<text.endIndex) }
        return segments
    }

    private static func splitPoint(in text: String, from start: String.Index, through limit: String.Index) -> String.Index {
        var clause: String.Index?
        var whitespace: String.Index?
        var previous: Character?
        var index = start
        while index < limit {
            let character = text[index]
            let next = text.index(after: index)
            switch character {
            case ";", ":", "—", ",": clause = next
            case "-" where previous == "-": clause = next
            default:
                if character.isWhitespace { whitespace = index }
            }
            previous = character
            index = next
        }
        if text[limit].isWhitespace { whitespace = limit }
        return clause ?? whitespace ?? limit
    }
}
