import Foundation
import UIKit

// MARK: - 片源（双片源）

/// 当前片源：作者池（现有设备码授权，行为不变）/ CAS片库（新增，账号密码登录）。
/// 两边令牌分开存 Keychain（作者池 caspool_*、CAS片库 caslib_*），切换不串号。
enum MediaSource: String, CaseIterable {
    case author
    case library

    var label: String { self == .author ? "CAS片池" : "CAS片库" }

    private static let key = "media_source"
    static var current: MediaSource {
        MediaSource(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .author
    }
    static func save(_ source: MediaSource) {
        UserDefaults.standard.set(source.rawValue, forKey: key)
    }
}

extension SeriesItem {
    /// 是否 CAS片库条目（收藏/详情按条目自身片源走，不受当前切换影响）。
    var isLibrary: Bool { source == MediaSource.library.rawValue }
}

/// CAS片库地址：默认 cas.clawcloud.de，设置里可改（与作者池域名分开存）。
struct CasLibraryConfig {
    static let defaultBase = "https://cas.clawcloud.de"
    static let baseKey = "caslib_base_url"
    static var base: URL {
        if let saved = UserDefaults.standard.string(forKey: baseKey),
           let url = CasPoolConfig.normalized(saved) { return url }
        return URL(string: defaultBase)!
    }
    static var baseText: String { base.absoluteString }
    static func saveBase(_ text: String) -> Bool {
        guard let url = CasPoolConfig.normalized(text) else { return false }
        UserDefaults.standard.set(url.absoluteString, forKey: baseKey)
        return true
    }
    static func resetBase() {
        UserDefaults.standard.removeObject(forKey: baseKey)
    }
}

// MARK: - 账号信息（/me）

struct LibraryAccount {
    var username: String = ""
    var role: String = ""
    var quotaRemaining: Int?
    var quotaTotal: Int?
    var downloadEnabled: Bool?
    var deviceCount: Int?
    var deviceLimit: Int?
    var expiresAt: String?

    var roleLabel: String {
        switch role.lowercased() {
        case "superadmin", "super_admin", "owner": return "超管"
        case "admin", "administrator": return "管理员"
        case "sharer", "share", "contributor": return "共享者"
        case "user", "member", "normal": return "普通用户"
        default: return role.isEmpty ? "—" : role
        }
    }

    /// 配额展示：不限（服务端给负数或缺失且角色不限）与剩余次数分开说清。
    var quotaText: String {
        if let remaining = quotaRemaining {
            if remaining < 0 { return "不限" }
            if let total = quotaTotal, total > 0 {
                return "剩余 \(remaining) / \(total) 次"
            }
            return "剩余 \(remaining) 次"
        }
        return "不限"
    }
}

// MARK: - 错误（明确中文提示）

enum CasLibraryError: LocalizedError, Equatable {
    /// 服务端要求两步验证码：登录页弹窗输入后重试。
    case totpRequired
    case notLoggedIn
    case sessionExpired
    case rateLimited(Int?)
    case http(Int, String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .totpRequired:
            return "该账号已开启两步验证，请输入验证码"
        case .notLoggedIn:
            return "尚未登录 CAS片库，请先登录"
        case .sessionExpired:
            return "CAS片库登录已过期，请重新登录"
        case .rateLimited(let retryAfter):
            if let sec = retryAfter, sec > 0 {
                if sec >= 120 { return "请求过于频繁，请约 \((sec + 59) / 60) 分钟后再试" }
                return "请求过于频繁，请 \(sec) 秒后再试"
            }
            return "请求过于频繁，请稍后再试"
        case .http(let code, let body):
            return Self.message(code: code, body: body)
        case .badResponse:
            return "CAS片库返回无法解析，请稍后再试"
        }
    }

