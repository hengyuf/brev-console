// Brev Console — 一个小型 macOS 应用：切换 org、启动/停止实例、用终端(SSH)或 VS Code 打开。
// 直接调用 Brev REST API（每个 org 一个 API key），不依赖 `brev` CLI 的慢速路径。
// 构建：./build.sh   配置：~/.config/brev-console/config.json

import SwiftUI
import AppKit

// MARK: - Paths

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let configDir = home.appendingPathComponent(".config/brev-console", isDirectory: true)
    static let configFile = configDir.appendingPathComponent("config.json")
    static let sshConfig = configDir.appendingPathComponent("ssh_config")
    static let sshEntries = configDir.appendingPathComponent("ssh_entries.json")
    static let launchDir = configDir.appendingPathComponent("launch", isDirectory: true)
    static let brevPem = home.appendingPathComponent(".brev/brev.pem")
    static let cloudflared = home.appendingPathComponent(".brev/cloudflared")
    static let userSSHDir = home.appendingPathComponent(".ssh", isDirectory: true)
    static let userSSHConfig = userSSHDir.appendingPathComponent("config")

    static var brevCLI: String? {
        let candidates = ["/opt/homebrew/bin/brev", "/usr/local/bin/brev", home.appendingPathComponent("bin/brev").path]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var vscodeCLI: String? {
        let apps = ["/Applications/Visual Studio Code.app", home.appendingPathComponent("Applications/Visual Studio Code.app").path]
        return apps.map { $0 + "/Contents/Resources/app/bin/code" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// 与 brev CLI 相同的规则：小写、空白变 '-'、去掉 [^a-z0-9-]、去掉首尾 '-'
func simpleName(_ s: String) -> String {
    let lowered = s.lowercased().replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
    let cleaned = lowered.replacingOccurrences(of: "[^a-z0-9-]", with: "", options: .regularExpression)
    let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return trimmed.isEmpty ? "instance" : trimmed
}

func writePrivate(_ text: String, to url: URL, mode: Int = 0o600) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try text.data(using: .utf8)!.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

// MARK: - Language / 语言

enum AppLanguage: String, CaseIterable {
    case system, zh, en
}

enum L10n {
    static var current: AppLanguage = .system

    /// 系统首选语言（直接读全局域，避免被本应用的 AppleLanguages 覆盖值影响）
    static var systemIsChinese: Bool {
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let langs = (global?["AppleLanguages"] as? [String]) ?? Locale.preferredLanguages
        return langs.first?.hasPrefix("zh") ?? false
    }

    static var isEnglish: Bool {
        switch current {
        case .en: return true
        case .zh: return false
        case .system: return !systemIsChinese
        }
    }

    static var locale: Locale { Locale(identifier: isEnglish ? "en_US" : "zh_Hans_CN") }

    /// 让系统提供的菜单（文件/编辑/窗口…）也用同一种语言，重启应用后生效
    static func applyToSystemMenus() {
        if isDemoMode { return }
        switch current {
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .zh: UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
        case .en: UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
        }
    }
}

/// tr("中文", "English")：按当前语言取字符串
func tr(_ zh: String, _ en: String) -> String { L10n.isEnglish ? en : zh }

/// 演示模式（BREV_CONSOLE_DEMO=1）：假数据、不联网、不写任何配置文件。用于截图。
let isDemoMode = ProcessInfo.processInfo.environment["BREV_CONSOLE_DEMO"] != nil

// MARK: - Config

struct OrgConfig: Codable, Hashable, Identifiable {
    var name: String
    var api_key: String
    var id: String { name }
}

struct AppConfig: Codable {
    var orgs: [OrgConfig] = []
    var last_org: String? = nil
    var show_all: Bool? = nil
    var language: String? = nil
}

func loadConfig() -> AppConfig {
    guard let data = try? Data(contentsOf: Paths.configFile),
          let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else { return AppConfig() }
    return cfg
}

func saveConfig(_ cfg: AppConfig) {
    if isDemoMode { return }
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(cfg), let text = String(data: data, encoding: .utf8) {
        try? writePrivate(text, to: Paths.configFile)
    }
}

// MARK: - Brev API

enum APIError: LocalizedError {
    case http(Int, String)
    case other(String)
    var errorDescription: String? {
        switch self {
        case .http(let code, let msg):
            if code == 401 || code == 403 {
                return tr("API key 无效或已过期（HTTP \(code)）", "Invalid or expired API key (HTTP \(code))")
            }
            return tr("HTTP \(code)：\(msg)", "HTTP \(code): \(msg)")
        case .other(let msg): return msg
        }
    }
}

struct BrevAPI {
    static let base = "https://brevapi.us-west-2-prod.control-plane.brev.dev/"
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c)
    }()

    let key: String

    /// path 以 https:// 开头时直接用（dev-plane 的 Connect API 在另一个域名上）
    func call(_ method: String, _ path: String, body: Any? = nil) async throws -> Any {
        guard let url = URL(string: path.hasPrefix("https://") ? path : Self.base + path) else { throw APIError.other("bad url") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, resp) = try await Self.session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            var msg = String(data: data.prefix(400), encoding: .utf8) ?? ""
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let m = (obj["message"] as? String) ?? (obj["error"] as? String)
                    ?? ((obj["errors"] as? [[String: Any]])?.compactMap { $0["message"] as? String }.joined(separator: "; ")) {
                msg = m
            }
            throw APIError.http(code, msg)
        }
        if data.isEmpty { return NSNull() }
        return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    func organizations() async throws -> [[String: Any]] { try await call("GET", "api/organizations") as? [[String: Any]] ?? [] }
    func me() async throws -> [String: Any] { try await call("GET", "api/me") as? [String: Any] ?? [:] }
    func workspaces(orgID: String) async throws -> [[String: Any]] {
        try await call("GET", "api/organizations/\(orgID)/workspaces") as? [[String: Any]] ?? []
    }
    func start(_ id: String) async throws { _ = try await call("PUT", "api/workspaces/\(id)/start") }
    func stop(_ id: String) async throws { _ = try await call("PUT", "api/workspaces/\(id)/stop") }
    func delete(_ id: String) async throws { _ = try await call("DELETE", "api/workspaces/\(id)") }

    /// 和 `brev create` 发的请求体一致（VM 模式、默认模板/规格、Jupyter）
    func create(orgID: String, name: String, type: InstanceTypeOption, diskGiB: Int) async throws -> [String: Any] {
        let body: [String: Any] = [
            "name": name,
            "cloudCredId": type.cloudCredID,
            "workspaceClassId": "2x8",
            "workspaceTemplateId": "4nbb4lg2s",
            "description": "",
            "isStoppable": false,
            "primaryApplicationId": "",
            "applications": NSNull(),
            "startupScript": "", "gitRepo": "", "initBranch": "", "startupScriptPath": "", "dotBrevPath": "",
            "ideConfig": NSNull(), "repos": NSNull(), "execs": NSNull(),
            "reposV1": [String: Any](), "execsV1": [String: Any](),
            "instanceType": type.type,
            "diskStorage": "\(diskGiB)Gi",
            "baseImage": "",
            "vmOnlyMode": false,
            "vmBuild": ["forceJupyterInstall": true],
            "portMappings": [String: Any](),
            "files": NSNull(), "labels": NSNull(),
            "workspaceVersion": "v1",
            "launchJupyterOnStart": false,
        ]
        return try await call("POST", "api/organizations/\(orgID)/workspaces", body: body) as? [String: Any] ?? [:]
    }

    /// 这个 org 能开的机型（和 `brev search` 同一个接口）
    func instanceTypes(orgID: String) async throws -> [InstanceTypeOption] {
        let body: [String: Any] = [
            "organizationId": orgID,
            "options": ["includeUnavailable": false, "includePreemptible": false, "includeCpu": true,
                        "uniqueInstanceType": true, "skipAccessFilter": false],
        ]
        let res = try await call("POST", "https://api.brev.dev/devplaneapi.v1.InstanceService/ListOrganizationAvailableInstanceTypes", body: body)
        let items = (res as? [String: Any])?["items"] as? [[String: Any]] ?? []
        return items.compactMap(InstanceTypeOption.init(json:)).sorted { ($0.price, $0.type) < ($1.price, $1.type) }
    }
}

/// 可以创建的机型
struct InstanceTypeOption: Identifiable, Hashable {
    var type: String
    var gpuName: String      // "" = 纯 CPU
    var gpuCount: Int
    var gpuMemory: String
    var vcpu: Int
    var memory: String
    var price: Double
    var provider: String
    var cloudCredID: String
    var stoppable: Bool
    var deployTime: String
    var fixedDisk: String    // 自带固定大小的盘时非空（如 "1TiB"），否则磁盘大小可选
    var diskPricePerGBHr: Double
    var id: String { type }

    var isGPU: Bool { !gpuName.isEmpty }
    var gpuLabel: String { isGPU ? "\(gpuCount)× \(gpuName)" : "CPU" }
    var gpuSort: String { isGPU ? gpuName : "~" }  // 排序时 CPU 放最后
    var vcpuSort: Int { vcpu }

    init?(json j: [String: Any]) {
        func s(_ v: Any?) -> String { (v as? String) ?? (v as? NSNumber)?.stringValue ?? "" }
        type = s(j["type"])
        cloudCredID = s(j["cloudCredId"])
        guard !type.isEmpty, !cloudCredID.isEmpty, (j["isAvailable"] as? Bool) ?? true else { return nil }
        let g = (j["supportedGpus"] as? [[String: Any]])?.first
        gpuName = s(g?["name"])
        gpuCount = (g?["count"] as? NSNumber)?.intValue ?? 0
        gpuMemory = s(g?["memory"])
        vcpu = (j["vcpu"] as? NSNumber)?.intValue ?? 0
        memory = prettySize(s(j["memory"]))
        price = Double(s((j["basePrice"] as? [String: Any])?["amount"])) ?? 0
        provider = s(j["provider"])
        stoppable = (j["stoppable"] as? Bool) ?? false
        deployTime = s(j["estimatedDeployTime"])
        let st = (j["supportedStorage"] as? [[String: Any]])?.first
        let size = s(st?["size"])
        fixedDisk = (size.isEmpty || size == "0B") ? "" : size
        diskPricePerGBHr = Double(s((st?["pricePerGbHr"] as? [String: Any])?["amount"])) ?? 0
    }

    init(type: String, gpuName: String, gpuCount: Int, gpuMemory: String, vcpu: Int, memory: String, price: Double,
         provider: String, stoppable: Bool = true, deployTime: String = "7m0s", fixedDisk: String = "", diskPricePerGBHr: Double = 0.00014) {
        self.type = type; self.gpuName = gpuName; self.gpuCount = gpuCount; self.gpuMemory = gpuMemory
        self.vcpu = vcpu; self.memory = memory; self.price = price; self.provider = provider; self.cloudCredID = "demo"
        self.stoppable = stoppable; self.deployTime = deployTime; self.fixedDisk = fixedDisk; self.diskPricePerGBHr = diskPricePerGBHr
    }

    /// 每小时总价：机器 + 可选磁盘
    func hourly(diskGiB: Int) -> Double { price + (fixedDisk.isEmpty ? Double(diskGiB) * diskPricePerGBHr : 0) }
}

/// Brev 实例名：小写字母、数字、连字符，字母开头，不以连字符结尾
func validInstanceName(_ s: String) -> Bool {
    s.range(of: "^[a-z][a-z0-9-]{0,62}$", options: .regularExpression) != nil && !s.hasSuffix("-")
}

// MARK: - Model

enum Access: Int {
    case mine = 0, shared = 1, other = 2
    var label: String {
        switch self {
        case .mine: return tr("我的", "Mine")
        case .shared: return tr("共享", "Shared")
        case .other: return tr("他人", "Others")
        }
    }
}

enum LaunchKind: String {
    case terminal, vscode
    var label: String { self == .vscode ? "VS Code" : tr("终端", "Terminal") }
}

struct Instance: Identifiable, Hashable {
    var id: String
    var org: String
    var name: String
    var status: String
    var statusMessage: String
    var health: String
    var instanceType: String
    var gpu: String
    var price: Double?
    var access: Access
    var host: String
    var port: Int
    var user: String
    var proxyHost: String
    var keyAuthorized: Bool
    var envStatus: Int = -1   // environment.status（dev-plane 枚举值），调试用

    var isRunning: Bool { status == "RUNNING" }
    /// 和 `brev delete` 一样：部署中不能删（等 RUNNING 之后再删）
    var isSettingUp: Bool { status == "DEPLOYING" }
    var canDelete: Bool { !isSettingUp && status != "DELETING" }
    var isStopped: Bool { status == "STOPPED" }
    var isTransitional: Bool { !["RUNNING", "STOPPED", "FAILURE"].contains(status) }
    var homeDir: String { "/home/\(user)" }
    var canSSH: Bool { !proxyHost.isEmpty || (!host.isEmpty && host != "-") }

    // 排序用
    var statusRank: Int {
        switch status {
        case "RUNNING": return 0
        case "STOPPED": return 2
        case "FAILURE": return 3
        default: return 1
        }
    }
    var priceSort: Double { price ?? -1 }
    var accessSort: Int { access.rawValue }
}

private func str(_ v: Any?) -> String {
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return ""
}

/// "ssh-rsa AAAA... comment" -> "AAAA..."
func publicKeyBody(_ s: String) -> String {
    let parts = s.split(separator: " ")
    return parts.count >= 2 ? String(parts[1]) : s
}

func parseInstance(_ w: [String: Any], org: String, me: String, myKey: String) -> Instance {
    let info = w["instanceTypeInfo"] as? [String: Any]
    var gpu = "—"
    if let g = (info?["supported_gpus"] as? [[String: Any]])?.first {
        let count = (g["count"] as? NSNumber)?.intValue ?? 1
        let name = str(g["name"])
        gpu = name.isEmpty ? "GPU" : "\(count)× \(name)"
    }
    let price = Double(str((info?["base_price"] as? [String: Any])?["amount"]))

    let env = w["environment"] as? [String: Any]
    let sshAccess = (env?["ssh_access"] as? [[String: Any]] ?? []).map { str($0["user_id"]) }
    let additional = w["additionalUsers"] as? [String] ?? []
    let creator = str(w["createdByUserId"])
    let access: Access = creator == me ? .mine : ((additional.contains(me) || sshAccess.contains(me)) ? .shared : .other)

    var keyAuthorized = false
    if !myKey.isEmpty {
        for u in env?["sys_users"] as? [[String: Any]] ?? [] {
            for kp in u["key_pairs"] as? [[String: Any]] ?? [] where publicKeyBody(str(kp["public_key"])) == myKey {
                keyAuthorized = true
            }
        }
    }

    let portNum = (w["sshPort"] as? NSNumber)?.intValue ?? 0
    let user = str(w["sshUser"])
    return Instance(
        id: str(w["id"]), org: org, name: str(w["name"]),
        status: str(w["status"]).isEmpty ? "UNKNOWN" : str(w["status"]),
        statusMessage: str(w["statusMessage"]), health: str(w["healthStatus"]),
        instanceType: str(w["instanceType"]), gpu: gpu, price: price, access: access,
        host: str(w["dns"]), port: portNum == 0 ? 22 : portNum, user: user.isEmpty ? "ubuntu" : user,
        proxyHost: str(w["sshProxyHostname"]), keyAuthorized: keyAuthorized,
        envStatus: (env?["status"] as? NSNumber)?.intValue ?? -1)
}

/// 调试用：BREV_CONSOLE_DEBUG_LOG=/path 时把状态栏消息等追加写到这个文件
func debugLog(_ s: String) {
    guard let path = ProcessInfo.processInfo.environment["BREV_CONSOLE_DEBUG_LOG"] else { return }
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - Demo data（全部是虚构的，仅用于截图 / 试用界面）

enum Demo {
    static let orgNames = ["acme-research", "vision-lab", "llm-infra"]

    static func config() -> AppConfig {
        AppConfig(orgs: orgNames.map { OrgConfig(name: $0, api_key: "demo") }, last_org: orgNames[0], show_all: false, language: nil)
    }

    static let instanceTypes: [InstanceTypeOption] = [
        .init(type: "n2d-highcpu-2", gpuName: "", gpuCount: 0, gpuMemory: "", vcpu: 2, memory: "2 GiB", price: 0.05, provider: "gcp"),
        .init(type: "n2d-standard-8", gpuName: "", gpuCount: 0, gpuMemory: "", vcpu: 8, memory: "32 GiB", price: 0.27, provider: "gcp"),
        .init(type: "m8g.4xlarge", gpuName: "", gpuCount: 0, gpuMemory: "", vcpu: 16, memory: "64 GiB", price: 0.72, provider: "aws"),
        .init(type: "g4dn.xlarge", gpuName: "T4", gpuCount: 1, gpuMemory: "16GiB", vcpu: 4, memory: "16 GiB", price: 0.53, provider: "aws"),
        .init(type: "g2-standard-8:nvidia-l4:1", gpuName: "L4", gpuCount: 1, gpuMemory: "24GiB", vcpu: 8, memory: "32 GiB", price: 0.85, provider: "gcp"),
        .init(type: "gpu_1x_a10", gpuName: "A10", gpuCount: 1, gpuMemory: "24GiB", vcpu: 30, memory: "200 GiB", price: 0.90, provider: "lambda-labs", stoppable: false, deployTime: "10m0s", fixedDisk: "1.4TiB"),
        .init(type: "g6e.xlarge", gpuName: "L40S", gpuCount: 1, gpuMemory: "48GiB", vcpu: 4, memory: "32 GiB", price: 1.86, provider: "aws"),
        .init(type: "a100-80gb.1x", gpuName: "A100", gpuCount: 1, gpuMemory: "80GiB", vcpu: 12, memory: "85 GiB", price: 1.98, provider: "gcp"),
        .init(type: "a100-80gb.2x", gpuName: "A100", gpuCount: 2, gpuMemory: "80GiB", vcpu: 24, memory: "170 GiB", price: 3.96, provider: "gcp"),
        .init(type: "gpu_1x_h100_pcie", gpuName: "H100", gpuCount: 1, gpuMemory: "80GiB", vcpu: 26, memory: "200 GiB", price: 4.55, provider: "lambda-labs", stoppable: false, deployTime: "10m0s", fixedDisk: "1TiB"),
        .init(type: "gpu-h100-sxm.1gpu-16vcpu-200gb", gpuName: "H100", gpuCount: 1, gpuMemory: "80GiB", vcpu: 16, memory: "200 GiB", price: 5.40, provider: "nebius"),
        .init(type: "gpu-h200-sxm.1gpu-16vcpu-200gb", gpuName: "H200", gpuCount: 1, gpuMemory: "141GiB", vcpu: 16, memory: "200 GiB", price: 5.40, provider: "nebius"),
        .init(type: "gpu-h100-sxm.8gpu-128vcpu-1600gb", gpuName: "H100", gpuCount: 8, gpuMemory: "80GiB", vcpu: 128, memory: "1600 GiB", price: 43.20, provider: "nebius", fixedDisk: "1000GiB"),
    ]

    private static func make(_ org: String, _ id: String, _ name: String, _ status: String, _ gpu: String,
                             _ type: String, _ price: Double, _ access: Access, health: String = "HEALTHY") -> Instance {
        Instance(id: id, org: org, name: name, status: status, statusMessage: "", health: health, instanceType: type,
                 gpu: gpu, price: price, access: access, host: "demo.invalid", port: 22, user: "ubuntu",
                 proxyHost: "", keyAuthorized: true)
    }

    static func instances(_ org: String) -> [Instance] {
        switch org {
        case "acme-research":
            return [
                make(org, "k3v9x2mpa", "llama-sft-8xh100", "RUNNING", "8× H100", "gpu-h100-sxm.8gpu-128vcpu-1600gb", 43.20, .mine),
                make(org, "p7q2w8zrt", "eval-harness", "RUNNING", "1× A100", "a100-80gb.1x", 1.98, .mine),
                make(org, "d4n6b1yhs", "rl-rollouts", "STARTING", "2× A100", "a100-80gb.2x", 3.96, .mine),
                make(org, "m2c8f5tlq", "data-prep", "RUNNING", "—", "n2d-standard-16", 0.54, .shared),
                make(org, "w9e3r7ukj", "notebook-dev", "STOPPED", "1× L4", "g2-standard-16:nvidia-l4:1", 0.85, .mine),
                make(org, "a6s1g4hvo", "ablation-sweep", "STOPPED", "4× A100", "a100-80gb.4x", 7.92, .shared),
                make(org, "z5x0c2nbi", "teammate-sandbox", "RUNNING", "1× H200", "gpu-h200-sxm.1gpu-16vcpu-200gb", 5.40, .other),
            ]
        case "vision-lab":
            return [
                make(org, "q1w2e3r4t", "diffusion-ft", "RUNNING", "4× H100", "gpu-h100-sxm.4gpu-64vcpu-800gb", 21.60, .mine),
                make(org, "y5u6i7o8p", "label-tool", "STOPPED", "—", "n2d-highmem-8", 0.45, .mine),
            ]
        default:
            return [
                make(org, "f9g8h7j6k", "inference-gw", "RUNNING", "2× L40S", "g6e.12xlarge", 10.49, .mine),
                make(org, "l5z4x3c2v", "kv-cache-bench", "RUNNING", "1× H100", "gpu-h100-sxm.1gpu-16vcpu-200gb", 5.40, .shared),
                make(org, "b1n2m3a4s", "ci-runner", "STOPPED", "—", "c3-highmem-4", 0.34, .mine),
            ]
        }
    }
}

// MARK: - SSH config entries (~/.config/brev-console/ssh_config, Include'd from ~/.ssh/config)

struct SSHEntry: Codable {
    var alias: String
    var id: String
    var org: String
    var name: String
    var host: String
    var port: Int
    var user: String
    var proxy: String
}

@MainActor
final class SSHEntries {
    static let shared = SSHEntries()
    private(set) var entries: [SSHEntry] = []

    init() {
        if let d = try? Data(contentsOf: Paths.sshEntries), let e = try? JSONDecoder().decode([SSHEntry].self, from: d) {
            entries = e
        }
    }

    func alias(for id: String) -> String? { entries.first { $0.id == id }?.alias }

    /// 写入/更新该实例的 Host 条目，返回 ssh 别名
    @discardableResult
    func upsert(_ inst: Instance) throws -> String {
        let base = simpleName(inst.name)
        var alias = base
        if let i = entries.firstIndex(where: { $0.id == inst.id }) {
            alias = entries[i].alias
            entries.remove(at: i)
        } else if let i = entries.firstIndex(where: { $0.alias == base }) {
            if entries[i].org == inst.org {
                entries.remove(at: i) // 同 org 同名 = 旧实例已被替换
            } else {
                alias = base + "-" + simpleName(inst.org)
                entries.removeAll { $0.alias == alias }
            }
        }
        entries.append(SSHEntry(alias: alias, id: inst.id, org: inst.org, name: inst.name, host: inst.host,
                                port: inst.port, user: inst.user, proxy: inst.proxyHost))
        try save()
        try ensureInclude()
        return alias
    }

    /// 刷新时调用：已有条目的 host/port 变了就更新（重启后端口可能变化）
    func syncExisting(_ list: [Instance]) {
        var changed = false
        for inst in list where inst.isRunning {
            guard let i = entries.firstIndex(where: { $0.id == inst.id }) else { continue }
            let e = entries[i]
            if e.host != inst.host || e.port != inst.port || e.user != inst.user || e.proxy != inst.proxyHost {
                entries[i].host = inst.host; entries[i].port = inst.port
                entries[i].user = inst.user; entries[i].proxy = inst.proxyHost
                changed = true
            }
        }
        if changed { try? save() }
    }

    /// 实例被删除后去掉它的 Host 条目
    func remove(ids: Set<String>) {
        let before = entries.count
        entries.removeAll { ids.contains($0.id) }
        if entries.count != before { try? save() }
    }

    private func save() throws {
        if isDemoMode { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writePrivate(String(data: try enc.encode(entries), encoding: .utf8)!, to: Paths.sshEntries)

        var out = "# Generated by Brev Console. Rewritten on every change; do not edit.\n"
        out += "# Included at the top of ~/.ssh/config, so these entries win over same-named ones in ~/.brev/ssh_config.\n\n"
        for e in entries.sorted(by: { $0.alias < $1.alias }) {
            out += "# org=\(e.org) name=\(e.name) id=\(e.id)\n"
            out += "Host \(e.alias)\n"
            if e.proxy.isEmpty {
                out += "  HostName \(e.host)\n  Port \(e.port)\n"
            } else {
                out += "  ProxyCommand \"\(Paths.cloudflared.path)\" access ssh --hostname \(e.proxy)\n"
            }
            out += """
              User \(e.user)
              IdentityFile "\(Paths.brevPem.path)"
              IdentitiesOnly yes
              IdentityAgent none
              AddKeysToAgent no
              ForwardAgent yes
              ControlMaster no
              ControlPath none
              RequestTTY auto
              StrictHostKeyChecking no
              UserKnownHostsFile /dev/null
              LogLevel ERROR
              ConnectTimeout 20
              ServerAliveInterval 30
              ServerAliveCountMax 6


            """
        }
        try writePrivate(out, to: Paths.sshConfig)
    }

    /// 确保 ~/.ssh/config 第一行 Include 我们的文件（首次修改前备份）
    func ensureInclude() throws {
        if isDemoMode { return }
        let fm = FileManager.default
        let line = "Include \"\(Paths.sshConfig.path)\""
        let existing = (try? String(contentsOf: Paths.userSSHConfig, encoding: .utf8)) ?? ""
        if existing.contains(Paths.sshConfig.path) { return }
        try fm.createDirectory(at: Paths.userSSHDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: Paths.userSSHConfig.path) {
            let backup = Paths.userSSHDir.appendingPathComponent("config.before-brev-console")
            if !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: Paths.userSSHConfig, to: backup) }
        }
        let header = "# Added by Brev Console\n\(line)\n\n"
        try writePrivate(header + existing, to: Paths.userSSHConfig, mode: 0o600)
    }
}

// MARK: - Launching

enum Launcher {
    /// 写一个一次性 .command 脚本并用 Terminal.app 打开（无需“自动化”权限）
    static func terminal(title: String, script: String) throws {
        let file = Paths.launchDir.appendingPathComponent("open-\(UUID().uuidString.prefix(8)).command")
        let body = """
        #!/bin/zsh
        rm -f -- "$0"
        printf '\\033]0;%s\\007' \(shq(title))
        \(script)

        """
        try writePrivate(body, to: file, mode: 0o700)
        try run("/usr/bin/open", ["-a", "Terminal", file.path])
    }

    static func vscode(alias: String, path: String) throws {
        if let cli = Paths.vscodeCLI {
            try run(cli, ["--new-window", "--remote", "ssh-remote+\(alias)", path])
        } else if let url = URL(string: "vscode://vscode-remote/ssh-remote+\(alias)\(path)?windowId=_blank") {
            NSWorkspace.shared.open(url)
        }
    }

    static func run(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    /// 运行并等待结果（带超时），不阻塞主线程
    static func capture(_ path: String, _ args: [String], env: [String: String] = [:], timeout: TimeInterval) async -> (Int32, String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            var environment = ProcessInfo.processInfo.environment
            env.forEach { environment[$0.key] = $0.value }
            p.environment = environment
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            p.standardInput = FileHandle.nullDevice
            p.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                cont.resume(returning: (proc.terminationStatus, String(data: data, encoding: .utf8) ?? ""))
            }
            do { try p.run() } catch {
                cont.resume(returning: (-1, error.localizedDescription))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if p.isRunning { p.terminate() }
            }
        }
    }
}

