import SwiftUI
import PhotosUI
import Vision
import ImageIO
import Darwin
import UIKit

enum FeedbackConfig {
    static let enabled = Bundle.main.object(forInfoDictionaryKey: "FeedbackEnabled") as? Bool ?? false
    static var endpoint: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "FeedbackEndpoint") as? String,
              let url = URL(string: raw), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.path == "/feedback",
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }
    static let issues = "https://github.com/O96u/ParcelHelper/issues"
}

private struct FeedbackReport: Encodable {
    let id, category, platform, version, device, system, steps, actual, expected: String
    let screenshot: Data?

    var title: String { "[\(category)] \(platform) · " + actual.components(separatedBy: .newlines).joined(separator: " ").prefix(36).description }
    private func quoted(_ value: String) -> String {
        (value.isEmpty ? "未填写" : value).components(separatedBy: .newlines).map { "    " + $0 }.joined(separator: "\n")
    }
    var body: String {
        """
        ### 平台与环境
        \(platform) · v\(version) · \(device) · iOS \(system)

        ### 复现步骤
        \(quoted(steps))

        ### 实际情况
        \(quoted(actual))

        ### 期望结果
        \(quoted(expected))
        """
    }
    static func mask(_ value: String) -> String {
        let patterns = [
            #"(?i)(?:(?:验证码|取件码|提货码|运单号|订单号)\s*[:：=为]?\s*(?=[A-Za-z0-9])|(?:cookie|authorization|bearer|token|密码|收件人|收货人|姓名|电话|手机号码?|地址))\s*[:：=为]?\s*[^\n，。；]+"#,
            #"(?i)https?://\S+|[\w.+-]+@[\w.-]+\.\w+|[a-z0-9_-]*\d{7,}[a-z0-9_-]*|\d{1,4}[-－]\d{2,6}(?:[-－]\d{1,6})?|\b1[3-9]\d[ -]?\d{4}[ -]?\d{4}\b"#
        ]
        return patterns.reduce(value) { $0.replacingOccurrences(of: $1, with: "[已隐藏]", options: .regularExpression) }
            .replacingOccurrences(of: "@", with: "＠")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// Only send re-encoded pixels. OCR and barcode detection stay on device.
private enum FeedbackImage {
    static func prepare(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary) else { throw URLError(.cannotDecodeContentData) }
        let words = VNRecognizeTextRequest()
        words.recognitionLanguages = ["zh-Hans", "en-US"]
        let codes = VNDetectBarcodesRequest()
        let faces = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([words, codes, faces])
        var masks = (codes.results ?? []).map(\.boundingBox)
        masks += (faces.results ?? []).map(\.boundingBox)
        for line in words.results ?? [] {
            let text = line.topCandidates(1).first?.string ?? ""
            if FeedbackReport.mask(text) != text || text.range(of: #"\d{4,}"#, options: .regularExpression) != nil {
                masks.append(line.boundingBox)
            }
        }
        let size = CGSize(width: CGFloat(image.width), height: CGFloat(image.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            for box in masks {
                ctx.fill(CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                                width: box.width * size.width, height: box.height * size.height)
                    .insetBy(dx: -5, dy: -5))
            }
        }
        guard let jpeg = rendered.jpegData(compressionQuality: 0.78), jpeg.count <= 900_000 else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        return jpeg
    }
}

struct FeedbackPage: View {
    @State private var category = "同步异常"
    @State private var platform = "通用"
    @State private var actual = ""
    @State private var steps = ""
    @State private var expected = ""
    @State private var photo: PhotosPickerItem?
    @State private var screenshot: Data?
    @State private var processing = false
    @State private var message = ""
    @State private var preview: FeedbackReport?
    @State private var requestID = UUID()
    @State private var submitting = false
    @State private var issue: URL?
    @Environment(\.openURL) private var openURL

    private func report() -> FeedbackReport {
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return FeedbackReport(id: requestID.uuidString, category: category, platform: platform,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知",
            device: model, system: UIDevice.current.systemVersion, steps: FeedbackReport.mask(steps),
            actual: FeedbackReport.mask(actual), expected: FeedbackReport.mask(expected), screenshot: screenshot)
    }

