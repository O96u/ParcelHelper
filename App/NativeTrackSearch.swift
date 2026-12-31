import SwiftUI
import UIKit

// Port of the original Scripting ui/trackSearch.tsx search + recent history.
// The page does not manufacture a parcel from an unverified order number.
struct NativeTrackSearchPage: View {
    @EnvironmentObject private var store: ParcelStore
    @Environment(\.dismiss) private var dismiss
    @State private var mailNo = ""
    @State private var shipperCode = ""
    @State private var phoneTail = ""
    @State private var loading = false
    @State private var result: NativeTrackLookup?
    @State private var history: [String] = NativeTracking.history()
    @State private var errorNotice: String?
    @State private var manualAdd = false
    @State private var lookupOwner: String?
    @State private var ownerGeneration = 0
    private let blue = Color(red:47/255,green:123/255,blue:246/255)

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                HStack(spacing:10) {
                    Image(systemName:"magnifyingglass")
                        .font(.system(size:20)).foregroundStyle(.secondary)
                    TextField("搜索运单号",text:$mailNo)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { search() }
                    if !mailNo.isEmpty {
                        Button { mailNo = ""; result = nil } label: {
                            Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal,18).frame(height:52)
                .background(Color(uiColor:.tertiarySystemFill),in:Capsule())
                HStack(spacing:12) {
                    Picker("快递公司",selection:$shipperCode) {
                        ForEach(NativeTracking.shippers.indices,id:\.self) { index in
                            Text(NativeTracking.shippers[index].1).tag(NativeTracking.shippers[index].0)
                        }
                    }.tint(blue)
                    TextField("收件手机尾号（可选）",text:$phoneTail)
                        .keyboardType(.numberPad)
                        .onChange(of:phoneTail) { _, next in
                            phoneTail=String(next.filter(\.isNumber).prefix(4))
                        }
                        .multilineTextAlignment(.trailing)
                }
                .font(.subheadline)
                .padding(14)
                .background(Color(uiColor:.secondarySystemGroupedBackground),
                            in:RoundedRectangle(cornerRadius:19))
                Text("京东和顺丰单号优先查询对应快递，其他单号优先查菜鸟，查不到时尝试已配置的快递鸟和快递100。")
                    .font(.caption).foregroundStyle(.secondary)
                Button(action:search) {
                    HStack {
                        Spacer()
                        if loading { ProgressView().tint(.white) }
                        else { Image(systemName:"magnifyingglass") }
                        Text(loading ? "正在查询物流…" : "查快递")
                        Spacer()
                    }
                    .font(.headline)
                    .frame(height:48)
                }
                .buttonStyle(.borderedProminent)
                .tint(blue)
                .disabled(loading || mailNo.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                if let result {
                    resultCard(result)
                } else if !history.isEmpty {
                    HStack {
                        Text("最近查询").font(.headline)
                        Spacer()
                        Button("清空") { NativeTracking.clearHistory();history=[] }
                            .font(.caption)
                    }.padding(.top,14)
                    ForEach(history,id:\.self) { number in
                        HStack {
                            Button {
                                mailNo=number
                                phoneTail=NativeTracking.phone(for:number)
                                search()
                            } label: {
                                HStack {
                                    Image(systemName:"clock.arrow.circlepath")
                                    Text(number).font(.system(.subheadline,design:.monospaced))
                                    Spacer()
                                    Image(systemName:"chevron.right")
                                }
                                .foregroundStyle(.primary)
                            }
                            Button {
                                NativeTracking.forget(number)
                                history=NativeTracking.history()
                            } label: {
                                Image(systemName:"xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(16)
                        .background(Color(uiColor:.secondarySystemGroupedBackground),
                                    in:RoundedRectangle(cornerRadius:16))
                    }
                }
                Button {
                    manualAdd = true
                } label: {
                    Label("无法查询？手动添加包裹",systemImage:"square.and.pencil")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top,15)
            }
            .padding(.horizontal,20)
            .padding(.top,16)
            .padding(.bottom,100)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor:.systemGroupedBackground))
        .navigationTitle("查快递")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.topBarLeading) {
                Button("取消") { dismiss() }
            }
        }
        .sheet(isPresented:$manualAdd) {
            NavigationStack {
                ParcelEditor(parcel:Parcel())
            }
        }
        .alert("查询结果",isPresented:Binding(
            get:{errorNotice != nil},set:{ if !$0 {errorNotice=nil} })) {
            Button("确定") {errorNotice=nil}
        } message: { Text(errorNotice ?? "") }
    }

