import SwiftUI
import UIKit

struct SFTPKeyPasteSheet: View {
    let onApply: (_ rawPrivateKey: String, _ label: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keyLabel = "id_ed25519"
    @State private var keyText = ""

    private var inspectionResult: Result<SSHKeyInspection, SSHKeyInspectionError>? {
        let trimmed = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return SSHKeyPairUtility.inspectPrivateKey(trimmed)
    }

    private var canConfirm: Bool {
        if case .success = inspectionResult {
            return true
        }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("backup.sftp_key_label".localized) {
                        TextField("id_ed25519", text: $keyLabel)
                            .multilineTextAlignment(.trailing)
                            .font(BF.mono)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Button {
                        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                            keyText = pasted
                        }
                    } label: {
                        Label("backup.sftp_paste_from_clipboard".localized, systemImage: "doc.on.clipboard")
                    }
                }
                .listRowBackground(BF.surface)

                Section {
                    TextEditor(text: $keyText)
                        .font(BF.monoSmall)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 180)
                } header: {
                    Text("backup.sftp_paste_key_header".localized.uppercased())
                        .font(BF.monoSmall)
                        .textCase(nil)
                } footer: {
                    statusFooter
                }
                .listRowBackground(BF.surface)
            }
            .scrollContentBackground(.hidden)
            .background(BF.bg)
            .navigationTitle("backup.sftp_paste_key".localized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("alert.cancel".localized) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("backup.ok".localized) {
                        let cleanedLabel = keyLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        onApply(keyText, cleanedLabel.isEmpty ? "id_ed25519" : cleanedLabel)
                        dismiss()
                    }
                    .disabled(!canConfirm)
                    .fontWeight(.semibold)
                }
            }
        }
        .tint(BF.accent)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var statusFooter: some View {
        switch inspectionResult {
        case .none:
            Text("backup.sftp_paste_key_hint".localized)
                .font(BF.monoSmall)
                .foregroundStyle(.secondary)
        case .success(let info):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                Text("\(info.algorithmName)\(info.fingerprintSHA256.map { " · \($0)" } ?? "")")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(BF.monoSmall)
            .foregroundStyle(BF.ok)
        case .failure(let error):
            Text(error.localizedDescription)
                .font(BF.monoSmall)
                .foregroundStyle(BF.fail)
        }
    }
}
