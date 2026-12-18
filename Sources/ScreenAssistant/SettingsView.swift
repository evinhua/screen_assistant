import SwiftUI
import AppKit
import ReadingCore

struct SettingsView: View {
    @ObservedObject var model: AssistantModel
    private var keyStatus: String {
        switch model.keySource {
        case .keychain: return "Key saved in Keychain"
        case .environment: return "Using AZURE_OPENAI_API_KEY from environment"
        case .none: return "No key"
        }
    }
    private var apps: [String: String] {
        var result = AssistantModel.defaults.merging(model.allowed) { _, saved in saved }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier, let name = app.localizedName {
                result[id] = name
            }
        }
        return result
    }

    var body: some View {
        let apps = self.apps
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                Text("Reading pauses while you change settings. Choose Start reading when ready.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Allowed apps").font(.headline)
                Text("Only the front window is read. Open another app to add it to this list.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(apps.keys.sorted { apps[$0]! < apps[$1]! }, id: \.self) { id in
                    Toggle(apps[id] ?? id, isOn: Binding(get: { model.allowed[id] != nil }, set: { enabled in
                        model.allowed[id] = enabled ? apps[id] : nil
                    })).toggleStyle(.checkbox).help(id)
                }
                Divider()
                Text("Page answers").font(.headline)
                Toggle("Answer the page automatically", isOn: $model.autoPage).toggleStyle(.checkbox)
                Text("Without a click, each page that holds still for two seconds is sent once to Azure OpenAI\(model.imageMode == .window ? ", screenshot included," : "") and its questions and blanks are answered in the panel. It is sent again only when new questions scroll into view, at most once per minimum interval (8 seconds or more). Every request counts against the deployment's quota.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Pointer answers").font(.headline)
                Picker("Answer automatically", selection: $model.autoMode) {
                    Text("Questions and blanks only").tag("questions")
                    Text("Everything").tag("everything")
                }.pickerStyle(.menu)
                Text("Hold the pointer still for two seconds to request an answer. Explain and Answer now always work on the current item.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Show answer beside pointer", isOn: $model.pointerBubble).toggleStyle(.checkbox)
                Text("While the panel is minimized, the newest answers follow the pointer in full.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Minimum interval · \(Int(model.cooldown)) seconds")
                Slider(value: $model.cooldown, in: 2...60, step: 1)
                Text("Shorter intervals send more requests to the deployment.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Send to Azure OpenAI", selection: $model.imageMode) {
                    Text("Page text only").tag(ImageMode.none)
                    Text("Text + pointer crop").tag(ImageMode.pointer)
                    Text("Text + whole window").tag(ImageMode.window)
                }.pickerStyle(.menu)
                Text(model.imageMode == .window
                     ? "A screenshot of the entire allowed window is sent with each request, including tabs and form fields. Choose Page text only to keep images on this Mac."
                     : model.imageMode == .pointer ? "An image of the area around the pointer is sent with hover requests."
                     : "No image leaves this Mac. Blanks drawn as input boxes and small web text can be missed.")
                    .font(.caption.bold())
                Text("All modes send text from the visible window. Text + whole window is the default: the model reads the page from the screenshot (reduced to 2048 pixels on the long side) and a pink ring marks the pointer on hover requests. The crop shows 360 × 240 points around the pointer. Images require a vision model.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Use Chrome text if no lines are detected", isOn: Binding(
                    get: { model.chromeTextEnabled }, set: { model.setChromeText($0) }
                )).toggleStyle(.checkbox)
                Text("Optional for this session. Uses Accessibility to read static text under the pointer in Chrome and send it to Azure OpenAI without an image.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.shortcutAvailable {
                    Text("Pause or resume anywhere with ⌘⇧⌥P.").font(.callout)
                }
                Divider()
                Text("Azure OpenAI").font(.headline)
                field("Endpoint", AzureSettings.defaultEndpoint, $model.endpoint)
                field("Deployment", AzureSettings.defaultDeployment, $model.deployment)
                Button("Reset to PTCO defaults") {
                    model.endpoint = AzureSettings.defaultEndpoint
                    model.deployment = AzureSettings.defaultDeployment
                }
                .buttonStyle(.bordered)
                .disabled(model.endpoint == AzureSettings.defaultEndpoint && model.deployment == AzureSettings.defaultDeployment)
                VStack(alignment: .leading, spacing: 5) {
                    Text("API key").font(.callout)
                    HStack {
                        SecureField("Paste a new key", text: $model.draftKey).textFieldStyle(.roundedBorder)
                            .onSubmit { model.saveKey() }
                        Button("Save") { model.saveKey() }.buttonStyle(.bordered)
                            .disabled(model.draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Remove") { model.clearKey() }.buttonStyle(.bordered).disabled(!model.hasKey)
                    }
                    Label(model.keyMessage.isEmpty ? keyStatus : model.keyMessage,
                          systemImage: model.hasKey ? "checkmark.seal" : "key.slash")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("The key is kept in your login Keychain and sent only to the endpoint above, so change the endpoint with care. The endpoint is reachable only on the corporate network (ECN or VPN).")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Reasoning effort", selection: $model.reasoningEffort) {
                    Text("Model default").tag("")
                    Text("Low").tag("low")
                    Text("Medium").tag("medium")
                    Text("High").tag("high")
                }.pickerStyle(.menu)
                Text("Low answers fastest. Higher effort can help with multi-step problems but takes longer.")
                    .font(.caption).foregroundStyle(.secondary)
                field("Explanation language", "English", $model.language)
                Button("Test connection") { model.testConnection() }
                    .buttonStyle(.bordered).disabled(model.busy)
                Text("Sends one question about a lunar eclipse to \(model.deploymentName). No screen access is needed.")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.diagnostic.isEmpty {
                    Text(model.diagnostic).font(.callout).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
    }

    private func field(_ label: String, _ prompt: String, _ value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.callout)
            TextField(prompt, text: value).textFieldStyle(.roundedBorder)
        }
    }
}