// MARK: - Store

struct OrgMeta { var orgID: String; var me: String; var myKey: String }
struct PendingAction {
    var target: String   // RUNNING / STOPPED / DELETED
    var since: Date
    var label: String {
        switch target {
        case "RUNNING": return tr("启动中…", "Starting…")
        case "DELETED": return tr("删除中…", "Deleting…")
        default: return tr("停止中…", "Stopping…")
        }
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var config: AppConfig
    @Published var selectedOrg: String? {
        didSet {
            guard selectedOrg != oldValue else { return }
            config.last_org = selectedOrg
            saveConfig(config)
            if let o = selectedOrg, instancesByOrg[o] == nil || (lastRefresh[o].map { Date().timeIntervalSince($0) > 15 } ?? true) {
                refreshNow(o)
            }
        }
    }
    @Published var showAll: Bool { didSet { config.show_all = showAll; saveConfig(config) } }
    @Published var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            L10n.current = language
            L10n.applyToSystemMenus()
            config.language = language.rawValue
            saveConfig(config)
            note(tr("界面已切换为中文（菜单栏重启应用后生效）", "Switched to English (menu bar updates after relaunch)"))
        }
    }
    @Published var instancesByOrg: [String: [Instance]] = [:]
    @Published var loadingOrgs: Set<String> = []
    @Published var errorByOrg: [String: String] = [:]
    @Published var lastRefresh: [String: Date] = [:]
    @Published var pendingAction: [String: PendingAction] = [:]
    @Published var pendingOpen: [String: LaunchKind] = [:]
    @Published var message = ""
    @Published var showNewInstance = false
    /// 正在删除的实例：id -> (org, 名称)。从列表里消失 = 删除完成
    private var deleting: [String: (org: String, name: String)] = [:]
    private var typesCache: [String: (at: Date, list: [InstanceTypeOption])] = [:]

    private var meta: [String: OrgMeta] = [:]
    private var probing: Set<String> = []
    private var timer: Timer?

    init() {
        let cfg = isDemoMode ? Demo.config() : loadConfig()
        config = cfg
        showAll = cfg.show_all ?? false
        let envLang = ProcessInfo.processInfo.environment["BREV_CONSOLE_LANG"].flatMap { AppLanguage(rawValue: $0) }
        let lang = envLang ?? AppLanguage(rawValue: cfg.language ?? "") ?? .system
        language = lang
        L10n.current = lang
        L10n.applyToSystemMenus()
        if let last = cfg.last_org, cfg.orgs.contains(where: { $0.name == last }) {
            selectedOrg = last
        } else {
            selectedOrg = cfg.orgs.first?.name
        }
        if isDemoMode {
            for org in cfg.orgs {
                instancesByOrg[org.name] = Demo.instances(org.name)
                lastRefresh[org.name] = Date()
            }
            note(tr("已用 VS Code 打开 eval-harness", "Opened eval-harness in VS Code"))
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        for org in cfg.orgs { Task { await refresh(org) } }
        // 调试用：BREV_CONSOLE_TEST_TOGGLE_ALL=次数  数据加载后反复切换「我的/全部」
        if let n = ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_TOGGLE_ALL"].flatMap(Int.init) {
            Task { @MainActor in
                while selectedOrg.flatMap({ instancesByOrg[$0] }) == nil { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .seconds(1))
                func table(_ v: NSView?) -> NSTableView? {
                    guard let v else { return nil }
                    if let t = v as? NSTableView, t.numberOfColumns > 1 { return t }
                    for c in v.subviews { if let t = table(c) { return t } }
                    return nil
                }
                let scroll = ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_SCROLL"] != nil
                for i in 1...n {
                    if ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_ANIMATE"] != nil {
                        withAnimation { showAll.toggle() }
                    } else {
                        showAll.toggle()
                    }
                    debugLog("toggle \(i): showAll=\(showAll) rows=\(instances(selectedOrg).filter { showAll || $0.access != .other }.count)")
                    try? await Task.sleep(for: .milliseconds(800))
                    if scroll, showAll, let t = table(NSApp.windows.first(where: { $0.isVisible })?.contentView) {
                        t.scrollRowToVisible(max(0, t.numberOfRows - 1))
                        debugLog("  scrolled to row \(t.numberOfRows - 1), selected=\(t.selectedRowIndexes.map { $0 })")
                    }
                    try? await Task.sleep(for: .milliseconds(800))
                }
                let stay = Int(ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_STAY"] ?? "") ?? 0
                if stay > 0 {
                    if !showAll { showAll = true }
                    debugLog("staying in All for \(stay)s")
                    try? await Task.sleep(for: .seconds(stay))
                }
                debugLog("toggle test finished without crashing")
            }
        }
    }

    // MARK: helpers

    func orgConfig(_ name: String) -> OrgConfig? { config.orgs.first { $0.name == name } }
    func instances(_ org: String?) -> [Instance] { org.flatMap { instancesByOrg[$0] } ?? [] }

    func displayStatus(_ inst: Instance) -> String {
        if let p = pendingAction[inst.id], inst.status != p.target { return p.label }
        if let k = pendingOpen[inst.id] {
            return inst.isRunning ? tr("等待 SSH…", "Waiting for SSH…") : tr("\(inst.status) → 打开\(k.label)", "\(inst.status) → \(k.label)")
        }
        if inst.isRunning && inst.health == "UNHEALTHY" { return "RUNNING ⚠︎" }
        return inst.status
    }

    func note(_ s: String) {
        // 和状态栏里「更新于」同一种时间格式
        message = "\(Date().formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: L10n.locale)))  \(s)"
        debugLog("note: \(s)")
    }

    // MARK: refresh loop

    private func tick() {
        let now = Date()
        for org in config.orgs {
            let list = instancesByOrg[org.name] ?? []
            let busy = list.contains { $0.isTransitional || pendingAction[$0.id] != nil || pendingOpen[$0.id] != nil }
            let interval: TimeInterval = busy ? 5 : (org.name == selectedOrg ? 20 : 120)
            if let last = lastRefresh[org.name], now.timeIntervalSince(last) < interval { continue }
            Task { await refresh(org) }
        }
    }

    func refreshNow(_ orgName: String? = nil) {
        guard let name = orgName ?? selectedOrg, let org = orgConfig(name) else { return }
        Task { await refresh(org) }
    }

    func refresh(_ org: OrgConfig) async {
        guard !isDemoMode, !loadingOrgs.contains(org.name) else { return }
        loadingOrgs.insert(org.name)
        defer { loadingOrgs.remove(org.name) }
        let api = BrevAPI(key: org.api_key)
        do {
            if meta[org.name] == nil {
                let orgs = try await api.organizations()
                guard let oid = orgs.first?["id"] as? String else {
                    throw APIError.other(tr("这个 API key 看不到任何 org", "This API key can't see any org"))
                }
                let me = try await api.me()
                meta[org.name] = OrgMeta(orgID: oid, me: str(me["id"]), myKey: publicKeyBody(str(me["publicKey"])))
            }
            guard let m = meta[org.name], orgConfig(org.name) != nil else { return }
            let raw = try await api.workspaces(orgID: m.orgID)
            let list = raw.map { parseInstance($0, org: org.name, me: m.me, myKey: m.myKey) }
            if instancesByOrg[org.name] != list { instancesByOrg[org.name] = list }  // 没变化就不触发表格更新
            if errorByOrg[org.name] != nil { errorByOrg[org.name] = nil }
            lastRefresh[org.name] = Date()
            finishDeletes(org.name, list)
            reconcile(list)
            runTestHook(org.name, list)
            runLiveTestHooks(org.name, list)
        } catch {
            errorByOrg[org.name] = error.localizedDescription
            lastRefresh[org.name] = Date()
        }
    }

    /// 删除请求发出后，实例从列表里消失才算删完
    private func finishDeletes(_ org: String, _ list: [Instance]) {
        let present = Set(list.map(\.id))
        let done = deleting.filter { $0.value.org == org && !present.contains($0.key) }
        guard !done.isEmpty else { return }
        for (id, d) in done {
            deleting[id] = nil
            pendingAction[id] = nil
            pendingOpen[id] = nil
            note(tr("\(d.name) 已删除", "\(d.name) has been deleted"))
        }
        SSHEntries.shared.remove(ids: Set(done.keys))
    }

    private func reconcile(_ list: [Instance]) {
        SSHEntries.shared.syncExisting(list)
        for inst in list {
            if let p = pendingAction[inst.id], p.target != "DELETED" {
                if inst.status == p.target || inst.status == "FAILURE" || Date().timeIntervalSince(p.since) > 1800 {
                    pendingAction[inst.id] = nil
                    if inst.status == p.target {
                        note(p.target == "RUNNING" ? tr("\(inst.name) 已启动", "\(inst.name) is running")
                                                   : tr("\(inst.name) 已停止", "\(inst.name) has stopped"))
                    }
                    if inst.status == "FAILURE" {
                        note(tr("\(inst.name) 状态 FAILURE：\(inst.statusMessage)", "\(inst.name) FAILED: \(inst.statusMessage)"))
                    }
                }
            }
            if let kind = pendingOpen[inst.id] {
                if inst.status == "FAILURE" || inst.status == "DELETING" || inst.isStopped && pendingAction[inst.id] == nil {
                    pendingOpen[inst.id] = nil
                } else if inst.isRunning && !probing.contains(inst.id) {
                    probeThenOpen(inst, kind)
                }
            }
        }
    }

    /// 实例刚变成 RUNNING 时 sshd 可能还没起来：探测成功后再打开
    private func probeThenOpen(_ inst: Instance, _ kind: LaunchKind) {
        probing.insert(inst.id)
        Task {
            defer { probing.remove(inst.id) }
            guard let alias = try? SSHEntries.shared.upsert(inst) else { return }
            let (code, _) = await Launcher.capture("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", alias, "true"], timeout: 20)
            if code == 0, pendingOpen[inst.id] != nil {
                pendingOpen[inst.id] = nil
                self.openInstance(inst, kind)
            }
        }
    }

    /// 调试用：BREV_CONSOLE_TEST_OPEN="org/实例名/terminal|vscode|sshconfig"
    private var testHookDone = false
    private func runTestHook(_ org: String, _ list: [Instance]) {
        guard !testHookDone, let spec = ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_OPEN"] else { return }
        let parts = spec.split(separator: "/").map(String.init)
        guard parts.count == 3, parts[0] == org, let inst = list.first(where: { $0.name == parts[1] }) else { return }
        testHookDone = true
        switch parts[2] {
        case "terminal": openInstance(inst, .terminal)
        case "vscode": openInstance(inst, .vscode)
        default: _ = try? SSHEntries.shared.upsert(inst); note("ssh entry written")
        }
    }

    /// 端到端测试用（会真的创建/删除实例并产生费用）：
    ///   BREV_CONSOLE_TEST_CREATE="org|名称|机型|磁盘GiB"  首次刷新该 org 后创建
    ///   BREV_CONSOLE_TEST_DELETE="org|名称"  该实例（必须是自己的）RUNNING 后：写 SSH 条目、探测 SSH，然后删除
    ///   BREV_CONSOLE_WATCH="名称"  每次刷新把它的状态写进 BREV_CONSOLE_DEBUG_LOG
    private var testCreateDone = false
    private var testDeleteDone = false
    private func runLiveTestHooks(_ org: String, _ list: [Instance]) {
        let env = ProcessInfo.processInfo.environment
        if let w = env["BREV_CONSOLE_WATCH"] {
            for i in list where i.name == w {
                debugLog("watch \(i.name) id=\(i.id) status=\(i.status) env=\(i.envStatus) health=\(i.health) host=\(i.host):\(i.port) proxy=\(i.proxyHost) msg=\(i.statusMessage)")
            }
        }
        if !testCreateDone, let p = env["BREV_CONSOLE_TEST_CREATE"]?.split(separator: "|").map(String.init), p.count == 4, p[0] == org {
            testCreateDone = true
            if list.contains(where: { $0.name == p[1] }) {
                note("test: \(p[1]) already exists; not creating")
            } else {
                Task {
                    do {
                        let types = try await instanceTypes(org)
                        guard let t = types.first(where: { $0.type == p[2] }) else { note("test: type \(p[2]) not found"); return }
                        debugLog("test: creating \(p[1]) as \(t.type) \(t.gpuLabel) $\(t.price)/hr disk \(p[3])GiB")
                        try await create(org: org, name: p[1], type: t, diskGiB: Int(p[3]) ?? 120, openWhenReady: nil)
                    } catch {
                        note("test: create failed: \(error.localizedDescription)")
                    }
                }
            }
        }
        if !testDeleteDone, let p = env["BREV_CONSOLE_TEST_DELETE"]?.split(separator: "|").map(String.init), p.count == 2, p[0] == org,
           let inst = list.first(where: { $0.name == p[1] && $0.access == .mine }), inst.isRunning {
            testDeleteDone = true
            Task {
                if let alias = try? SSHEntries.shared.upsert(inst) {
                    var ok = false
                    for attempt in 1...12 {
                        let (code, out) = await Launcher.capture("/usr/bin/ssh", ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", alias,
                                                                                  "hostname; nproc; df -h / | tail -1"], timeout: 30)
                        debugLog("test: ssh \(alias) attempt \(attempt) exit=\(code) out=\(out.replacingOccurrences(of: "\n", with: " | "))")
                        if code == 0 { ok = true; break }
                        try? await Task.sleep(for: .seconds(15))
                    }
                    debugLog("test: ssh \(ok ? "OK" : "FAILED")")
                }
                let current = instances(org).first { $0.id == inst.id } ?? inst
                debugLog("test: deleting \(current.name) (status \(current.status))")
                await delete([current])
            }
        }
    }

    // MARK: actions

    func start(_ list: [Instance]) async {
        if isDemoMode { note(tr("演示模式：不会真的启动", "Demo mode: nothing is started")); return }
        for inst in list {
            guard let org = orgConfig(inst.org) else { continue }
            do {
                try await BrevAPI(key: org.api_key).start(inst.id)
                pendingAction[inst.id] = PendingAction(target: "RUNNING", since: Date())
                note(tr("已请求启动 \(inst.name)", "Requested start of \(inst.name)"))
            } catch {
                note(tr("启动 \(inst.name) 失败：\(error.localizedDescription)", "Failed to start \(inst.name): \(error.localizedDescription)"))
                pendingOpen[inst.id] = nil
            }
        }
        refreshNow(list.first?.org)
    }

    func stop(_ list: [Instance]) async {
        if isDemoMode { note(tr("演示模式：不会真的停止", "Demo mode: nothing is stopped")); return }
        for inst in list {
            guard let org = orgConfig(inst.org) else { continue }
            do {
                try await BrevAPI(key: org.api_key).stop(inst.id)
                pendingAction[inst.id] = PendingAction(target: "STOPPED", since: Date())
                pendingOpen[inst.id] = nil
                note(tr("已请求停止 \(inst.name)", "Requested stop of \(inst.name)"))
            } catch {
                note(tr("停止 \(inst.name) 失败：\(error.localizedDescription)", "Failed to stop \(inst.name): \(error.localizedDescription)"))
            }
        }
        refreshNow(list.first?.org)
    }

    /// 删除实例（不可恢复：磁盘一起删）
    func delete(_ list: [Instance]) async {
        if isDemoMode { note(tr("演示模式：不会真的删除", "Demo mode: nothing is deleted")); return }
        for inst in list {
            guard let org = orgConfig(inst.org) else { continue }
            if !inst.canDelete {
                note(inst.isSettingUp ? tr("\(inst.name) 还在部署，等它 RUNNING 之后才能删除", "\(inst.name) is still deploying; it can be deleted once it's running")
                                      : tr("\(inst.name) 已经在删除了", "\(inst.name) is already being deleted"))
                continue
            }
            do {
                try await BrevAPI(key: org.api_key).delete(inst.id)
                deleting[inst.id] = (inst.org, inst.name)
                pendingAction[inst.id] = PendingAction(target: "DELETED", since: Date())
                pendingOpen[inst.id] = nil
                note(tr("已请求删除 \(inst.name)", "Requested deletion of \(inst.name)"))
            } catch {
                note(tr("删除 \(inst.name) 失败：\(error.localizedDescription)", "Failed to delete \(inst.name): \(error.localizedDescription)"))
            }
        }
        refreshNow(list.first?.org)
    }

    private func orgMeta(_ org: OrgConfig) async throws -> OrgMeta {
        if let m = meta[org.name] { return m }
        await refresh(org)
        if let m = meta[org.name] { return m }
        throw APIError.other(errorByOrg[org.name] ?? tr("无法读取 org 信息", "Couldn't load the org"))
    }

    /// 这个 org 能开的机型（缓存 10 分钟）
    func instanceTypes(_ orgName: String, force: Bool = false) async throws -> [InstanceTypeOption] {
        if isDemoMode { return Demo.instanceTypes }
        if !force, let c = typesCache[orgName], Date().timeIntervalSince(c.at) < 600 { return c.list }
        guard let org = orgConfig(orgName) else { return [] }
        let m = try await orgMeta(org)
        let list = try await BrevAPI(key: org.api_key).instanceTypes(orgID: m.orgID)
        typesCache[orgName] = (Date(), list)
        return list
    }

    /// 创建实例；openWhenReady 非空时，实例就绪（SSH 可连）后自动打开
    func create(org orgName: String, name: String, type: InstanceTypeOption, diskGiB: Int, openWhenReady: LaunchKind?) async throws {
        if isDemoMode { note(tr("演示模式：不会真的创建", "Demo mode: nothing is created")); return }
        guard let org = orgConfig(orgName) else { return }
        let m = try await orgMeta(org)
        let w = try await BrevAPI(key: org.api_key).create(orgID: m.orgID, name: name, type: type, diskGiB: diskGiB)
        let inst = parseInstance(w, org: orgName, me: m.me, myKey: m.myKey)
        if !inst.id.isEmpty {
            // 立刻显示在列表里，不用等下一次刷新
            if !(instancesByOrg[orgName] ?? []).contains(where: { $0.id == inst.id }) {
                instancesByOrg[orgName, default: []].append(inst)
            }
            if let k = openWhenReady { pendingOpen[inst.id] = k }
        }
        note(openWhenReady == nil
             ? tr("已创建 \(name)（\(type.gpuLabel)），部署\(prettyDuration(type.deployTime))", "Created \(name) (\(type.gpuLabel)); deploying takes \(prettyDuration(type.deployTime))")
             : tr("已创建 \(name)，就绪后会用\(openWhenReady!.label)打开", "Created \(name); it will open in \(openWhenReady!.label) once it's ready"))
        refreshNow(orgName)
    }

    func startThenOpen(_ inst: Instance, _ kind: LaunchKind) async {
        pendingOpen[inst.id] = kind
        if inst.isStopped { await start([inst]) }
        if pendingOpen[inst.id] != nil {
            note(tr("\(inst.name) 就绪后会自动用\(kind.label)打开", "\(inst.name) will open in \(kind.label) once it's ready"))
        }
    }

    func openInstance(_ inst: Instance, _ kind: LaunchKind, viaCLI: Bool = false) {
        if isDemoMode { note(tr("演示模式：不会真的打开", "Demo mode: nothing is opened")); return }
        guard let org = orgConfig(inst.org) else { return }
        if viaCLI || !inst.canSSH || (inst.access == .other && !inst.keyAuthorized) {
            openViaCLI(inst, org, kind)
            return
        }
        do {
            let alias = try SSHEntries.shared.upsert(inst)
            switch kind {
            case .terminal: try Launcher.terminal(title: "\(inst.name) · \(inst.org)", script: "exec /usr/bin/ssh \(alias)")
            case .vscode: try Launcher.vscode(alias: alias, path: inst.homeDir)
            }
            note(tr("用\(kind.label)打开 \(inst.name)（ssh \(alias)）", "Opened \(inst.name) in \(kind.label) (ssh \(alias))"))
        } catch {
            note(tr("打开失败：\(error.localizedDescription)", "Open failed: \(error.localizedDescription)"))
        }
    }

    /// 备用：通过 brev CLI 打开（用该 org 的 API key，不改动 CLI 的当前 org）
    func openViaCLI(_ inst: Instance, _ org: OrgConfig, _ kind: LaunchKind) {
        guard let brev = Paths.brevCLI else { note(tr("找不到 brev CLI", "brev CLI not found")); return }
        var script = "export BREV_API_KEY=\(shq(org.api_key))\n"
        if let code = Paths.vscodeCLI { script += "export PATH=\"$PATH:\((code as NSString).deletingLastPathComponent)\"\n" }
        script += kind == .vscode ? "\(shq(brev)) open \(inst.id) code\n" : "\(shq(brev)) shell \(inst.id)\n"
        do {
            try Launcher.terminal(title: "brev · \(inst.name)", script: script)
            note(tr("已通过 brev CLI 打开 \(inst.name)", "Opened \(inst.name) via brev CLI"))
        } catch { note(tr("打开失败：\(error.localizedDescription)", "Open failed: \(error.localizedDescription)")) }
    }

    func copySSHCommand(_ inst: Instance) {
        guard let alias = try? SSHEntries.shared.upsert(inst) else { return }
        copy("ssh \(alias)")
    }

    func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        note(tr("已复制：\(s)", "Copied: \(s)"))
    }

    // MARK: org management

    func addOrg(key: String) async throws -> String {
        let api = BrevAPI(key: key)
        let orgs = try await api.organizations()
        guard let name = orgs.first?["name"] as? String else {
            throw APIError.other(tr("这个 API key 看不到任何 org", "This API key can't see any org"))
        }
        if let i = config.orgs.firstIndex(where: { $0.name == name }) {
            config.orgs[i].api_key = key
        } else {
            config.orgs.append(OrgConfig(name: name, api_key: key))
        }
        meta[name] = nil
        saveConfig(config)
        selectedOrg = name
        refreshNow(name)
        return name
    }

    func removeOrg(_ name: String) {
        config.orgs.removeAll { $0.name == name }
        instancesByOrg[name] = nil
        errorByOrg[name] = nil
        meta[name] = nil
        if selectedOrg == name { selectedOrg = config.orgs.first?.name }
        saveConfig(config)
    }

    func moveOrg(from: IndexSet, to: Int) {
        config.orgs.move(fromOffsets: from, toOffset: to)
        saveConfig(config)
    }

    func setCLIActive(_ name: String) {
        if isDemoMode { return }
        guard let brev = Paths.brevCLI else { note(tr("找不到 brev CLI", "brev CLI not found")); return }
        note(tr("正在执行 brev set \(name)…", "Running brev set \(name)…"))
        Task {
            let (code, out) = await Launcher.capture(brev, ["set", name], timeout: 60)
            let last = out.split(separator: "\n").last.map(String.init) ?? ""
            note(code == 0 ? tr("brev CLI 当前 org 已切换为 \(name)", "brev CLI active org is now \(name)")
                           : tr("brev set 失败：\(last)", "brev set failed: \(last)"))
        }
    }
}

