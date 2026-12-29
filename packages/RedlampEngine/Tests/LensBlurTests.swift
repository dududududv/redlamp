import Foundation
import RedlampEngineAPI
import Testing
@testable import RedlampEngine

struct LensBlurTests {
    @Test func planes() throws {
        var depth = try LensDepth(width: 3, height: 2, values: [0, 128, 255, 10, 120, 235])
        #expect(depth.layer(at: 0) == .far && depth.layer(at: 1) == .subject && depth.layer(at: 2) == .near)
        for layer in [LensDepth.Layer.near, .subject, .far] {
            #expect(depth.mask(layer) != nil)
        }
        depth.reverse()
        #expect(depth.layer(at: 0) == .near && depth.layer(at: 2) == .far)
        depth.pick(x: 1, y: 1)
        #expect(depth.plane == 235)
        depth.pick(x: 0, y: 0)
        #expect(depth.plane == 0)
        depth.pick(x: .nan, y: 0)
        depth.undo()
        #expect(depth.plane == 235)
        depth.undo()
        #expect(depth.plane == 120 && !depth.canUndo)
        #expect(throws: LensDepth.Failure.missing) { try LensDepth(width: 2, height: 2, values: [0, 2, 1, 1]) }
        #expect(throws: LensDepth.Failure.missing) { try LensDepth(width: 1, height: 1, values: []) }
    }
}
