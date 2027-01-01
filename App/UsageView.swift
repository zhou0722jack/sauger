import SwiftUI

struct UsageView: View {
    @ObservedObject var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var period = UsageStatement.Period.month
    @State private var statement = UsageStatement()
    @State private var problem = ""
    @State private var resetting = false

    private var current: UsageKey? {
        guard let endpoint = try? Connection.resolve(session.chatEndpoint), !session.composerModel.isEmpty else { return nil }
        return UsageKey(endpoint: endpoint.absoluteString, model: session.composerModel)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("统计范围", selection: $period) {
                        ForEach(UsageStatement.Period.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("usage-period")
                    if !problem.isEmpty {
                        SettingsNotice(tone: .warning, text: problem)
                    }
                }
                let groups = statement.totals(period)
                overview(groups)
                ForEach(keys(groups), id: \.self) { key in
                    model(key, counts: groups[key] ?? UsageTotals())
                }
                Section {
                    Button("清空全部用量记录", systemImage: "trash", role: .destructive) { resetting = true }
                        .disabled(statement.days.isEmpty || session.busy)
                } header: {
                    Text("数据管理")
                } footer: {
                    Text("按本机日期记录中转站返回的用量（含测试、协作与压缩）。费用按当前单价估算，以中转站账单为准。")
                }
            }
            .settingsFormSurface()
            .navigationTitle("Token 与费用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("usage-done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新", systemImage: "arrow.clockwise") { reload() }
                }
            }
            .onAppear { reload() }
            .onChange(of: session.busy) { _, busy in if !busy { reload() } }
            .alert("清空所有中转站的用量记录？", isPresented: $resetting) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) {
                    do { try UsageLedger.shared.clearCounts(); reload() }
                    catch { problem = error.localizedDescription }
                }
            } message: { Text("无法撤销，已设置的单价会保留。") }
        }
        .settingsTheme()
    }

    private func keys(_ groups: [UsageKey: UsageTotals]) -> [UsageKey] {
        var keys = Set(groups.keys).union(statement.prices.keys)
        if let current { keys.insert(current) }
        let selected = current
        return keys.sorted {
            if $0 == selected || $1 == selected { return $0 == selected && $1 != selected }
            return ($0.endpoint, $0.model) < ($1.endpoint, $1.model)
        }
    }

    private func reload() {
        do { statement = try UsageLedger.shared.statement(); problem = "" }
        catch { problem = error.localizedDescription }
    }

    private func overview(_ groups: [UsageKey: UsageTotals]) -> some View {
        let total = groups.values.reduce(into: UsageTotals()) { $0.combine($1) }
        var costs = [TokenPrices.Currency: Decimal]()
        var unpriced = 0
        for (key, counts) in groups {
            if let prices = statement.prices[key], let amount = prices.estimate(counts) {
                costs[prices.currency, default: 0] += amount
            } else { unpriced += counts.requests - counts.missing }
        }
        return Section {
            LabeledContent("总 Token", value: (total.input + total.output).formatted())
                .font(.headline)
            LabeledContent("请求", value: total.requests.formatted())
            LabeledContent("输入 / 输出", value: "\(total.input.formatted()) / \(total.output.formatted())")
            if costs.isEmpty { LabeledContent("预估费用", value: "暂无估算") }
            ForEach(TokenPrices.Currency.allCases, id: \.self) { currency in
                if let cost = costs[currency] {
                    LabeledContent(unpriced + total.missing > 0 ? "已计价部分" : "预估费用", value: money(cost, currency))
                }
            }
            if total.missing > 0 {
                Text("\(total.missing) 次请求缺少有效用量，未计入统计。")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
            if unpriced > 0 {
                Text("\(unpriced) 次请求缺少单价或缓存明细，未计入费用。")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
        } header: {
            Text("总览 · 全部中转站")
        }
    }

    private func money(_ value: Decimal, _ currency: TokenPrices.Currency) -> String {
        currency.rawValue + " " + value.formatted(.number.precision(.fractionLength(2...10)))
    }

    private func model(_ key: UsageKey, counts: UsageTotals) -> some View {
        let prices = statement.prices[key]
        let isCurrent = key == current
        return Section {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: key.model)
                        .font(.headline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    if isCurrent {
                        SettingsBadge(text: "当前", tone: .positive)
                    }
                }
                Text(verbatim: key.endpoint)
                    .font(.caption.monospaced())
                    .foregroundStyle(muted)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)
            LabeledContent("请求", value: counts.requests.formatted())
            LabeledContent("输入", value: counts.input.formatted())
            LabeledContent("其中已知缓存命中", value: counts.cached.formatted()).foregroundStyle(muted)
            LabeledContent("输出", value: counts.output.formatted())
            LabeledContent("其中已知推理", value: counts.reasoning.formatted()).foregroundStyle(muted)
            if counts.unknownCache + counts.unknownReasoning > 0 {
                Text("部分请求未返回缓存或推理明细。")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
            if let prices, let amount = prices.estimate(counts) {
                LabeledContent("已上报用量估算", value: money(amount, prices.currency))
            } else if prices != nil && counts.unknownCache > 0 {
                Text("缓存单价与普通输入不同且缺少明细，暂无法估算。")
                    .font(.caption)
                    .foregroundStyle(muted)
            }
            NavigationLink {
                PriceEditor(key: key, prices: prices) { reload() }
            } label: {
                Label(prices == nil ? "设置单价" : "修改单价", systemImage: "slider.horizontal.3")
            }
            .accessibilityIdentifier("usage-pricing")
        } header: {
            Text(isCurrent ? "当前连接" : "其他连接")
        }
    }
}

