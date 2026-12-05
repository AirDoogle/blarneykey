import SwiftUI

/// Where Option + your Blarney key sends what you said.
struct SendSettings: View {
    @ObservedObject var store: Store
    let index: Int

    var body: some View {
        Section_(label: "SEND TO A COMMAND", index: index) {
            Row(
                title: "Option + your Blarney key",
                detail: "Hold \u{2325} with your Blarney key and what you say goes to a command of your own instead of the cursor: a home assistant, a notes file, a to-do list. It gets the words on its standard input, and each line it prints shows on a small pill. Leave it empty and \u{2325} does nothing."
            ) {
                EmptyView()
            }
            RowDivider()
            TextField("/path/to/your-script", text: Binding(
                get: { store.settings.sendCommand },
                set: { store.settings.sendCommand = $0; store.save() }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            RowDivider()
            Note(kind: .plain,
                 text: "This is the one place your words leave BlarneyKey, and only when you hold \u{2325}. Where they go from there is up to the command.")
                .padding(.horizontal, Theme.Space.md)
                .padding(.vertical, Theme.Space.sm)
        }
    }
}
