import Foundation

@main
struct SessionCoreHost {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let index = arguments.firstIndex(of: "--data"), arguments.indices.contains(index + 1) else { return }
        let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        let host = BrowserHost(demo: arguments.contains("--demo"), directory: directory)
        await host.refresh()
        let commands = AsyncStream<String> { feed in
            let reader = Task.detached {
                while !Task.isCancelled, let line = readLine() { feed.yield(line) }
                feed.finish()
            }
            feed.onTermination = { _ in reader.cancel() }
        }
        for await line in commands {
            if let command = try? JSONDecoder().decode(BrowserCommand.self, from: Data(line.utf8)) {
                if command.kind == "quit" { break }
                await host.accept(command)
            }
        }
        await host.stop()
    }
}
