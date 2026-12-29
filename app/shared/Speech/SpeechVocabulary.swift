#if os(iOS)
import UIKit
#else
import AppKit
#endif

#if os(iOS)
@MainActor
#endif
enum SpeechVocabulary {
    #if os(iOS)
    private static let checker = UITextChecker()
    #endif

    /// Whether every heard word is an ordinary dictionary word, so the fix must be
    /// contextual (`SpeechCorrection.contextual`). Main thread: it asks the spell checker.
    static func isOrdinary(_ heard: String, locale: Locale = .current) -> Bool {
        heard.replacingOccurrences(of: "’", with: "'").split(separator: " ").allSatisfy { word in
            let letters = String(word.filter { $0.isLetter || $0 == "'" || $0 == "-" })
            guard letters.count > 1 else { return true }
            return isWord(letters, locale: locale)
        }
    }

    /// Left to guess the language, the spell checker takes "gosti" for a word of another one,
    /// so English is asked for by name. A name is only a word with its capital ("Monday",
    /// "Paul"), and an acronym always counts: the checker knows few of them ("AWS").
    /// Other languages keep the guess.
    private static func isWord(_ word: String, locale: Locale) -> Bool {
        #if os(iOS)
        let language = locale.language.languageCode?.identifier ?? "en"
        guard let dictionary = UITextChecker.availableLanguages.first(where: {
            Locale(identifier: $0).language.languageCode?.identifier == language
        }) else { return true }
        if word == word.uppercased() { return true }
        return [word.lowercased(), word.capitalized].contains {
            checker.rangeOfMisspelledWord(
                in: $0, range: NSRange(location: 0, length: $0.utf16.count), startingAt: 0,
                wrap: false, language: dictionary).location == NSNotFound
        }
        #else
        let checker = NSSpellChecker.shared
        guard locale.language.languageCode == .english else {
            return checker.checkSpelling(of: word, startingAt: 0).location == NSNotFound
        }
        if word == word.uppercased() { return true }
        return [word.lowercased(), word.capitalized].contains {
            checker.checkSpelling(
                of: $0, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
        #endif
    }

    /// The keys of the words in `heard` that aren't in the dictionary, leaving out "2nd",
    /// "and/or" and other tokens that aren't plain letters. Main thread.
    static func unknownWords(in heard: String, locale: Locale = .current) -> Set<String> {
        Set(SpeechGuard.tokens(heard).filter {
            $0.text.trimmingCharacters(in: .punctuationCharacters).allSatisfy { $0.isLetter || "'’".contains($0) }
                && !isOrdinary($0.text, locale: locale)
        }.map(\.key))
    }
}
