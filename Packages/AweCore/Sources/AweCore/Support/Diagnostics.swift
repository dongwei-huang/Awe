// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
import UIKit

/// 日志。只存在本机，最多两份各 256KB，新的顶掉旧的；用户在设置里导出才会离开手机
enum DYLiveModel {
    private static let queue = DispatchQueue(label: "awe.log", qos: .utility)
    private static let isEchoing = ProcessInfo.processInfo.environment["AWE_LOG"] == "1"
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var size = 0
    /// 单份日志超过这个大小就滚动，旧的只留一份，自动清掉更早的
    private static let limit = 256 * 1024
    static let current = URL.cachesDirectory.appending(path: "awe.log"), previous = URL.cachesDirectory.appending(path: "awe.old.log")
    nonisolated(unsafe) private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func log(_ s: @autoclosure () -> String) {
        let line = s(), now = Date.now
        #if DEBUG
        if isEchoing { print(line) }
        #endif
        queue.async {
            if handle == nil {
                if !FileManager.default.fileExists(atPath: current.path) { FileManager.default.createFile(atPath: current.path, contents: nil) }
                handle = try? FileHandle(forWritingTo: current)
                size = Int((try? handle?.seekToEnd()) ?? 0)
            }
            let d = Data((clock.string(from: now) + " " + line.prefix(600) + "\n").utf8)
            try? handle?.write(contentsOf: d)
            size += d.count
            guard size > limit else { return }
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: current, to: previous)
        }
    }

    static func flushed<T>(_ body: () -> T) -> T { queue.sync(execute: body) }
}

func ddWrite(_ s: @autoclosure () -> String) { DYLiveModel.log(s()) }

/// 导出给人看的诊断日志
public enum Diagnostics {
    /// 凭据、手机号、账号标识都抹掉
    nonisolated(unsafe) private static let secrets: [(NSRegularExpression, String)] = [
        (#"(?i)\b(sessionid\w*|sid_\w+|uid_tt\w*|ssid\w*|ms_?token|a_bogus|x-bogus|ticket|ts_?sign|csrf\w*|token|sec_?u?id|sec_user_id|verifyfp|fp|ttwid|odin_tt|s_v_web_id|uifid|cookie|note|text)(["']?\s*[=:]\s*["']?)[^\s&"',;}]+"#, "$1$2…"),
        (#"MS4wLjAB[\w-]+"#, "…"),
        (#"(?<!\d)1[3-9]\d{9}(?!\d)"#, "…"),
        (#"[A-Za-z0-9+/_-]{48,}={0,2}"#, "…"),
        (#"(https?://[^\s?]+)\?\S+"#, "$1?…"),
    ].map { (try! NSRegularExpression(pattern: $0), $1) }

    static func redact(_ s: String) -> String {
        secrets.reduce(s) { $1.0.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: $1.1) }
    }

    private static let model: String = {
        var machine = utsname()
        uname(&machine)
        return withUnsafeBytes(of: &machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    @MainActor public static func export() async throws -> URL {
        let info = Bundle.main.infoDictionary ?? [:], client = AweClient.shared
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        let head = """
        Awe \(info["CFBundleShortVersionString"] ?? "") (\(info["CFBundleVersion"] ?? ""))
        \(model) iOS \(UIDevice.current.systemVersion)
        窗口 \(Int(window?.bounds.width ?? 0))×\(Int(window?.bounds.height ?? 0)) 边距 \(window?.safeAreaInsets ?? .zero)
        登录 \(client.session) 资料 \(client.me != nil) 原生票据 \(DYNativeTicket.hasTicket) 蜂窝 \(DYNetPath.shared.cellular)
        导出 \(Date.now.formatted(date: .numeric, time: .standard))

        """
        return try await Task.detached {
            let all = DYLiveModel.flushed {
                [DYLiveModel.previous, DYLiveModel.current].reduce(into: Data()) { out, url in
                    if let d = try? Data(contentsOf: url) { out.append(d) }
                }
            }
            // 导出的文件也限量：只留最近一段，从完整行开始，更早的自动省略
            let cap = 384 * 1024
            var body = all
            if all.count > cap {
                body = Data(all.suffix(cap))
                if let nl = body.firstIndex(of: 0x0A) { body = Data(body[body.index(after: nl)...]) }
            }
            let omitted = all.count > cap ? "（更早日志已自动省略）\n" : ""
            // 以前导出的旧文件顺手删掉，不在临时目录里越堆越多
            let dir = URL.temporaryDirectory
            if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for u in old where u.lastPathComponent.hasPrefix("Awe_log_") { try? FileManager.default.removeItem(at: u) }
            }
            let url = dir.appending(path: "Awe_log_\(Int(Date.now.timeIntervalSince1970)).txt")
            try (head + omitted + redact(String(decoding: body, as: UTF8.self))).write(to: url, atomically: true, encoding: .utf8)
            return url
        }.value
    }
}
