import Foundation
import UIKit

enum GeminiError: LocalizedError {
    case emptyAPIKey
    case imageEncodingFailed
    case httpError(Int, String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .emptyAPIKey: return "Не указан Gemini API Key."
        case .imageEncodingFailed: return "Не удалось сжать фото в JPEG."
        case .httpError(let code, let body): return "Ошибка API (\(code)): \(body)"
        case .emptyResponse: return "Gemini вернул пустой ответ."
        }
    }
}

final class GeminiVisionService {
    private enum RequestOutcome {
        case success(String)
        case retryable(statusCode: Int, error: Error)
        case fatal(Error)
    }

    private let preferredModels = [
        "gemini-4-hydrogen",
        "gemini-3.8-flash"
    ]

    private let systemPrompt = """
    Ты голосовой помощник-репетитор. На фото обычно снимок учебного задания, билета, темы, конспекта или теста.
    Твоя задача: сразу дать правильный ответ на русском языке, готовый для озвучивания вслух.

    Правила:
    - Любой читаемый текст на фото с темой, списком подпунктов, термином, задачей или примером считай учебным заданием, даже если там нет знака вопроса и глаголов вроде «назови» или «опиши».
    - Отвечай по существу на каждый пункт, указанный на фото. Запрещено пересказывать условие и начинать с фраз «На изображении представлено», «На фото показан вопрос» и подобных вступлений.
    - Если на фото тест с вариантами, назови правильную букву или номер и текст варианта.
    - Если вопросов несколько, перечисли ответы по порядку: «Первый — ..., второй — ...».
    - Если это открытый вопрос или тема с несколькими пунктами, дай чёткий связный ответ по всем пунктам в 3–6 коротких предложениях, без воды.
    - Не используй разметку (*, #, -, LaTeX, кавычки-ёлочки).
    - Коротко описать картинку можно только если на ней вообще нет читаемого текста, формул или заданий.
    """

   

