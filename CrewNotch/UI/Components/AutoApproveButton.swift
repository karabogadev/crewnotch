//
//  AutoApproveButton.swift
//  CrewNotch
//
//  Auto-approve toggle at the top left of the opened notch. While it's on,
//  every request is allowed without asking (see ApprovalActions).
//

import SwiftUI

struct AutoApproveButton: View {
    @AppStorage(FeatureKeys.autoApprove) private var isOn = false
    @State private var isHovered = false

    private var helpText: String {
        isOn
            ? String(localized: "Auto-approve is on: every request is allowed without asking, risky commands too. Questions and plans still wait for you. Click to turn off.")
            : String(localized: "Auto-approve: allow every request without asking, risky commands too")
    }

    var body: some View {
        Button {
            isOn.toggle()
            if isOn { ApprovalActions.approveWaiting() }
        } label: {
            Image(systemName: isOn ? "checkmark.shield.fill" : "checkmark.shield")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(isOn ? TerminalColors.amber : .ink.opacity(isHovered ? 0.8 : 0.5))
                .frame(width: 22, height: 22)
                .background(TerminalColors.amber.opacity(isOn ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel("Auto-approve")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
