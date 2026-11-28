#if canImport(SwiftUI) && canImport(AppKit)
import RVDomain
import RVGlance
import RVIPC
import SwiftUI

/// The glass sheet for one loosen proposal (Menu bar v5 / v5b): who is
/// waiting, what gets looser in rv's words, every pack by id, the agent's
/// words labelled as its own, the check words, then Deny and Allow with
/// Touch ID. An expired or decided proposal shows why and offers nothing.
public struct ProposalSheetView: View {
    let model: ProposalReviewModel

    public init(model: ProposalReviewModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let sheet = model.sheet {
                ProposalSheetBody(sheet: sheet, busy: model.review.isBusy, model: model)
            } else if case .answered(_, let status) = model.review.phase {
                Text(ProposalOutcomeText.line(status, looser: model.review.answeredLooser ?? "the change"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(status.status == .approved || status.status == .rejected
                        ? GlanceTheme.ok : GlanceTheme.stop)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Done") { model.close() }.keyboardShortcut(.defaultAction)
            } else if case .binding = model.review.phase {
                ProgressView().controlSize(.small)
            }
            if let notice = model.review.notice {
                Text(notice).font(.system(size: 12)).foregroundStyle(GlanceTheme.watch)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: GlanceTheme.popoverWidth)
    }
}

struct ProposalSheetBody: View {
    let sheet: ProposalSheet
    let busy: Bool
    let model: ProposalReviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(sheet.title).font(.system(size: 14, weight: .semibold))
                Text(sheet.subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Text(sheet.who).font(.system(size: 12.5)).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(sheet.looser)
                        .font(.system(size: 12.5, weight: .medium))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(sheet.packs, id: \.self) { pack in
                        Text(verbatim: "· \(pack)").font(.system(size: 12, design: .monospaced))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 180)
            .padding(8)
            .glanceTile(cornerRadius: 9)
            .accessibilityLabel(Text(sheet.looser))
            if let says = sheet.agentSays {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sheet.agentSaysLabel).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text(says).font(.system(size: 12).italic()).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(sheet.checkWords).font(.system(size: 12, weight: .medium)).foregroundStyle(GlanceTheme.rv)
            Text(sheet.idLine).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
            if let answeredBefore = sheet.answeredBefore {
                Text(answeredBefore).font(.system(size: 12, weight: .medium)).foregroundStyle(GlanceTheme.watch)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let unavailable = sheet.unavailable {
                Text(unavailable).font(.system(size: 12)).foregroundStyle(GlanceTheme.watch)
            } else {
                Text(sheet.scope).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                if let challenge = sheet.challengeID, sheet.canReject {
                    Button(ProposalSheet.rejectLabel) { model.reject(on: challenge) }.disabled(busy)
                } else {
                    Button("Close") { model.close() }
                }
                Spacer()
                Button(ProposalSheet.approveLabel) {
                    // Answers the review this sheet shows, and no other.
                    guard let challenge = sheet.challengeID else { return }
                    model.approve(on: challenge)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || !sheet.canApprove)
            }
        }
    }
}

/// The popover's "Needs you" rows for proposals: rv's short title only.
struct ProposalAskRows: View {
    let model: ProposalReviewModel

    var body: some View {
        ForEach(model.review.waiting, id: \.id) { item in
            Button {
                model.open(id: item.id)
            } label: {
                HStack(spacing: 8) {
                    Text("◐").font(.system(size: 11, weight: .bold)).frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "\(ProposalSpeaker(from: item.from).described) wants to loosen rv · \(item.title)")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(verbatim: item.status == .expired ? "expired · \(item.id.rawValue)" : "proposal \(item.id.rawValue)")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text("Review").font(.system(size: 11.5)).foregroundStyle(GlanceTheme.rv)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }
}
#endif
