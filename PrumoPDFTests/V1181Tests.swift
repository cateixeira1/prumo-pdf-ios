import XCTest
import UIKit
@testable import PrumoPDF

/// 1.18.1 (auditoria de 16/12/2026): texto copiado de documentos fica só neste aparelho (sem Handoff).
@MainActor
final class V1181Tests: XCTestCase {
    func testPrivateCopyKeepsTextForLocalPaste() {
        PrivatePasteboard.copy("Prontuário da paciente — página 3")
        XCTAssertEqual(UIPasteboard.general.string, "Prontuário da paciente — página 3")
        XCTAssertEqual(UIPasteboard.general.numberOfItems, 1)
    }

    func testGuardCanStartTwice() {
        PrivatePasteboard.startGuard()
        PrivatePasteboard.startGuard()
        PrivatePasteboard.copy("abc")
        XCTAssertEqual(UIPasteboard.general.string, "abc")
    }

    /// A cópia do sistema é regravada só-local depois, sem laço (a notificação chega durante a gravação).
    func testSystemCopyIsRewrittenWithoutLoop() {
        PrivatePasteboard.startGuard()
        UIPasteboard.general.string = "Laudo — trecho"
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(UIPasteboard.general.string, "Laudo — trecho")
        XCTAssertEqual(UIPasteboard.general.numberOfItems, 1)
    }
}
