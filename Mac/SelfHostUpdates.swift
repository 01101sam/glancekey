import AppCore
import SwiftUI

struct SelfHostUpdates: View {
    private enum Request: String { case check, update }

    private let directory = URL.applicationSupportDirectory.appending(path: Brand.name, directoryHint: .isDirectory)
    private var requestFile: URL { directory.appending(path: "check-now") }
    @State private var isShowing = false
    @State private var error: String?

    var body: some View {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            Text("Version \(version)").font(.caption).foregroundStyle(.secondary)
        }
        Button("Updates") {
            error = nil
            isShowing = true
        }
        .popover(isPresented: $isShowing) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let queued = FileManager.default.fileExists(atPath: requestFile.path)
                let status = try? String(contentsOf: directory.appending(path: "update-status.txt"), encoding: .utf8)
                let lines = status?.split(whereSeparator: \.isNewline).map(String.init) ?? []
                VStack(alignment: .leading, spacing: 10) {
                    Text(queued ? "Request queued. Waiting for the updater…" : lines.first ?? "No update checks yet.")
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(["Last check", "Last success"], id: \.self) { label in
                            LabeledContent(label, value: timestamp(label, in: lines))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                    HStack {
                        Button("Check Now") { request(.check) }
                        Spacer()
                        Button("Update Now") { request(.update) }
                    }
                    .disabled(queued)
                }
                .padding(14)
                .frame(width: 280)
            }
        }
    }

    private func timestamp(_ label: String, in lines: [String]) -> String {
        let prefix = label + ": "
        guard let line = lines.first(where: { $0.hasPrefix(prefix) }) else { return "—" }
        let value = String(line.dropFirst(prefix.count))
        guard let date = try? Date(value, strategy: .iso8601) else { return value }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func request(_ action: Request) {
        guard !FileManager.default.fileExists(atPath: requestFile.path) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (action.rawValue + "\n").write(to: requestFile, atomically: true, encoding: .utf8)
            error = nil
        } catch {
            self.error = "Couldn’t send the request. \(error.localizedDescription)"
        }
    }
}