    /// 从服务端错误体提炼中文提示：服务端给了中文短句就原样展示；
    /// 否则按错误码/关键词映射（配额、下载开关、封禁、失效各说各的）。
    static func message(code: Int, body: String) -> String {
        var serverText: String?
        var errorCode = ""
        if let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["error", "code", "error_code"] {
                if let text = obj[key] as? String { errorCode += " " + text.lowercased() }
            }
            for key in ["detail", "message", "msg", "error_description", "error"] {
                if let text = obj[key] as? String, !text.isEmpty, text.count <= 80,
                   !text.contains("<") {
                    serverText = text
                    break
                }
            }
        }
        let haystack = (errorCode + " " + (serverText ?? "") + " " + body.prefix(300)).lowercased()
        if haystack.contains("invalid_totp") || haystack.contains("totp_invalid")
            || haystack.contains("invalid totp") || haystack.contains("验证码错误")
            || haystack.contains("验证码不正确") {
            return "两步验证码不正确，请重新输入"
        }
        if haystack.contains("quota") || haystack.contains("配额") {
            return "配额不足：今日取用次数已用完，请明天再试或联系管理员"
        }
        if haystack.contains("download_closed") || haystack.contains("download_disabled")
            || haystack.contains("downloads_disabled") || haystack.contains("下载已关闭")
            || haystack.contains("下载关闭") {
            return "管理员已关闭下载，暂时不能取用，请稍后再试"
        }
        if haystack.contains("banned") || haystack.contains("blocked")
            || haystack.contains("封禁") || haystack.contains("已被限制") {
            return "账号或设备已被限制使用，请联系管理员"
        }
        if code == 404 || code == 410 || haystack.contains("not_found")
            || haystack.contains("已失效") || haystack.contains("不存在") {
            return "该资源已失效或不存在"
        }
        if code == 401 {
            return "账号或密码不正确"
        }
        if code == 403 {
            return "没有权限执行此操作，请联系管理员"
        }
        // 服务端中文短句原样展示（英文错误码不展示给用户）
        if let serverText, serverText.range(of: "\\p{Han}", options: .regularExpression) != nil {
            return serverText
        }
        return "CAS片库接口错误（HTTP \(code)），请稍后再试"
    }

    static func isTotpRequired(code: Int, body: String) -> Bool {
        // 约定：401 且 error 含 totp_required 时弹 TOTP 输入；
        // 容错其它 4xx 同样带该错误码的情况。
        guard (400..<500).contains(code) else { return false }
        let lower = body.lowercased()
        return lower.contains("totp_required") || lower.contains("totp required")
    }
}

// MARK: - CAS片库客户端（/api/app/v1）

