#if DEBUG
import AppKit
import HappierKit

/// Tries `ComputerController` on real apps without the relay: `--computer-harness <folder>` answers each
/// `<name>.in.json` in the folder with `<name>.out.json`. `{"scroll": dy, "x": …, "y": …, "focus": …}` scrolls as
/// a viewer would. Only in Debug: it would lend Happier Screen's
/// permissions to whoever opened it.
enum ComputerHarness {
    @MainActor
    static func run(in folder: URL) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let input = InputInjector(clipboard: { _ in })
        let controller = ComputerController(input: input, isAllowed: { ComputerControlSwitch.isOn(in: folder) },
                                            used: { _ in }, log: { print($0) })
        Task {
            while true {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                for name in names.sorted() where name.hasSuffix(".in.json") {
                    let url = folder.appending(path: name)
                    let request = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? [:]
                    try? FileManager.default.removeItem(at: url)
                    let answer: JSONValue
                    if let dy = request["scroll"]?.doubleValue {
                        input.scroll(dx: 0, dy: dy, at: CGPoint(x: request["x"]?.doubleValue ?? 0, y: request["y"]?.doubleValue ?? 0),
                                     inFocus: request["focus"]?.boolValue ?? false)
                        answer = ["ok": true]
                    } else {
                        answer = await controller.handle(request)
                    }
                    try? JSONEncoder().encode(answer).write(to: folder.appending(path: name.replacing(".in.json", with: ".out.json")), options: .atomic)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        app.run()
        exit(0)
    }
}
#endif