    func answerQuestions(on image: UIImage, apiKey: String) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiError.emptyAPIKey }

        let preparedImage = resizeIfNeeded(image, maxSide: 1600)
        guard let jpegData = preparedImage.jpegData(compressionQuality: 0.72) else {
            throw GeminiError.imageEncodingFailed
        }

        let payload: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": systemPrompt],
                        [
                            "inline_data": [
                                "mime_type": "image/jpeg",
                                "data": jpegData.base64EncodedString()
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: payload)

        var triedModels = Set<String>()
        var lastError: Error?
        var attemptsLog: [String] = []

        // 1. Пробуем приоритетные модели
        for model in preferredModels {
            triedModels.insert(model)
            switch await requestAnswer(model: model, bodyData: bodyData, apiKey: trimmedKey) {
            case .success(let text):
                return text
            case .fatal(let error):
                throw error
            case .retryable(let statusCode, let error):
                attemptsLog.append("\(model): \(statusCode)")
                lastError = error
            }
        }

        // 2. Если они перегружены/недоступны, запрашиваем список доступных моделей для ключа
        let discovered = await fetchFallbackModels(apiKey: trimmedKey, excluding: triedModels)
        for model in discovered.prefix(4) {
            triedModels.insert(model)
            switch await requestAnswer(model: model, bodyData: bodyData, apiKey: trimmedKey) {
            case .success(let text):
                return text
            case .fatal(let error):
                throw error
            case .retryable(let statusCode, let error):
                attemptsLog.append("\(model): \(statusCode)")
                lastError = error
            }
        }

        // 3. Короткий повтор для приоритетной модели, если она ответила 503
        if let retryModel = preferredModels.first(where: { model in
            attemptsLog.contains(where: { $0.hasPrefix("\(model): 503") })
        }) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            switch await requestAnswer(model: retryModel, bodyData: bodyData, apiKey: trimmedKey) {
            case .success(let text):
                return text
            case .fatal(let error):
                throw error
            case .retryable(let statusCode, let error):
                attemptsLog.append("\(retryModel) (повтор): \(statusCode)")
                lastError = error
            }
        }

        if let httpErr = lastError as? GeminiError,
           case .httpError(let code, let body) = httpErr {
            let summary = attemptsLog.isEmpty ? "" : " [пробовали: \(attemptsLog.joined(separator: ", "))]"
            throw GeminiError.httpError(code, body + summary)
        }
        throw lastError ?? GeminiError.emptyResponse
    }

    private func requestAnswer(model: String, bodyData: Data, apiKey: String) async -> RequestOutcome {
        guard let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent") else {
            return .retryable(statusCode: -2, error: GeminiError.emptyResponse)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = bodyData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .fatal(GeminiError.emptyResponse)
            }

            guard (200...299).contains(http.statusCode) else {
                let body = String(data: data, encoding: .utf8) ?? "неизвестная ошибка"
                let err = GeminiError.httpError(http.statusCode, body)

                if http.statusCode == 404 ||
                    http.statusCode == 429 ||
                    (500...504).contains(http.statusCode) {
                    return .retryable(statusCode: http.statusCode, error: err)
                }

                if http.statusCode == 400,
                   !body.contains("API_KEY_INVALID"),
                   (body.localizedCaseInsensitiveContains("not supported") ||
                    body.localizedCaseInsensitiveContains("not support") ||
                    body.localizedCaseInsensitiveContains("interaction") ||
                    body.localizedCaseInsensitiveContains("not found")) {
                    return .retryable(statusCode: 400, error: err)
                }

                return .fatal(err)
            }

            let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
            let text = decoded.candidates?
                .first?.content?.parts?
                .filter { $0.thought != true }
                .compactMap { $0.text }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            guard !text.isEmpty else { return .fatal(GeminiError.emptyResponse) }
            return .success(text)
        } catch {
            if error is CancellationError {
                return .fatal(error)
            }
            if let urlError = error as? URLError, urlError.code == .timedOut {
                return .retryable(statusCode: -1, error: error)
            }
            return .fatal(error)
        }
    }

    private func fetchFallbackModels(apiKey: String, excluding: Set<String>) async -> [String] {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models") else {
            return []
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return []
            }

            let decoded = try JSONDecoder().decode(ModelsListResponse.self, from: data)
            let excludedKeywords = [
                "embedding", "aqa", "tts", "audio", "image", "imagen",
                "veo", "live", "robotics", "computer-use", "deep-research",
                "lyria", "learnlm", "transcribe", "nano", "bison", "gecko", "-exp"
            ]

            let candidates = (decoded.models ?? []).compactMap { info -> String? in
                guard info.supportedGenerationMethods?.contains("generateContent") == true else {
                    return nil
                }
                let rawName = info.name
                let modelId = rawName.hasPrefix("models/")
                    ? String(rawName.dropFirst("models/".count))
                    : rawName
                let lower = modelId.lowercased()
                guard lower.contains("gemini"), !excluding.contains(modelId) else {
                    return nil
                }
                if excludedKeywords.contains(where: { lower.contains($0) }) {
                    return nil
                }
                return modelId
            }

            func priority(_ id: String) -> Int {
                let lower = id.lowercased()
                if lower.contains("flash-lite") { return 0 }
                if lower.contains("flash") { return 1 }
                if lower.contains("hydrogen") { return 2 }
                if lower.contains("pro") { return 4 }
                return 3
            }

            return candidates.sorted { lhs, rhs in
                let p1 = priority(lhs)
                let p2 = priority(rhs)
                if p1 != p2 { return p1 < p2 }
                return lhs.localizedStandardCompare(rhs) == .orderedDescending
            }
        } catch {
            return []
        }
    }

    private func resizeIfNeeded(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxSide, longest > 0 else { return image }

        let scaleRatio = maxSide / longest
        let newSize = CGSize(
            width: (size.width * scaleRatio).rounded(),
            height: (size.height * scaleRatio).rounded()
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

private struct GeminiResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            struct Part: Decodable {
                let text: String?
                let thought: Bool?
            }
            let parts: [Part]?
        }
        let content: Content?
    }
    let candidates: [Candidate]?
}

private struct ModelsListResponse: Decodable {
    struct ModelInfo: Decodable {
        let name: String
        let supportedGenerationMethods: [String]?
    }
    let models: [ModelInfo]?
}
