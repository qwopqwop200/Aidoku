import SwiftUI

/// The series glossary: names the translations settled on by themselves, plus candidates still being voted.
/// The user may fix a name's form, return it to the vote, hide it, or add one.
struct TranslationGlossaryView: View {
    let key: String

    @State private var glossary = PipelineGlossary()
    @State private var editing: Edit?
    @State private var query = ""

    private struct Edit: Identifiable {
        var id: String { source.isEmpty ? "new" : source }
        var source: String
        var target: String
        var isNew: Bool
    }

    private struct Row: Identifiable {
        var id: String { source }
        let source: String
        let display: String
        let target: String?
        let votes: [(String, Int)]
        let pinned: Bool
        let hidden: Bool
    }

    private var rows: [Row] {
        glossary.entries.map { source, entry in
            Row(source: source, display: glossary.display(source), target: glossary.settled(entry, source: source)?.target ?? entry.pinned,
                votes: entry.votes.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { ($0.key, $0.value) },
                pinned: entry.pinned != nil, hidden: entry.hidden == true)
        }
        .filter { row in
            query.isEmpty || row.display.localizedCaseInsensitiveContains(query)
                || row.votes.contains { $0.0.localizedCaseInsensitiveContains(query) }
                || (row.target?.localizedCaseInsensitiveContains(query) ?? false)
        }
        .sorted { ($0.votes.reduce(0) { $0 + $1.1 }, $1.source) > ($1.votes.reduce(0) { $0 + $1.1 }, $0.source) }
    }

    var body: some View {
        let all = rows
        let settled = all.filter { $0.target != nil && !$0.hidden }
        // Names seen on a single page are mostly noise; candidates need a second vote.
        let candidates = all.filter { $0.target == nil && !$0.hidden && $0.votes.reduce(0) { $0 + $1.1 } >= 2 }
        let hidden = all.filter(\.hidden)
        List {
            Section {
                ForEach(settled) { row($0) }
            } header: {
                Text(NSLocalizedString("TRANSLATION_GLOSSARY_SETTLED"))
            } footer: {
                Text(NSLocalizedString("TRANSLATION_GLOSSARY_FOOTER"))
            }
            if !candidates.isEmpty {
                Section(NSLocalizedString("TRANSLATION_GLOSSARY_CANDIDATES")) {
                    ForEach(candidates) { row($0) }
                }
            }
            if !hidden.isEmpty {
                Section(NSLocalizedString("TRANSLATION_GLOSSARY_HIDDEN")) {
                    ForEach(hidden) { row($0) }
                }
            }
        }
        .searchable(text: $query)
        .navigationTitle(NSLocalizedString("TRANSLATION_GLOSSARY"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editing = Edit(source: "", target: "", isNew: true)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(NSLocalizedString("TRANSLATION_GLOSSARY_ADD"))
            }
        }
        .task { glossary = await TranslationGlossaryStore.shared.glossary(key) }
        .sheet(item: $editing) { edit in
            editor(edit)
        }
    }

    private func row(_ row: Row) -> some View {
        Button {
            editing = Edit(source: row.display, target: row.target ?? row.votes.first?.0 ?? "", isNew: false)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(row.display).foregroundStyle(.primary)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    Text(row.target ?? row.votes.first?.0 ?? "").foregroundStyle(row.target == nil ? .secondary : .primary)
                    if row.pinned {
                        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.tint)
                    }
                }
                if !row.votes.isEmpty {
                    Text(row.votes.prefix(3).map { "\($0.0) \($0.1)" }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            if row.hidden {
                Button(NSLocalizedString("TRANSLATION_GLOSSARY_SHOW")) { change { $0.hide(row.source, false) } }
            } else {
                Button(NSLocalizedString("TRANSLATION_GLOSSARY_HIDE"), role: .destructive) { change { $0.hide(row.source, true) } }
            }
        }
    }

    private func editor(_ edit: Edit) -> some View {
        GlossaryEditor(edit: edit.isNew ? nil : (edit.source, edit.target),
                       pinned: glossary.entries[PipelineGlossary.normalized(edit.source)]?.pinned != nil) { source, target in
            change { $0.pin(source, target) }
        } unpin: {
            change { $0.pin(edit.source, nil) }
        }
    }

    private func change(_ update: @escaping @Sendable (inout PipelineGlossary) -> Void) {
        let key = key
        Task {
            await TranslationGlossaryStore.shared.update(key, update)
            glossary = await TranslationGlossaryStore.shared.glossary(key)
        }
    }
}

private struct GlossaryEditor: View {
    let edit: (source: String, target: String)?
    let pinned: Bool
    let save: (String, String) -> Void
    let unpin: () -> Void

    @State private var source: String
    @State private var target: String
    @Environment(\.dismiss) private var dismiss

    init(edit: (source: String, target: String)?, pinned: Bool,
         save: @escaping (String, String) -> Void, unpin: @escaping () -> Void) {
        self.edit = edit
        self.pinned = pinned
        self.save = save
        self.unpin = unpin
        _source = State(initialValue: edit?.source ?? "")
        _target = State(initialValue: edit?.target ?? "")
    }

    var body: some View {
        PlatformNavigationStack {
            Form {
                Section {
                    // Names are not dictionary words: autocorrect would rewrite them.
                    Group {
                        TextField(NSLocalizedString("TRANSLATION_GLOSSARY_SOURCE"), text: $source)
                            .disabled(edit != nil)
                        TextField(NSLocalizedString("TRANSLATION_GLOSSARY_TARGET"), text: $target)
                    }
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                } footer: {
                    Text(NSLocalizedString("TRANSLATION_GLOSSARY_EDIT_FOOTER"))
                }
                if pinned {
                    Section {
                        Button(NSLocalizedString("TRANSLATION_GLOSSARY_UNPIN")) {
                            unpin()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(NSLocalizedString(edit == nil ? "TRANSLATION_GLOSSARY_ADD" : "TRANSLATION_GLOSSARY_EDIT"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("CANCEL")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("SAVE")) {
                        save(source, target)
                        dismiss()
                    }
                    .disabled(source.trimmingCharacters(in: .whitespaces).isEmpty || target.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
