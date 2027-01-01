import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: Model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false

    private func binding<T>(_ path: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in model.change { $0[keyPath: path] = value } })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Picture") {
                    Picker("Camera", selection: binding(\.lens)) {
                        ForEach(model.capabilities.lenses, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Quality", selection: binding(\.quality)) {
                        ForEach(Quality.allCases.filter { $0 != .fhd60 || model.capabilities.fps60 }, id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }
                    VStack(alignment: .leading) {
                        LabeledContent("Brightness", value: model.settings.exposure.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))))
                        Slider(value: binding(\.exposure), in: -2...2, step: 0.1) { Text("Brightness") }
                    }
                    Toggle("Lock focus and colour", isOn: binding(\.locked))
                    Toggle("Mirror picture", isOn: binding(\.mirror))
                    if model.capabilities.torch { Toggle("Light", isOn: binding(\.torch)) }
                }
                Section {
                    LabeledContent("Address", value: model.address ?? "Not on Wi-Fi")
                    LabeledContent("Code", value: model.code)
                    Button("Forget paired computers", role: .destructive) { confirmForget = true }
                } header: {
                    Text("Computer")
                } footer: {
                    Text("Your computer finds this iPhone by itself, over a cable or the same Wi-Fi. The address and code are only needed for browsers and older scripts. Wi-Fi video isn't encrypted, so use a network you trust or a cable.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Forget paired computers?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { model.server.forgetComputers() }
            } message: {
                Text("They will have to ask for permission again. The code changes too.")
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { model.refreshAddress() }
    }
}
