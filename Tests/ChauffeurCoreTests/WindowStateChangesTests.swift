import Foundation
import Testing
import ChauffeurCore

struct WindowStateChangesTests {
    @Test func windowsSavedBeforeTheChangesViewOpenOnSessions() throws {
        var state = WindowState(projectID: UUID()); state.showsChanges = true
        var object = try #require(JSONSerialization.jsonObject(with: JSONCoding.encode(state)) as? [String: Any])
        #expect(try JSONCoding.decode(WindowState.self, from: JSONCoding.encode(state)).showsChanges)
        object.removeValue(forKey: "showsChanges")
        #expect(try !JSONCoding.decode(WindowState.self, from: JSONSerialization.data(withJSONObject: object)).showsChanges)
    }
}
