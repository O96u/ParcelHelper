import SwiftUI
import UIKit

/// Manual fallback for orders the web session cannot read.
struct DouyinImportView: View {
    @EnvironmentObject private var store: ParcelStore
    @Environment(\.dismiss) private var dismiss

    @State private var trackingNumber = ""
    @State private var pastedOrder: DouyinImportResult?
    @State private var importing = false
    @State private var notice: String?
    @State private var errorMessage: String?

    private var normalizedTrackingNumber: String {
        trackingNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
    }

    private var validTrackingNumber: Bool {
        normalizedTrackingNumber.range(of: #"^[A-Z0-9-]{8,40}$"#,
                                      options: .regularExpression) != nil
    }

    var body: some View {
        Form {
            Section("抖音商城") {
                Label("物流单号导入", systemImage: "shippingbox.and.arrow.backward")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("从「查看物流」复制运单号或物流详情，点「粘贴」后确认导入。也可在「账号授权 → 抖音商城」登录后同步订单。导入后会显示抖音来源小图标。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(spacing: 10) {
                    TextField("请输入或粘贴运单号", text: $trackingNumber)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .submitLabel(.done)
                    Button("粘贴") {
                        let text = UIPasteboard.general.string ?? ""
                        let parsed = DouyinTextParser.parse(text)
                        pastedOrder = parsed.trackingNumber.isEmpty ? nil : parsed
                        trackingNumber = pastedOrder?.trackingNumber ?? text
                        if !validTrackingNumber {
                            errorMessage = "未识别到运单号，请复制运单号或包含运单号的物流详情。"
                        }
                    }
                    .font(.subheadline)
                    .disabled(importing)
                }

                if let order = pastedOrder, order.trackingNumber.uppercased() == normalizedTrackingNumber {
                    if !order.title.isEmpty { Text(order.title).font(.subheadline) }
                    if !order.company.isEmpty { Text(order.company).font(.caption) }
                }
                if importing { ProgressView("正在查询物流…") }

                Button(action: importTrackingNumber) {
                    Label(importing ? "正在导入…" : "导入快递单号",
                          systemImage: "shippingbox.and.arrow.backward")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!validTrackingNumber || importing)
            } header: {
                Text("导入快递单号")
            } footer: {
                Text("至少输入 8 位字母、数字或短横线组成的运单号。相同运单号会合并，不会清除已取件记录；物流自动查询取决于已授权平台或快递查询服务。")
            }
        }
        .navigationTitle("抖音物流导入")
        .navigationBarTitleDisplayMode(.inline)
        .alert("导入结果", isPresented: Binding(
            get: { notice != nil },
            set: { if !$0 { notice = nil } }
        )) {
            Button("完成") { dismiss() }
        } message: {
            Text(notice ?? "")
        }
        .alert("无法导入", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func importTrackingNumber() {
        guard validTrackingNumber, !importing else {
            errorMessage = "请输入有效的快递单号（8 至 40 位字母、数字或短横线）。"
            return
        }
        let mail = normalizedTrackingNumber
        let parsed = pastedOrder.flatMap { $0.trackingNumber.uppercased() == mail ? $0 : nil }
        var parcel = parsed?.asParcel() ?? Parcel()
        // Never retain the original pasted address or phone number.
        parcel.smsContent = ""
        parcel.retainedLocally = true
        parcel.mailNo = mail
        if parsed == nil { parcel.userTitle = "抖音商城包裹" }
        parcel.source = "douyin"
        parcel.srcApp = SourceApp(id: "douyin", name: "抖音商城")
        let merged = store.importDouyin(parcel)
        importing = true

        Task {
            defer { importing = false }
            do {
                let result = try await NativeTracking.lookup(mail, recordHistory: false)
                if var saved = store.snapshot.parcels.first(where: {
                    $0.mailNo?.caseInsensitiveCompare(mail) == .orderedSame
                }) {
                    TrackMerge.apply(to: &saved, nodes: result.nodes, summary: result.latest, summaryStatus: result.summaryStatus)
                    if !result.company.isEmpty { saved.trackCompany = result.company }
                    if !result.shipperCode.isEmpty { saved.shipperCode = result.shipperCode }
                    saved.trackUpdatedAt = Date().timeIntervalSince1970 * 1000
                    store.upsert(saved)
                }
                notice = (merged ? "已合并相同单号包裹，" : "已导入包裹，") +
                         "物流轨迹查询完成。"
            } catch {
                notice = (merged ? "已合并相同单号包裹。" : "快递单号已保存。") +
                         "暂未获取物流轨迹：" + error.localizedDescription
            }
        }
    }
}
