import LocalWebCore
import SwiftUI

struct DashboardPanel<Content: View>: View {
    let title: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(appText("dashboardPanels.close"), action: close).keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(20).frame(width: 660, height: 435)
    }
}

struct SoftwareCheckPanel: View {
    let report: SoftwareCheck?
    let checking: Bool
    let close: () -> Void

    var body: some View {
        DashboardPanel(title: appText("dashboardPanels.required-software"), close: close) {
            if checking {
                ProgressView(appText("dashboardPanels.checking-local-homebrew-information"))
            } else if let report {
                switch report.freshness {
                case .stale(let date):
                    Text(appText("dashboardPanels.homebrew-information-may-be-out-date-last", String(describing: AppLocalization.date(date))))
                        .textSelection(.enabled)
                case .unknown:
                    Text(appText("dashboardPanels.cannot-read-or-parse-homebrew-information-or"))
                case .recent(let date):
                    Text(appText("dashboardPanels.homebrew-information-last-updated", String(describing: AppLocalization.date(date)))).foregroundStyle(.secondary)
                }
                ForEach(report.items) { item in
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(item.name)　\(item.required ? appText("dashboardPanels.required") : appText("dashboardPanels.optional"))").font(.headline)
                            if let formula = item.formula { Text(formula).textSelection(.enabled) }
                        }
                        if item.required {
                            Text(item.reasons.joined(separator: Localization.listSeparator)).foregroundStyle(.secondary)
                        } else if item.formula == "mariadb@11.8" {
                            Text(appText("dashboardPanels.no-registered-site-uses-database")).foregroundStyle(.secondary)
                        }
                        HStack {
                            Text(appText("dashboardPanels.installed-version", String(describing: item.installed.label)))
                            if let update = item.update {
                                Text(appText("dashboardPanels.available-update", String(describing: update)))
                            } else {
                                Text(item.updateKnown ? appText("dashboardPanels.no-update-local-homebrew-information") : appText("dashboardPanels.cannot-determine-whether-an-update-available"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let command = item.command {
                            Text(command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }
}
