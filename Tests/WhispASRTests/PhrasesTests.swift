import Testing
@testable import WhispASR

@Suite struct PhrasesTests {
    @Test func cutsAtSentencesAndPauses() {
        let tokens: [Phrases.Token] = [("▁При", 0.2, 0.4), ("вет", 0.4, 0.6), (".", 0.6, 0.7), ("▁Как", 1.0, 1.2),
                                       ("▁дела", 1.2, 1.5), ("▁сегодня", 4.0, 4.4), ("?", 4.4, 4.5)]
        let phrases = Phrases.split("Привет. Как дела сегодня?", tokens: tokens)
        #expect(phrases.map(\.text) == ["Привет.", "Как дела", "сегодня?"])
        #expect(phrases.map(\.start) == [0.2, 1.0, 4.0])
        #expect(phrases.map(\.end) == [0.7, 1.5, 4.5])
    }

    @Test func numbersStayWhole() {
        let phrases = Phrases.split("версия 3.5 готова", tokens: [("▁версия", 0, 0.5), ("▁3", 0.5, 0.6), (".5", 0.6, 0.8), ("▁готова", 0.8, 1.2)])
        #expect(phrases.map(\.text) == ["версия 3.5 готова"])
    }

    @Test func tokensThatDontSpellTheTextGiveNoTimes() {
        #expect(Phrases.split("one two", tokens: [("▁one", 0, 1)]).isEmpty)
        #expect(Phrases.split("one two", tokens: []).isEmpty)
        #expect(Phrases.split("", tokens: []).isEmpty)
    }
}
