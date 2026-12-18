import XCTest
@testable import Ghostype

/// The bar under test: a structured completion is offered only when the user's own
/// text already contains the answer. Every refusal case here is a place a model
/// would invent a domain, an address, or a number instead.
final class StructuredTextCompletionPolicyTests: XCTestCase {
    private func complete(
        _ preceding: String,
        trailing: String = "",
        evidence: [String] = [],
        isSecure: Bool = false
    ) -> StructuredTextCompletionPolicy.Completion? {
        StructuredTextCompletionPolicy.completion(for: .init(
            precedingText: preceding, trailingText: trailing, evidence: evidence, isSecure: isSecure
        ))
    }

    // MARK: - URLs and hosts

    func testHostCompletesFromRepeatedEvidence() {
        let result = complete(
            "The docs live at example.co",
            evidence: ["see example.com for details", "example.com again"]
        )
        XCTAssertEqual(result?.kind, .url)
        XCTAssertEqual(result?.text, "m")
    }

    func testHostCompletesFromEarlierMentionInSameDocument() {
        let result = complete("As linked above, example.com has it. Again: example.co")
        // One earlier mention behind a long typed prefix, with no rival, clears the bar.
        XCTAssertEqual(result?.text, "m")
    }

    func testSchemeURLPreservesPathPunctuation() {
        let result = complete(
            "open https://example.com/docs/get",
            evidence: ["https://example.com/docs/getting-started?lang=de",
                       "https://example.com/docs/getting-started?lang=de"]
        )
        XCTAssertEqual(result?.kind, .url)
        XCTAssertEqual(result?.text, "ting-started?lang=de")
    }

    func testSingleSightingBehindShortPrefixRefuses() {
        XCTAssertNil(complete("go to exa", evidence: ["example.com"]))
    }

    func testTiedCandidatesRefuse() {
        XCTAssertNil(complete(
            "go to example.c",
            evidence: ["example.com", "example.com", "example.co.uk", "example.co.uk"]
        ))
    }

    func testNoEvidenceRefusesRatherThanInventingTLD() {
        XCTAssertNil(complete("go to example.c"))
        XCTAssertNil(complete("go to www.exampl"))
    }

    // MARK: - Email

    func testEmailDomainCompletesFromHistory() {
        let result = complete(
            "write to bogdan@gm",
            evidence: ["bogdan@gmail.com", "also bogdan@gmail.com"]
        )
        XCTAssertEqual(result?.kind, .email)
        XCTAssertEqual(result?.text, "ail.com")
    }

    func testEmailDomainRefusesWhenTwoDomainsAreEquallyUsed() {
        XCTAssertNil(complete(
            "write to bogdan@g",
            evidence: ["bogdan@gmail.com", "bogdan@gmail.com",
                       "bogdan@gmx.de", "bogdan@gmx.de"]
        ))
    }

    func testEmailNeverInventsADomain() {
        XCTAssertNil(complete("write to bogdan@"))
        XCTAssertNil(complete("write to bogdan@somewhere"))
    }

    func testMalformedEmailRefuses() {
        XCTAssertNil(complete("a@@b.co", evidence: ["a@@b.com", "a@@b.com"]))
        XCTAssertNil(complete(".bogdan@gm", evidence: [".bogdan@gmail.com", ".bogdan@gmail.com"]))
    }

    // MARK: - Filenames

    func testFilenameCompletesFromEvidenceWithExactPunctuation() {
        let result = complete(
            "attach report-2026.pd",
            evidence: ["report-2026.pdf", "sent report-2026.pdf yesterday"]
        )
        XCTAssertEqual(result?.kind, .filename)
        XCTAssertEqual(result?.text, "f")
    }

    func testPathCompletesFromEvidence() {
        let result = complete(
            "open ~/Documents/rep",
            evidence: ["~/Documents/report.pdf", "~/Documents/report.pdf"]
        )
        XCTAssertEqual(result?.text, "ort.pdf")
    }

    func testGenericExtensionCompletesForFileLikeStem() {
        XCTAssertEqual(complete("attach report-2026.pd")?.text, "f")
        XCTAssertEqual(complete("IMG_2041.pn")?.text, "g")
    }