// MARK: - Views

func statusColor(_ s: String) -> Color {
    switch s {
    case "RUNNING": return .green
    case "STOPPED": return .gray
    case "FAILURE", "DELETING": return .red
    default: return .orange
    }
}

struct ConfirmRequest: Identifiable {
    enum Kind { case start, stop, startAndOpen(LaunchKind), removeOrg(String) }
    let id = UUID()
    let kind: Kind
    let instances: [Instance]
}

@main
struct BrevConsoleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = Store()

    var body: some Scene {
        Window("Brev Console", id: "main") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 880, minHeight: isDemoMode ? 240 : 440)
        }
        .defaultSize(width: 1100, height: 620)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(tr("新建实例…", "New Instance…")) { store.showNewInstance = true }
                    .keyboardShortcut("n")
                    .disabled(store.selectedOrg == nil)
            }
            CommandGroup(after: .toolbar) {
                Button(tr("刷新", "Refresh")) { store.refreshNow() }.keyboardShortcut("r")
                Divider()
                LanguagePicker(language: $store.language)
            }
        }
    }
}

/// 语言选择（菜单栏「显示」菜单和侧边栏底部都用它）
struct LanguagePicker: View {
    @Binding var language: AppLanguage
    var body: some View {
        Picker(tr("语言", "Language"), selection: $language) {
            Text(tr("跟随系统", "System")).tag(AppLanguage.system)
            Text("中文").tag(AppLanguage.zh)
            Text("English").tag(AppLanguage.en)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 调试用：BREV_CONSOLE_SNAPSHOT=/path.png 时，延迟几秒把自己的窗口存成 PNG（不需要录屏权限）
    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = ProcessInfo.processInfo.environment
        switch env["BREV_CONSOLE_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        guard let path = env["BREV_CONSOLE_SNAPSHOT"] else { return }
        let delay = Double(env["BREV_CONSOLE_SNAPSHOT_DELAY"] ?? "") ?? 6
        // BREV_CONSOLE_SNAPSHOT_SIZE=1000x420：截图前把窗口内容区调成这个大小
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApp.activate(ignoringOtherApps: true)
            if let size = env["BREV_CONSOLE_SNAPSHOT_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
               let win = NSApp.windows.first(where: { $0.isVisible }) {
                win.setContentSize(NSSize(width: size[0], height: size[1]))
                win.center()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            var captured = false
            // 优先用窗口服务器合成后的真实画面（含玻璃侧边栏/工具栏和阴影）；自己的窗口不需要录屏权限
            if let win = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }),
               let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray") {
                // 主窗口 + 正在显示的 sheet 一起合成；kCGWindowImageBestResolution = 8（含窗口阴影）
                typealias FromArray = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
                let fromArray = unsafeBitCast(sym, to: FromArray.self)
                var ids: [UnsafeRawPointer?] = [win.attachedSheet?.windowNumber, win.windowNumber]
                    .compactMap { $0 }.map { UnsafeRawPointer(bitPattern: UInt($0)) }
                if let arr = CFArrayCreate(nil, &ids, ids.count, nil),
                   let cg = fromArray(.null, arr, 8)?.takeRetainedValue() {
                    let rep = NSBitmapImageRep(cgImage: cg)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    captured = true
                }
            }
            if !captured, let win = NSApp.windows.first(where: { $0.isVisible }),
               let view = win.contentView?.superview ?? win.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            if let win = NSApp.windows.first(where: { $0.isVisible }) {
                var out = ""
                func val(_ o: NSObject, _ sel: String) -> Any? {
                    let s = NSSelectorFromString(sel)
                    guard o.responds(to: s) else { return nil }
                    return o.perform(s)?.takeUnretainedValue()
                }
                func walk(_ e: Any, _ depth: Int) {
                    guard depth < 60, let el = e as? NSObject else { return }
                    let role = (val(el, "accessibilityRole") as? String) ?? "?"
                    let label = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                        .compactMap { val(el, $0).map { "\($0)" } }.filter { !$0.isEmpty }.joined(separator: " | ")
                    if !label.isEmpty { out += String(repeating: "  ", count: min(depth, 20)) + "\(role): \(label)\n" }
                    for c in (val(el, "accessibilityChildren") as? [Any]) ?? [] { walk(c, depth + 1) }
                }
                walk(win, 0)
                func views(_ v: NSView, _ d: Int) {
                    if let t = v as? NSTableView {
                        let f = t.convert(t.bounds, to: nil)
                        if t.numberOfColumns == 1, let rep = t.bitmapImageRepForCachingDisplay(in: t.visibleRect) {
                            t.cacheDisplay(in: t.visibleRect, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".sidebar.png"))
                        }
                        out += "TABLE \(type(of: t)) rows=\(t.numberOfRows) cols=\(t.numberOfColumns) frame=\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) hidden=\(t.isHiddenOrHasHiddenAncestor) alpha=\(t.alphaValue)\n"
                    }
                    for c in v.subviews { views(c, d + 1) }
                }
                if let root = win.contentView?.superview { views(root, 0) }
                for item in NSApp.mainMenu?.items ?? [] {
                    out += "MENU \(item.title): " + (item.submenu?.items.map { $0.isSeparatorItem ? "|" : $0.title } ?? []).joined(separator: ", ") + "\n"
                }
                try? out.write(toFile: path + ".ax.txt", atomically: true, encoding: .utf8)
            }
            if env["BREV_CONSOLE_SNAPSHOT_QUIT"] != nil { NSApp.terminate(nil) }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var store: Store
    @State private var showAddOrg = false
    @State private var confirm: ConfirmRequest?

    var body: some View {
        NavigationSplitView {
            Sidebar(showAddOrg: $showAddOrg, confirm: $confirm)
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
        } detail: {
            if let org = store.selectedOrg {
                InstancesView(org: org, confirm: $confirm)
                    .id("\(org)|\(store.language.rawValue)")  // 切换语言时重建表格（列标题等）
            } else {
                ContentUnavailableView(tr("还没有 Org", "No Orgs Yet"), systemImage: "key",
                                       description: Text(tr("点左下角的 + ，粘贴某个 org 的 Brev API key（bak-…）",
                                                            "Click + at the bottom left and paste an org's Brev API key (bak-…)")))
            }
        }
        .sheet(isPresented: $showAddOrg) { AddOrgSheet().environmentObject(store) }
        .alert(alertTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { req in
            switch req.kind {
            case .start:
                Button(tr("启动", "Start")) { Task { await store.start(req.instances) } }
            case .stop:
                Button(tr("停止", "Stop"), role: .destructive) { Task { await store.stop(req.instances) } }
            case .startAndOpen(let kind):
                Button(tr("启动并打开", "Start & Open")) { Task { await store.startThenOpen(req.instances[0], kind) } }
            case .removeOrg(let name):
                Button(tr("移除", "Remove"), role: .destructive) { store.removeOrg(name) }
            }
            Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: { req in
            Text(alertMessage(req))
        }
    }

    private var alertTitle: String {
        guard let req = confirm else { return "" }
        let names = req.instances.map(\.name).joined(separator: tr("、", ", "))
        switch req.kind {
        case .start: return tr("启动 \(names)？", "Start \(names)?")
        case .stop: return tr("停止 \(names)？", "Stop \(names)?")
        case .startAndOpen: return tr("\(names) 没有在运行", "\(names) isn't running")
        case .removeOrg(let n): return tr("移除 org「\(n)」？", "Remove org “\(n)”?")
        }
    }

    private func alertMessage(_ req: ConfirmRequest) -> String {
        var lines: [String] = []
        switch req.kind {
        case .start, .startAndOpen:
            for i in req.instances {
                let hw = i.gpu == "—" ? i.instanceType : i.gpu
                let price = i.price.map { String(format: tr(" · $%.2f/小时", " · $%.2f/hr"), $0) } ?? ""
                lines.append(tr("\(i.name)：\(hw)\(price)", "\(i.name): \(hw)\(price)"))
            }
            if case .startAndOpen(let k) = req.kind {
                lines.append(tr("启动后（SSH 可连上时）会自动用\(k.label)打开。",
                                "Once it's up (SSH reachable) it will open in \(k.label)."))
            }
        case .stop:
            lines.append(tr("磁盘会保留，但运行中的进程和内存状态会丢失。",
                            "The disk is kept, but running processes and in-memory state will be lost."))
        case .removeOrg:
            lines.append(tr("只是从本应用中删除这个 API key，不影响 Brev 上的任何东西。",
                            "This only removes the API key from this app; nothing on Brev changes."))
        }
        if req.instances.contains(where: { $0.access == .other }) {
            lines.append(tr("⚠️ 其中有别人创建的实例。", "⚠️ Some of these were created by someone else."))
        }
        return lines.joined(separator: "\n")
    }
}

struct Sidebar: View {
    @EnvironmentObject var store: Store
    @Binding var showAddOrg: Bool
    @Binding var confirm: ConfirmRequest?

    var body: some View {
        List(selection: $store.selectedOrg) {
            Section("Organizations") {
                ForEach(store.config.orgs) { org in
                    row(org).tag(org.name)
                        .contextMenu {
                            Button(tr("刷新", "Refresh")) { store.refreshNow(org.name) }
                            Button(tr("设为 brev CLI 当前 org", "Set as brev CLI Active Org")) { store.setCLIActive(org.name) }
                            Divider()
                            Button(tr("移除…", "Remove…"), role: .destructive) {
                                confirm = ConfirmRequest(kind: .removeOrg(org.name), instances: [])
                            }
                        }
                }
                .onMove { store.moveOrg(from: $0, to: $1) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { showAddOrg = true } label: { Label(tr("添加 Org", "Add Org"), systemImage: "plus") }
                    .buttonStyle(.borderless)
                Spacer()
                Menu {
                    LanguagePicker(language: $store.language).pickerStyle(.inline)
                } label: {
                    Image(systemName: "globe")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(tr("语言 / Language", "Language / 语言"))
            }
            .padding(10)
        }
    }

    @ViewBuilder
    private func row(_ org: OrgConfig) -> some View {
        let list = store.instances(org.name)
        let running = list.filter { $0.isRunning && $0.access != .other }.count
        HStack {
            Image(systemName: "building.2")
                .foregroundStyle(.secondary)
            Text(org.name).lineLimit(1)
            Spacer()
            if store.loadingOrgs.contains(org.name) && store.instancesByOrg[org.name] == nil {
                ProgressView().controlSize(.mini)
            } else if store.errorByOrg[org.name] != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else if running > 0 {
                Text("\(running)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(.green.opacity(0.25)))
                    .help(tr("运行中的（我的/共享）实例", "Running instances (mine / shared)"))
            }
        }
    }
}

struct InstancesView: View {
    @EnvironmentObject var store: Store
    let org: String
    @Binding var confirm: ConfirmRequest?
    @State private var selection = Set<Instance.ID>()
    @State private var search = ""
    @State private var sortOrder = [KeyPathComparator(\Instance.statusRank), KeyPathComparator(\Instance.name)]
    @State private var deleteRequest: DeleteRequest?

    private func askDelete(_ list: [Instance]) {
        let deletable = list.filter { store.pendingAction[$0.id]?.target != "DELETED" && $0.canDelete }
        if !deletable.isEmpty {
            deleteRequest = DeleteRequest(instances: deletable)
        } else if let i = list.first(where: \.isSettingUp) {
            store.note(tr("\(i.name) 还在部署，等它 RUNNING 之后才能删除", "\(i.name) is still deploying; it can be deleted once it's running"))
        }
    }

    private var all: [Instance] { store.instances(org) }
    private var rows: [Instance] {
        all.filter { inst in
            (store.showAll || inst.access != .other) &&
            (search.isEmpty || [inst.name, inst.id, inst.instanceType, inst.gpu].contains { $0.localizedCaseInsensitiveContains(search) })
        }
        .sorted(using: sortOrder)
    }
    private var selected: [Instance] { rows.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            if let err = store.errorByOrg[org] {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(err).lineLimit(2)
                    Spacer()
                    Button(tr("重试", "Retry")) { store.refreshNow(org) }
                }
                .padding(8)
                .background(.orange.opacity(0.15))
            }
            table
            Divider()
            statusBar
        }
        .navigationTitle(org)
        .searchable(text: $search, placement: .toolbar, prompt: tr("搜索名称 / ID / 机型", "Search name / ID / type"))
        .toolbar { toolbar }
        .sheet(isPresented: $store.showNewInstance) { NewInstanceSheet(org: org).environmentObject(store) }
        .sheet(item: $deleteRequest) { DeleteSheet(request: $0).environmentObject(store) }
        .onAppear {
            if isDemoMode, selection.isEmpty, let i = rows.first(where: { $0.name == "eval-harness" }) { selection = [i.id] }
            switch ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_SORT"] {
            case "name"?: sortOrder = [KeyPathComparator(\Instance.name)]
            case "name-desc"?: sortOrder = [KeyPathComparator(\Instance.name, order: .reverse)]
            case "owner"?: sortOrder = [KeyPathComparator(\Instance.accessSort)]
            case "price"?: sortOrder = [KeyPathComparator(\Instance.priceSort, order: .reverse)]
            case "gpu"?: sortOrder = [KeyPathComparator(\Instance.gpu)]
            default: break
            }
            if let n = ProcessInfo.processInfo.environment["BREV_CONSOLE_TEST_SELECT"] {
                Task { @MainActor in
                    while rows.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                    if let i = (n == "*" ? rows.first : all.first(where: { $0.name == n })) { selection = [i.id]; debugLog("selected \(i.name)") }
                }
            }
            // 截图用：BREV_CONSOLE_DEMO_SHEET=new|delete
            switch ProcessInfo.processInfo.environment["BREV_CONSOLE_DEMO_SHEET"] {
            case "new"?: DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { store.showNewInstance = true }
            case "delete"?:
                if let i = rows.first(where: { $0.name == "notebook-dev" }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { askDelete([i]) }
                }
            default: break
            }
        }
    }

    private var table: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn(tr("状态", "Status"), value: \.statusRank) { inst in
                let s = store.displayStatus(inst)
                HStack(spacing: 6) {
                    Circle().fill(statusColor(store.pendingAction[inst.id] != nil || store.pendingOpen[inst.id] != nil ? "PENDING" : inst.status))
                        .frame(width: 8, height: 8)
                    Text(s).font(.callout)
                }
                .help(inst.statusMessage.isEmpty ? inst.status : "\(inst.status)：\(inst.statusMessage)")
            }
            .width(min: 90, ideal: 120)

            TableColumn(tr("名称", "Name"), value: \.name) { inst in
                Text(inst.name).fontWeight(.medium).textSelection(.enabled)
            }
            .width(min: 140, ideal: 240)

            TableColumn("GPU", value: \.gpu) { inst in Text(inst.gpu) }
                .width(min: 60, ideal: 80)

            TableColumn(tr("机型", "Type"), value: \.instanceType) { inst in
                Text(inst.instanceType).foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 200)

            TableColumn(tr("$/小时", "$/hr"), value: \.priceSort) { inst in
                Text(inst.price.map { String(format: "$%.2f", $0) } ?? "—").monospacedDigit()
            }
            .width(min: 55, ideal: 65)

            TableColumn(tr("归属", "Owner"), value: \.accessSort) { inst in
                Text(inst.access.label).foregroundStyle(inst.access == .other ? .secondary : .primary)
            }
            .width(min: 50, ideal: 64)

            TableColumn("ID", value: \.id) { inst in
                Text(inst.id).font(.callout.monospaced()).foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90)
        }
        .contextMenu(forSelectionType: Instance.ID.self) { ids in
            menuItems(all.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if let inst = all.first(where: { ids.contains($0.id) }) { launch(inst, .vscode) }
        }
        .onDeleteCommand { askDelete(selected) }   // ⌘⌫
        // 切换「我的/全部」时整张表重建，而不是让 NSTableView 增量插入几十行：
        // macOS 上 SwiftUI Table 增量插入大量行时会在 _doAutomaticRowHeightsForInsertedAndVisibleRows 里抛异常崩溃
        .id(store.showAll)
        .transaction { $0.disablesAnimations = true; $0.animation = nil }
        .overlay {
            if rows.isEmpty {
                if store.instancesByOrg[org] == nil {
                    ProgressView(tr("加载中…", "Loading…"))
                } else {
                    ContentUnavailableView {
                        Label(search.isEmpty ? tr("没有实例", "No Instances") : tr("没有匹配的实例", "No Matching Instances"),
                              systemImage: "server.rack")
                    } description: {
                        Text(store.showAll ? "" : tr("当前只显示「我的/共享」。可以在工具栏切到「全部」。",
                                                     "Showing only Mine / Shared. Switch to All in the toolbar."))
                    } actions: {
                        if search.isEmpty {
                            Button(tr("新建实例…", "New Instance…")) { store.showNewInstance = true }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func menuItems(_ list: [Instance]) -> some View {
        if list.count == 1, let inst = list.first {
            Button(tr("用 VS Code 打开", "Open in VS Code")) { launch(inst, .vscode) }
            Button(tr("用终端 SSH 打开", "Open in Terminal (SSH)")) { launch(inst, .terminal) }
            Divider()
            Button(tr("复制 SSH 命令", "Copy SSH Command")) { store.copySSHCommand(inst) }
            Button(tr("复制实例 ID", "Copy Instance ID")) { store.copy(inst.id) }
            Divider()
            Menu(tr("通过 brev CLI 打开（备用）", "Open via brev CLI (Fallback)")) {
                Button("VS Code") { store.openInstance(inst, .vscode, viaCLI: true) }
                Button(tr("终端", "Terminal")) { store.openInstance(inst, .terminal, viaCLI: true) }
            }
            Divider()
        }
        let startable = list.filter { $0.isStopped }
        let stoppable = list.filter { $0.isRunning }
        Button(startable.count > 1 ? tr("启动 \(startable.count) 个实例", "Start \(startable.count) Instances") : tr("启动", "Start")) {
            confirm = ConfirmRequest(kind: .start, instances: startable)
        }
        .disabled(startable.isEmpty)
        Button(stoppable.count > 1 ? tr("停止 \(stoppable.count) 个实例", "Stop \(stoppable.count) Instances") : tr("停止", "Stop")) {
            confirm = ConfirmRequest(kind: .stop, instances: stoppable)
        }
        .disabled(stoppable.isEmpty)
        Divider()
        Button(list.count > 1 ? tr("删除 \(list.count) 个实例…", "Delete \(list.count) Instances…") : tr("删除…", "Delete…"), role: .destructive) {
            askDelete(list)
        }
    }

    private func launch(_ inst: Instance, _ kind: LaunchKind) {
        if inst.isRunning {
            store.openInstance(inst, kind)
        } else if inst.isStopped {
            confirm = ConfirmRequest(kind: .startAndOpen(kind), instances: [inst])
        } else if inst.isTransitional {
            Task { await store.startThenOpen(inst, kind) }
        } else {
            store.note(tr("\(inst.name) 当前状态 \(inst.status)，无法打开", "\(inst.name) is \(inst.status); can't open it"))
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Picker(tr("显示", "Show"), selection: $store.showAll) {
                Text(tr("我的", "Mine")).tag(false)
                Text(tr("全部", "All")).tag(true)
            }
            .pickerStyle(.segmented)
            .help(tr("「我的」= 自己创建的 + 共享给我的", "“Mine” = created by you + shared with you"))
        }
        ToolbarItemGroup(placement: .primaryAction) {
            let startable = selected.filter { $0.isStopped }
            let stoppable = selected.filter { $0.isRunning }
            Button { store.showNewInstance = true } label: {
                Label(tr("新建实例", "New Instance"), systemImage: "plus")
            }
            .help(tr("新建实例（⌘N）", "New instance (⌘N)"))

            Button { confirm = ConfirmRequest(kind: .start, instances: startable) } label: {
                Label(tr("启动", "Start"), systemImage: "play.fill")
            }
            .disabled(startable.isEmpty)
            .help(tr("启动选中的实例", "Start the selected instances"))

            Button { confirm = ConfirmRequest(kind: .stop, instances: stoppable) } label: {
                Label(tr("停止", "Stop"), systemImage: "stop.fill")
            }
            .disabled(stoppable.isEmpty)
            .help(tr("停止选中的实例", "Stop the selected instances"))

            Button { askDelete(selected) } label: {
                Label(tr("删除", "Delete"), systemImage: "trash")
            }
            .disabled(selected.isEmpty)
            .help(tr("删除选中的实例（⌘⌫）", "Delete the selected instances (⌘⌫)"))

            Button { if let i = selected.first { launch(i, .terminal) } } label: {
                Label(tr("终端", "Terminal"), systemImage: "terminal")
            }
            .disabled(selected.count != 1)
            .help(tr("在 Terminal 里 SSH 进去", "SSH in with Terminal"))

            Button { if let i = selected.first { launch(i, .vscode) } } label: {
                Label("VS Code", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .disabled(selected.count != 1)
            .help(tr("用 VS Code Remote-SSH 打开（双击行也可以）", "Open with VS Code Remote-SSH (or double-click a row)"))

            Button { store.refreshNow(org) } label: {
                Label(tr("刷新", "Refresh"), systemImage: "arrow.clockwise")
            }
            .help(tr("刷新（⌘R）", "Refresh (⌘R)"))
        }
    }

    private var statusBar: some View {
        let visible = rows
        let mineRunning = all.filter { $0.isRunning && $0.access != .other }
        let cost = String(format: "$%.2f", mineRunning.compactMap(\.price).reduce(0, +))
        return HStack(spacing: 10) {
            if store.loadingOrgs.contains(org) { ProgressView().controlSize(.small) }
            Text(tr("\(visible.count) 个实例", visible.count == 1 ? "1 instance" : "\(visible.count) instances"))
            if !mineRunning.isEmpty {
                Text("·")
                Text(tr("我的运行中 \(mineRunning.count) 个，约 \(cost)/小时", "\(mineRunning.count) of mine running, ~\(cost)/hr"))
            }
            if let t = store.lastRefresh[org] {
                Text("·")
                let time = t.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: L10n.locale))
                Text(tr("更新于 \(time)", "Updated \(time)"))
            }
            Spacer()
            Text(store.message).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct AddOrgSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var busy = false
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("添加 Org", "Add Org")).font(.headline)
            Text(tr("粘贴该 org 的 Brev API key（bak-…），org 名称会自动识别。\nKey 保存在 ~/.config/brev-console/config.json（仅本人可读）。",
                    "Paste the org's Brev API key (bak-…). The org name is detected automatically.\nThe key is stored in ~/.config/brev-console/config.json (readable only by you)."))
                .font(.callout).foregroundStyle(.secondary)
            SecureField("bak-…", text: $key)
                .textFieldStyle(.roundedBorder)
                .frame(width: 380)
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? tr("验证中…", "Verifying…") : tr("添加", "Add")) { Task { await add() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || !key.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("bak-"))
            }
        }
        .padding(20)
    }

    private func add() async {
        busy = true
        defer { busy = false }
        do {
            _ = try await store.addOrg(key: key.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - New instance

/// "3GiB768MiB" -> "3.8 GiB"；"1TiB376GiB" -> "1.4 TiB"；"80GiB" -> "80 GiB"
func prettySize(_ s: String) -> String {
    let units: [String: Double] = ["KiB": 1.0 / 1048576, "MiB": 1.0 / 1024, "GiB": 1, "TiB": 1024, "PiB": 1048576,
                                   "KB": 1.0 / 1048576, "MB": 1.0 / 1024, "GB": 1, "TB": 1024]
    guard let re = try? NSRegularExpression(pattern: "([0-9.]+)\\s*([KMGTP]i?B)") else { return s }
    var gib = 0.0, found = false
    for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
        guard let r1 = Range(m.range(at: 1), in: s), let r2 = Range(m.range(at: 2), in: s),
              let n = Double(s[r1]), let u = units[String(s[r2])] else { continue }
        gib += n * u
        found = true
    }
    guard found else { return s }
    func fmt(_ v: Double) -> String { v >= 10 || v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.1f", v) }
    return gib >= 1024 ? "\(fmt(gib / 1024)) TiB" : "\(fmt(gib)) GiB"
}

/// "7m0s" -> "~7 min"
func prettyDuration(_ s: String) -> String {
    guard let m = s.range(of: "^[0-9]+(?=m)", options: .regularExpression) else { return s }
    return tr("约 \(s[m]) 分钟", "~\(s[m]) min")
}

struct NewInstanceSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let org: String

    @State private var name = ""
    @State private var types: [InstanceTypeOption] = []
    @State private var loading = true
    @State private var loadError = ""
    @State private var wantGPU = true
    @State private var gpuFilter = ""
    @State private var search = ""
    @State private var selection: InstanceTypeOption.ID?
    @State private var sortOrder = [KeyPathComparator(\InstanceTypeOption.price)]
    @State private var diskGiB = 120
    @State private var openAfter: LaunchKind? = nil
    @State private var busy = false
    @State private var error = ""

    private var gpuNames: [String] { Array(Set(types.filter(\.isGPU).map(\.gpuName))).sorted() }
    private var rows: [InstanceTypeOption] {
        types.filter { t in
            (wantGPU ? t.isGPU && (gpuFilter.isEmpty || t.gpuName == gpuFilter) : !t.isGPU) &&
            (search.isEmpty || [t.type, t.provider, t.gpuName].contains { $0.localizedCaseInsensitiveContains(search) })
        }
        .sorted(using: sortOrder)
    }
    private var chosen: InstanceTypeOption? { rows.first { $0.id == selection } }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var nameTaken: Bool { store.instances(org).contains { $0.name == trimmedName } }
    private var nameOK: Bool { validInstanceName(trimmedName) && !nameTaken }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("在 \(org) 新建实例", "New Instance in \(org)")).font(.headline)

            HStack(alignment: .firstTextBaseline) {
                Text(tr("名称", "Name")).frame(width: 60, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    TextField(tr("例如 my-gpu-box", "e.g. my-gpu-box"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                    if !trimmedName.isEmpty && !validInstanceName(trimmedName) {
                        Text(tr("只能用小写字母、数字和连字符，并以字母开头", "Use lowercase letters, numbers and dashes, starting with a letter"))
                            .font(.caption).foregroundStyle(.red)
                    } else if nameTaken {
                        Text(tr("这个 org 里已经有同名实例", "This org already has an instance with that name"))
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }

            HStack {
                Picker("", selection: $wantGPU) {
                    Text("GPU").tag(true)
                    Text("CPU").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if wantGPU {
                    Picker(tr("型号", "Model"), selection: $gpuFilter) {
                        Text(tr("全部 GPU", "Any GPU")).tag("")
                        Divider()
                        ForEach(gpuNames, id: \.self) { Text($0).tag($0) }
                    }
                    .fixedSize()
                }
                Spacer()
                TextField(tr("搜索机型 / 云厂商", "Search type / provider"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
            }

            typeTable
                .frame(minHeight: 280)

            options
            footer
        }
        .padding(20)
        .frame(width: 880, height: 600)
        .task { await load(force: false) }
    }

    private var typeTable: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("GPU", value: \.gpuSort) { t in Text(t.gpuLabel).fontWeight(t.isGPU ? .medium : .regular) }
                .width(min: 70, ideal: 115)
            TableColumn(tr("显存", "VRAM")) { t in Text(t.isGPU ? prettySize(t.gpuMemory) : "—").foregroundStyle(.secondary) }
                .width(min: 50, ideal: 60)
            TableColumn("vCPU", value: \.vcpuSort) { t in Text("\(t.vcpu)").monospacedDigit() }
                .width(min: 40, ideal: 45)
            TableColumn(tr("内存", "RAM")) { t in Text(t.memory) }
                .width(min: 55, ideal: 70)
            TableColumn(tr("磁盘", "Disk")) { t in
                Text(t.fixedDisk.isEmpty ? tr("可选", "Custom") : prettySize(t.fixedDisk)).foregroundStyle(.secondary)
            }
            .width(min: 55, ideal: 70)
            TableColumn(tr("云厂商", "Provider"), value: \.provider) { t in
                HStack(spacing: 4) {
                    Text(t.provider)
                    if !t.stoppable {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help(tr("不能停止，删除前一直计费", "Can't be stopped; bills until deleted"))
                    }
                }
            }
            .width(min: 90, ideal: 115)
            TableColumn(tr("$/小时", "$/hr"), value: \.price) { t in Text(String(format: "$%.2f", t.price)).monospacedDigit() }
                .width(min: 50, ideal: 60)
            TableColumn(tr("机型", "Type"), value: \.type) { t in Text(t.type).foregroundStyle(.secondary) }
                .width(min: 120, ideal: 230)
        }
        .overlay {
            if loading {
                ProgressView(tr("正在读取可用机型…", "Loading available types…"))
            } else if !loadError.isEmpty {
                ContentUnavailableView {
                    Label(tr("读取机型失败", "Couldn't Load Types"), systemImage: "exclamationmark.triangle")
                } description: { Text(loadError) } actions: {
                    Button(tr("重试", "Retry")) { Task { await load(force: true) } }
                }
            } else if rows.isEmpty {
                ContentUnavailableView(tr("没有匹配的机型", "No Matching Types"), systemImage: "magnifyingglass")
            }
        }
    }

    @ViewBuilder
    private var options: some View {
        HStack(spacing: 24) {
            HStack {
                Text(tr("磁盘", "Disk"))
                if let t = chosen, !t.fixedDisk.isEmpty {
                    Text(tr("\(prettySize(t.fixedDisk))（机型自带）", "\(prettySize(t.fixedDisk)) included")).foregroundStyle(.secondary)
                } else {
                    TextField("", value: $diskGiB, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                        .multilineTextAlignment(.trailing)
                    Stepper("", value: $diskGiB, in: 20...16000, step: 20).labelsHidden()
                    Text("GiB").foregroundStyle(.secondary)
                }
            }
            Picker(tr("就绪后", "When ready"), selection: $openAfter) {
                Text(tr("什么都不做", "Do nothing")).tag(LaunchKind?.none)
                Text(tr("用 VS Code 打开", "Open in VS Code")).tag(LaunchKind?.some(.vscode))
                Text(tr("用终端打开", "Open in Terminal")).tag(LaunchKind?.some(.terminal))
            }
            .fixedSize()
        }
    }

    private var footer: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                if let t = chosen {
                    Text("\(t.gpuLabel) · \(t.vcpu) vCPU · \(t.memory) · \(t.provider) · \(tr("部署", "deploys in")) \(prettyDuration(t.deployTime))")
                        .font(.callout)
                    if !t.stoppable {
                        Label(tr("这个机型不能停止：在删除之前会一直计费。", "This type can't be stopped: it bills until you delete it."),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(.orange)
                    }
                } else if !loading && loadError.isEmpty {
                    Text(tr("从上面的列表里选一个机型", "Pick a machine type from the list above")).font(.callout).foregroundStyle(.secondary)
                }
                if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.red).lineLimit(3) }
            }
            Spacer()
            Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button {
                Task { await create() }
            } label: {
                if busy {
                    Text(tr("创建中…", "Creating…"))
                } else if let t = chosen {
                    Text(String(format: tr("创建 · $%.2f/小时", "Create · $%.2f/hr"), t.hourly(diskGiB: diskGiB)))
                } else {
                    Text(tr("创建", "Create"))
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(busy || chosen == nil || !nameOK || diskGiB < 20)
        }
    }

    private func load(force: Bool) async {
        loading = true
        loadError = ""
        defer { loading = false }
        do {
            types = try await store.instanceTypes(org, force: force)
            if isDemoMode, ProcessInfo.processInfo.environment["BREV_CONSOLE_DEMO_SHEET"] != nil {
                name = "llama-eval"
                selection = "a100-80gb.1x"
                openAfter = .vscode
            }
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func create() async {
        guard let t = chosen else { return }
        busy = true
        error = ""
        defer { busy = false }
        do {
            try await store.create(org: org, name: trimmedName, type: t, diskGiB: diskGiB, openWhenReady: openAfter)
            dismiss()
        } catch {
            self.error = tr("创建失败：", "Create failed: ") + error.localizedDescription
        }
    }
}

// MARK: - Delete

struct DeleteRequest: Identifiable {
    let id = UUID()
    let instances: [Instance]
}

struct DeleteSheet: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) private var dismiss
    let request: DeleteRequest
    @State private var typed = ""

    private var list: [Instance] { request.instances }
    /// 单个：输入实例名；多个：输入 "delete N"
    private var phrase: String { list.count == 1 ? list[0].name : "delete \(list.count)" }
    private var title: String {
        list.count == 1 ? tr("删除 \(list[0].name)？", "Delete \(list[0].name)?") : tr("删除 \(list.count) 个实例？", "Delete \(list.count) instances?")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "trash.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(tr("实例和它的磁盘会被永久删除，上面的文件无法恢复。删除完成后停止计费。",
                            "The instance and its disk are permanently deleted, and files on it can't be recovered. Billing stops once it's gone."))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(list) { i in
                    HStack(spacing: 6) {
                        Circle().fill(statusColor(i.status)).frame(width: 8, height: 8)
                        Text(i.name).fontWeight(.medium)
                        Text("· \(i.gpu == "—" ? i.instanceType : i.gpu) · \(i.status)").foregroundStyle(.secondary)
                        Spacer()
                        if i.access != .mine {
                            Text(i.access == .shared ? tr("共享给你的", "Shared with you") : tr("别人的", "Someone else's"))
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.callout)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.6)))

            if list.contains(where: { $0.access != .mine }) {
                Label(tr("其中有别人创建的实例，删除会同时删掉他们的工作。", "Some of these were created by someone else. Deleting removes their work too."),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("\(tr("输入", "Type")) \(Text(phrase).font(.body.monospaced()).bold()) \(tr("以确认：", "to confirm:"))")
                    .font(.callout)
                TextField(phrase, text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
            }

            HStack {
                Spacer()
                Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(list.count == 1 ? tr("删除实例", "Delete Instance") : tr("删除 \(list.count) 个实例", "Delete \(list.count) Instances")) {
                    let l = list
                    dismiss()
                    Task { await store.delete(l) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(typed.trimmingCharacters(in: .whitespaces) != phrase)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
