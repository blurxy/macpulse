import Foundation

actor ModelEndpoints {
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.5
        config.timeoutIntervalForResource = 0.75
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: LoopbackOnly(), delegateQueue: nil)
    }()

    func ollamaModels() async -> Set<String> {
        struct Reply: Decodable {
            struct Model: Decodable { let name: String?; let model: String? }
            let models: [Model]
        }
        let reply: Reply? = await get("/api/ps", port: 11434)
        return Set(reply?.models.compactMap { $0.name ?? $0.model }.filter { !$0.isEmpty } ?? [])
    }

    func mlxModels(port: UInt16) async -> Set<String> {
        struct Reply: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        let reply: Reply? = await get("/v1/models", port: port)
        return Set(reply?.data.map(\.id).filter { !$0.isEmpty && $0 != "default" } ?? [])
    }

    static func mlxPort(in arguments: [String]) -> UInt16? {
        let launch = arguments.prefix(6).map { ($0 as NSString).lastPathComponent }
        let isServer = launch.contains("mlx_lm.server") ||
            (launch.contains("mlx_lm") && launch.contains("server"))
        guard isServer else { return nil }
        for (index, argument) in arguments.enumerated() {
            if argument.hasPrefix("--port=") { return UInt16(argument.dropFirst("--port=".count)) }
            if argument == "--port", arguments.indices.contains(index + 1) {
                return UInt16(arguments[index + 1])
            }
        }
        return 8080
    }

    private func get<Response: Decodable>(_ path: String, port: UInt16) async -> Response? {
        guard port > 0, let url = URL(string: "http://127.0.0.1:\(port)\(path)"),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 262_144 else { return nil }
        return try? JSONDecoder().decode(Response.self, from: data)
    }

    private final class LoopbackOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