    @ViewBuilder private func resultCard(_ r:NativeTrackLookup) -> some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(spacing:11) {
                CourierBrandView(company:r.company,shipperCode:r.shipperCode,size:50)
                VStack(alignment:.leading,spacing:4) {
                    Text(r.company.isEmpty ? "物流包裹" : r.company)
                        .font(.headline)
                    Text(r.mailNo)
                        .font(.system(.caption,design:.monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string=r.mailNo
                } label: {
                    Image(systemName:"doc.on.doc").foregroundStyle(blue)
                }
            }
            if !r.latest.isEmpty {
                Text(r.latest).font(.subheadline).fixedSize(horizontal:false,vertical:true)
            }
            Text("数据来源："+r.provider)
                .font(.caption).foregroundStyle(.secondary)
            if !r.nodes.isEmpty {
                Divider()
                ForEach(Array(r.nodes.prefix(10).enumerated()),id:\.offset) { index,node in
                    HStack(alignment:.top,spacing:11) {
                        Circle().fill(index == 0 ? blue : Color.gray)
                            .frame(width:8,height:8).padding(.top,5)
                        VStack(alignment:.leading,spacing:5) {
                            Text(node.text).font(.subheadline)
                            if !node.time.isEmpty {
                                Text(node.time).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Button {
                save(r)
            } label: {
                Label("加入包裹",systemImage:"plus.circle.fill")
                    .frame(maxWidth:.infinity)
            }
            .buttonStyle(.borderedProminent).tint(blue)
        }
        .padding(18)
        .background(Color(uiColor:.secondarySystemGroupedBackground),
                    in:RoundedRectangle(cornerRadius:24))
    }
    private func search() {
        guard !loading else { return }
        let mail=mailNo.trimmingCharacters(in:.whitespacesAndNewlines)
        loading=true
        result=nil
        Task {
            defer { loading=false }
            do {
                let account = ParcelAccounts.activeID(for: "taobao")
                let generation = ParcelAccounts.syncGeneration(account)
                let found = try await NativeTracking.lookup(mail, shipperCode: shipperCode, phone: phoneTail, accountIDs: [account])
                lookupOwner = found.owner ?? (found.provider == "菜鸟" ? account : nil)
                ownerGeneration = found.owner.map { ParcelAccounts.syncGeneration($0) } ?? generation
                result = found
                history=NativeTracking.history()
            } catch {
                errorNotice=error.localizedDescription
            }
        }
    }
    private func save(_ r:NativeTrackLookup) {
        guard !r.nodes.isEmpty || !r.latest.isEmpty else {
            errorNotice="没有取得有效物流数据，不能自动导入"
            return
        }
        var item=store.snapshot.parcels.first {
            ($0.mailNo ?? "").caseInsensitiveCompare(r.mailNo) == .orderedSame
        } ?? Parcel()
        if let owner = lookupOwner {
            let kind = r.provider == "京东快递" ? "jd" : (r.provider == "顺丰速运" ? "sf" : "taobao")
            guard ParcelAccounts.canSync(kind, accountID: owner),
                  ParcelAccounts.syncGeneration(owner) == ownerGeneration else {
                errorNotice = "查询账号已变化，请重新查询"
                return
            }
            var linked = item.linkedAccounts ?? []
            if !linked.contains(owner) { linked.append(owner) }
            item.linkedAccounts = linked
            item.retainedLocally = true
        }
        item.mailNo=r.mailNo
        if !r.company.isEmpty { item.trackCompany=r.company }
        if !r.shipperCode.isEmpty { item.shipperCode=r.shipperCode }
        TrackMerge.apply(to: &item, nodes: r.nodes, summary: r.latest, summaryStatus: r.summaryStatus)
        if item.isPending, item.displayCode.isEmpty, !r.pickupCode.isEmpty, r.pickupCode != r.mailNo {
            item.code = r.pickupCode
            item.codes = Array(([r.pickupCode] + item.codes).prefix(3))
        }
        if !r.receiverCity.isEmpty { item.receiverCity=r.receiverCity }
        if !r.receiverAddress.isEmpty { item.receiverAddress=r.receiverAddress }
        item.trackUpdatedAt=Date().timeIntervalSince1970*1000
        if item.source == nil {
            let source: (id: String, name: String)
            switch r.provider {
            case "快递鸟": source = ("kdniao", "快递鸟")
            case "快递100": source = ("kuaidi100", "快递100")
            case "顺丰速运": source = ("sf", "顺丰速运")
            case "京东快递": source = ("jdexpress", "京东快递")
            case "菜鸟": source = ("cainiao", "菜鸟")
            case "拼多多": source = ("pdd", "拼多多")
            default:
                source = r.provider.hasPrefix("快递100") ?
                    ("kuaidi100", "快递100") : ("manual", "手动添加")
            }
            item.source = source.id
            item.srcApp = SourceApp(id: source.id, name: source.name)
        }
        store.upsert(item)
        dismiss()
    }
}