private struct PriceEditor: View {
    let key: UsageKey
    let prices: TokenPrices?
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var currency = TokenPrices.Currency.USD
    @State private var input = ""
    @State private var cached = ""
    @State private var output = ""
    @State private var problem = ""

    var body: some View {
        Form {
            Section("模型与币种") {
                Text(verbatim: key.model).font(.headline)
                Text(verbatim: key.endpoint).font(.caption.monospaced()).foregroundStyle(muted)
                Picker("币种", selection: $currency) {
                    ForEach(TokenPrices.Currency.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            Section {
                field("普通输入", $input)
                field("缓存输入", $cached)
                field("输出", $output)
                if !problem.isEmpty {
                    SettingsNotice(tone: .warning, text: problem)
                }
            } header: {
                Text("每百万 Token 单价")
            } footer: {
                Text("无缓存折扣时填写与普通输入相同的单价。推理已包含在输出中，更新后会重算历史费用。")
            }
            Section {
                Button { update(remove: false) } label: {
                    Label("保存单价", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(white: 0.09))
                .foregroundStyle(.white)
                if prices != nil {
                    Button("取消计价", role: .destructive) { update(remove: true) }
                }
            }
        }
        .settingsFormSurface()
        .navigationTitle("设置单价")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard let prices else { return }
            currency = prices.currency
            input = "\(prices.input)"
            cached = "\(prices.cached)"
            output = "\(prices.output)"
        }
    }

    private func field(_ label: String, _ value: Binding<String>) -> some View {
        LabeledContent(label) {
            TextField("必填", text: value)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel(label)
        }
    }

    private func number(_ text: String) throws -> Decimal {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
        guard value.range(of: #"^[0-9]{1,10}(\.[0-9]{1,8})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) else {
            throw Failure("请完整填写三项非负单价，最多 8 位小数")
        }
        return value
    }

    private func update(remove: Bool) {
        do {
            let next = remove ? nil : try TokenPrices(currency: currency, input: number(input), cached: number(cached), output: number(output))
            try UsageLedger.shared.setPrices(next, for: key)
            saved()
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
