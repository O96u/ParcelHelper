import SwiftUI
import WidgetKit
import AppIntents
import Combine
import UIKit
import CoreImage.CIFilterBuiltins
import UserNotifications
import WebKit

// Native Settings implementation. The original Scripting-only auth and live-code
// retrieval APIs are not reproduced; this code never fabricates login success.
private enum NativeSettingsUI {
    static let background = Color(uiColor: .systemGroupedBackground)
    static let brand = Color(red: 0.42, green: 0.36, blue: 0.82)
}

struct ProfileSettingsPage: View {
    @EnvironmentObject private var store: ParcelStore
    @State private var nickname = ""
    @AppStorage("native.profile.avatar") private var avatar = "person.crop.circle.fill"
    @State private var saved = false
    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: avatar)
                            .font(.system(size: 48, weight: .regular))
                            .foregroundStyle(.white)
                            .frame(width: 94, height: 94)
                            .background(AppTheme.accent, in: Circle())
                    }
                    Spacer()
                }.padding(.vertical, 12)
                Picker("头像样式", selection: $avatar) {
                    Label("默认", systemImage: "person.crop.circle.fill").tag("person.crop.circle.fill")
                    Label("包裹", systemImage: "shippingbox.circle.fill").tag("shippingbox.circle.fill")
                    Label("笑脸", systemImage: "face.smiling.fill").tag("face.smiling.fill")
                }
                TextField("昵称", text: $nickname)
                    .textInputAutocapitalization(.never)
                    .onSubmit(save)
                Button("保存资料", action: save).disabled(nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if saved { Label("已保存到本机", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            } header: { Text("资料") }
            Section("数据") {
                LabeledContent("包裹总数", value: String(store.snapshot.parcels.count))
                LabeledContent("驿站数量", value: String(store.snapshot.stations.count))
            }
        }
        .navigationTitle("个人资料")
        .onAppear { nickname = store.snapshot.preferences.nickName }
    }
    private func save() {
        let v = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        store.changePreferences { $0.nickName = v }
        saved = true
    }
}

struct PlatformImportHubPage: View {
    var body: some View { PlatformsHome().navigationTitle("平台物流导入") }
}

struct PickupKeywordSettings: View {
    @EnvironmentObject private var store: ParcelStore
    @Environment(\.dismiss) private var dismiss
    @State private var pending = UserDefaults.standard.stringArray(forKey: PickupKeywords.pendingKey)?.joined(separator: "，") ?? ""
    @State private var picked = UserDefaults.standard.stringArray(forKey: PickupKeywords.pickedKey)?.joined(separator: "，") ?? ""

