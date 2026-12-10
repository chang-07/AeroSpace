@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct SecureInputPanelTest {
    init() { setUpWorkspacesForTests() }

    @Test func testRefresh_doesntCreatePanelIfThereIsNothingToShow() {
        // setUpWorkspacesForTests removes all the bindings, that's why the panel has nothing to warn about
        SecureInputPanel.refresh()
        assertNil(SecureInputPanel.instance)
    }
}