    func testGenericExtensionRefusesAmbiguousAndProseStems() {
        // "jp" could be jpg or jpeg; "doc" could stay doc or become docx.
        XCTAssertNil(complete("IMG_2041.jp"))
        XCTAssertNil(complete("letter-1.doc"))
        // A plain word stem is prose, not a filename, even with an extension fragment.
        XCTAssertNil(complete("hello.pd"))
    }

    func testThinEvidenceBlocksGenericExtensionFallback() {
        // Rival sightings that clear no bar are still evidence against guessing ".pdf".
        XCTAssertNil(complete(
            "attach report-2026.pd",
            evidence: ["report-2026.pdx", "report-2026.pdy"]
        ))
    }

    // MARK: - Section numbers

    func testNextSectionCompletesInDocumentStyle() {
        let result = complete("1. Introducere\n2. Domeniu\n3")
        XCTAssertEqual(result?.kind, .sectionNumber)
        XCTAssertEqual(result?.text, ".")
    }

    func testSubsectionSequenceCompletes() {
        XCTAssertEqual(complete("2. Kapitel\n2.1 Überblick\n2.2 Details\n2.")?.text, "3.")
        XCTAssertEqual(complete("## 1. Einleitung\n## 2. Methode\n## 3")?.text, ".")
    }

    func testParenthesisStyleIsPreserved() {
        XCTAssertEqual(complete("1) First\n2) Second\n3")?.text, ")")
    }

    func testDedentToAncestorSiblingCompletes() {
        XCTAssertEqual(complete("2. Chapter\n2.1 Part\n2.2 Part\n3")?.text, ".")
    }

    func testSinglePriorHeadingOnlyCompletesTerminator() {
        // Style is established, sequence is not: "2" is the user's own number and
        // only its dot is completed; a predicted "3" would be invention.
        XCTAssertEqual(complete("1. Intro\n2")?.text, ".")
        XCTAssertNil(complete("1. Intro\n3"))
    }

    func testSectionRefusals() {
        // No numbering in the document at all.
        XCTAssertNil(complete("Some prose\n3"))
        // Typed number is not the one the sequence predicts.
        XCTAssertNil(complete("1. Intro\n2. Scope\n5"))
        // Mid-line numbers are references, not headings.
        XCTAssertNil(complete("1. Intro\n2. Scope\nsee section 3"))
        // A flat document never sprouts its first subsection from thin air.
        XCTAssertNil(complete("1. Intro\n2. Scope\n2."))
    }

    func testGermanAndRomanianHeadingsParse() {
        XCTAssertEqual(complete("1. Übersicht und Größe\n2. Durchführung\n3")?.text, ".")
        XCTAssertEqual(complete("1. Început și sfârșit\n2. Mijloc\n3")?.text, ".")
    }

    // MARK: - Boundaries and safety

    func testSecureFieldRefuses() {
        XCTAssertNil(complete(
            "bogdan@gm",
            evidence: ["bogdan@gmail.com", "bogdan@gmail.com"],
            isSecure: true
        ))
    }

    func testMidTokenCaretRefuses() {
        XCTAssertNil(complete(
            "example.co", trailing: "m is the site",
            evidence: ["example.com", "example.com"]
        ))
    }

    func testPlainWordsAndProseRefuse() {
        XCTAssertNil(complete("looking forward to hear"))
        XCTAssertNil(complete("Version 2 is out. Next"))
        XCTAssertNil(complete("email me, bogdan, at home"))
    }

    func testDiacriticTextDoesNotBreakTokenBoundaries() {
        // Romanian prose before the token; the token itself is plain ASCII.
        let result = complete(
            "Trimite fișierul la bogdan@gm",
            evidence: ["bogdan@gmail.com", "bogdan@gmail.com"]
        )
        XCTAssertEqual(result?.text, "ail.com")
        // German prose with umlauts and ß before a host.
        XCTAssertEqual(complete(
            "Die Größe steht auf example.co",
            evidence: ["example.com", "example.com"]
        )?.text, "m")
    }

    func testCompletionPreservesCandidateCasing() {
        let result = complete(
            "open README-2026.m",
            evidence: ["README-2026.md", "README-2026.md"]
        )
        XCTAssertEqual(result?.text, "d")
    }
}
