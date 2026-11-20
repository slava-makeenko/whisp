import Foundation
import Testing
@testable import WhispASR

struct FileSpeakerDiarizerTests {
    @Test func preservesIdentityOverlapAndTieOrder() throws {
        let a = DiarizedSegment(speakerId: "A", start: 0, end: 2)
        let b = DiarizedSegment(speakerId: "B", start: 0, end: 1)
        let c = DiarizedSegment(speakerId: "A", start: 1, end: 3)
        #expect(try FileSpeakerDiarizer.orderedSegments([c, a, b]) == [a, b, c])
        #expect(try FileSpeakerDiarizer.orderedSegments([]).isEmpty)
    }
    @Test func rejectsInvalidIntervals() {
        for segment in [DiarizedSegment(speakerId: "", start: 0, end: 1),
                        .init(speakerId: "a", start: -1, end: 1),
                        .init(speakerId: "a", start: 2, end: 1),
                        .init(speakerId: "a", start: 0, end: .infinity)] {
            #expect(throws: (any Error).self) { try FileSpeakerDiarizer.orderedSegments([segment]) }
        }
    }
}