    var body: some View {
        Form {
            Section("待取件") {
                TextField("例如：已存至邻里服务站", text: $pending, axis: .vertical)
            }
            Section("已取件") {
                TextField("例如：本人已核销出库", text: $picked, axis: .vertical)
            }
            Text("匹配物流文字，多个短语用逗号分隔。清空后仅使用内置规则。平台明确状态优先。请使用完整短语，以免误判。同步时已确认取件的记录不会自动撤销。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("取件状态关键词")
        .toolbar {
            Button("保存") {
                UserDefaults.standard.set(PickupKeywords.parse(pending), forKey: PickupKeywords.pendingKey)
                UserDefaults.standard.set(PickupKeywords.parse(picked), forKey: PickupKeywords.pickedKey)
                store.persist()
                dismiss()
            }
        }
    }
}

struct ShortcutsSettingsPage: View {
    @AppStorage("native.clipboard.autoRecognize") private var autoRecognizeClipboard = true

    var body: some View {
        Form {
            Section("系统快捷指令") {
                ShortcutsLink().shortcutsLinkStyle(.automatic)
                Toggle("打开 App 时识别剪贴板", isOn: $autoRecognizeClipboard)
                Text("复制取件短信或 SF、ZT、JT 等快递运单号，打开 App 后可确认导入；不会自动添加。")
                    .font(.footnote).foregroundStyle(.secondary)
                ShareLink(item: "包裹助手支持复制物流短信或订单文字，然后在包裹页面中选择平台物流导入。") {
                    Label("分享导入说明", systemImage: "square.and.arrow.up")
                }
            }
            Section("短信自动化") {
                Text("在「快捷指令 → 自动化 → 信息」设置触发条件，添加「包裹助手·导入快递文字」动作。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("快捷指令与自动化")
    }
}

// Faithful native port of ui/identity.tsx: separate Taobao, Cainiao and PDD
// dynamic identity codes. No manually fabricated identity codes.
private enum IdentityRoute: Hashable, Identifiable {
    case accounts
    case code(String)
    var id: String {
        switch self {
        case .accounts: return "accounts"
        case .code(let value): return "code-" + value
        }
    }
}

struct IdentitySettingsPage: View {
    @AppStorage("native.id.taobao.enabled") private var taobao = true
    @AppStorage("native.id.cainiao.enabled") private var cainiao = true
    @AppStorage("native.id.pdd.enabled") private var pdd = true
    @AppStorage("native.id.jd.enabled") private var jd = true
    @State private var hasSession: [String: Bool] = [:]
    @State private var alert: String?
    @State private var destination: IdentityRoute?

    var body: some View {
        Form {
            Section {
                row("淘宝", "taobao", enabled: $taobao)
                row("菜鸟", "cainiao", enabled: $cainiao)
                row("拼多多", "pdd", enabled: $pdd)
                row("京东", "jd", enabled: $jd)
            } header: { Text("快捷入口设置") } footer: {
                Text("这里只管理首页身份码快捷入口，不影响取件列表。登录统一在「设置 → 账号授权」操作；关闭入口不会解除授权。")
            }
            Section {
                Button {
                    destination = .accounts
                } label: {
                    Label("账号授权", systemImage: "person.badge.key")
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle("身份码设置")
        .navigationDestination(item: $destination) { selected in
            switch selected {
            case .accounts:
                PlatformAccountsPage()
            case .code(let id):
                if id == "jd" {
                    JDIdentityPage()
                } else {
                    IdentityDetailPage(
                        title: id == "pdd" ? "拼多多" : id == "cainiao" ? "菜鸟" : "淘宝",
                        platform: id
                    )
                }
            }
        }
        .task { await checkLogin() }
        .onAppear { Task { await checkLogin() } }
        .alert("身份码", isPresented: Binding(
            get: { alert != nil },
            set: { if !$0 { alert = nil } }
        )) {
            Button("确定") { alert = nil }
        } message: { Text(alert ?? "") }
    }

    private func row(_ name: String, _ id: String, enabled: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Image("brand_" + id)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 38, height: 38)
                .clipShape(Circle())
            Button {
                destination = .code(id)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.body).foregroundStyle(.primary)
                    Text(hasSession[id] == true
                         ? "已授权 · 动态取件码"
                         : "未授权 · 请前往账号授权")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("显示", isOn: Binding(
                get: { enabled.wrappedValue },
                set: { value in
                    if value && hasSession[id] != true {
                        alert = "请先在「账号授权」中登录" +
                            (id == "pdd" ? "拼多多" : id == "cainiao" ? "菜鸟" :
                              id == "jd" ? "京东" : "淘宝")
                    } else {
                        enabled.wrappedValue = value
                    }
                }
            ))
            .labelsHidden()
        }
        .padding(.vertical, 6)
    }

    private func checkLogin() async {
        for platform in ["taobao", "cainiao", "pdd"] {
            hasSession[platform] = await NativeParcelSync.hasIdentitySession(platform)
        }
        hasSession["jd"] = await ParcelAccounts.hasSession(
            "jd", accountID: ParcelAccounts.activeID(for: "jd"))
    }
}

private enum IdentityPresentation: String, Identifiable {
    case qr, barcode
    var id: String { rawValue }
}

struct IdentityDetailPage: View {
    let title: String
    let platform: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var identity: NativeParcelSync.IdentityResult?
    @State private var identityAccountID = ""
    @State private var now = Date()
    @State private var fetching = false
    @State private var authorized = false
    @State private var failure: String?
    @State private var fullScreen: IdentityPresentation?
    @State private var nextAttempt = Date.distantPast
    @State private var notice: String?
    @State private var cainiaoOfficialFallback = false
    @State private var officialRefresh = 0
    @State private var identityGeneration = 0
    @State private var officialPhase: CainiaoIdentityPhase = .loading
    @State private var cainiaoCertificationUnavailable = false
    @State private var showingCainiaoPage = false
    @State private var officialPageFailed = false
    private let blue = Color(red: 0.19, green: 0.49, blue: 0.96)
    private var validCode: String? {
        guard let identity, identity.expiresAt > now, authorized,
              identityAccountID == ParcelAccounts.activeID(for: platform),
              identityGeneration == ParcelAccounts.syncGeneration(identityAccountID) else {
            return nil
        }
        return identity.code
    }
    private var remaining: Int {
        guard let identity else { return 0 }
        return max(0, Int(identity.expiresAt.timeIntervalSince(now).rounded(.down)))
    }
    private var remainingText: String {
        String(format: "%02d:%02d", remaining / 60, remaining % 60)
    }
    private var qr: UIImage? {
        guard let code = validCode else { return nil }
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(code.utf8)
        generator.correctionLevel = "M"
        guard let ci = generator.outputImage else { return nil }
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: 9, y: 9))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: image)
    }
    private var barcode: UIImage? {
        guard let code = validCode else { return nil }
        let generator = CIFilter.code128BarcodeGenerator()
        generator.message = Data(code.utf8)
        guard let ci = generator.outputImage else { return nil }
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: 3, y: 3))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: image)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Label("默认账号：" + ParcelAccounts.displayName(
                        ParcelAccounts.activeID(for: platform), platform: platform),
                          systemImage: "person.crop.circle")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    NavigationLink {
                        MultiAccountPage(platformID: platform)
                    } label: {
                        Text("管理默认账号").font(.subheadline)
                    }
                }
                if platform == "cainiao" && cainiaoOfficialFallback {
                    VStack(spacing: 12) {
                        if officialPhase == .loading || officialPhase == .ready {
                            ZStack {
                                CainiaoOfficialIdentityWebView(
                                    accountID: identityAccountID
                                ) { phase in
                                    guard identityAccountID == ParcelAccounts.activeID(for: "cainiao"),
                                          identityGeneration == ParcelAccounts.syncGeneration(identityAccountID) else {
                                        officialPhase = .authorizationRequired
                                        return
                                    }
                                    officialPhase = phase
                                }
                                .id(identityAccountID + ":" + String(officialRefresh))
                                .opacity(officialPhase == .ready &&
                                         identityAccountID == ParcelAccounts.activeID(for: "cainiao") &&
                                         identityGeneration == ParcelAccounts.syncGeneration(identityAccountID) ? 1 : 0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(officialPhase != .ready)
                                if officialPhase == .loading {
                                    ProgressView("正在获取菜鸟身份码…")
                                }
                            }
                            .frame(height: 265)
                            .background(officialPhase == .ready ? Color.white : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 14))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        } else {
                            Image(systemName: "qrcode")
                                .font(.system(size: 52)).foregroundStyle(.secondary)
                            Text(!authorized ? "请先登录菜鸟账号" : "暂未获取菜鸟出库码")
                                .font(.headline)
                            if authorized {
                                Text(officialPhase == .authorizationRequired
                                     ? "包裹查询已授权，但菜鸟网页提示需要验证。请用上方默认账号在官方页面查看，如有提示请按页内指引操作。"
                                     : cainiaoCertificationUnavailable
                                        ? "当前账号的网页会话未获取出库码。请确认默认账号与菜鸟 App 中使用的账号一致。"
                                        : "菜鸟网页暂未加载出库码，请稍后重试。")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                Button("打开菜鸟官方页面") {
                                    officialPageFailed = false
                                    showingCainiaoPage = true
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(fetching)
                                Text("若网页仍未提供出库码，请使用菜鸟官方 App。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if !authorized {
                                NavigationLink {
                                    MultiAccountPage(platformID: "cainiao")
                                } label: {
                                    Text("前往账号授权").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button("重新获取") { Task { await refresh() } }
                                    .buttonStyle(.bordered)
                                    .disabled(fetching)
                            }
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 24))
                } else if !authorized {
                    VStack(spacing: 15) {
                        Image(systemName: "person.badge.key")
                            .font(.system(size: 44)).foregroundStyle(blue)
                        Text("当前账号暂时无法获取身份码")
                            .font(.headline)
                        NavigationLink {
                            PlatformAccountsPage()
                        } label: {
                            Text("管理账号授权").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 23))
                } else {
                    VStack(spacing: 14) {
                        if let img = barcode {
                            Button {
                                fullScreen = .barcode
                            } label: {
                                Image(uiImage: img)
                                    .resizable().interpolation(.none)
                                    .scaledToFit().frame(maxWidth: 320, maxHeight: 95)
                                    .padding(12)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                            }.buttonStyle(.plain)
                        }
                        if let img = qr {
                            Button {
                                fullScreen = .qr
                            } label: {
                                Image(uiImage: img)
                                    .resizable().interpolation(.none)
                                    .scaledToFit()
                                    .frame(width: 185, height: 185)
                                    .padding(10)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 15))
                            }.buttonStyle(.plain)
                        } else {
                            Image(systemName: "qrcode")
                                .font(.system(size: 110, weight: .ultraLight))
                                .foregroundStyle(.secondary)
                                .frame(width: 210, height: 210)
                        }
                        if fetching {
                            ProgressView(platform == "cainiao" ? "正在读取菜鸟官方身份码…" : "正在从平台获取身份码…")
                        } else if let _ = validCode {
                            Text("点条码或二维码可全屏出示")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(remainingText + " 后自动换码")
                                .font(.caption).foregroundStyle(remaining < 60 ? Color.red : Color.secondary)
                                .monospacedDigit()
                        } else {
                            Text(identity == nil ? "尚未取得有效身份码" : "身份码已过期，请刷新")
                                .font(.subheadline).foregroundStyle(.orange)
                        }
                        if platform != "cainiao" && identity?.certified != nil {
                            Label(identity?.certified == true ? "已实名认证" : "未完成实名认证",
                                  systemImage: identity?.certified == true ? "checkmark.shield" : "exclamationmark.shield")
                                .font(.caption)
                                .foregroundStyle(identity?.certified == true ? Color.green : Color.red)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 24))
                    if let mobile = identity?.mobile, platform == "pdd" {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("取件人").font(.headline)
                            LabeledContent("绑定手机号", value: mobile)
                        }
                        .padding(18)
                        .background(Color(uiColor: .secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 22))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("身份码编号").font(.headline)
                        HStack(spacing: 12) {
                            Image("brand_" + platform)
                                .resizable().scaledToFill().frame(width: 34, height: 34)
                                .clipShape(Circle())
                            Text(validCode ?? "未获取")
                                .font(.system(size: 17, weight: .semibold, design: .rounded))
                                .minimumScaleFactor(0.6).lineLimit(1)
                                .textSelection(.enabled)
                            Spacer(minLength: 2)
                            Button("复制") {
                                if let code = validCode {
                                    UIPasteboard.general.string = code
                                    notice = "身份码已复制。请注意它可能很快过期。"
                                }
                            }.disabled(validCode == nil)
                        }
                    }
                    .padding(18)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 22))
                }
                if let failure {
                    Text(failure)
                        .font(.subheadline).foregroundStyle(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 22)
            .padding(.bottom, 90)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(title + "身份码")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }.disabled(fetching)
            }
        }
        .sheet(isPresented: $showingCainiaoPage, onDismiss: {
            Task { await refresh() }
        }) {
            NavigationStack {
                VStack(spacing: 8) {
                    if officialPageFailed {
                        Text("网页加载失败或跳转受限，请使用菜鸟官方 App。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if identityAccountID == ParcelAccounts.activeID(for: "cainiao"),
                       identityGeneration == ParcelAccounts.syncGeneration(identityAccountID),
                       ParcelAccounts.canSync("cainiao", accountID: identityAccountID) {
                        CainiaoOfficialIdentityWebView(accountID: identityAccountID, interactive: true) { phase in
                            officialPageFailed = phase == .failed || phase == .authorizationRequired
                        }
                    } else {
                        Text("默认账号已变更，请关闭后重新获取。")
                    }
                }
                .navigationTitle("菜鸟官方页面")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("关闭并刷新") { showingCainiaoPage = false }
                    }
                }
            }
        }
        .onAppear { Task { await refresh() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await refresh() }
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { date in
            now = date
            if let item = identity, date >= item.expiresAt,
               date >= nextAttempt, !fetching {
                nextAttempt = date.addingTimeInterval(15)
                Task { await refresh() }
            }
        }
        .fullScreenCover(item: $fullScreen) { mode in
            IdentityFullScreenCode(
                mode: mode, code: validCode ?? "",
                expiresAt: identity?.expiresAt ?? Date.distantPast,
                image: mode == .qr ? qr : barcode)
        }
        .alert("身份码", isPresented: Binding(get: { notice != nil },
                                             set: { if !$0 { notice = nil } })) {
            Button("确定") { notice = nil }
        } message: { Text(notice ?? "") }
    }
    @MainActor private func refresh() async {
        guard !fetching, !showingCainiaoPage else { return }
        let requestedAccountID = ParcelAccounts.activeID(for: platform)
        if platform == "cainiao" {
            cainiaoOfficialFallback = false
            officialPhase = .loading
            officialRefresh += 1
            cainiaoCertificationUnavailable = false
        }
        fetching = true
        defer { fetching = false }
        let generation = ParcelAccounts.syncGeneration(requestedAccountID)
        if requestedAccountID != identityAccountID || identityGeneration != generation {
            identity = nil
            authorized = false
            cainiaoOfficialFallback = false
        }
        identityGeneration = generation
        if platform == "cainiao" {
            identityAccountID = requestedAccountID
            identity = nil
            ParcelRunLog.record("菜鸟身份码", "开始获取默认账号身份码")
            let session = await ParcelAccounts.hasSession("cainiao", accountID: requestedAccountID)
            ParcelRunLog.record("菜鸟身份码", "包裹同步登录标记：\(session ? "有效" : "未识别")")
        }
        authorized = await NativeParcelSync.hasIdentitySession(platform)
        if platform == "cainiao" {
            ParcelRunLog.record("菜鸟身份码", "原生身份码会话预检查：\(authorized ? "通过" : "未通过")")
        }
        guard requestedAccountID == ParcelAccounts.activeID(for: platform),
              generation == ParcelAccounts.syncGeneration(requestedAccountID),
              !Task.isCancelled else {
            identity = nil
            cainiaoOfficialFallback = false
            return
        }
        guard authorized else {
            identity = nil
            failure = nil
            if platform == "cainiao" {
                cainiaoOfficialFallback = true
                officialPhase = .authorizationRequired
                ParcelRunLog.record("菜鸟身份码", "未授权，需前往账号授权")
            }
            return
        }
        do {
            let response = try await NativeParcelSync.identityCode(platform)
            guard requestedAccountID == ParcelAccounts.activeID(for: platform),
                  generation == ParcelAccounts.syncGeneration(requestedAccountID),
                  !Task.isCancelled,
                  !response.code.isEmpty, response.expiresAt > Date() else {
                throw NativeSyncError.badResponse("接口未返回有效身份码")
            }
            identityAccountID = requestedAccountID
            identity = response
            cainiaoOfficialFallback = false
            if platform == "cainiao" {
                ParcelRunLog.record("菜鸟身份码", "原生接口已返回有效身份码")
            }
            now = Date()
            failure = nil
            nextAttempt = response.expiresAt
        } catch {
            // An expired/revoked code must never remain scannable.
            identity = nil
            guard requestedAccountID == ParcelAccounts.activeID(for: platform),
                  generation == ParcelAccounts.syncGeneration(requestedAccountID),
                  !Task.isCancelled else {
                cainiaoOfficialFallback = false
                return
            }
            if platform == "cainiao" {
                failure = nil
                cainiaoOfficialFallback = true
                officialPhase = .loading
                // Classify only known failure categories. Never log raw response or credentials.
                let reason = error.localizedDescription.uppercased()
                cainiaoCertificationUnavailable = reason.contains("认证状态均未通过")
                let category: String
                if reason.contains("SESSION_EXPIRED") { category = "接口会话过期" }
                else if reason.contains("TOKEN") { category = "网关令牌异常" }
                else if reason.contains("ILLEGAL_ACCESS") { category = "接口访问受限" }
                else if reason.contains("TRAFFIC_LIMIT") || reason.contains("RGV") { category = "平台限制访问" }
                else if reason.contains("有效期") { category = "有效期异常" }
                else if reason.contains("认证状态均未通过") { category = "当前网页会话三项认证标记均为 false，未下发出库码" }
                else if reason.contains("仅返回认证状态") { category = "接口只返回认证状态，未下发出库码" }
                else if reason.contains("未返回有效身份码") { category = "响应缺少有效身份码" }
                else if reason.contains("验证") { category = "平台要求验证或响应异常" }
                else { category = "原生请求失败" }
                ParcelRunLog.record("菜鸟身份码", category + "，尝试只读官方页面")
            } else {
                failure = error.localizedDescription
            }
        }
    }
}

