import XCTest
@testable import RemoteMac

final class PairingSecretTests: XCTestCase {
    func test_generate_formatAndAlphabet() {
        let s = PairingSecret.generate()
        let groups = s.split(separator: "-")
        XCTAssertEqual(groups.count, PairingSecret.groupCount)
        XCTAssertTrue(groups.allSatisfy { $0.count == PairingSecret.groupLength })
        XCTAssertTrue(PairingSecret.canonical(s).allSatisfy { "23456789ABCDEFGHJKMNPQRSTUVWXYZ".contains($0) })
    }

    func test_generate_isRandom() {
        XCTAssertEqual(Set((0..<50).map { _ in PairingSecret.generate() }).count, 50)
    }

    func test_canonical_ignoresCaseSpacesAndDashes() {
        XCTAssertEqual(PairingSecret.canonical(" abcde-FGHJK \n mnpqr-stuvw\t"), "ABCDEFGHJKMNPQRSTUVW")
        XCTAssertEqual(PairingSecret.canonical(" - "), "")
    }
}