    var body: some View {
        Form {
            if let issue {
                Section {
                    Label("反馈已提交，感谢你的测试！", systemImage: "checkmark.circle.fill")
                    Link("查看 GitHub 工单", destination: issue)
                }
            } else if let preview {
                Section("公开内容预览") {
                    Text(preview.title).font(.headline)
                    Text(preview.body).textSelection(.enabled)
                    if let bytes = preview.screenshot, let image = UIImage(data: bytes) {
                        Image(uiImage: image).resizable().scaledToFit()
                        if FeedbackConfig.endpoint == nil {
                            Button("复制处理后的截图") {
                                UIPasteboard.general.setItems([["public.jpeg": bytes]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                                message = "已复制，5 分钟内可粘贴到 GitHub。"
                            }
                        }
                    }
                }
                Section {
                    Text("工单将公开显示在 GitHub。自动遮盖可能遗漏，请确认没有姓名、地址、账号、取件码或其他隐私信息。")
                    Button(FeedbackConfig.endpoint == nil ? "前往 GitHub 确认发布" : "确认公开并提交") {
                        submitting = true
                        Task { await send(preview) }
                    }
                    Button("返回修改") { self.preview = nil; message = ""; requestID = UUID() }
                }.disabled(submitting)
            } else {
                Section("问题分类") {
                    Picker("类型", selection: $category) {
                        ForEach(["同步异常", "物流状态", "取件码", "登录授权", "卡顿或崩溃", "功能建议", "其他"], id: \.self) { Text($0) }
                    }
                    Picker("平台", selection: $platform) {
                        ForEach(["通用"] + PlatformCatalog.rows.map(\.title) + ["其他"], id: \.self) { Text($0) }
                    }
                }
                Section("反馈内容") {
                    TextField("遇到了什么问题？", text: $actual, axis: .vertical).lineLimit(3...9)
                    TextField("如何复现？（选填）", text: $steps, axis: .vertical).lineLimit(2...6)
                    TextField("期望的结果（选填）", text: $expected, axis: .vertical).lineLimit(2...6)
                    Text("请勿填写隐私信息。将自动附上应用版本、机型和 iOS 版本，不读取运行日志。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label(screenshot == nil ? "添加截图（选填）" : "更换截图", systemImage: "photo")
                    }.disabled(processing)
                    if processing { ProgressView("正在本机遮盖敏感内容…") }
                    if screenshot != nil {
                        Button("移除截图", role: .destructive) { photo = nil; screenshot = nil }
                    }
                    if FeedbackConfig.endpoint == nil {
                        Text("将打开 GitHub 预填页面，需要登录后发布。截图请在预览页复制，再粘贴到 GitHub。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("预览反馈") {
                        let draft = report()
                        guard [draft.actual, draft.steps, draft.expected].allSatisfy({ $0.utf16.count <= 1200 }) else {
                            message = "每项内容请控制在 1200 字以内。"; return
                        }
                        message = ""
                        preview = draft
                    }.disabled(processing || (photo != nil && screenshot == nil) || actual.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if !message.isEmpty {
                Text(message).foregroundStyle(.secondary)
                if let url = URL(string: FeedbackConfig.issues) { Link("查看已有工单", destination: url) }
            }
            if submitting { ProgressView("正在提交…") }
        }
        .navigationTitle("问题反馈")
        .task(id: photo) {
            guard let photo else { return }
            screenshot = nil
            processing = true
            message = ""
            defer { processing = false }
            do {
                guard let bytes = try await photo.loadTransferable(type: Data.self) else { throw URLError(.badURL) }
                let safe = try await Task.detached(priority: .userInitiated) { try FeedbackImage.prepare(bytes) }.value
                try Task.checkCancellation()
                screenshot = safe
            } catch {
                self.photo = nil
                message = "截图处理失败，请换一张较小的截图或仅提交文字。"
            }
        }
    }

    @MainActor private func send(_ draft: FeedbackReport) async {
        defer { submitting = false }
        guard let endpoint = FeedbackConfig.endpoint else {
            var parts = URLComponents(string: FeedbackConfig.issues + "/new")
            parts?.queryItems = [.init(name: "title", value: draft.title), .init(name: "body", value: draft.body)]
            guard let url = parts?.url, url.absoluteString.count < 7800 else {
                message = "内容过长，请精简后再试。"; return
            }
            openURL(url)
            return
        }
        do {
            var request = URLRequest(url: endpoint, timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(draft)
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 429 { message = "提交过于频繁，请稍后再试。"; return }
            if status == 503 { message = "反馈服务暂时关闭，请稍后再试。"; return }
            struct Receipt: Decodable { let number: Int }
            guard status == 201, let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                  receipt.number > 0 else { throw URLError(.badServerResponse) }
            message = ""
            issue = URL(string: FeedbackConfig.issues + "/" + String(receipt.number))
            screenshot = nil
            photo = nil
            preview = nil
        } catch {
            message = "未确认提交结果，请先查看 GitHub 工单列表，避免重复提交。"
        }
    }
}
