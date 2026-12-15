import HappierKit
import SwiftUI

@main
struct HappierWatchApp: App {
    @State private var phone = PhoneLink.shared
    @State private var ear = WatchEar.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $phone.path) {
                HomeView()
                    .navigationDestination(for: String.self) { sessionId in
                        SessionView(sessionId: sessionId)
                    }
            }
            .environment(phone)
            .environment(ear)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { ear.appBecameActive() }
            }
            // A complication tapped: straight to that session.
            .onOpenURL { url in
                guard url.scheme == "happier-watch", url.host == "session", let id = url.pathComponents.dropFirst().first else { return }
                phone.path = [id]
            }
        }
    }
}