// The automatic preview is read-only. Interactive verification stays in the official page.
enum CainiaoIdentityPhase: String {
    case loading, ready, authorizationRequired, failed
}

private struct CainiaoOfficialIdentityWebView: UIViewRepresentable {
    let accountID: String
    var interactive = false
    let onPhase: (CainiaoIdentityPhase) -> Void
    private static let entry = URL(string: "https://page.cainiao.com/cn-app-web/identity-code/index.html#/")!

    func makeCoordinator() -> Coordinator { Coordinator(interactive: interactive, onPhase: onPhase) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = ParcelAccounts.websiteDataStore(for: accountID)
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        if interactive {
            ParcelRunLog.record("菜鸟身份码", "用户打开官方验证页面")
        } else {
            web.isUserInteractionEnabled = false
            ParcelRunLog.record("菜鸟身份码", "开始官方 H5 只读检查")
            context.coordinator.start(web)
        }
        web.load(URLRequest(url: Self.entry, cachePolicy: .reloadIgnoringLocalCacheData))
        return web
    }
    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.onPhase = onPhase
    }
    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        web.stopLoading()
        web.navigationDelegate = nil
        web.uiDelegate = nil
    }

    static let phaseJS = #"""
    (function(){
      if(location.origin!=='https://page.cainiao.com' ||
         location.pathname!=='/cn-app-web/identity-code/index.html')return 'authorizationRequired';
      function visible(node){
        if(!node||!node.getClientRects().length)return false;
        for(var n=node;n;n=n.parentElement){
          var s=getComputedStyle(n);
          if(s.display==='none'||s.visibility==='hidden'||Number(s.opacity)===0)return false;
        }
        return true;
      }
      var frames=document.querySelectorAll('iframe');
      for(var i=0;i<frames.length;i++){
        var f=frames[i];
        if(!visible(f))continue;
        var raw=f.getAttribute('src')||'';
        var r=f.getBoundingClientRect();
        if(r.width<=0||r.height<=0||
           (typeof r.right==='number'&&r.right<=0)||
           (typeof r.bottom==='number'&&r.bottom<=0)||
           (typeof r.left==='number'&&r.left>=innerWidth)||
           (typeof r.top==='number'&&r.top>=innerHeight))continue;
        if(!raw||raw==='about:blank'){
          if(r.width>=innerWidth*0.8&&r.height>=innerHeight*0.5)return 'authorizationRequired';
          continue;
        }
        try{
          var u=new URL(raw,location.href);
          if(/^(login|passport|aq|sec)\./i.test(u.hostname)||
             /(^|\/)(login|punish|verify|baxia)(\.|\/|_|-|$)/i.test(u.pathname))
            return 'authorizationRequired';
        }catch(e){}
      }
      var workflow=document.querySelectorAll('[class*="modal-auth-auth-modal-body-"],[class^="bind-phone-root-"],input,textarea,[contenteditable="true"],[role="textbox"]');
      for(var j=0;j<workflow.length;j++){
        var node=workflow[j],type=(node.type||'').toLowerCase();
        if(/^(hidden|checkbox|radio|button|submit|reset|image|range)$/.test(type))continue;
        if(visible(node))return 'authorizationRequired';
      }
      var code=document.getElementById('auth-code-id');
      if(visible(code)&&code.complete&&code.naturalWidth>0)return 'ready';
      return 'loading';
    })()
    """#

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onPhase: (CainiaoIdentityPhase) -> Void
        private var task: Task<Void, Never>?
        private var phase: CainiaoIdentityPhase = .loading
        private var stopped = false
        private var epoch = 0

        private let interactive: Bool
        init(interactive: Bool, onPhase: @escaping (CainiaoIdentityPhase) -> Void) {
            self.interactive = interactive
            self.onPhase = onPhase
        }
        func stop() {
            stopped = true
            task?.cancel()
            task = nil
        }
        private func report(_ next: CainiaoIdentityPhase) {
            guard !stopped, phase != next else { return }
            phase = next
            onPhase(next)
            if interactive { return }
            if next == .ready {
                ParcelRunLog.record("菜鸟身份码", "官方条形码已就绪")
            } else if next == .authorizationRequired || next == .failed {
                ParcelRunLog.record("菜鸟身份码", next == .authorizationRequired ?
                    "官方页面要求独立验证，已停止只读展示" : "官方页面未取得条形码")
                stop()
            }
        }
        func start(_ web: WKWebView) {
            task?.cancel()
            var waitingSince = Date()
            var authSince: Date?
            task = Task { [weak self, weak web] in
                while !Task.isCancelled {
                    guard let self, let web, !self.stopped else { return }
                    if !web.isLoading, let url = web.url, url.absoluteString != "about:blank" {
                        let epoch = self.epoch
                        if let raw = try? await web.evaluateJavaScript(CainiaoOfficialIdentityWebView.phaseJS),
                           let value = raw as? String, let next = CainiaoIdentityPhase(rawValue: value) {
                            guard !Task.isCancelled, !self.stopped else { return }
                            if epoch != self.epoch { continue }
                            if next == .authorizationRequired {
                                if authSince == nil { authSince = Date() }
                                if self.phase == .ready { self.report(.loading); waitingSince = Date() }
                                if Date().timeIntervalSince(authSince ?? Date()) >= 2 {
                                    self.report(.authorizationRequired)
                                }
                            } else {
                                authSince = nil
                                if next != self.phase && next == .loading { waitingSince = Date() }
                                self.report(next)
                            }
                        }
                    }
                    if self.phase == .ready { waitingSince = Date() }
                    if self.phase == .loading && Date().timeIntervalSince(waitingSince) > 30 {
                        self.report(.failed)
                        return
                    }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
            }
        }
        private func officialEntry(_ url: URL?) -> Bool {
            guard let url, url.scheme?.lowercased() == "https",
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
            if interactive {
                return ["page.cainiao.com", "login.taobao.com", "login.m.taobao.com",
                        "passport.cainiao.com", "login.cainiao.com"].contains(url.host?.lowercased() ?? "")
            }
            return url.host?.lowercased() == "page.cainiao.com" &&
                url.path == "/cn-app-web/identity-code/index.html"
        }
        private func allowsFrame(_ url: URL?) -> Bool {
            if url?.absoluteString == "about:blank" { return true }
            guard let url, url.scheme?.lowercased() == "https",
                  url.user == nil, url.password == nil, url.port == nil || url.port == 443,
                  let host = url.host?.lowercased() else { return false }
            return ["cainiao.com", "taobao.com", "tmall.com", "alipay.com", "alibaba.com"].contains {
                host == $0 || host.hasSuffix("." + $0)
            }
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = action.targetFrame else { decisionHandler(.cancel); return }
            if !target.isMainFrame {
                decisionHandler(allowsFrame(action.request.url) ? .allow : .cancel)
                return
            }
            let allowed = officialEntry(action.request.url)
            decisionHandler(allowed ? .allow : .cancel)
            if !allowed { report(interactive ? .failed : .authorizationRequired) }
        }
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard response.isForMainFrame else { decisionHandler(.allow); return }
            let allowed = officialEntry(response.response.url)
            let status = (response.response as? HTTPURLResponse)?.statusCode
            ParcelRunLog.record("菜鸟身份码", "H5 主页面 HTTP \(status.map { String($0) } ?? "未知")，\(allowed ? "允许" : "已拦截")")
            decisionHandler(allowed ? .allow : .cancel)
            if !allowed { report(interactive ? .failed : .authorizationRequired) }
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            epoch += 1
            report(.loading)
        }
        private func navigationFailed(_ error: Error) {
            let failure = error as NSError
            if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
            ParcelRunLog.record("菜鸟身份码", "H5 导航失败，错误编号 \(failure.code)", level: "警告")
            report(.failed)
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            navigationFailed(error)
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            navigationFailed(error)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { report(.failed) }
    }
}

private struct IdentityFullScreenCode: View {
    @Environment(\.dismiss) private var dismiss
    let mode: IdentityPresentation
    let code: String
    let expiresAt: Date
    let image: UIImage?
    @State private var now = Date()
    var body: some View {
        ZStack {
            Color.white.ignoresSafeArea()
            VStack(spacing: 30) {
                Spacer()
                if let image, !code.isEmpty, now < expiresAt {
                    Image(uiImage: image)
                        .resizable().interpolation(.none)
                        .scaledToFit()
                        .frame(maxWidth: mode == .qr ? 330 : 500,
                               maxHeight: mode == .qr ? 330 : 260)
                        .rotationEffect(mode == .barcode ? .degrees(90) : .degrees(0))
                        .padding(.vertical, mode == .barcode ? 75 : 0)
                } else {
                    Text("身份码已失效，请关闭后刷新")
                        .foregroundStyle(.red)
                }
                Spacer()
                Text(code)
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .lineLimit(2).minimumScaleFactor(0.7)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22)
                Text(mode == .barcode ? "条形码已放大，请对准扫码口" :
                                         "二维码已放大，请对准扫描区")
                    .font(.caption).foregroundStyle(.gray)
            }
            .padding(.bottom, 35)
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.headline).foregroundStyle(.black)
                            .frame(width: 43, height: 43)
                            .background(Color.black.opacity(0.06), in: Circle())
                    }
                }
                Spacer()
            }.padding(.top, 22).padding(.trailing, 23)
        }
        .preferredColorScheme(.light)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) {
            now = $0
            if now >= expiresAt { dismiss() }
        }
    }
}

struct ReminderSettingsPage: View {
    @EnvironmentObject private var store: ParcelStore
    @AppStorage("native.reminder.arrival") private var onArrival = true
    @AppStorage("native.reminder.dispatch") private var onDispatch = true
    @AppStorage("native.reminder.transit") private var onTransit = false
    @AppStorage("native.reminder.failure") private var onFailure = true
    @AppStorage("native.reminder.signed") private var onSigned = true
    @AppStorage("native.reminder.exception") private var onException = true
    @AppStorage("native.reminder.collected") private var onCollected = true
    @State private var permission = "未检查"
    var body: some View {
        Form {
            Section("通知权限") {
                LabeledContent("系统通知", value: permission)
                Button("请求通知权限") { Task {
                    _ = await ParcelNotifications.requestPermission()
                    await checkPermission()
                } }
            }
            Section("取件提醒") {
                Toggle("启用通知提醒", isOn: Binding(get: { store.snapshot.preferences.reminderEnabled }, set: { v in
                    store.changePreferences { $0.reminderEnabled = v }
                    if v { Task { _ = await ParcelNotifications.requestPermission() } }
                }))
                Toggle("运输节点更新提醒", isOn: $onTransit)
                Toggle("正在派送提醒", isOn: $onDispatch)
                Toggle("包裹到站提醒", isOn: $onArrival)
                Toggle("签收提醒", isOn: $onSigned)
                Toggle("物流异常提醒", isOn: $onException)
                Toggle("已取件提醒", isOn: $onCollected)
                Toggle("同步失败提醒", isOn: $onFailure)
                Stepper("超时提醒：\(store.snapshot.preferences.reminderAfterHours) 小时", value: Binding(
                    get: { store.snapshot.preferences.reminderAfterHours },
                    set: { value in store.changePreferences { $0.reminderAfterHours = value } }), in: 1...168)
            }
            Section {
                Text("仅在成功同步到新状态时提醒；后台通知时机由 iOS 决定。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("取件提醒")
         .task { await checkPermission() }
    }
    private func checkPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        permission = switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: "已允许"
        case .denied: "已拒绝"
        default: "未允许"
        }
    }
}

struct AppearanceSettingsPage: View {
    @EnvironmentObject private var store: ParcelStore
    @AppStorage("native.appearance.color") private var themeColor = "blue"
    var body: some View {
        Form {
            Section("外观") {
                Picker("外观模式", selection: Binding(
                    get: { store.snapshot.preferences.appearanceMode },
                    set: { v in store.changePreferences { $0.appearanceMode = v } })) {
                    Text("跟随系统").tag("system")
                    Text("浅色模式").tag("light")
                    Text("深色模式").tag("dark")
                }
                Picker("主题颜色", selection: $themeColor) {
                    Text("天空蓝（默认）").tag("blue")
                    Text("星辉紫").tag("purple")
                    Text("青柠绿").tag("green")
                    Text("品牌橙").tag("orange")
                }

            }
            Section { Text("主题色会影响 App 导航、按钮和强调色，默认天空蓝。")
                .font(.footnote).foregroundStyle(.secondary) }
        }.navigationTitle("外观与显示")
    }
}

struct LiveSettingsPage: View {
    @EnvironmentObject private var store: ParcelStore
    @AppStorage("native.live.style") private var liveStyle = "glass"
    @AppStorage("native.live.expiry") private var expiry = "10分钟"
    @State private var previewMode = "expanded"

    private var previewPending: [Parcel] {
        store.snapshot.parcels.filter { $0.type == "delivery" && $0.isPending }
            .sorted { ($0.arrivedAt ?? $0.createdAt) > ($1.arrivedAt ?? $1.createdAt) }
    }
    private var previewTint: Color {
        switch liveStyle {
        case "white": return Color(red: 0.18, green: 0.43, blue: 0.81)
        case "black": return Color(red: 1, green: 0.72, blue: 0.35)
        default: return Color(red: 0.46, green: 0.82, blue: 1)
        }
    }

    var body: some View {
        Form {
            Section("预览") {
                VStack(spacing: 14) {
                    Picker("预览模式", selection: $previewMode) {
                        Text("展开").tag("expanded")
                        Text("未展开").tag("compact")
                        Text("锁屏").tag("lock")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    livePreview
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .listRowSeparator(.hidden)
            }
            Section("实时活动") {
                Toggle("开启实时活动", isOn: Binding(
                    get: { store.snapshot.preferences.liveActivityEnabled },
                    set: { enabled in
                        LiveActivityCoordinator.resetSession()
                        store.changePreferences { $0.liveActivityEnabled = enabled }
                    }
                ))
                Picker("灵动岛样式", selection: $liveStyle) {
                    Text("流光玻璃").tag("glass")
                    Text("清爽白").tag("white")
                    Text("极夜黑").tag("black")
                }
                .onChange(of: liveStyle) { _, _ in
                    Task { await LiveActivityCoordinator.updateAppearance() }
                }
                Picker("显示时长", selection: $expiry) {
                    Text("5分钟").tag("5分钟")
                    Text("10分钟").tag("10分钟")
                    Text("30分钟").tag("30分钟")
                    Text("2小时").tag("2小时")
                }
                .onChange(of: expiry) { _, _ in
                    LiveActivityCoordinator.resetSession()
                    Task { await LiveActivityCoordinator.updateAppearance() }
                }
            }
        }
        .navigationTitle("实时活动（灵动岛）")
        .onAppear {
            if !["5分钟", "10分钟", "30分钟", "2小时"].contains(expiry) {
                expiry = "10分钟"
                LiveActivityCoordinator.resetSession()
            }
            if store.snapshot.preferences.liveActivityEnabled {
                Task { await LiveActivityCoordinator.update(with: store.snapshot.parcels) }
            }
        }
    }
    private var livePreview: some View {
        let state = LiveActivityCoordinator.presentationState(parcels: store.snapshot.parcels, stations: store.snapshot.stations, style: liveStyle)
        return Group {
            if previewMode == "compact" {
                HStack(spacing: 34) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 16, weight: .semibold))
                    Text(previewPending.count > 99 ? "99+" : "\(previewPending.count)")
                        .font(.system(size: 17, weight: .medium, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 17)
                .frame(height: 37)
                .background(Color.black, in: Capsule())
            } else if previewMode == "lock" {
                PickupLockScreenView(state: state)
                    .background(PickupPalette.lockBackground(liveStyle), in: RoundedRectangle(cornerRadius: 25))
            } else {
                VStack(spacing: 6) {
                    HStack {
                        Label("待取包裹", systemImage: "shippingbox.fill")
                            .foregroundStyle(PickupPalette.accent(liveStyle))
                        Spacer()
                        Text("\(state.pending) 件").monospacedDigit()
                    }.font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    PickupExpandedView(state: state)
                }
                .padding(12)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 25))
            }
        }
    }
}

// Actual package data preview; WidgetKit renders the same snapshot as the
// main App, never a fabricated or internet-fetched sample.
// Preview uses the same ParcelHelper blue-card vocabulary as the actual
// WidgetKit extension. Unlike a mockup, rows are populated from ParcelStore.
struct HomeWidgetSettingsPage: View {
    @EnvironmentObject private var store: ParcelStore
    @State private var selectedSize = "medium"
    @State private var writeStatus: String?

    private var showTransit: Binding<Bool> {
        Binding(get: { store.snapshot.preferences.widgetShowTransit },
                set: { value in store.changePreferences { $0.widgetShowTransit = value } })
    }

    private var pending: [Parcel] {
        store.snapshot.parcels.filter { $0.type == "delivery" && $0.isPending }
            .sorted { ($0.trackUpdatedAt ?? $0.createdAt) > ($1.trackUpdatedAt ?? $1.createdAt) }
    }
    private var transit: [Parcel] {
        store.snapshot.parcels.filter { $0.type == "delivery" && $0.isTransit }
            .sorted { ($0.trackUpdatedAt ?? $0.createdAt) > ($1.trackUpdatedAt ?? $1.createdAt) }
    }
    private var slots: Int {
        selectedSize == "small" ? 2 : (selectedSize == "medium" ? 3 : 7)
    }
    private var visible: [Parcel] {
        let first = Array(pending.prefix(slots))
        guard showTransit.wrappedValue else { return first }
        return first + Array(transit.prefix(max(0, slots - first.count)))
    }
    private var blueGradient: LinearGradient {
        LinearGradient(colors: [Color(red: 0.23, green: 0.48, blue: 0.95),
                                Color(red: 0.12, green: 0.29, blue: 0.58)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var body: some View {
        Form {
            Section("预览") {
                // Keep picker, preview, and explanation in a single Form row.
                // Form's automatic inset separators were leaving a short line
                // on the right; explicit dividers span the complete row.
                VStack(spacing: 12) {
                    Picker("尺寸", selection: $selectedSize) {
                        Text("小号").tag("small")
                        Text("中号").tag("medium")
                        Text("大号").tag("large")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Divider()
                        .frame(maxWidth: .infinity)

                    HStack {
                        Spacer(minLength: 0)
                        widgetPreview
                            .frame(width: selectedSize == "small" ? 158 : 310,
                                   height: selectedSize == "large" ? 337 : 161)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)

                    Divider()
                        .frame(maxWidth: .infinity)
                    Text("预览使用当前本地包裹。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
            }
            Section("显示") {
                Toggle("包含在途包裹", isOn: showTransit)

            }
            Section("共享数据与签名") {
                LabeledContent("App Groups",
                               value: HomeWidgetSharedStore.activeGroup != nil
                                    ? "当前签名可访问" : "当前签名未配置")
                LabeledContent("构建共享组") {
                    Text(HomeWidgetSharedStore.configuredGroup.isEmpty
                         ? "未写入" : HomeWidgetSharedStore.configuredGroup)
                        .font(.caption)
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                }
                Text("主 App 与 Widget 必须通过签名获得同一个 App Group，且与构建共享组一致。本页仅验证主 App 的访问权限。若不匹配，请使用自定义共享组手动构建。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Link(destination: URL(string: "https://github.com/O96u/ParcelHelper/actions/workflows/build-ipa.yml")!) {
                    Label("前往 GitHub 自定义小组件构建", systemImage: "arrow.up.right.square")
                        .font(.subheadline)
                }
                if !HomeWidgetSharedStore.isAvailable {
                    Label("当前签名无法访问构建 App Group，请检查主 App 与 Widget 签名。",
                          systemImage: "exclamationmark.shield")
                        .font(.footnote).foregroundStyle(.orange)
                } else if HomeWidgetSharedStore.canReadSnapshot {
                    Label("已读取共享快照", systemImage: "checkmark.circle.fill")
                        .font(.footnote).foregroundStyle(.green)
                } else {
                    Label("共享组可访问，但没有可读取的包裹快照。", systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Button("重新写入小组件数据") {
                    store.persist(forceWidgetReload: true)
                    writeStatus = "已请求写入共享快照；正在检查…"
                    Task { @MainActor in
                        await store.flushPersistence()
                        writeStatus = HomeWidgetSharedStore.canReadSnapshot
                            ? "主 App 已读到共享快照，请回到桌面验证 Widget 是否能读取"
                            : (HomeWidgetSharedStore.isAvailable
                               ? "未读到共享快照，请检查存储写入情况"
                               : "当前签名无法访问构建共享组，请检查签名")
                    }
                }
                if let writeStatus {
                    Text(writeStatus).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("安装提示") {
                Text("桌面长按空白处 → 编辑 → 添加小组件 → 包裹助手。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("小组件")
    }

    private var widgetPreview: some View {
        ParcelHomeContent(model: store.homeWidgetSnapshot(), sharedGroupReady: true, snapshotReady: true,
                          family: selectedSize == "small" ? .systemSmall : selectedSize == "large" ? .systemLarge : .systemMedium) { _, compact in
            Image(systemName: "circle")
                .font(.system(size: compact ? 16 : 19))
                .foregroundStyle(.secondary)
                .frame(width: compact ? 21 : 29, height: 29)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 19))
    }
}

struct RefreshSettingsPage: View {
    @AppStorage("native.refresh.mode") private var mode = RefreshPolicy.mode.rawValue
    @AppStorage("native.refresh.app") private var appMin = 15
    @AppStorage("native.bg.refresh.enabled") private var backgroundEnabled = true
    @AppStorage("native.bg.refresh.registration") private var registration = "尚未检查"
    @AppStorage("native.bg.refresh.scheduleStatus") private var scheduleStatus = "尚未申请"
    @AppStorage("native.bg.refresh.nextScheduledAt") private var nextScheduled = 0.0
    @AppStorage("native.bg.refresh.lastStarted") private var lastStarted = 0.0
    @AppStorage("native.bg.refresh.lastFinished") private var lastFinished = 0.0
    @AppStorage("native.bg.refresh.lastResult") private var lastResult = "尚未运行"

    private func dateLabel(_ value: Double) -> String {
        value > 0 ? Date(timeIntervalSince1970: value).formatted(date: .abbreviated, time: .shortened) : "无"
    }

    var body: some View {
        Form {
            Section("前台自动同步") {
                Picker("刷新模式", selection: $mode) {
                    Text("智能刷新").tag("smart")
                    Text("固定间隔").tag("fixed")
                    Text("仅手动刷新").tag("manual")
                }
                if mode == "fixed" {
                    Stepper("刷新间隔：\(appMin) 分钟", value: $appMin, in: 5...120, step: 5)
                } else if mode == "smart" {
                    Text("派送中的订阅运单最快 5 分钟检查一次，待取件约 10 分钟，运输中约 30 分钟。网页订单至少间隔 30 分钟，暂无活跃包裹时每小时检查新单。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if mode == "manual" {
                    Text("停止新的自动同步和后台申请。正在读取的任务会继续完成。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("低电量模式下自动查询至少间隔 1 小时。下拉刷新仍可手动查询。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                NavigationLink("同步日志") { ParcelRunLogPage() }
            }
            Section("后台智能刷新") {
                Toggle("允许后台刷新", isOn: $backgroundEnabled).disabled(mode == "manual")
                Text("后台由 iOS 调度：小米、丰巢及已启用的运单查询服务可尝试运行，即使当前没有包裹也可发现新件。京东快递、顺丰、菜鸟与拼多多驿站可使用已有授权检查首屏列表和轮询运单，完整订单与网页验证需回到前台。低电量、系统限制和强制关闭 App 均可能暂停后台刷新。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("后台诊断") {
                LabeledContent("任务注册", value: registration)
                LabeledContent("任务标识", value: ParcelBackgroundRefresh.identifier).font(.caption)
                LabeledContent("系统后台刷新", value: UIApplication.shared.backgroundRefreshStatus == .available ? "可用" : "不可用")
                LabeledContent("低电量模式", value: ProcessInfo.processInfo.isLowPowerModeEnabled ? "开启" : "关闭")
                LabeledContent("申请状态", value: scheduleStatus)
                LabeledContent("最早申请时间", value: dateLabel(nextScheduled))
                LabeledContent("最近开始", value: dateLabel(lastStarted))
                LabeledContent("最近结束", value: dateLabel(lastFinished))
                LabeledContent("最近结果", value: lastResult)
                Button("重新申请后台刷新") { ParcelBackgroundRefresh.scheduleNext() }
                    .disabled(!backgroundEnabled || mode == "manual")
                Text("最早申请时间不是系统承诺的执行时间。").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("刷新频率")
        .onChange(of: mode) { _, value in
            if value == "manual" { NativeWebAutoSync.shared.removeAutomaticJobs() }
            ParcelBackgroundRefresh.scheduleNext()
            ParcelStore.shared.persist()
        }
        .onChange(of: backgroundEnabled) { _, enabled in
            if enabled { ParcelBackgroundRefresh.scheduleNext() }
            else { ParcelBackgroundRefresh.cancelScheduled() }
        }
        .onChange(of: appMin) { _, _ in
            ParcelBackgroundRefresh.scheduleNext()
            ParcelStore.shared.persist()
        }
    }
}

struct FAQSettingsPage: View {
    private let answers: [(String,String)] = [
        ("怎样添加包裹？", "在包裹页点击右上角加号查询运单，或通过「导入包裹」读取已授权平台的订单。也可以复制取件短信再打开包裹助手进行识别，确认后保存。"),
        ("包裹搜索在哪里？", "包裹页面右上角的放大镜用于展开搜索框；再次点击可以收起。可搜索取件码、运单号、商品、快递公司和驿站。"),
        ("物流显示已签收，为什么还不是已取件？", "物流「已签收」可能由驿站或代收点代签，不一定是本人已取。只有明确的取件完成记录或手动标记，才显示为「已取件」。"),
        ("怎样手动标记已取件？", "进入包裹详情点击「标记已取」，或在包裹列表中左滑操作。已取记录会计入取件统计。"),
        ("刷新频率怎样生效？", "设置的分钟数控制前台自动检查，也作为后台和 Widget 智能调度的偏好值。后台有省电下限，且 iOS 不保证按时唤醒；主动下拉刷新可另行触发查询。"),
        ("为什么有些订单或物流轨迹没有同步？", "已授权不代表一定读取成功。淘宝、京东通过独立网页登录会话读取订单和物流，网页未加载完成、安全验证、页面结构变化、运单号暂未生成或每轮数量限制都可能导致漏读。请在「设置 → 运行日志」查看实际读取到的订单数、有效运单数与跳过原因。"),
        ("京东有物流信息，却显示 0 件或无法重新同步？", "先在「账号授权 → 京东账号」确认网页登录有效，再同步并查看「运行日志」。京东优先读取官方订单 JSON 和真实物流进度链接；若暂未生成运单号，但官方订单已有明确的传统快递进度或取件码，也可导入订单关联的物流记录。秒送、虚拟商品、取消订单不会伪装成快递。单笔异常可跳过，整轮部分成功会保留结果；平台安全验证仍需本人完成。"),
        ("清空日志或 API 配置需要确认吗？", "需要。清空运行日志、清理缓存/查询历史、删除历史包裹、解除账号授权以及清除快递鸟或快递100 的 API 配置，均须在警告弹窗中明确确认；直接返回或点击取消不会执行删除。"),
        ("如何查看或分享运行日志？", "打开「设置 → 运行日志」，可以按来源筛选，点击「刷新」查看最新记录，或「复制全部」分享诊断信息。最近 240 条记录仅保存在本机，显示中文平台名称，不会上传登录凭据或订单详情；分享前仍建议检查内容。清空操作需要二次确认。"),
        ("快递鸟和快递100怎样配置？", "两者是独立的备用物流查询服务。先尝试包裹来源平台的数据，再使用已配置的快递鸟、快递100 API。快递100需自行申请 Customer 和 Key，并遵守服务次数与费用限制。"),
        ("包裹助手能在后台实时推送物流吗？", "有活跃包裹时，App 会请求系统安排低频轻量 API 刷新，包括京东快递、顺丰、小米、丰巢、菜鸟及拼多多驿站列表。系统不保证执行时刻，网页平台仍须前台同步，也没有云端 APNs 实时推送。获取到新物流状态后才会安排本地通知。"),
        ("为什么找不到主屏幕小组件？", "新版提供小、中、大号 WidgetKit 小组件。如果安装后未出现，需检查主 App 与小组件扩展是否分别正确签名，且拥有共同的 App Group；证书列出 App Groups 不代表扩展一定签名成功。"),
        ("灵动岛为什么不显示？", "需要支持实时活动的 iPhone 和 iOS 系统，并在系统中允许该功能。使用第三方证书重新签名时，若缺少相关授权，也可能无法启动实时活动。"),
        ("剪贴板能识别快递运单号吗？", "可以。复制 SF、ZT、JT、JD 等字母前缀的运单号，或者包含「运单号」「快递单号」的文字，打开 App 后会弹窗确认是否导入。单独的纯数字不自动识别，以免把手机号、验证码和订单编号误当成运单。取件短信原有识别方式保持不变。"),
        ("快捷指令可以导入快递短信吗？", "支持「导入快递文字」和「识别剪贴板」两个 App 快捷指令动作。也可以直接复制短信或带快递前缀的运单号，然后打开包裹助手确认导入。是否能在快捷指令中看到这些动作，仍取决于重签名后的 iOS 系统注册情况。"),
        ("能自动读取手机收到的短信吗？", "iOS 不允许普通 App 直接读取短信数据库。可以复制短信后打开 App，或在系统快捷指令自动化中自行设置短信触发器。"),
        ("数据保存在哪里？", "包裹数据默认保存在本机 App 的 Documents 目录。卸载 App 可能删除本机包裹数据，重装前请注意备份。")
    ]
    var body: some View {
        List { ForEach(answers, id: \.0) { item in
            VStack(alignment: .leading, spacing: 8) {
                Text(item.0).font(.headline)
                Text(item.1).font(.subheadline).foregroundStyle(.secondary)
            }.padding(.vertical, 7)
        } }
        .navigationTitle("常见问题")
    }
}

struct CacheSettingsPage: View {
    @EnvironmentObject private var store: ParcelStore
    @State private var confirmOldParcels = false
    @State private var confirmingHistory = false
    @State private var confirmingCache = false
    @State private var clearing = false
    @State private var cacheBytes: Int64 = 0
    @State private var notice: String?

    private var expired: [Parcel] {
        let deadline = Date().addingTimeInterval(-30 * 24 * 3600)
            .timeIntervalSince1970 * 1000
        return store.snapshot.parcels.filter {
            $0.isDone && ($0.pickedAt ?? $0.createdAt) < deadline
        }
    }
    private var cacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }
    private var cacheSizeText: String {
        ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("App 本地缓存", value: cacheSizeText)
                Text("包含网络响应和 App 缓存目录。网页缓存也会清理，但 WebKit 不提供精确字节统计。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    confirmingCache = true
                } label: {
                    HStack {
                        Label("清除实际缓存", systemImage: "trash")
                        Spacer()
                        if clearing { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(clearing)
            } header: {
                Text("缓存")
            } footer: {
                Text("不会清除登录 Cookie、账号授权、Keychain、物流记录或驿站信息。")
            }

            Section("搜索历史") {
                LabeledContent("最近查快递记录", value: "\(NativeTracking.history().count) 条")
                Button("清空查询历史", role: .destructive) {
                    confirmingHistory = true
                }
                .disabled(NativeTracking.history().isEmpty)
            }

            Section("历史包裹（非缓存）") {
                LabeledContent("已取超过 30 天", value: "\(expired.count) 件")
                Button("清理历史已取包裹", role: .destructive) {
                    confirmOldParcels = true
                }
                .disabled(expired.isEmpty)
                Text("与缓存分开处理。不会删除在途、待取包裹。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("清除缓存")
        .task { updateCacheSize() }
        .alert("确认清除缓存？", isPresented: $confirmingCache) {
            Button("取消", role: .cancel) {}
            Button("清除缓存", role: .destructive) {
                Task { await clearCaches() }
            }
        } message: {
            Text("将删除本机的缓存文件并清理可清除的网页缓存；不会删除包裹、账号授权或登录凭据。")
        }
        .alert("确认清除查询历史？", isPresented: $confirmingHistory) {
            Button("清空", role: .destructive) {
                NativeTracking.clearHistory()
                notice = "查询历史已清空。"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清除查快递的最近搜索记录。")
        }
        .alert("确认删除历史包裹？", isPresented: $confirmOldParcels) {
            Button("删除 \(expired.count) 件", role: .destructive) {
                let ids = expired.map(\.uuid)
                for id in ids { store.delete(id) }
                notice = "已删除 \(ids.count) 条历史包裹记录。"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法撤销，后续同步不会自动恢复这些已删除的记录。")
        }
        .alert("清理结果", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("知道了", role: .cancel) { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    private func directoryBytes(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let attrs = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  attrs.isRegularFile == true else { continue }
            total += Int64(attrs.fileSize ?? 0)
        }
        return total
    }

    private func updateCacheSize() {
        cacheBytes = cacheDirectory.map(directoryBytes(at:)) ?? 0
    }

    private func clearCaches() async {
        guard !clearing else { return }
        clearing = true
        defer { clearing = false }

        let before = cacheBytes
        URLCache.shared.removeAllCachedResponses()
        // Only caches: preserve WebKit cookies, LocalStorage and login tokens.
        let webStore = WKWebsiteDataStore.default()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            webStore.removeData(
                ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache],
                modifiedSince: .distantPast
            ) {
                continuation.resume()
            }
        }

        var failures = 0
        if let dir = cacheDirectory,
           let files = try? FileManager.default.contentsOfDirectory(
               at: dir, includingPropertiesForKeys: nil
           ) {
            for file in files {
                do { try FileManager.default.removeItem(at: file) }
                catch { failures += 1 }
            }
        }
        updateCacheSize()
        let released = max(0, before - cacheBytes)
        notice = "缓存清理完成，释放约 \(ByteCountFormatter.string(fromByteCount: released, countStyle: .file))。" +
            (failures > 0 ? "有 \(failures) 项被系统占用，未能删除。" : "") +
            " 登录状态和包裹信息已保留。"
    }
}
