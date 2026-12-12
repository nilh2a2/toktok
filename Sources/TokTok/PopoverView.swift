import SwiftUI
import TokTokCore

@MainActor
final class TokSpeedViewModel: ObservableObject {
    @Published var snapshot: TokSpeedSnapshot = .empty
}

struct PopoverView: View {
    @ObservedObject var viewModel: TokSpeedViewModel
    @ObservedObject var launchAtLogin: LaunchAtLoginController
    let onQuit: () -> Void

    @State private var hoveredModel: String?

    private let colWidth: CGFloat = 46

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 7)

            Divider()
                .opacity(0.6)

            contentSection
                .padding(.vertical, 6)

            Divider()
                .opacity(0.6)

            footerRow
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(width: 324)
    }

    private var headerRow: some View {
        HStack(spacing: 4) {
            Text("tok/s")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text("1m")
                .frame(width: colWidth, alignment: .trailing)
            Text("5m")
                .frame(width: colWidth, alignment: .trailing)
            Text("15m")
                .frame(width: colWidth, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var contentSection: some View {
        let rows = viewModel.snapshot.rows
        let errors = viewModel.snapshot.errors

        if rows.isEmpty && errors.isEmpty {
            HStack {
                Text("Waiting for data…")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(rows) { row in
                    modelRow(row)
                }
                if !errors.isEmpty {
                    ForEach(errors, id: \.self) { message in
                        Text(message)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func modelRow(_ row: ModelRateRow) -> some View {
        let isActive1m = (row.rate1m ?? 0) > 0
        let isHovered = hoveredModel == row.model

        return HStack(spacing: 4) {
            Text(row.model)
                .font(.system(size: 12, weight: isActive1m ? .medium : .regular))
                .foregroundStyle(isActive1m ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            rateCell(row.rate1m, prominent: true)
            rateCell(row.rate5m, prominent: false)
            rateCell(row.rate15m, prominent: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredModel = hovering ? row.model : (hoveredModel == row.model ? nil : hoveredModel)
        }
        .help(rowTooltip(row))
    }

    private func rateCell(_ value: Double?, prominent: Bool) -> some View {
        let hasValue = (value ?? 0) > 0
        let text = TokSpeedFormatting.formatRate(value)
        return Text(text)
            .font(.system(size: 12, weight: (prominent && hasValue) ? .medium : .regular).monospacedDigit())
            .foregroundStyle(hasValue ? (prominent ? .primary : .secondary) : .tertiary)
            .frame(width: colWidth, alignment: .trailing)
    }

    private func rowTooltip(_ row: ModelRateRow) -> String {
        let tokens = formatTokenCount(row.totalTokens15m)
        let reqWord = row.requestCount15m == 1 ? "request" : "requests"
        return "\(row.model) · 15m: \(tokens) output tokens across \(row.requestCount15m) \(reqWord)"
    }

    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000.0)
        }
        return "\(count)"
    }

    private var footerRow: some View {
        HStack {
            Toggle("Launch at Login", isOn: Binding(
                get: { launchAtLogin.isEnabled },
                set: { launchAtLogin.setEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)

            Spacer()

            Button("Quit") {
                onQuit()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}
