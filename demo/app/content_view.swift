import SwiftUI
import UIKit

struct ContentView: View {
    private enum Phase: Int {
        case idle = 0
        case kaslr = 1
        case exploit = 2
        case find = 3
        case remote = 4
        case done = 5
        case failed = 6
        case remote2 = 7
        case remote3 = 8
    }

    private let clips = ["Lagoon", "Ember", "Iris"]
    @State private var phase: Phase = .idle
    @State private var selected = "Lagoon"
    @State private var logText = ""

    private var title: String {
        switch phase {
        case .idle: return "Set video wallpaper"
        case .failed: return "failed — reboot and try again"
        case .kaslr: return "defeating kASLR..."
        case .exploit: return "running exploit..."
        case .find: return "finding SpringBoard..."
        case .remote: return "sending video to SpringBoard... (1/3)"
        case .remote2: return "downloading into SpringBoard... (2/3)"
        case .remote3: return "installing player layer... (3/3)"
        case .done: return "done!"
        }
    }

    private var isEnabled: Bool {
        phase == .idle || phase == .done || phase == .failed
    }

    private var isBlue: Bool {
        phase == .idle || phase == .done
    }

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Text("Drift × Terminus")
                .font(.title2.bold())
            Text("Experimental video wallpaper for iPhone18,3 / iOS 27.0.1")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Picker("Sample loop", selection: $selected) {
                ForEach(clips, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!isEnabled)
            Button(action: run) {
                Text(title)
                    .foregroundColor(isBlue ? .blue : .primary)
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            Text("After installation, press Home. A reboot/restart removes the current test wallpaper.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ScrollView {
                Text(logText.isEmpty ? "No log yet." : logText)
                    .font(.system(size: 9, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 260)
            .padding(6)
            .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            if !logText.isEmpty {
                ShareLink(item: logFileURL) {
                    Label("Share Demo.log", systemImage: "square.and.arrow.up")
                }
                .font(.caption)
            }
            Spacer()
        }
        .padding()
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            if phase != .idle { loadLog() }
        }
        .navigationTitle("Drift")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadLog()
            if let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--clip=") }) {
                let name = String(arg.dropFirst("--clip=".count))
                if clips.contains(name) { selected = name }
            }
            if CommandLine.arguments.contains("--auto-run") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    run()
                }
            }
        }
    }

    private var logFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Demo.log")
    }

    private func loadLog() {
        if let text = try? String(contentsOf: logFileURL, encoding: .utf8) {
            logText = text.split(separator: "\n").suffix(50).joined(separator: "\n")
        }
    }

    private func run() {
        guard isEnabled else { return }
        guard let url = Bundle.main.url(forResource: selected, withExtension: "mp4") else {
            phase = .failed
            return
        }
        phase = .kaslr
        UIApplication.shared.isIdleTimerDisabled = true
        RemoteCallRunVideo(url.path) { newPhase in
            DispatchQueue.main.async {
                if let mapped = Phase(rawValue: Int(newPhase.rawValue)) {
                    phase = mapped
                    loadLog()
                    if mapped == .failed {
                        UIApplication.shared.isIdleTimerDisabled = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { loadLog() }
                    } else if mapped == .done {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            UIApplication.shared.perform(
                                NSSelectorFromString("suspend"))
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 0.5) {
                                exit(0)
                            }
                        }
                    }
                }
            }
        }
    }
}
