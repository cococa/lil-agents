import Foundation

class DeepSeekSession: AgentSession {
    static let apiKeyDefaultsKey = "deepseek.apiKey"
    static let modelDefaultsKey = "deepseek.model"

    private(set) var isRunning = false
    private(set) var isBusy = false

    private var apiKey: String?
    private var model: String = "deepseek-chat"
    private var dataTask: URLSessionDataTask?

    var onText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onToolUse: ((String, [String: Any]) -> Void)?
    var onToolResult: ((String, Bool) -> Void)?
    var onSessionReady: (() -> Void)?
    var onTurnComplete: (() -> Void)?
    var onProcessExit: (() -> Void)?

    var history: [AgentMessage] = []

    func start() {
        if isRunning {
            onSessionReady?()
            return
        }

        let env = ProcessInfo.processInfo.environment
        let storedKey = UserDefaults.standard.string(forKey: Self.apiKeyDefaultsKey)
        let envKey = env["DEEPSEEK_API_KEY"]
        let key = (storedKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? storedKey : envKey

        let storedModel = UserDefaults.standard.string(forKey: Self.modelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envModel = env["DEEPSEEK_MODEL"]
        let selectedModel: String
        if let storedModel, !storedModel.isEmpty {
            selectedModel = storedModel
        } else {
            selectedModel = envModel ?? "deepseek-chat"
        }

        guard let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let msg = "DeepSeek API key not found.\n\n\(AgentProvider.deepseek.installInstructions)"
            onError?(msg)
            history.append(AgentMessage(role: .error, text: msg))
            return
        }

        apiKey = key
        model = selectedModel
        isRunning = true
        onSessionReady?()
    }

    func send(message: String) {
        guard isRunning, !isBusy, let apiKey else { return }

        isBusy = true
        history.append(AgentMessage(role: .user, text: message))

        var request = URLRequest(url: URL(string: "https://api.deepseek.com/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let messages = buildRequestMessages()
        let body: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": false
        ]

        guard let payload = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            isBusy = false
            let msg = "Failed to encode DeepSeek request payload."
            onError?(msg)
            history.append(AgentMessage(role: .error, text: msg))
            onTurnComplete?()
            return
        }

        request.httpBody = payload

        dataTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.dataTask = nil

                if let error {
                    self.finishWithError("DeepSeek request failed: \(error.localizedDescription)")
                    return
                }

                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    let bodyText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    self.finishWithError("DeepSeek API error (\(http.statusCode)).\n\(bodyText)")
                    return
                }

                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.finishWithError("DeepSeek returned an invalid response.")
                    return
                }

                if let errorObj = json["error"] as? [String: Any] {
                    let msg = (errorObj["message"] as? String) ?? "Unknown DeepSeek error"
                    self.finishWithError(msg)
                    return
                }

                let choices = json["choices"] as? [[String: Any]]
                let firstChoice = choices?.first
                let messageObj = firstChoice?["message"] as? [String: Any]

                var assistantText = ""
                if let content = messageObj?["content"] as? String {
                    assistantText = content
                } else if let contentParts = messageObj?["content"] as? [[String: Any]] {
                    assistantText = contentParts.compactMap { $0["text"] as? String }.joined()
                }

                assistantText = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)

                if assistantText.isEmpty {
                    self.finishWithError("DeepSeek returned an empty response.")
                    return
                }

                self.history.append(AgentMessage(role: .assistant, text: assistantText))
                self.onText?(assistantText)

                self.isBusy = false
                self.onTurnComplete?()
            }
        }

        dataTask?.resume()
    }

    func terminate() {
        dataTask?.cancel()
        dataTask = nil
        isBusy = false
        isRunning = false
    }

    private func finishWithError(_ message: String) {
        isBusy = false
        onError?(message)
        history.append(AgentMessage(role: .error, text: message))
        onTurnComplete?()
    }

    private func buildRequestMessages() -> [[String: String]] {
        var messages: [[String: String]] = []

        for item in history {
            switch item.role {
            case .user:
                messages.append(["role": "user", "content": item.text])
            case .assistant:
                messages.append(["role": "assistant", "content": item.text])
            case .error, .toolUse, .toolResult:
                continue
            }
        }

        return messages
    }
}
