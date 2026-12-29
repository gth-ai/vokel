import SwiftUI

struct VocabularyView: View {
    @Bindable var vocabulary: VocabularyStore
    @State private var showingAddSheet = false
    @State private var editingEntry: VocabularyStore.Entry?
    @State private var draftTerm = ""
    @State private var formError: String?

    var body: some View {
        List {
            Section {
                Toggle(L10n.tr("vocab.toggle_learning"), isOn: $vocabulary.learningEnabled)
            } footer: {
                Text(L10n.tr("vocab.footer"))
            }
            .listRowBackground(DesignTokens.Colors.surface)

            Section(L10n.tr("vocab.section_terms", vocabulary.sortedEntries.count)) {
                if vocabulary.sortedEntries.isEmpty {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text(L10n.tr("vocab.empty.title"))
                            .font(.headline)
                            .foregroundStyle(DesignTokens.Colors.inkPrimary)
                        Text(L10n.tr("vocab.empty.body"))
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.inkSecondary)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                } else {
                    ForEach(vocabulary.sortedEntries) { entry in
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                Text(entry.term)
                                    .font(.body)
                                    .foregroundStyle(DesignTokens.Colors.inkPrimary)
                                Text(entrySubtitle(entry))
                                    .font(.caption)
                                    .foregroundStyle(DesignTokens.Colors.inkSecondary)
                            }
                            Spacer(minLength: 0)
                            if entry.isEligible {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(DesignTokens.Colors.success)
                                    .accessibilityLabel(L10n.tr("vocab.a11y.active"))
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingEntry = entry
                            draftTerm = entry.term
                            formError = nil
                            showingAddSheet = true
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                vocabulary.remove(entry.term)
                            } label: {
                                Label(L10n.tr("common.delete"), systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listRowBackground(DesignTokens.Colors.surface)
            .listRowSeparatorTint(DesignTokens.Colors.border)
        }
        .scrollContentBackground(.hidden)
        .background(DesignTokens.Colors.background.ignoresSafeArea())
        .navigationTitle(L10n.tr("vocab.nav_title"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editingEntry = nil
                    draftTerm = ""
                    formError = nil
                    showingAddSheet = true
                } label: {
                    Label(L10n.tr("vocab.add_term"), systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            NavigationStack {
                Form {
                    Section {
                        TextField(L10n.tr("vocab.field_placeholder"), text: $draftTerm)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text(L10n.tr("vocab.field_footer"))
                    }
                    .listRowBackground(DesignTokens.Colors.surface)

                    if let formError {
                        Section {
                            Text(formError)
                                .font(.footnote)
                                .foregroundStyle(DesignTokens.Colors.recordingText)
                        }
                        .listRowBackground(DesignTokens.Colors.surface)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(DesignTokens.Colors.background.ignoresSafeArea())
                .navigationTitle(editingEntry == nil ? L10n.tr("vocab.add_term") : L10n.tr("vocab.edit_term"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.tr("common.cancel")) {
                            showingAddSheet = false
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.tr("common.save")) {
                            saveDraft()
                        }
                        .fontWeight(.semibold)
                    }
                }
            }
            .presentationDetents([.medium])
        }
    }

    private func entrySubtitle(_ entry: VocabularyStore.Entry) -> String {
        if entry.manual {
            return L10n.tr("vocab.status.manual")
        }
        if entry.isEligible {
            return L10n.tr("vocab.status.learned", entry.observations)
        }
        return L10n.tr("vocab.status.pending", entry.observations, VocabularyStore.threshold)
    }

    private func saveDraft() {
        do {
            try vocabulary.addManual(draftTerm, replacing: editingEntry?.term)
            showingAddSheet = false
        } catch {
            formError = error.localizedDescription
        }
    }
}
