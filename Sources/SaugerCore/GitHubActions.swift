import Foundation

struct GitHubActions {
    struct Workflow: Decodable, Identifiable {
        let id: Int
        let name, path, state: String
    }

    struct Run: Decodable, Identifiable {
        let id, runNumber: Int
        let name, displayTitle, headBranch, conclusion: String?
        let status, event, headSha, createdAt: String
    }

    struct Job: Decodable, Identifiable {
        struct Step: Decodable {
            let number: Int
            let name, status: String
            let conclusion: String?
        }
        let id: Int
        let name, status: String
        let conclusion: String?
        let steps: [Step]?
    }

    struct Artifact: Decodable, Identifiable {
        let id, sizeInBytes: Int
        let name: String
        let expired: Bool
        let digest: String?
    }

    enum Operation: String { case cancel, rerun }

    private struct Workflows: Decodable { let workflows: [Workflow] }
    private struct Runs: Decodable { let workflowRuns: [Run] }
    private struct Jobs: Decodable { let jobs: [Job] }
    private struct Artifacts: Decodable { let artifacts: [Artifact] }
    private let base: String
    private let request: (String, String, Data?) async throws -> Data

    init(repository: String, token: String) throws {
        let api = GitHubAPI(token: token)
        try self.init(repository: repository) { try await api.request($0, method: $1, body: $2) }
    }

    init(repository: String, request: @escaping (String, String, Data?) async throws -> Data) throws {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." &&
            part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }
        }) else { throw Failure("请指定有效的 GitHub 仓库，格式为 owner/repo") }
        base = "/repos/\(repository)/actions"
        self.request = request
    }

    private func get<T: Decodable>(_ suffix: String, _ type: T.Type) async throws -> T {
        let data = try await request(base + suffix, "GET", nil)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(type, from: data) }
        catch { throw Failure("无法解析 GitHub Actions 返回的数据") }
    }

    func workflows() async throws -> [Workflow] {
        try await get("/workflows?per_page=100", Workflows.self).workflows
    }

    static let pageSize = 30
    func runs(workflow: Int?, page: Int) async throws -> [Run] {
        let path = workflow.map { "/workflows/\($0)" } ?? ""
        return try await get("\(path)/runs?per_page=\(Self.pageSize)&page=\(page)", Runs.self).workflowRuns
    }

    func runs(headSHA: String) async throws -> [Run] {
        guard headSHA.count == 40, headSHA.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw Failure("PR 提交编号无效")
        }
        return try await get("/runs?head_sha=\(headSHA)&per_page=100", Runs.self).workflowRuns
    }

    func run(_ id: Int) async throws -> Run {
        try await get("/runs/\(id)", Run.self)
    }

    func jobs(_ id: Int) async throws -> [Job] {
        try await get("/runs/\(id)/jobs?per_page=100", Jobs.self).jobs
    }

    func artifacts(_ id: Int) async throws -> [Artifact] {
        try await get("/runs/\(id)/artifacts?per_page=100", Artifacts.self).artifacts
    }

    func perform(_ operation: Operation, run: Int) async throws {
        _ = try await request("\(base)/runs/\(run)/\(operation.rawValue)", "POST", nil)
    }

    func dispatch(workflow: Int, ref: String, inputs: String) async throws {
        let ref = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { throw Failure("请输入分支或标签") }
        var payload: [String: Any] = ["ref": ref]
        if !inputs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard inputs.utf8.count <= 65535,
                  let fields = try? JSONSerialization.jsonObject(with: Data(inputs.utf8)) as? [String: Any],
                  fields.count <= 25, fields.allSatisfy({ key, value in
                      !key.isEmpty && (value is String || value is NSNumber)
                  }) else { throw Failure("输入应为 JSON 对象，最多 25 项。值可为字符串、数字或布尔值。") }
            payload["inputs"] = fields
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        _ = try await request("\(base)/workflows/\(workflow)/dispatches", "POST", body)
    }
}
