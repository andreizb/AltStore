import SwiftUI

struct ActivityView: View {
    enum Mode {
        case refreshAttempts
        case errorLog

        var title: LocalizedStringKey {
            switch self {
            case .refreshAttempts: "Refresh Attempts"
            case .errorLog: "Error Log"
            }
        }

        var emptyMessage: LocalizedStringKey {
            switch self {
            case .refreshAttempts: "Manual and automatic refresh attempts appear here."
            case .errorLog: "Errors from installing, refreshing and configuring AltStore appear here."
            }
        }

        func includes(_ entry: StoreActivity) -> Bool {
            switch self {
            case .refreshAttempts: entry.operation.isRefresh
            case .errorLog: entry.outcome.isError
            }
        }
    }

    @EnvironmentObject private var library: AppLibrary
    @State private var confirmingClear = false
    let mode: Mode

    private var entries: [StoreActivity] { library.activity.filter(mode.includes) }

    var body: some View {
        List {
            if entries.isEmpty {
                Text(mode.emptyMessage).foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        if let subject = entry.subject {
                            Text(subject).font(.headline)
                        } else {
                            Text(entry.operation.title).font(.headline)
                        }
                        Spacer()
                        Label(entry.outcome.title, systemImage: entry.outcome.icon)
                            .font(.callout)
                    }
                    HStack {
                        if entry.subject != nil {
                            Text(entry.operation.title)
                        }
                        if entry.operation.isRefresh {
                            Text(entry.automatic ? LocalizedStringKey("Automatic") : LocalizedStringKey("Manual"))
                        }
                        Text(entry.date, format: .dateTime.month().day().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let error = entry.error {
                        if let detail = error.detail { Text(detail).font(.callout) }
                        Text("\(error.domain) · \(error.code, format: .number.grouping(.never))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
            }
            if entries.contains(where: { $0.outcome != .running }) {
                Button("Clear Shown History", role: .destructive) { confirmingClear = true }
            }
        }
        .navigationTitle(mode.title)
        .alert("Clear Shown History?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) { library.clearActivity(mode.includes) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Any matching entries also disappear from the other diagnostics view.")
        }
    }
}

private extension StoreActivity.Operation {
    var title: LocalizedStringKey {
        switch self {
        case .install: "Install App"
        case .sideload: "Install IPA from URL"
        case .refresh: "Refresh Apps"
        case .refreshAltStore: "Refresh AltStore"
        case .remove: "Remove App"
        case .certificate: "Development Certificate"
        case .checkApps: "Check Installed Apps"
        case .pairing: "Apple TV Pairing"
        }
    }
}

private extension StoreActivity.Outcome {
    var title: LocalizedStringKey {
        switch self {
        case .running: "In Progress"
        case .succeeded: "Completed"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .interrupted: "Interrupted"
        }
    }

    var icon: String {
        switch self {
        case .running: "ellipsis.circle"
        case .succeeded: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .cancelled: "minus.circle"
        case .interrupted: "pause.circle"
        }
    }
}
