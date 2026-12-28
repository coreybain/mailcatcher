#if os(macOS)
import SwiftUI

struct MacUpdatePanel: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    private var run: UpdateRun { MacFleetWork.shared.update }

    var body: some View {
        let rows = run.arrange(UpdateRow.plan(mailbox)), ready = data.supports("fleet") ? rows.filter(\.updatable) : []
        let target = UpdateRow.target(mailbox) ?? "the latest version"
        Panel(width: 492, top: 54) {
            FleetSheetHeader(title: "Update to Mailcatcher \(target)", detail: "One workstation at a time. If one doesn’t come back, the rest wait.")
            ViewThatFits(in: .vertical) {
                list(rows, target)
                ScrollView { list(rows, target) }
            }
            .padding(EdgeInsets(top: 0, leading: 18, bottom: 16, trailing: 18)).frame(maxHeight: 400).fixedSize(horizontal: false, vertical: true)
            FleetSheetFooter {
                Text(note).fleetSmall().foregroundStyle(Look.muted).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                if run.running {
                    Button(run.stopping ? "Stopping…" : "Stop After This One") { run.stop() }.buttonStyle(.mac).disabled(run.stopping)
                } else if run.summary != nil {
                    Button("Done") { close() }.buttonStyle(.mac(primary: true)).keyboardShortcut(.cancelAction)
                } else {
                    Button("Cancel") { close() }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
                    Button("Update \(ready.count)") { start(ready) }.buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction).disabled(ready.isEmpty)
                }
            }
        }
        .background {
            // An update takes minutes. Escape hides the sheet and it carries on.
            if run.running { Button("Hide") { state.panel = nil }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
        }
    }

    private func close() {
        state.panel = nil
        run.reset()
    }

    private func start(_ rows: [UpdateRow]) {
        guard let relay = mailbox.relay else { return }
        let mailbox = mailbox
        let service = UpdateRun.Service(send: { try await relay.command($0, kind: "update") }, poll: { try await relay.commandProgress($0) },
                                        pause: { try await Task.sleep(for: .seconds(1)) }, changed: { await mailbox.refresh() },
                                        ending: { UpdateRun.finished(UpdateRow.plan(mailbox), target: UpdateRow.target(mailbox) ?? "the latest version") })
        Task { await run.start(rows.map { .init(id: $0.id, name: $0.station.name) }, service) }
    }

    private var note: String {
        if let summary = run.summary { return summary }
        if mailbox.relay != nil, mailbox.relayAnswers, !data.supports("fleet") { return "Update the relay first. This one can’t manage workstations." }
        return "Mail keeps arriving during the update, apart from a short restart."
    }

    private func list(_ rows: [UpdateRow], _ target: String) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                UpdateLine(row: row, target: target, progress: run.progress[row.id], running: run.running) { start(rows.filter(\.updatable)) }
                    .overlay(alignment: .top) { if row.id != rows.first?.id { Look.edge.frame(height: 1).padding(.leading, 11) } }
            }
        }
        .background(Look.box, in: .rect(cornerRadius: 9))
    }
}

private struct UpdateLine: View {
    let row: UpdateRow
    let target: String
    let progress: UpdateRun.Progress?
    let running: Bool
    let retry: () -> Void

    var body: some View {
        // Once it's current, the plan says so better than the progress does.
        let warn = progress.map { ["restoring", "restored", "lost", "failed"].contains($0.state) } ?? (row.kind == .offline || row.kind == .unknown)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                icon.frame(width: 17)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(row.station.name).fontWeight(.semibold).lineLimit(1)
                        if row.station.here { Text("This Mac").type(11.5).foregroundStyle(Look.muted) }
                    }
                    .frame(minHeight: 17.5)
                    Text(text).type(11.5).lineSpacing(1.5).foregroundStyle(warn ? Look.warn : Look.muted).fixedSize(horizontal: false, vertical: true).frame(minHeight: 17.5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if progress == nil, let command = row.command { FleetCopyButton("Copy", text: command) }
                else { Text(versions).fleetSmall().monospacedDigit().foregroundStyle(Look.muted).fixedSize() }
                if progress?.retry == true, !running, row.updatable { Button("Try Again", action: retry).buttonStyle(.mac(small: true)) }
            }
            if let percent = progress?.percent {
                GeometryReader { bar in
                    Capsule().fill(Look.accent).frame(width: bar.size.width * CGFloat(min(100, max(0, percent))) / 100)
                        .calm(.linear(duration: 0.25), value: percent)
                }
                .frame(height: 5).background(Look.wash2, in: .capsule).padding(EdgeInsets(top: 8, leading: 27, bottom: 1, trailing: 0))
                .accessibilityElement().accessibilityLabel("Downloaded").accessibilityValue("\(percent)%")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10).accessibilityElement(children: .contain)
    }

    private var text: String { progress.map { UpdateRun.text($0, waiting: row.kind == .busy ? row.reason : "Next") } ?? row.reason }

    private var versions: String {
        if row.kind == .current { return progress == nil ? "" : row.station.version }
        return "\(progress?.from ?? row.station.version) → \(progress?.to ?? target)"
    }

    @ViewBuilder private var icon: some View {
        if progress?.succeeded == true || (progress == nil && row.kind == .current) {
            Image(systemName: "checkmark").font(.system(size: 13)).foregroundStyle(Look.green).accessibilityLabel("Up to date")
        } else if let progress, progress.retry {
            Image(systemName: progress.state == "restored" ? "arrow.uturn.backward" : "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(Look.warn)
        } else if let progress, !progress.settled, !progress.state.isEmpty, progress.state != "waiting" {
            Spinner()
        } else {
            StatusDot(state: .off).accessibilityHidden(true)
        }
    }
}
#endif
