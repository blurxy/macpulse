import Foundation

public enum ModelNames {
    private static let weightsExtensions = ["gguf", "safetensors", "mlmodel", "mlmodelc", "onnx"]
    private static let identifier = #/^[A-Za-z0-9_][A-Za-z0-9_.-]*\/[A-Za-z0-9_][A-Za-z0-9_.-]*$/#

    public static func fromArguments(_ arguments: [String], process: String) -> String? {
        let runtimeNames = ["mlx_lm", "mlx_whisper", "llama", "ollama", "whisper", "vllm", "koboldcpp", "lmstudio"]
        let runtimeParts = [process] + arguments.prefix(4).map { ($0 as NSString).lastPathComponent }
        let localRuntime = runtimeParts.contains { part in
            runtimeNames.contains { name in
                let token = part.lowercased()
                return token == name || token.hasPrefix(name + "-") || token.hasPrefix(name + ".")
            }
        }
        let python = runtimeParts.first?.localizedCaseInsensitiveContains("python") == true
        // -m also selects the Python module. A module name is insufficient evidence.
        for option in ["--model", "-m"] {
            for (index, argument) in arguments.enumerated() {
                let value: String
                if argument == option, arguments.indices.contains(index + 1) {
                    value = arguments[index + 1]
                } else if argument.hasPrefix(option + "=") {
                    value = String(argument.dropFirst(option.count + 1))
                } else {
                    continue
                }
                if let model = fromPath(value) { return model }
                let url = URL(fileURLWithPath: value)
                if weightsExtensions.contains(url.pathExtension.lowercased()) { return url.lastPathComponent }
                if value.wholeMatch(of: identifier) != nil { return value }
                // Bare names are also common in clients for remote models.
                guard localRuntime, option == "--model" || !python,
                      !value.isEmpty, !value.hasPrefix("-"), !value.contains("/blobs/") else { continue }
                return value.contains("/") ? url.lastPathComponent : value
            }
        }
        return localRuntime ? arguments.first { $0.wholeMatch(of: identifier) != nil } : nil
    }

    public static func fromPath(_ path: String) -> String? {
        for component in path.split(separator: "/") where component.hasPrefix("models--") {
            let parts = component.dropFirst("models--".count).components(separatedBy: "--")
            guard parts.allSatisfy({ !$0.isEmpty }) else { continue }
            return parts.joined(separator: "/")
        }
        return nil
    }

    public static func ollamaModels(in root: URL, preferred: Set<String> = []) -> [String: String] {
        let manifests = root.appendingPathComponent("manifests", isDirectory: true)
        guard let files = FileManager.default.enumerator(atPath: manifests.path) else { return [:] }

        struct Manifest: Decodable {
            struct Layer: Decodable { let mediaType: String; let digest: String }
            let layers: [Layer]
        }

        var models: [String: String] = [:]
        for path in files.compactMap({ $0 as? String }).sorted() {
            let parts = path.split(separator: "/")
            let url = manifests.appendingPathComponent(path)
            guard let tag = parts.last, parts.count >= 4, !parts.contains(where: { $0.hasPrefix(".") }),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? Data(contentsOf: url),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { continue }
            let nameParts = parts.dropLast()
            let name = nameParts.joined(separator: "/")
                .replacingOccurrences(of: "^registry\\.ollama\\.ai/(library/)?", with: "", options: .regularExpression)
            let label = name + ":" + tag
            for layer in manifest.layers where layer.mediaType == "application/vnd.ollama.image.model" {
                let blob = layer.digest.replacingOccurrences(of: ":", with: "-")
                let previous = models[blob]
                if previous == nil || (preferred.contains(label) && previous.map(preferred.contains) == false) {
                    models[blob] = label
                }
            }
        }
        return models
    }

    public static func ollamaModel(from path: String, blobs: [String: String]) -> String? {
        let components = path.split(separator: "/")
        guard components.dropLast().last == "blobs", let digest = components.last else { return nil }
        return blobs[String(digest)]
    }
}
