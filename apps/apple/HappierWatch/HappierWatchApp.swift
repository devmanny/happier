import HappierKit
import SwiftUI

@main
struct HappierWatchApp: App {
    @State private var phone = PhoneLink.shared
    @State private var ear = WatchEar.shared
    @State private var walkie = WatchWalkie.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $phone.path) {
                HomeView()
                    .navigationDestination(for: WatchRoute.self) { route in
                        switch route {
                        case .session(let id): SessionView(sessionId: id)
                        case .walkie: WalkieView()
                        }
                    }
            }
            .environment(phone)
            .environment(ear)
            .environment(walkie)
            .onChange(of: scenePhase, initial: true) { _, phase in
                guard phase == .active else { return }
                ear.appBecameActive()
                walkie.sendWaiting()
            }
            // A complication tapped: straight to that session.
            .onOpenURL { url in
                guard url.scheme == "happier-watch", url.host == "session", let id = url.pathComponents.dropFirst().first else { return }
                phone.path = [.session(id)]
            }
        }
    }
}

enum WatchRoute: Hashable {
    case session(String)
    case walkie
}
