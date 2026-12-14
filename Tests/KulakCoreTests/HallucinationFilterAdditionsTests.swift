import XCTest
@testable import KulakCore

/// Tests for new hallucination filter additions: subtitle credit markers and meeting thank-you phrases.
final class HallucinationFilterAdditionsTests: XCTestCase {

    // MARK: - Turkish phrases

    func testFlagsTurkishThankYouPhrases() {
        // Turkish: thank you for watching / listening
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Bir sonraki videoda görüşmek üzere"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("bir sonraki videoda gorusmek uzere"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Bir sonraki videoda görüşmek üzere."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("bir sonraki videoda gorusmek uzere,"))

        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Beğenmeyi unutmayın"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("begenmeyi unutmayin"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Beğenmeyi unutmayın."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("begenmeyi unutmayin,"))
    }

    // MARK: - English phrases

    func testFlagsEnglishThankYouPhrases() {
        // English: thank you for listening
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Thank you for listening"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("thank you for listening"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Thank you for listening."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("thank you for listening,"))

        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Thanks for listening"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("thanks for listening"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Thanks for listening."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("thanks for listening!"))

        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("See you next time"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("see you next time"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("See you next time."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("see you next time!"))
    }

    // MARK: - German phrases

    func testFlagsGermanThankYouPhrases() {
        // German: thank you and goodbye
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Bis zum nächsten mal"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("bis zum nachsten mal"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Bis zum nächsten mal."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("bis zum nachsten mal,"))

        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Danke fürs zuschauen"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("danke furs zuschauen"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Danke fürs zuschauen."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("danke furs zuschauen!"))
    }

    // MARK: - East Asian phrases

    func testFlagsJapaneseThankYouPhrases() {
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("ありがとうございました"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("ありがとうございました。"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("ご視聴ありがとうございました"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("ご視聴ありがとうございました。"))
    }

    func testFlagsChineseThankYouPhrases() {
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("谢谢观看"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("谢谢观看。"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("谢谢观看!"))
    }

    func testFlagsKoreanThankYouPhrases() {
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("시청해 주셔서 감사합니다"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("시청해 주셔서 감사합니다."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("시청해 주셔서 감사합니다!"))
    }

    // MARK: - Subtitle credit markers

    func testFlagsSubtitleCreditsInMultipleLanguages() {
        // Nordic / Scandinavian subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Teksting av"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("teksting av"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Teksting av."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Nicolai Winther"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("nicolai winther"))

        // Dutch/Flemish subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Undertekster"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("undertekster"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Undertekster."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Undertexter"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("undertexter"))

        // French subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Sous-titres"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("sous-titres"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Sous-titres."))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Sous-titrage"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("sous-titrage"))

        // Spanish subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Subtítulos"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("subtítulos"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Subtitulos"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("subtitulos"))

        // Portuguese subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Legendas"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("legendas"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Legendas."))

        // Polish subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Napisy"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("napisy"))

        // Czech subtitle credits
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Titulky"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("titulky"))

        // CJK credits (very short, but still shouldn't match innocent speech)
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("字幕"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("자막"))

        // Russian
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Субтитры"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("субтитры"))

        // Turkish subtitle credit
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Altyazı çeviri"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("altyazi ceviri"))
        XCTAssertTrue(HallucinationFilter.isLikelyHallucination("Altyazı çeviri."))
    }

    // MARK: - Real meeting speech should NOT be flagged

    func testDoesNotFlagRealMeetingSpeechFromTranscript() {
        // Real speech from 2026-09-03 transcript that should not be filtered
        let realSpeech = [
            "O bir task.",
            "Team Decision on our",
            "Yeah, yeah, of course, you can take everything.",
            "Evet, katılıyorum.",
            "Mm-hmm.",
            "Bu bir ticket'ın içindeki bir task değil",
        ]
        for line in realSpeech {
            XCTAssertFalse(HallucinationFilter.isLikelyHallucination(line), "wrongly filtered: \(line)")
        }
    }
}
