import SwiftUI

@main
struct SidecarchyApp: App {
    @State private var model = Phase0Model()

    var body: some Scene {
        WindowGroup {
            Phase0View(model: model)
        }
    }
}
