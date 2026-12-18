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
    private let endpoint = URL(
        string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:generateContent"
    )!

    private let systemPrompt = """
    Внимательно изучи фотографию. Найди на ней любые вопросы, задания, тесты или задачи.
    Дай точный, но максимально краткий ответ на русском языке, готовый для озвучивания вслух.
    Правила:
    - Не используй символы разметки (*, #, -, LaTeX, кавычки-ёлочки).
    - Если на фото тест с вариантами, назови букву/номер и текст правильного ответа.
    - Если вопросов несколько, перечисли ответы по порядку: «Первый — ..., второй — ...».
    - Не добавляй вступлений вроде «На фото изображено». Сразу переходи к ответу.
    - Если вопросов на фото нет, просто коротко опиши суть снимка в одном предложении.
    """

    func answerQuestions(on image: UIImage, apiKey: String) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiError.emptyAPIKey }
        guard let jpegData = image.jpegData(compressionQuality: 0.75) else {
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

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GeminiError.emptyResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "неизвестная ошибка"
            throw GeminiError.httpError(http.statusCode, body)
        }

        let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
        let text = decoded.candidates?
            .first?.content?.parts?
            .filter { $0.thought != true }
            .compactMap { $0.text }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !text.isEmpty else { throw GeminiError.emptyResponse }
        return text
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
