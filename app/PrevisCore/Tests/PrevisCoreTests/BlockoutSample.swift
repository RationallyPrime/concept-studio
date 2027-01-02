import Foundation
import PrevisCore

extension ShotsSamples {
    /// A small Blockout-format project: two actors approach each other while the camera pushes in, 3 s at 24 fps
    /// (73 frames) in 9:16. Blockout's own ids, so `keepIDs: true` keeps them.
    static func blockoutProjectJSON() throws -> Data {
        var tests = URL(fileURLWithPath: #filePath)
        for _ in 0 ..< 4 {
            tests.deleteLastPathComponent()
        }
        return try Data(contentsOf: tests.appending(path: "Tests/Fixtures/Blockout/two-actors.json"))
    }
}