/// 连 cas.clawcloud.de 的 APP 专用接口。账号密码换 Bearer 令牌（7 天，
/// 绑 device_id），令牌只存 Keychain；只记用户名、不记片库密码。
actor CasLibraryClient {
    static let shared = CasLibraryClient()

    private static let tokenKey = "caslib_token"
    private static let expiryKey = "caslib_token_exp"
    private static let deviceKey = "caslib_device_id"
    static let rememberedUsernameKey = "caslib_remembered_username"

    private var token: String? { Keychain.get(Self.tokenKey) }
    private var expiry: Date {
        Date(timeIntervalSince1970: Double(Keychain.get(Self.expiryKey) ?? "0") ?? 0)
    }

    var isLoggedIn: Bool { token != nil && expiry > Date() }

    /// device_id 首次生成存 Keychain，退出不清（同一安装同一标识，
    /// 服务端据此绑设备/顶最旧）；卸载重装生成新值属预期。
    private var deviceID: String {
        if let saved = Keychain.get(Self.deviceKey), !saved.isEmpty { return saved }
        let fresh = UUID().uuidString.lowercased()
        Keychain.set(fresh, for: Self.deviceKey)
        return fresh
    }

    private var deviceName: String {
        let name = UIDevice.current.name
        return String((name.isEmpty ? UIDevice.current.model : name).prefix(64))
    }

    private func clearToken() {
        Keychain.delete(Self.tokenKey)
        Keychain.delete(Self.expiryKey)
    }

    // MARK: 请求基础

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var req = request
        req.setValue("CASPlayer/1.09 (iOS)", forHTTPHeaderField: "User-Agent")
        if req.value(forHTTPHeaderField: "Accept") == nil {
            req.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        return try await Net.data(for: req)
    }

    private func httpError(_ resp: URLResponse, _ data: Data) -> CasLibraryError {
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 429 {
            let retry = http?.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            return .rateLimited(retry)
        }
        return .http(code, String(data: data, encoding: .utf8) ?? "")
    }

    /// 带令牌请求：401 视为令牌失效（过期/被踢/封禁），清本地令牌回登录。
    private func authedJSON(_ path: String, method: String = "GET",
                            query: [String: String] = [:],
                            body: [String: Any]? = nil) async throws -> Any {
        guard let token, expiry > Date() else {
            clearToken()
            throw CasLibraryError.notLoggedIn
        }
        var comps = URLComponents(url: CasLibraryConfig.base.appendingPathComponent(path),
                                  resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            comps.queryItems = query.sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await send(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 {
            clearToken()
            throw CasLibraryError.sessionExpired
        }
        guard (200..<300).contains(code) else { throw httpError(resp, data) }
        if data.isEmpty { return [String: Any]() }
        return try JSONSerialization.jsonObject(with: data)
    }

    // MARK: 登录 / 退出 / 账号

    /// 账号密码登录（可选 TOTP）。服务端要求两步验证时抛 totpRequired，
    /// 登录页弹窗输入验证码后带 totp 重调本方法。
    func login(username: String, password: String, totp: String? = nil) async throws -> LibraryAccount {
        var payload: [String: Any] = [
            "username": username,
            "password": password,
            "device_id": deviceID,
            "device_name": deviceName,
        ]
        if let totp, !totp.isEmpty { payload["totp"] = totp }
        var req = URLRequest(url: CasLibraryConfig.base
            .appendingPathComponent("/api/app/v1/login"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await send(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(data: data, encoding: .utf8) ?? ""
        guard (200..<300).contains(code) else {
            if CasLibraryError.isTotpRequired(code: code, body: body) {
                throw CasLibraryError.totpRequired
            }
            throw httpError(resp, data)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let root = unwrap(json),
              let newToken = str(root, ["token", "access_token"]), !newToken.isEmpty else {
            throw CasLibraryError.badResponse("登录响应缺 token")
        }
        Keychain.set(newToken, for: Self.tokenKey)
        let exp = parseExpiry(root) ?? Date().addingTimeInterval(7 * 24 * 3600)
        Keychain.set(String(exp.timeIntervalSince1970), for: Self.expiryKey)
        // 只记用户名，不记密码
        UserDefaults.standard.set(username, forKey: Self.rememberedUsernameKey)
        var account = parseAccount(root)
        if account.username.isEmpty { account.username = username }
        return account
    }

    /// 退出：先请服务端吊销本设备令牌（失败不阻塞），再清本地令牌。
    /// device_id 与记住的用户名保留。
    func logout() async {
        if let token {
            var req = URLRequest(url: CasLibraryConfig.base
                .appendingPathComponent("/api/app/v1/logout"))
            req.httpMethod = "POST"
            req.timeoutInterval = 5
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? await send(req)
        }
        clearToken()
    }

    func me() async throws -> LibraryAccount {
        let json = try await authedJSON("/api/app/v1/me")
        guard let root = unwrap(json) else {
            throw CasLibraryError.badResponse("me 响应无法解析")
        }
        var account = parseAccount(root)
        if account.username.isEmpty {
            account.username = UserDefaults.standard
                .string(forKey: Self.rememberedUsernameKey) ?? ""
        }
        if account.expiresAt == nil, expiry.timeIntervalSince1970 > 0 {
            account.expiresAt = Self.dateText(expiry)
        }
        return account
    }

    // MARK: 目录 / 搜索 / 详情 / 取 CAS

    func catalog(page: Int) async throws -> (items: [SeriesItem], hasMore: Bool, total: Int?, rawCount: Int, rawIds: [String]) {
        let json = try await authedJSON("/api/app/v1/catalog", query: [
            "page": String(page), "page_size": "100",
        ])
        return parseSeriesList(json)
    }

    func search(_ keyword: String) async throws -> [SeriesItem] {
        let json = try await authedJSON("/api/app/v1/search", query: ["q": keyword])
        return parseSeriesList(json).items
    }

    func detail(libraryId: Int) async throws -> (meta: SeriesMeta, episodes: [EpisodeEntry], debugKeys: String) {
        let json = try await authedJSON("/api/app/v1/shows/\(libraryId)")
        let root = unwrap(json) ?? [:]
        let show = (root["show"] as? [String: Any])
            ?? (root["series"] as? [String: Any]) ?? root
        var meta = SeriesMeta()
        meta.title = str(show, ["title", "name"]) ?? str(root, ["title", "name"]) ?? "剧集"
        meta.backdropURL = urlValue(show, ["backdrop_url", "backdrop", "backdrop_path"])
            ?? urlValue(root, ["backdrop_url", "backdrop", "backdrop_path"])
        meta.posterURL = urlValue(show, ["poster_url", "poster", "poster_path"])
        meta.overview = str(show, ["overview", "description", "intro", "summary"])
        meta.year = str(show, ["year"]) ?? int(show, ["year"]).map(String.init)
            ?? str(show, ["first_air_date", "release_date", "air_date"]).map { String($0.prefix(4)) }
        if let g = show["genres"] as? [Any] {
            meta.genres = g.compactMap { ($0 as? String) ?? str(($0 as? [String: Any]) ?? [:], ["name"]) }
        } else if let g = str(show, ["genres", "genre"]) {
            meta.genres = g.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        meta.rating = str(show, ["rating", "vote_average", "score"])
        meta.score = (show["vote_average"] as? Double)
            ?? (show["score"] as? Double)
            ?? meta.rating.flatMap(Double.init)
        meta.firstAirDate = str(show, ["first_air_date", "release_date", "air_date"])
        meta.runtime = int(show, ["runtime", "episode_run_time", "duration"])
        meta.category = str(show, ["category_label", "category", "media_type"])
        meta.episodeCount = int(show, ["episodes_with_source", "episode_count", "total_eps", "total_episodes"])
        meta.seasonCount = int(show, ["season_count", "seasons_count", "total_seasons"])
        let mediaType = str(show, ["media_type", "kind"]) ?? str(root, ["media_type", "kind"])
        meta.isMovie = mediaType == "movie"
            || (meta.category?.hasPrefix("movie") ?? false)

        var episodes: [EpisodeEntry] = []
        collectEpisodes(json, into: &episodes)
        var seen = Set<Int>()
        episodes = episodes.filter { seen.insert($0.id).inserted }
        episodes.sort {
            ($0.season ?? 0, $0.episode ?? 0, $0.name) < ($1.season ?? 0, $1.episode ?? 0, $1.name)
        }
        if meta.seasonCount == nil {
            let seasons = Set(episodes.compactMap(\.season))
            if !seasons.isEmpty { meta.seasonCount = seasons.count }
        }
        let debugKeys = episodes.isEmpty ? describeShape(json) : ""
        return (meta, episodes, debugKeys)
    }

    /// 单集取 CAS：服务端验配额/下载开关/封禁后下发四字段；
    /// 失败走 CasLibraryError 中文提示（配额/下载关/封禁各说各的）。
    func issue(itemId: Int) async throws -> CasFile {
        let json = try await authedJSON("/api/app/v1/items/\(itemId)/issue", method: "POST")
        guard let root = unwrap(json) else {
            throw CasLibraryError.badResponse("issue 响应无法解析")
        }
        let casDict = (root["cas"] as? [String: Any])
            ?? (root["item"] as? [String: Any]) ?? root
        guard let name = str(casDict, ["name", "file_name", "filename"]),
              let md5 = str(casDict, ["md5"]), !md5.isEmpty,
              let slice = str(casDict, ["sliceMd5", "slice_md5"]), !slice.isEmpty else {
            throw CasLibraryError.badResponse("issue 缺 name/md5/sliceMd5")
        }
        return CasFile(name: name, size: int64(casDict, ["size"]) ?? 0,
                       md5: md5, sliceMd5: slice)
    }

    /// 1.08(2) 播放心跳：playing/paused/stopped 都报，失败静默，
    /// 绝不影响播放。服务端按本设备会话记状态，stopped 立即清后台显示。
    func heartbeat(itemId: Int, state: String = "playing",
                   positionSeconds: TimeInterval = 0) async {
        var body: [String: Any] = ["item_id": itemId, "device_id": deviceID,
                                   "state": state]
        if positionSeconds > 0 {
            body["position_ticks"] = Int(positionSeconds * 10_000_000)
        }
        _ = try? await authedJSON("/api/app/v1/playback/heartbeat", method: "POST",
                                  body: body)
    }

    // MARK: 解析

    /// 顶层或 {data: {...}} 包裹都认。
    private func unwrap(_ json: Any) -> [String: Any]? {
        guard let dict = json as? [String: Any] else { return nil }
        if let data = dict["data"] as? [String: Any],
           dict["token"] == nil, dict["access_token"] == nil,
           dict["username"] == nil, dict["title"] == nil, dict["name"] == nil {
            return data
        }
        return dict
    }

    private func parseAccount(_ root: [String: Any]) -> LibraryAccount {
        let user = (root["user"] as? [String: Any])
            ?? (root["account"] as? [String: Any]) ?? root
        var account = LibraryAccount()
        account.username = str(user, ["username", "name", "account"]) ?? ""
        account.role = str(user, ["role", "role_name"]) ?? str(root, ["role"]) ?? ""
        // 配额形态容错：quota 数字 / quota{remaining,total} / quota_remaining
        if let quota = (root["quota"] as? [String: Any]) ?? (user["quota"] as? [String: Any]) {
            account.quotaRemaining = int(quota, ["remaining", "left", "available"])
            account.quotaTotal = int(quota, ["total", "limit", "max"])
        }
        if account.quotaRemaining == nil {
            account.quotaRemaining = int(root, ["quota_remaining", "remaining_quota", "quota_left"])
                ?? int(user, ["quota_remaining", "remaining_quota", "quota_left"])
                ?? int(root, ["quota"]) ?? int(user, ["quota"])
        }
        if account.quotaTotal == nil {
            account.quotaTotal = int(root, ["quota_total", "quota_limit"])
                ?? int(user, ["quota_total", "quota_limit"])
        }
        account.downloadEnabled = bool(root, ["download_enabled", "downloads_enabled",
                                              "download_open", "can_download"])
            ?? bool(user, ["download_enabled", "downloads_enabled", "can_download"])
            ?? bool(root, ["download_closed", "downloads_closed"]).map { !$0 }
        account.deviceCount = int(root, ["device_count", "devices_count", "device_total"])
            ?? int(user, ["device_count", "devices_count"])
            ?? (root["devices"] as? [Any])?.count
        account.deviceLimit = int(root, ["device_limit", "max_devices", "device_max"])
            ?? int(user, ["device_limit", "max_devices"])
        if let exp = parseExpiry(root) ?? parseExpiry(user) {
            account.expiresAt = Self.dateText(exp)
        } else {
            account.expiresAt = str(root, ["expires_at", "expire_at", "expires"])
        }
        return account
    }

    /// expires_at 容错：ISO8601 字符串 / epoch 秒数字或字符串 / expires_in 秒数。
    private func parseExpiry(_ root: [String: Any]) -> Date? {
        if let seconds = int(root, ["expires_in"]), seconds > 0 {
            return Date().addingTimeInterval(TimeInterval(seconds))
        }
        for key in ["expires_at", "expire_at", "expires", "expiry"] {
            if let num = root[key] as? NSNumber, num.doubleValue > 0 {
                // 毫秒 epoch 容错
                let v = num.doubleValue > 10_000_000_000 ? num.doubleValue / 1000 : num.doubleValue
                return Date(timeIntervalSince1970: v)
            }
            if let text = root[key] as? String, !text.isEmpty {
                if let epoch = Double(text), epoch > 0 {
                    return Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000 : epoch)
                }
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = iso.date(from: text) { return date }
                iso.formatOptions = [.withInternetDateTime]
                if let date = iso.date(from: text) { return date }
                let plain = DateFormatter()
                plain.locale = Locale(identifier: "en_US_POSIX")
                plain.dateFormat = "yyyy-MM-dd HH:mm:ss"
                if let date = plain.date(from: text) { return date }
            }
        }
        return nil
    }

    private static func dateText(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: date)
    }

    private func parseSeriesList(_ json: Any) -> (items: [SeriesItem], hasMore: Bool, total: Int?, rawCount: Int, rawIds: [String]) {
        var dicts: [[String: Any]] = []
        var hasMore = false
        var total: Int?
        var pageSize: Int?
        func walk(_ value: Any, depth: Int) {
            if depth > 4 { return }
            if let arr = value as? [Any] {
                for v in arr { walk(v, depth: depth + 1) }
            } else if let dict = value as? [String: Any] {
                if depth <= 1 {
                    if let hm = dict["has_more"] as? Bool { hasMore = hm }
                    if let hm = dict["hasMore"] as? Bool { hasMore = hm }
                    if let hm = dict["has_next"] as? Bool { hasMore = hm }
                    if total == nil { total = int(dict, ["total", "total_count", "count"]) }
                    if pageSize == nil { pageSize = int(dict, ["page_size", "per_page", "limit"]) }
                    if let p = int(dict, ["page"]), let tp = int(dict, ["total_pages", "totalPages"]) {
                        hasMore = p < tp
                    }
                }
                let hasTitle = str(dict, ["title", "name"]) != nil
                let hasId = dict["id"] != nil
                if hasTitle && hasId
                    && (dict["poster"] != nil || dict["poster_url"] != nil
                        || dict["episodes_with_source"] != nil || dict["total_eps"] != nil
                        || dict["media_type"] != nil || dict["category"] != nil) {
                    dicts.append(dict)
                    return
                }
                for key in ["items", "results", "data", "list", "shows", "catalog"] {
                    if let v = dict[key] { walk(v, depth: depth + 1) }
                }
            }
        }
        walk(json, depth: 0)
        var seen = Set<String>()
        let items: [SeriesItem] = dicts.compactMap { d in
            guard let libraryId = int(d, ["id"]) else { return nil }
            let rawId = "lib-\(libraryId)"
            guard seen.insert(rawId).inserted else { return nil }
            let title = str(d, ["title", "name"]) ?? "未命名"
            let poster = str(d, ["poster_url", "poster", "poster_path"])
                .flatMap { URL(string: $0, relativeTo: CasLibraryConfig.base)?.absoluteURL }
            let mediaType = str(d, ["media_type", "kind"])
                ?? str(d, ["category"]).flatMap { $0.hasPrefix("movie") ? "movie" : nil }
            let withSource = int(d, ["episodes_with_source"])
            let totalEps = int(d, ["total_eps", "total_episodes", "episode_count"])
            var parts: [String] = []
            if let y = str(d, ["year"]) ?? int(d, ["year"]).map(String.init) { parts.append(y) }
            if mediaType == "movie" {
                parts.append("电影")
            } else if let c = withSource ?? totalEps {
                // 有源集数与总集数不一致时两个都露，不装齐全
                if let totalEps, let withSource, totalEps > withSource {
                    parts.append("\(withSource)/\(totalEps) 集")
                } else {
                    parts.append("\(c) 集")
                }
            }
            if let cat = CategoryMap.name(for: str(d, ["category_label", "category"])) { parts.append(cat) }
            var item = SeriesItem(id: rawId, tmdbId: int(d, ["tmdb_id"]),
                                  title: title, posterURL: poster,
                                  subtitle: parts.joined(separator: " · "),
                                  episodeCount: withSource ?? totalEps,
                                  year: str(d, ["year"]) ?? int(d, ["year"]).map(String.init),
                                  inPool: true, episodesWithSource: withSource,
                                  mediaType: mediaType)
            item.source = MediaSource.library.rawValue
            item.libraryId = libraryId
            item.categoryLabel = str(d, ["category_label", "category"])
            item.score = (d["vote_average"] as? NSNumber)?.doubleValue
                ?? (d["score"] as? NSNumber)?.doubleValue
                ?? str(d, ["rating"]).flatMap(Double.init)
            return item
        }
        let rawIds = dicts.compactMap { d in int(d, ["id"]).map { "lib-\($0)" } }
        // 服务端没给 has_more 时：整页满 page_size 才可能还有下一页
        if !hasMore, let pageSize, pageSize > 0, dicts.count >= pageSize {
            hasMore = true
        }
        return (items, hasMore && !dicts.isEmpty, total, dicts.count, rawIds)
    }

    /// 递归容错收集集条目：季/集号从父级透传，带 item_id（或带
    /// size/status 的 id）的都收；status 为 dead/missing 等失效源不收
    /// （不给点播）。含 sources/items 子数组的集节点本身不算一条源。
    private func collectEpisodes(_ value: Any, into out: inout [EpisodeEntry],
                                 seasonHint: Int? = nil, episodeHint: Int? = nil,
                                 stillHint: URL? = nil, overviewHint: String? = nil,
                                 airDateHint: String? = nil, runtimeHint: Int? = nil,
                                 titleHint: String? = nil, depth: Int = 0) {
        if depth > 8 { return }
        if let arr = value as? [Any] {
            for v in arr {
                collectEpisodes(v, into: &out, seasonHint: seasonHint,
                                episodeHint: episodeHint, stillHint: stillHint,
                                overviewHint: overviewHint, airDateHint: airDateHint,
                                runtimeHint: runtimeHint, titleHint: titleHint,
                                depth: depth + 1)
            }
            return
        }
        guard let dict = value as? [String: Any] else { return }
        let season = int(dict, ["season", "season_number", "seasonNumber"]) ?? seasonHint
        let episode = int(dict, ["episode", "episode_number", "episodeNumber", "ep"]) ?? episodeHint
        let still = urlValue(dict, ["still_url", "still_path", "still", "thumbnail_url", "image_url"]) ?? stillHint
        let overview = str(dict, ["overview", "description", "intro"]) ?? overviewHint
        let airDate = str(dict, ["air_date", "airDate"]) ?? airDateHint
        let runtime = int(dict, ["runtime", "duration"]) ?? runtimeHint
        let epTitle = str(dict, ["episode_title", "ep_title"]) ?? titleHint

        let childSources = (dict["sources"] as? [Any])
            ?? (dict["items"] as? [Any])
            ?? (dict["files"] as? [Any])
        let hasChildSources = !(childSources?.isEmpty ?? true)
        let status = str(dict, ["status", "state"])?.lowercased()
        let unavailable = status.map {
            ["dead", "missing", "unavailable", "invalid", "expired", "removed"].contains($0)
        } ?? false
        let itemId = int(dict, ["item_id", "itemId", "entry_id", "entryId"])
            ?? ((!hasChildSources
                 && (dict["size"] != nil || dict["status"] != nil
                     || dict["file_name"] != nil || dict["filename"] != nil
                     || episode != nil))
                ? int(dict, ["id"]) : nil)
        if let itemId, !unavailable {
            let name = str(dict, ["file_name", "filename", "fileName", "name", "title"])
                ?? "第\(episode ?? itemId)集"
            let size = int64(dict, ["size", "file_size", "fileSize"])
            var labelParts: [String] = []
            if let q = str(dict, ["quality", "quality_label", "qualityLabel", "label", "resolution"]) {
                labelParts.append(q)
            }
            if let size {
                labelParts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
            var entry = EpisodeEntry(id: itemId, season: season, episode: episode,
                                     name: name, size: size,
                                     label: labelParts.joined(separator: " · "),
                                     stillURL: still, overview: overview,
                                     airDate: airDate, runtime: runtime)
            entry.episodeTitle = epTitle
            out.append(entry)
        }
        for (_, v) in dict {
            collectEpisodes(v, into: &out, seasonHint: season, episodeHint: episode,
                            stillHint: still, overviewHint: overview,
                            airDateHint: airDate, runtimeHint: runtime,
                            titleHint: epTitle, depth: depth + 1)
        }
    }

    /// 只描述 JSON 结构（键名+数组长度，深度 3），不输出任何字段值。
    private func describeShape(_ value: Any, depth: Int = 0) -> String {
        if depth > 3 { return "…" }
        if let arr = value as? [Any] {
            let inner = arr.first.map { describeShape($0, depth: depth + 1) } ?? ""
            return "[\(arr.count) 项 \(inner)]"
        }
        if let dict = value as? [String: Any] {
            let parts = dict.keys.sorted().map { key -> String in
                if let v = dict[key], v is [Any] || v is [String: Any] {
                    return "\(key):\(describeShape(v, depth: depth + 1))"
                }
                return key
            }
            return "{\(parts.joined(separator: ", "))}"
        }
        return "值"
    }

    // MARK: 工具

    private func urlValue(_ d: [String: Any], _ keys: [String]) -> URL? {
        str(d, keys).flatMap { URL(string: $0, relativeTo: CasLibraryConfig.base)?.absoluteURL }
    }

    private func str(_ d: [String: Any], _ keys: [String]) -> String? {
        for k in keys {
            if let v = d[k] as? String, !v.isEmpty { return v }
            if let v = d[k] as? NSNumber { return v.stringValue }
        }
        return nil
    }

    private func int(_ d: [String: Any], _ keys: [String]) -> Int? {
        for k in keys {
            if let v = d[k] as? NSNumber { return v.intValue }
            if let v = d[k] as? String, let n = Int(v) { return n }
        }
        return nil
    }

    private func int64(_ d: [String: Any], _ keys: [String]) -> Int64? {
        for k in keys {
            if let v = d[k] as? NSNumber { return v.int64Value }
            if let v = d[k] as? String, let n = Int64(v) { return n }
        }
        return nil
    }

    private func bool(_ d: [String: Any], _ keys: [String]) -> Bool? {
        for k in keys {
            if let v = d[k] as? Bool { return v }
            if let v = d[k] as? NSNumber { return v.boolValue }
            if let v = d[k] as? String {
                if v == "true" || v == "1" { return true }
                if v == "false" || v == "0" { return false }
            }
        }
        return nil
    }
}

// MARK: - 片源路由（UI 只认统一模型）

/// 目录/搜索走当前片源；详情/取 CAS 按条目自身片源走
/// （收藏里另一片源的剧也能直接打开，不用先切换）。
enum PoolRouter {
    static func catalog(page: Int, offset: Int = 0) async throws -> (items: [SeriesItem], hasMore: Bool, total: Int?, rawCount: Int, rawIds: [String]) {
        switch MediaSource.current {
        case .author:
            return try await CasPool.shared.catalog(page: page, offset: offset)
        case .library:
            return try await CasLibraryClient.shared.catalog(page: page)
        }
    }

    static func search(_ keyword: String) async throws -> [SeriesItem] {
        switch MediaSource.current {
        case .author:
            return try await CasPool.shared.search(keyword)
        case .library:
            return try await CasLibraryClient.shared.search(keyword)
        }
    }

    static func detail(item: SeriesItem) async throws -> (meta: SeriesMeta, episodes: [EpisodeEntry], debugKeys: String) {
        if item.isLibrary {
            guard let libraryId = item.libraryId
                ?? Int(item.id.replacingOccurrences(of: "lib-", with: "")) else {
                throw CasLibraryError.badResponse("条目缺片库 id")
            }
            return try await CasLibraryClient.shared.detail(libraryId: libraryId)
        }
        guard let tmdbId = item.tmdbId else {
            throw CasPoolError.badResponse("条目缺 tmdb_id")
        }
        return try await CasPool.shared.seriesDetail(tmdbId: tmdbId, mediaType: item.mediaType)
    }

    static func issueCas(item: SeriesItem, entryId: Int) async throws -> CasFile {
        if item.isLibrary {
            return try await CasLibraryClient.shared.issue(itemId: entryId)
        }
        return try await CasPool.shared.issueCas(entryId: entryId)
    }
}
