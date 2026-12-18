import Foundation
import Photos
import AVFoundation
import UIKit

@MainActor
final class GlassesBridgeManager: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    @Published var isMonitoring = false
    @Published var statusText = "Остановлено"
    @Published var lastAnswer = ""
    @Published var apiKey: String {
        didSet { UserDefaults.standard.set(apiKey, forKey: "gemini_api_key") }
    }
    @Published var useAlbumFilter: Bool {
        didSet { UserDefaults.standard.set(useAlbumFilter, forKey: "use_album_filter") }
    }
    @Published var albumTitle: String {
        didSet { UserDefaults.standard.set(albumTitle, forKey: "album_title") }
    }
    @Published var speakStatusCues: Bool = true

    private let gemini = GeminiVisionService()
    private let synthesizer = AVSpeechSynthesizer()
    private var keepAlivePlayer: AVAudioPlayer?
    private var fetchResult: PHFetchResult<PHAsset>?
    private var processedIDs = Set<String>()
    private var sessionStartDate = Date()

    override init() {
        self.apiKey = UserDefaults.standard.string(forKey: "gemini_api_key") ?? ""
        self.useAlbumFilter = UserDefaults.standard.object(forKey: "use_album_filter") as? Bool ?? false
        self.albumTitle = UserDefaults.standard.string(forKey: "album_title") ?? "Meta AI"
        super.init()
        synthesizer.usesApplicationAudioSession = true
    }

    func start() async {
        guard !isMonitoring else { return }

        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusText = "Сначала вставьте Gemini API Key"
            return
        }

        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized else {
            statusText = "Нужен полный доступ к «Фото» (в Настройках → Конфиденциальность)"
            return
        }

        guard let initialResult = buildFetchResult() else {
            return
        }

        sessionStartDate = Date()
        processedIDs.removeAll()
        fetchResult = initialResult

        configureAudioSessionAndKeepAlive()
        PHPhotoLibrary.shared().register(self)

        isMonitoring = true
        statusText = useAlbumFilter
            ? "Слушаю альбом «\(albumTitle)»..."
            : "Слушаю все новые фото (кроме скриншотов)..."
        if speakStatusCues { speak("Слушаю очки") }
    }

    func stop() {
        guard isMonitoring else { return }
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        synthesizer.stopSpeaking(at: .immediate)
        fetchResult = nil
        isMonitoring = false
        statusText = "Остановлено"
    }

    func testOnLatestPhoto() async {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            statusText = "Сначала вставьте Gemini API Key"
            return
        }
        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized else {
            statusText = "Нет доступа к «Фото»"
            return
        }

        configureAudioSessionAndKeepAlive()

        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1

        guard let asset = PHAsset.fetchAssets(with: options).firstObject else {
            statusText = "В галерее нет фото"
            return
        }

        statusText = "Тест: отправляю последнее фото..."
        process(asset: asset, skipDateCheck: true)
    }

    // MARK: - PHPhotoLibraryChangeObserver

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            self?.handleChange(changeInstance)
        }
    }

    private func handleChange(_ changeInstance: PHChange) {
        guard isMonitoring,
              let current = fetchResult,
              let details = changeInstance.changeDetails(for: current) else { return }

        fetchResult = details.fetchResultAfterChanges

        for asset in details.insertedObjects {
            process(asset: asset, skipDateCheck: false)
        }
    }

    // MARK: - Обработка снимка

    private func buildFetchResult() -> PHFetchResult<PHAsset>? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        if useAlbumFilter {
            let trimmed = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let albumOptions = PHFetchOptions()
            albumOptions.predicate = NSPredicate(format: "localizedTitle CONTAINS[cd] %@", trimmed)
            guard let collection = PHAssetCollection.fetchAssetCollections(
                with: .album,
                subtype: .any,
                options: albumOptions
            ).firstObject else {
                statusText = "Альбом «\(trimmed)» не найден. Выключите фильтр по альбому или уточните имя."
                return nil
            }
            return PHAsset.fetchAssets(in: collection, options: options)
        } else {
            return PHAsset.fetchAssets(with: options)
        }
    }

    private func process(asset: PHAsset, skipDateCheck: Bool) {
        guard asset.mediaType == .image else { return }
        if !skipDateCheck {
            guard !asset.mediaSubtypes.contains(.photoScreenshot) else { return }
            guard !processedIDs.contains(asset.localIdentifier) else { return }
            if let created = asset.creationDate,
               created < sessionStartDate.addingTimeInterval(-60) {
                return
            }
            processedIDs.insert(asset.localIdentifier)
        }

        statusText = "Найдено новое фото, загружаю..."
        if speakStatusCues { speak("Обрабатываю") }

        let reqOptions = PHImageRequestOptions()
        reqOptions.isNetworkAccessAllowed = true
        reqOptions.deliveryMode = .highQualityFormat
        reqOptions.resizeMode = .fast
        reqOptions.isSynchronous = false

        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 1600, height: 1600),
            contentMode: .aspectFit,
            options: reqOptions
        ) { [weak self] image, info in
            let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            guard !isDegraded, let image = image else { return }

            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.sendToGeminiAndSpeak(image: image)
            }
        }
    }

    private func sendToGeminiAndSpeak(image: UIImage) async {
        statusText = "Запрашиваю Gemini..."
        do {
            let answer = try await gemini.answerQuestions(on: image, apiKey: apiKey)
            lastAnswer = answer
            statusText = "Ответ озвучен"
            speak(answer)
        } catch {
            let message = error.localizedDescription
            statusText = message
            speak("Ошибка обработки фото")
        }
    }

    // MARK: - Аудиосессия и русская озвучка

    private func configureAudioSessionAndKeepAlive() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            statusText = "Ошибка аудиосессии: \(error.localizedDescription)"
        }

        guard keepAlivePlayer == nil else { return }
        do {
            let silentData = makeSilentWavData()
            let player = try AVAudioPlayer(data: silentData)
            player.numberOfLoops = -1
            player.volume = 0.01
            player.prepareToPlay()
            player.play()
            keepAlivePlayer = player
        } catch {
            statusText = "Ошибка фонового аудио: \(error.localizedDescription)"
        }
    }

    private func speak(_ text: String) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ru-RU")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    private func makeSilentWavData() -> Data {
        let sampleRate: UInt32 = 8000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let numSamples: UInt32 = 8000
        let dataSize = numSamples * UInt32(channels) * UInt32(bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) + dataSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
