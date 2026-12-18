import SwiftUI

struct ContentView: View {
    @StateObject private var bridge = GlassesBridgeManager()

    var body: some View {
        NavigationStack {
            Form {
                Section("Gemini API") {
                    SecureField("Вставьте API-ключ Google AI Studio", text: $bridge.apiKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("Фильтр фотографий") {
                    Toggle("Искать только в альбоме очков", isOn: $bridge.useAlbumFilter)
                    if bridge.useAlbumFilter {
                        TextField("Имя альбома (напр. Meta AI)", text: $bridge.albumTitle)
                    }
                    Toggle("Короткий отклик голосом («Обрабатываю»)", isOn: $bridge.speakStatusCues)
                }

                Section("Управление") {
                    Button {
                        if bridge.isMonitoring {
                            bridge.stop()
                        } else {
                            Task { await bridge.start() }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Text(bridge.isMonitoring ? "Остановить фон" : "Запустить фон")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .tint(bridge.isMonitoring ? .red : .blue)

                    Button("Тест на последнем фото") {
                        Task { await bridge.testOnLatestPhoto() }
                    }
                }

                Section("Статус") {
                    Text(bridge.statusText)
                        .foregroundStyle(.secondary)
                    if !bridge.lastAnswer.isEmpty {
                        Text(bridge.lastAnswer)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Ray-Ban → Gemini")
        }
    }
}
