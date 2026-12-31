import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization
import Testing

final class LTXReadinessTestProtocol: URLProtocol {
    struct Reply: Sendable {
        let body: String
        var status = 200
    }

    private struct State: Sendable {
        var replies: [Reply] = []
        var paths: [String] = []
    }

    private static let state = Mutex(State())

    static func session(replies: [Reply]) -> URLSession {
        state.withLock { $0 = State(replies: replies, paths: []) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }

    static func recordedPaths() -> [String] {
        state.withLock(\.paths)
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let reply = Self.state.withLock { state -> Reply in
            state.paths.append(url.path)
            return state.replies.isEmpty ? Reply(body: "{}", status: 200) : state.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

actor LTXOnlyRentalWire: HTTPTransport {
    static let ltxTemplateID = "ltxrender01"
    static let ltxImage =
        "ghcr.io/rationallyprime/concept-studio-render:v1"
            + "@sha256:1111111111111111111111111111111111111111111111111111111111111111"
    static let swappedLTXImage =
        "ghcr.io/rationallyprime/concept-studio-render:v1"
            + "@sha256:2222222222222222222222222222222222222222222222222222222222222222"
    static let approvedLTXTemplate = CockpitPodInventory.ApprovedLTXTemplate(
        templateID: ltxTemplateID,
        image: ltxImage
    )

    private(set) var requests: [URLRequest] = []
    private var name: String?
    private var status = "RUNNING"
    private var removed = false
    private var stopAt: JSONValue = .null
    private var ltxSecret: String? = "{{ RUNPOD_SECRET_hf_token }}"
    private var ltxTemplateImage: String? = LTXOnlyRentalWire.ltxImage
    private var ltxTemplateEntrypoint: [String]? = ["/opt/render/start-render.sh"]
    private var ltxPodImage: String? = LTXOnlyRentalWire.ltxImage
    private var lostCreateResponse = false

    func setLTXSecret(_ value: String?) {
        ltxSecret = value
    }

    func setLTXTemplateImage(_ value: String?) {
        ltxTemplateImage = value
    }

    func setLTXTemplateEntrypoint(_ value: [String]?) {
        ltxTemplateEntrypoint = value
    }

    func setLTXPodImage(_ value: String?) {
        ltxPodImage = value
    }

    func setLostCreateResponse(_ value: Bool) {
        lostCreateResponse = value
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        let path = request.url?.path
        switch (request.httpMethod, path) {
        case ("GET", "/v2/templates/\(Self.ltxTemplateID)"):
            return json(ltxTemplateJSON())
        case ("GET", "/v2/templates/\(CockpitPodInventory.templateID)"):
            return json(h3TemplateJSON())
        case ("GET", "/v2/catalog/gpus"):
            return json("""
            {"gpus":[{"id":"\(CockpitPodInventory.compactGPU)","name":"RTX 5090","memory":32,"secure":true,
              "price":{"secure":1.39},"maxCount":{"secure":1},
              "dataCenters":[{"id":"EU-RO-1","availability":"HIGH"}]}]}
            """)
        case ("POST", "/v2/pods"):
            let rawBody = try #require(request.httpBody)
            let body = try JSONValue(parsing: rawBody).objectValue
            name = body?["name"]?.stringValue
            status = "RUNNING"
            removed = false
            stopAt = body?["stopAt"] ?? .null
            if lostCreateResponse { throw URLError(.networkConnectionLost) }
            return json(podJSON(), status: 201)
        case ("GET", "/v2/pods"):
            return json(removed
                ? #"{"pods":[],"pagination":{"hasNextPage":false}}"#
                : #"{"pods":[\#(podJSON())],"pagination":{"hasNextPage":false}}"#)
        case ("GET", "/v2/pods/ltxpod123"):
            return removed ? HTTPResponse(status: 404) : json(podJSON())
        case ("PATCH", "/v2/pods/ltxpod123"):
            let patchRaw = try #require(request.httpBody)
            var doc = try #require(JSONValue(parsing: patchRaw).objectValue)
            if let moved = doc["stopAt"] {
                stopAt = moved
                return json(podJSON())
            }
            doc["id"] = .string("ltxpod123")
            doc["status"] = .string(status)
            return json(JSONValue.object(doc).pythonDumps())
        case ("POST", "/v2/pods/ltxpod123/action"):
            let actionRaw = try #require(request.httpBody)
            let body = try JSONValue(parsing: actionRaw).objectValue
            status = body?["action"]?.stringValue == "stop" ? "EXITED" : "RUNNING"
            stopAt = body?["stopAt"] ?? .null
            return json(podJSON())
        case ("DELETE", "/v2/pods/ltxpod123"):
            removed = true
            return HTTPResponse(status: 204)
        default:
            Issue.record("Unexpected \(request.httpMethod ?? "") \(path ?? "")")
            return HTTPResponse(status: 500)
        }
    }

    private func ltxTemplateJSON() -> String {
        let env = ltxSecret.map { #"{"CONCEPTSTUDIO_HF_TOKEN":"\#($0)"}"# } ?? "{}"
        let imageField = ltxTemplateImage.map { #""image":"\#($0)","# } ?? ""
        let entrypointField = ltxTemplateEntrypoint.map { items -> String in
            let encoded = items.map { #""\#($0)""# }.joined(separator: ",")
            return #""entrypoint":[\#(encoded)],"#
        } ?? ""
        return """
        {"name":"LTX-2.5 Render (concept-studio-render)","disk":500,"ports":["8188/http"],
         \(imageField)\(entrypointField)"env":\(env),
         "mounts":{"persistent":{"size":20,"path":"/outputs"}}}
        """
    }

    private func h3TemplateJSON() -> String {
        let env = ltxSecret.map {
            #"{"HF_TOKEN":"{{ RUNPOD_SECRET_hf_token }}","CONCEPTSTUDIO_HF_TOKEN":"\#($0)","H3_PROFILE":"render"}"#
        } ?? #"{"HF_TOKEN":"{{ RUNPOD_SECRET_hf_token }}","H3_PROFILE":"render"}"#
        return """
        {"name":"H3 Lab (boot-v2)","disk":500,"ports":["8188/http"],
         "env":\(env),
         "entrypoint":["/bin/bash","-lc"],
         "cmd":["curl -fsSL https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh -o /tmp/boot.sh && exec bash /tmp/boot.sh"],
         "mounts":{"persistent":{"size":20,"path":"/outputs"}}}
        """
    }

    private func podJSON() -> String {
        let podName = name ?? "ConceptStudioCockpit-ltx"
        let imageField = ltxPodImage.map { #","image":"\#($0)""# } ?? ""
        return """
        {"id":"ltxpod123","name":"\(podName)","status":"\(status)","cost":1.39\(imageField),
         "gpu":{"id":"\(CockpitPodInventory.compactGPU)","count":1},
         "stopAt":\(stopAt.pythonDumps())}
        """
    }

    private func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }
}

struct StartComfyRunResult {
    let status: Int32
    let curlURLs: [String]
    let comfyArgs: String?
    let watchdogPolicy: String?
    let comfyRoot: URL
    let slimComfy: URL
    let outputDir: URL
}

enum LTXStartComfyHarness {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    static var startComfyURL: URL {
        repoRoot.appendingPathComponent("pod/images/render/start-comfy.sh")
    }

    static var runtimePacksURL: URL {
        repoRoot.appendingPathComponent("pod/images/render/runtime-packs.txt")
    }

    static func sha256Hex(of data: Data) throws -> String {
        let process = Process()
        let inPipe = Pipe()
        let outPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256"]
        process.standardInput = inPipe
        process.standardOutput = outPipe
        try process.run()
        inPipe.fileHandleForWriting.write(data)
        try inPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        return try #require(
            String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .split(separator: " ").first.map(String.init)
        )
    }

    static func runStartComfy(
        in root: URL,
        groups: String,
        arguments: [String] = [],
        manifest: URL,
        fetchScript: URL,
        payloadBytes: Data,
        trustAnyChecksum: Bool = false
    ) throws -> StartComfyRunResult {
        let env = try prepareSandbox(in: root, payloadBytes: payloadBytes, trustAnyChecksum: trustAnyChecksum)
        var processEnv = env.environment
        processEnv["RENDER_WEIGHT_GROUPS"] = groups
        processEnv["RENDER_WEIGHTS_MANIFEST"] = manifest.path
        processEnv["RENDER_FETCH_WEIGHTS"] = fetchScript.path
        processEnv["HF_TOKEN"] = "fixture-token"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [startComfyURL.path] + arguments
        process.environment = processEnv
        try process.run()
        process.waitUntilExit()
        return collectResult(status: process.terminationStatus, sandbox: env)
    }

    static func runCapturedPodCommand(
        _ command: String,
        in root: URL,
        payloadBytes: Data,
        trustAnyChecksum: Bool
    ) throws -> StartComfyRunResult {
        let env = try prepareSandbox(in: root, payloadBytes: payloadBytes, trustAnyChecksum: trustAnyChecksum)
        var processEnv = env.environment
        processEnv["CONCEPTSTUDIO_HF_TOKEN"] = "fixture-secret-token"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.environment = processEnv
        try process.run()
        process.waitUntilExit()
        return collectResult(status: process.terminationStatus, sandbox: env)
    }

    private struct Sandbox {
        let comfyRoot: URL
        let slimComfy: URL
        let outputDir: URL
        let curlLog: URL
        let comfyLog: URL
        let policyLog: URL
        let environment: [String: String]
    }

    private static func prepareSandbox(in root: URL, payloadBytes: Data, trustAnyChecksum: Bool) throws -> Sandbox {
        let fm = FileManager.default
        let bin = root.appendingPathComponent("bin")
        let comfyRoot = root.appendingPathComponent("comfy")
        let slimDir = root.appendingPathComponent("slim")
        let outputDir = root.appendingPathComponent("outputs/output")
        for dir in [bin, comfyRoot, slimDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let payloadFile = root.appendingPathComponent("payload.bin")
        try payloadBytes.write(to: payloadFile)
        let packTar = try makeDummyPackArchive(in: root)
        let curlLog = root.appendingPathComponent("curl-urls.log")
        let comfyLog = root.appendingPathComponent("comfy-args.log")
        let policyLog = root.appendingPathComponent("watchdog-policy.log")
        try writeStubTools(
            in: bin,
            curlLog: curlLog,
            comfyLog: comfyLog,
            policyLog: policyLog,
            payloadFile: payloadFile,
            packTar: packTar,
            trustAnyChecksum: trustAnyChecksum
        )
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "HF_TOKEN")
        env.removeValue(forKey: "CUDA_VISIBLE_DEVICES")
        env["PATH"] = bin.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["RENDER_START_COMFY"] = startComfyURL.path
        env["RENDER_ROOT"] = startComfyURL.deletingLastPathComponent().path
        env["RENDER_COMFY_ROOT"] = comfyRoot.path
        env["RENDER_SLIM_DIR"] = slimDir.path
        env["RENDER_OUTPUT_DIRECTORY"] = outputDir.path
        env["RENDER_RUNTIME_PACKS"] = runtimePacksURL.path
        env["RENDER_VENV_BIN"] = bin.path
        env["RENDER_PYTHON"] = bin.appendingPathComponent("render-python").path
        return Sandbox(
            comfyRoot: comfyRoot,
            slimComfy: slimDir.appendingPathComponent("ComfyUI"),
            outputDir: outputDir,
            curlLog: curlLog,
            comfyLog: comfyLog,
            policyLog: policyLog,
            environment: env
        )
    }

    private static func makeDummyPackArchive(in root: URL) throws -> URL {
        let packSrc = root.appendingPathComponent("pack-src/repo-rev")
        try FileManager.default.createDirectory(at: packSrc, withIntermediateDirectories: true)
        try Data("# stub runtime pack\n".utf8).write(to: packSrc.appendingPathComponent("__init__.py"))
        let tarURL = root.appendingPathComponent("pack.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", tarURL.path, "-C", root.appendingPathComponent("pack-src").path, "repo-rev"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
        return tarURL
    }

    private static func writeStubTools(
        in bin: URL,
        curlLog: URL,
        comfyLog: URL,
        policyLog: URL,
        payloadFile: URL,
        packTar: URL,
        trustAnyChecksum: Bool
    ) throws {
        let curl = """
        #!/bin/bash
        out=""
        url=""
        while (( $# > 0 )); do
            case "$1" in
                --output|-o) out="$2"; shift 2 ;;
                -H|--retry) shift 2 ;;
                http://*|https://*) url="$1"; shift ;;
                *) shift ;;
            esac
        done
        echo "$url" >> "\(curlLog.path)"
        if [[ -n "$out" ]]; then
            cp "\(payloadFile.path)" "$out"
        else
            cat "\(packTar.path)"
        fi
        """
        let sha = trustAnyChecksum ? """
        #!/bin/bash
        read -r expected path
        [[ ${#expected} -eq 64 && -f "$path" ]]
        """ : """
        #!/bin/bash
        exec /usr/bin/shasum -a 256 "$@"
        """
        let nvidia = """
        #!/bin/bash
        echo "GPU 0: NVIDIA GeForce RTX 5090 (UUID: GPU-test)"
        """
        let renderPython = """
        #!/bin/bash
        printf '%s\\n' "$*" > "\(comfyLog.path)"
        """
        let watchdogPython = """
        #!/bin/bash
        [[ "$1" == "-u" ]] && shift
        script="$1"; policy="$2"; workload="$3"
        [[ -f "$script" && -f "$(dirname "$script")/compute_policy.py" ]] || exit 91
        printf '%s' "$policy" > "\(policyLog.path)"
        exec /bin/bash -c "$workload"
        """
        let files: [(String, String)] = [
            ("curl", curl),
            ("sha256sum", sha),
            ("nvidia-smi", nvidia),
            ("render-python", renderPython),
            ("python3", watchdogPython),
        ]
        for (name, body) in files {
            let file = bin.appendingPathComponent(name)
            try body.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
    }

    private static func collectResult(status: Int32, sandbox: Sandbox) -> StartComfyRunResult {
        let urls = (try? String(contentsOf: sandbox.curlLog, encoding: .utf8))?
            .split(separator: "\n").map(String.init) ?? []
        let comfyArgs = (try? String(contentsOf: sandbox.comfyLog, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let policy = try? String(contentsOf: sandbox.policyLog, encoding: .utf8)
        return StartComfyRunResult(
            status: status,
            curlURLs: urls,
            comfyArgs: comfyArgs,
            watchdogPolicy: policy,
            comfyRoot: sandbox.comfyRoot,
            slimComfy: sandbox.slimComfy,
            outputDir: sandbox.outputDir
        )
    }
}
