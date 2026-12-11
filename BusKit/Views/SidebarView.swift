import SwiftUI
import GRPCCore

// MARK: - Loading state

private enum LoadState<T> {
    case loading
    case loaded(T)
    case failed(String)
}

extension LoadState: Equatable where T: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.loading, .loading):           return true
        case (.loaded(let a), .loaded(let b)): return a == b
        case (.failed(let a), .failed(let b)): return a == b
        default:                             return false
        }
    }
}

/// True when `error` represents this Task (or the underlying gRPC call)
/// being cancelled rather than a genuine failure. Used so a cancelled
/// prefetch (e.g. the search-debounce task restarting on every keystroke)
/// doesn't get cached as a permanent `.failed` state — that would make a
/// topic's subscriptions appear stuck in error until a full refresh.
private func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let rpcError = error as? RPCError {
        if rpcError.code == .cancelled { return true }
        // grpc-swift's client stream executor wraps a locally-thrown
        // CancellationError (Task cancellation) as an `.unknown`-coded
        // RPCError with the original error as `cause`, rather than surfacing
        // it as `.cancelled` — see ClientStreamExecutor._waitForFirstResponsePart.
        if rpcError.cause is CancellationError { return true }
    }
    return false
}

// MARK: - Message count badge

private struct MessageCountBadge: View {
    let active: Int64
    let deadLetter: Int64

    var body: some View {
        HStack(spacing: 4) {
            if active > 0 {
                pill(label: "\(active)", fg: .blue, bg: Color.blue.opacity(0.1))
            }
            if deadLetter > 0 {
                pill(label: "\(deadLetter)", fg: .red, bg: Color.red.opacity(0.1))
            }
        }
    }

    private func pill(label: String, fg: Color, bg: Color) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .medium))
            .monospacedDigit()
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(bg)
            .foregroundStyle(fg)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct MessageFilterToggleButton: View {
    @Binding var isOn: Bool
    let color: Color
    let accessibilityLabel: String
    let helpText: String

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Circle()
                .fill(isOn ? color : color.opacity(0.12))
                .overlay {
                    Circle()
                        .stroke(color.opacity(isOn ? 1.0 : 0.55), lineWidth: 1.5)
                }
                .frame(width: 14, height: 14)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityValue(Text(isOn ? "On" : "Off"))
    }
}

// MARK: - Sidebar data model

@available(macOS 15.0, *)
@Observable
private final class SidebarModel {
    // List data
    var queues: [QueueItem] = []
    var topics: [TopicItem] = []
    var subscriptions: [String: LoadState<[SubscriptionItem]>] = [:]
    var rules: [String: LoadState<[RuleItem]>] = [:]
    var isLoading = false

    // Context-menu dialog state (hoisted here so sheet/alert live on the List)
    var contextTarget: SidebarSelection? = nil
    var showReceiveSheet   = false
    var receiveIsDLQ       = false
    var receiveCount       = 10
    var showPurgeAlert     = false
    var purgeIsDLQ         = false
    var isPurging          = false
    var showPurgeResult    = false
    var purgeResultTitle   = ""
    var purgeResultMessage = ""
    // Message count snapshotted when a purge starts, and the latest count
    // polled while it's in flight — used to derive an approximate progress
    // fraction since purgeMessages() only resolves once fully complete.
    var purgeInitialCount  : Int64 = 0
    var purgeCurrentCount  : Int64 = 0
    // Tracks the in-flight purge Task so the Cancel button can cancel it directly —
    // there is no server-side cancel RPC, cancelling the underlying gRPC call is enough
    // since the sidecar's purge loop already checks ServerCallContext.CancellationToken.
    var purgeTask: Task<Void, Never>? = nil

    // Rule operation state
    var ruleOpTarget: (rule: RuleItem, sub: SubscriptionItem)? = nil
    var showEditRuleSheet    = false
    var editRuleFilter       = ""
    var editRuleError: String? = nil
    var isEditingRule        = false
    var showDeleteRuleConfirm = false
    var isDeletingRule       = false

    // Add Rule state
    var showAddRuleSheet  = false
    var addRuleTarget: SubscriptionItem? = nil
    var addRuleName   = ""
    var addRuleFilter = ""
    var addRuleError: String? = nil
    var isAddingRule  = false

    // Create Queue state
    var showCreateQueueSheet = false

    // Delete Queue state
    var deleteQueueTarget: QueueItem? = nil
    var showDeleteQueueConfirm = false
    var isDeletingQueue = false

    // Create Topic state
    var showCreateTopicSheet = false

    // Create Subscription state
    var showCreateSubscriptionSheet = false
    var createSubscriptionTopic: TopicItem? = nil

    // Delete Subscription state
    var deleteSubscriptionTarget: SubscriptionItem? = nil
    var showDeleteSubscriptionConfirm = false
    var isDeletingSubscription = false

    // Delete Topic state
    var deleteTopicTarget: TopicItem? = nil
    var showDeleteTopicConfirm = false
    var isDeletingTopic = false

    // Send Message state
    var showSendMessageSheet  = false
    var sendMessageTarget: SidebarSelection? = nil

    // Disable/Enable Topic state
    var disableTopicTarget: TopicItem? = nil
    var showDisableTopicConfirm = false
    var isSettingTopicStatus = false

    // Expanded topics state (keyed by topic name, persists across refreshes)
    var expandedTopics: Set<String> = []
    // Expanded subscriptions state (keyed by "topicName/subName")
    var expandedSubscriptions: Set<String> = []
    // Expanded rule groups state (keyed by "topicName/subName")
    var expandedRuleGroups: Set<String> = []

    // Search: once true, subscriptions/rules for every topic have been
    // fetched so search can match against their names too.
    var hasLoadedAllForSearch = false
    // Count filters only need subscriptions, not rules.
    var hasLoadedAllSubscriptionsForFilters = false
}

// MARK: - Receive Count Dialog

@available(macOS 15.0, *)
private struct ReceiveCountDialog: View {
    let isDLQ: Bool
    @Binding var count: Int
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isDLQ ? "Receive Deadletter Messages" : "Receive Messages")
                .font(.headline)

            Divider()

            HStack {
                Text("Number of messages:")
                Spacer()
                TextField("", value: $count, format: .number)
                    .frame(width: 64)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                Stepper("", value: $count, in: 1...1000)
                    .labelsHidden()
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.escape)
                Button("Receive") { onConfirm(); dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return)
            }
        }
        .padding()
        .frame(width: 340)
    }
}

// MARK: - SidebarView

@available(macOS 15.0, *)
struct SidebarView: View {
    @Environment(GRPCManager.self) var grpc
    @Environment(EntityActionStore.self) var actionStore
    @Environment(ActivityLogStore.self) var activityLog
    @Environment(AppStatusModel.self) var appStatus
    @Binding var selection: SidebarSelection?
    @State private var model = SidebarModel()
    @State private var namespaceExpanded = true
    @State private var queuesExpanded    = true
    @State private var topicsExpanded    = true

    // ── Search ────────────────────────────────────────────────────
    // Raw text bound to the search field (updates every keystroke).
    @State private var searchText = ""
    // Debounced copy actually used for filtering, so a fast typist doesn't
    // trigger a full-list re-filter/re-render on every character.
    @State private var debouncedSearchText = ""
    // When the user taps a search result we stash the target here so the
    // List can rebuild (search → tree mode) before the selection is
    // re-applied, which causes NSOutlineView to scroll the item into view.
    @State private var pendingRevealTarget: SidebarSelection? = nil
    @AppStorage("sidebarFilterHasMessages") private var filterHasMessages = false
    @AppStorage("sidebarFilterHasDeadletters") private var filterHasDeadletters = false

    // Queues sorted alphabetically.
    private var sortedQueues: [QueueItem] {
        model.queues.sorted { $0.name < $1.name }
    }

    private var trimmedSearchQuery: String {
        debouncedSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedSearchQuery.isEmpty }
    private var hasCountFilter: Bool { filterHasMessages || filterHasDeadletters }
    private var filterTaskID: String {
        "\(searchText)|\(filterHasMessages)|\(filterHasDeadletters)"
    }

    private var filteredQueues: [QueueItem] {
        sortedQueues.filter(queueMatchesFilters)
    }

    private var filteredTopics: [TopicItem] {
        model.topics.filter { !filteredSubscriptions(for: $0).isEmpty }
    }

    private var isPreparingFilteredTopics: Bool {
        hasCountFilter && !model.hasLoadedAllSubscriptionsForFilters && !model.topics.isEmpty
    }

    private var hasFilteredResults: Bool {
        !filteredQueues.isEmpty || !filteredTopics.isEmpty
    }

    private func textMatches(_ values: String...) -> Bool {
        let query = trimmedSearchQuery.lowercased()
        guard !query.isEmpty else { return true }
        return values.contains { $0.lowercased().contains(query) }
    }

    private func countMatches(active: Int64, deadLetter: Int64) -> Bool {
        guard hasCountFilter else { return true }
        return (filterHasMessages && active > 0)
            || (filterHasDeadletters && deadLetter > 0)
    }

    private func queueMatchesFilters(_ queue: QueueItem) -> Bool {
        textMatches(queue.name)
            && countMatches(active: queue.messageCount, deadLetter: queue.deadLetterCount)
    }

    private func subscriptionMatchesFilters(_ subscription: SubscriptionItem) -> Bool {
        textMatches(subscription.topicName, subscription.name)
            && countMatches(active: subscription.activeMessageCount,
                            deadLetter: subscription.deadLetterCount)
    }

    private func filteredSubscriptions(for topic: TopicItem) -> [SubscriptionItem] {
        guard case .loaded(let subs) = model.subscriptions[topic.name] else { return [] }
        return subs.filter(subscriptionMatchesFilters)
    }

    // Flat list of every match across queues, topics, subscriptions and
    // rules. Only recomputed when the debounced query or underlying data
    // changes (SwiftUI/@Observable dependency tracking), never per keystroke.
    private var searchResults: [SidebarSelection] {
        let query = trimmedSearchQuery.lowercased()
        guard !query.isEmpty else { return [] }

        var results: [SidebarSelection] = []
        results.append(contentsOf: model.queues
            .filter { $0.name.lowercased().contains(query) }
            .sorted { $0.name < $1.name }
            .map { .queue($0) })
        results.append(contentsOf: model.topics
            .filter { $0.name.lowercased().contains(query) }
            .sorted { $0.name < $1.name }
            .map { .topic($0) })

        for topic in model.topics.sorted(by: { $0.name < $1.name }) {
            guard case .loaded(let subs) = model.subscriptions[topic.name] else { continue }
            for sub in subs.sorted(by: { $0.name < $1.name }) {
                if sub.name.lowercased().contains(query) {
                    results.append(.subscription(sub))
                }
                let key = "\(sub.topicName)/\(sub.name)"
                guard case .loaded(let rules) = model.rules[key] else { continue }
                for rule in rules.sorted(by: { $0.name < $1.name })
                where rule.name.lowercased().contains(query) {
                    results.append(.rule(rule, sub))
                }
            }
        }
        return results
    }

    private var groupedSearchResults: (queues: [SidebarSelection], topics: [SidebarSelection],
                                        subscriptions: [SidebarSelection], rules: [SidebarSelection]) {
        var queues: [SidebarSelection] = [], topics: [SidebarSelection] = []
        var subscriptions: [SidebarSelection] = [], rules: [SidebarSelection] = []
        for result in searchResults {
            switch result {
            case .queue:        queues.append(result)
            case .topic:        topics.append(result)
            case .subscription: subscriptions.append(result)
            case .rule:         rules.append(result)
            case .rulesGroup:   break
            }
        }
        return (queues, topics, subscriptions, rules)
    }

    // MARK: - Normal (hierarchical) tree content

    @ViewBuilder
    private var normalContent: some View {
        if model.isLoading && model.queues.isEmpty && model.topics.isEmpty {
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading…").foregroundStyle(.secondary)
            }
        }

        if grpc.connectionState == .connected || !model.queues.isEmpty || !model.topics.isEmpty {
            DisclosureGroup(isExpanded: $namespaceExpanded) {

                // ── Queues ──────────────────────────────────────
                DisclosureGroup(isExpanded: $queuesExpanded) {
                    if model.queues.isEmpty && !model.isLoading {
                        Text("No queues found.")
                            .foregroundStyle(.secondary).font(.caption)
                    } else {
                        ForEach(sortedQueues) { queue in
                            HStack {
                                Label(queue.name, systemImage: "tray")
                                Spacer()
                                MessageCountBadge(
                                    active: queue.messageCount,
                                    deadLetter: queue.deadLetterCount)
                            }
                            .frame(height: 22)
                            .opacity(queue.status == "Active" || queue.status.isEmpty ? 1.0 : 0.4)
                            .tag(SidebarSelection.queue(queue))
                            .id(SidebarSelection.queue(queue))
                            .contextMenu {
                                queueContextMenu(for: queue)
                            }
                        }
                    }
                } label: {
                    Label("Queues", systemImage: "tray.full")
                        .contextMenu {
                            Button("Create Queue") {
                                model.showCreateQueueSheet = true
                            }
                            .disabled(!grpc.capabilityMap.createResources)
                            Divider()
                            Button("Expand All") { expandAllQueues() }
                            Button("Collapse All") { collapseAllQueues() }
                        }
                }

                // ── Topics ──────────────────────────────────────
                DisclosureGroup(isExpanded: $topicsExpanded) {
                    if model.topics.isEmpty && !model.isLoading {
                        Text("No topics found.")
                            .foregroundStyle(.secondary).font(.caption)
                    } else {
                        ForEach(model.topics) { topic in
                            TopicRow(topic: topic, model: model, grpc: grpc)
                        }
                    }
                } label: {
                    Label("Topics", systemImage: "bubble.left.and.bubble.right")
                        .contextMenu {
                            Button("Create Topic") {
                                model.showCreateTopicSheet = true
                            }
                            .disabled(!grpc.capabilityMap.createResources)
                            Divider()
                            Button("Expand All") { Task { await expandAllTopics() } }
                            Button("Collapse All") { collapseAllTopics() }
                        }
                }

            } label: {
                Label(grpc.namespaceName ?? "Service Bus", systemImage: "server.rack")
                    .fontWeight(.semibold)
            }
        }

        if !model.isLoading && model.queues.isEmpty && model.topics.isEmpty
            && grpc.connectionState != .connected {
            Text("Not connected.")
                .foregroundStyle(.secondary).font(.caption)
        }
    }

    @ViewBuilder
    private var filteredContent: some View {
        if model.isLoading && model.queues.isEmpty && model.topics.isEmpty {
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading…").foregroundStyle(.secondary)
            }
        } else if isPreparingFilteredTopics && !hasFilteredResults {
            HStack {
                ProgressView().controlSize(.small)
                Text("Filtering…").foregroundStyle(.secondary)
            }
        } else if !hasFilteredResults {
            VStack(alignment: .leading, spacing: 8) {
                Text("No queues or subscriptions match the current filters.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                Button("Clear filters") {
                    clearFilters()
                }
                .font(.caption)
            }
        } else {
            DisclosureGroup(isExpanded: $namespaceExpanded) {
                if !filteredQueues.isEmpty {
                    DisclosureGroup(isExpanded: $queuesExpanded) {
                        ForEach(filteredQueues) { queue in
                            HStack {
                                Label(queue.name, systemImage: "tray")
                                Spacer()
                                MessageCountBadge(
                                    active: queue.messageCount,
                                    deadLetter: queue.deadLetterCount)
                            }
                            .frame(height: 22)
                            .opacity(queue.status == "Active" || queue.status.isEmpty ? 1.0 : 0.4)
                            .tag(SidebarSelection.queue(queue))
                            .id(SidebarSelection.queue(queue))
                            .contextMenu {
                                queueContextMenu(for: queue)
                            }
                        }
                    } label: {
                        Label("Queues", systemImage: "tray.full")
                    }
                }

                if !filteredTopics.isEmpty {
                    DisclosureGroup(isExpanded: $topicsExpanded) {
                        ForEach(filteredTopics) { topic in
                            TopicRow(topic: topic, model: model, grpc: grpc,
                                     subscriptionFilter: subscriptionMatchesFilters)
                        }
                    } label: {
                        Label("Topics", systemImage: "bubble.left.and.bubble.right")
                    }
                }
            } label: {
                Label(grpc.namespaceName ?? "Service Bus", systemImage: "server.rack")
                    .fontWeight(.semibold)
            }
        }
    }

    // MARK: - Search results content

    /// Grouped like a native macOS "Search" navigator (Xcode/Mail-style):
    /// results grouped by entity kind, each row showing a breadcrumb so the
    /// match is unambiguous even before the user navigates to it.
    ///
    /// NOTE: Deliberately uses plain header rows instead of SwiftUI `Section`
    /// — mixing `Section` with the plain `DisclosureGroup` rows used by
    /// `normalContent` in the same `List` corrupts macOS's outline-view
    /// layout (a header can render detached at the bottom of the sidebar).
    @ViewBuilder
    private var searchResultsContent: some View {
        let grouped = groupedSearchResults
        if searchResults.isEmpty {
            if model.hasLoadedAllForSearch {
                Text("No results for \"\(trimmedSearchQuery)\".")
                    .foregroundStyle(.secondary).font(.caption)
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Searching…").foregroundStyle(.secondary)
                }
            }
        } else {
            if !grouped.queues.isEmpty {
                searchResultsHeader("Queues")
                ForEach(grouped.queues, id: \.self) { result in
                    searchResultRow(result)
                }
            }
            if !grouped.topics.isEmpty {
                searchResultsHeader("Topics")
                ForEach(grouped.topics, id: \.self) { result in
                    searchResultRow(result)
                }
            }
            if !grouped.subscriptions.isEmpty {
                searchResultsHeader("Subscriptions")
                ForEach(grouped.subscriptions, id: \.self) { result in
                    searchResultRow(result)
                }
            }
            if !grouped.rules.isEmpty {
                searchResultsHeader("Rules")
                ForEach(grouped.rules, id: \.self) { result in
                    searchResultRow(result)
                }
            }
        }
    }

    private func searchResultsHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2).fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .padding(.top, 4)
    }

    @ViewBuilder
    private func searchResultRow(_ result: SidebarSelection) -> some View {
        switch result {
        case .queue(let q):
            Label(q.name, systemImage: "tray")
                .frame(height: 22)
                .tag(result)
                .id(result)

        case .topic(let t):
            Label(t.name, systemImage: "bubble.left.and.bubble.right")
                .frame(height: 22)
                .tag(result)
                .id(result)

        case .subscription(let s):
            VStack(alignment: .leading, spacing: 1) {
                Label(s.name, systemImage: "envelope")
                Text(s.topicName)
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .tag(result)
            .id(result)

        case .rule(let r, let sub):
            VStack(alignment: .leading, spacing: 1) {
                Label(r.name, systemImage: "line.3.horizontal.decrease.circle")
                Text("\(sub.topicName)/\(sub.name)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .tag(result)
            .id(result)

        case .rulesGroup:
            EmptyView()
        }
    }

    private var sidebarList: some View {
        ScrollViewReader { proxy in
            List(selection: $selection) {
                if hasCountFilter
                    && (grpc.connectionState == .connected || !model.queues.isEmpty || !model.topics.isEmpty) {
                    filteredContent
                } else if isSearching {
                    searchResultsContent
                } else {
                    normalContent
                }
            }
            // Force AppKit to tear down and rebuild the outline view's rows
            // whenever we swap between the flat search-results content and the
            // hierarchical tree content, instead of trying to diff/reuse rows
            // across two structurally very different content trees. Without
            // this, stale row text (e.g. "Topics") can be left behind visually
            // after searching, collapsing, or expanding.
            .id("\(isSearching)-\(hasCountFilter)")
            // The sidebar's NSScrollView ignores the bottom safeAreaInset used by
            // the status bar, so reserve its height so the last row can scroll clear.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: 22)
            }
            .task(id: filterTaskID) {
                // Debounce: wait for a short pause in typing before committing
                // the query used for filtering. Cancelled automatically by
                // SwiftUI if searchText changes again before it completes.
                guard !searchText.isEmpty else {
                    debouncedSearchText = ""
                    if hasCountFilter {
                        await ensureSubscriptionsLoadedForFilters()
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                debouncedSearchText = searchText
                if hasCountFilter {
                    await ensureSubscriptionsLoadedForFilters()
                } else {
                    await ensureSearchDataLoaded()
                }
            }
            .onChange(of: selection) { _, newSelection in
                // A click on a search result row selects it via the List's
                // native tag-selection; once that happens, reveal it in the
                // normal hierarchical tree and dismiss the search.
                guard isSearching, !hasCountFilter, let newSelection else { return }
                revealInSidebar(newSelection)
                // Clear selection before dismissing search so the List rebuilds
                // (via .id(isSearching)) without a pre-set selection. The pending
                // target is re-applied by the task below after the tree is ready.
                pendingRevealTarget = newSelection
                selection = nil
                searchText = ""
                debouncedSearchText = ""
            }
            // Re-apply the selection that was stashed during search dismissal.
            // The task is cancelled and restarted whenever pendingRevealTarget
            // changes, so a quick second tap simply replaces the prior scroll.
            .task(id: pendingRevealTarget) {
                guard let target = pendingRevealTarget, !isSearching, !hasCountFilter else { return }
                // Allow a couple of run-loop cycles for SwiftUI to rebuild the
                // List with all disclosure groups already expanded before we
                // change the selection and explicitly scroll the row into view.
                try? await Task.sleep(for: .milliseconds(100))
                // Bail out if the user started a new search during the wait.
                guard !Task.isCancelled, !isSearching, pendingRevealTarget == target else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    selection = target
                    proxy.scrollTo(target, anchor: .center)
                }
                pendingRevealTarget = nil
            }
        }
    }

    private var searchAndFilterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter Queues & Topics", text: $searchText)
                .textFieldStyle(.plain)
                .help("Search queues, topics, subscriptions, rules")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    debouncedSearchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
            MessageFilterToggleButton(
                isOn: $filterHasMessages,
                color: .blue,
                accessibilityLabel: "Filter: has messages",
                helpText: "Filter: has messages")
            MessageFilterToggleButton(
                isOn: $filterHasDeadletters,
                color: .red,
                accessibilityLabel: "Filter: has deadletter messages",
                helpText: "Filter: has deadletter messages")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    var body: some View {
        VStack(spacing: 0) {
            searchAndFilterBar
            sidebarList
        }
        // ── Receive sheet ────────────────────────────────────────
        .sheet(isPresented: $model.showReceiveSheet) {
            ReceiveCountDialog(isDLQ: model.receiveIsDLQ, count: $model.receiveCount) {
                postReceiveAction()
            }
        }
        // ── Purge confirmation alert ─────────────────────────────
        .alert(
            model.purgeIsDLQ ? "Purge Deadletter Messages" : "Purge Messages",
            isPresented: $model.showPurgeAlert
        ) {
            Button("Purge All", role: .destructive) { model.purgeTask = Task { await performPurge() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(purgeAlertMessage)
        }
        // ── Purge result ─────────────────────────────────────────
        .alert(model.purgeResultTitle, isPresented: $model.showPurgeResult) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.purgeResultMessage)
        }
        // ── Purge in-progress popup ────────────────────────────
        // Progress is derived from polling the remaining message count
        // against the count snapshotted when the purge started.
        .sheet(isPresented: $model.isPurging) {
            ProgressPopupView(
                messageProgress: purgeProgressMessage,
                isCircular: false,
                progress: purgeProgressFraction,
                cancelAction: { Task { await cancelPurge() } }
            )
        }
        // ── Edit Rule sheet ───────────────────────────────────────
        .sheet(isPresented: $model.showEditRuleSheet) {
            if let target = model.ruleOpTarget {
                EditRuleSidebarSheet(
                    ruleName: target.rule.name,
                    filter: $model.editRuleFilter,
                    errorMessage: $model.editRuleError,
                    isSaving: $model.isEditingRule
                ) {
                    Task { await performEditRule() }
                }
            }
        }
        // ── Add Rule sheet ────────────────────────────────────────
        .sheet(isPresented: $model.showAddRuleSheet) {
            if let target = model.addRuleTarget {
                AddRuleSidebarSheet(
                    subscriptionPath: "\(target.topicName)/\(target.name)",
                    ruleName: $model.addRuleName,
                    filter: $model.addRuleFilter,
                    errorMessage: $model.addRuleError,
                    isSaving: $model.isAddingRule
                ) {
                    Task { await performAddRule() }
                }
            }
        }
        // ── Create Queue sheet ────────────────────────────────
        .sheet(isPresented: $model.showCreateQueueSheet) {
            CreateQueueSheet { _ in
                Task { await load() }
            }
            .environment(grpc)
            .environment(activityLog)
        }
        // ── Create Topic sheet ────────────────────────────────
        .sheet(isPresented: $model.showCreateTopicSheet) {
            CreateTopicSheet { _ in
                Task { await load() }
            }
            .environment(grpc)
            .environment(activityLog)
        }
        // ── Create Subscription sheet ─────────────────────────
        .sheet(isPresented: $model.showCreateSubscriptionSheet) {
            if let topic = model.createSubscriptionTopic {
                CreateSubscriptionSheet(topicName: topic.name) { _ in
                    model.subscriptions[topic.name] = nil
                }
                .environment(grpc)
                .environment(activityLog)
            }
        }
        // ── Send Message sheet ────────────────────────────────
        .sheet(isPresented: $model.showSendMessageSheet) {
            if let target = model.sendMessageTarget {
                let (name, label): (String, String) = {
                    switch target {
                    case .queue(let q):  return (q.name, "Queue")
                    case .topic(let t):  return (t.name, "Topic")
                    default:             return ("", "")
                    }
                }()
                SendMessageSheet(queueOrTopic: name, entityLabel: label)
                    .environment(grpc)
                    .environment(activityLog)
            }
        }
        // ── Delete Rule confirm ───────────────────────────────────
        .confirmationDialog(
            "Delete Rule?",
            isPresented: $model.showDeleteRuleConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await performDeleteRule() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let target = model.ruleOpTarget {
                Text("Rule \"\(target.rule.name)\" will be permanently deleted from \(target.sub.topicName)/\(target.sub.name).")
            }
        }
        // ── Delete Queue confirm ──────────────────────────────────
        .confirmationDialog(
            "Delete Queue?",
            isPresented: $model.showDeleteQueueConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await performDeleteQueue() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let q = model.deleteQueueTarget {
                Text("Queue \"\(q.name)\" and all its messages will be permanently deleted. This cannot be undone.")
            }
        }
        // ── Delete Topic confirm ──────────────────────────────────
        .confirmationDialog(
            "Delete Topic?",
            isPresented: $model.showDeleteTopicConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await performDeleteTopic() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let t = model.deleteTopicTarget {
                Text("Topic \"\(t.name)\" and all its subscriptions will be permanently deleted. This cannot be undone.")
            }
        }
        // ── Disable Topic confirm ─────────────────────────────────
        .confirmationDialog(
            "Disable Topic?",
            isPresented: $model.showDisableTopicConfirm,
            titleVisibility: .visible
        ) {
            Button("Disable Topic", role: .destructive) {
                Task { await performSetTopicStatus(status: "Disabled") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let t = model.disableTopicTarget {
                Text("Topic \"\(t.name)\" will be disabled. Publishers will no longer be able to send messages to this topic. You can re-enable it at any time.")
            }
        }
        // ── Delete Subscription confirm ───────────────────────────
        .confirmationDialog(
            "Delete Subscription?",
            isPresented: $model.showDeleteSubscriptionConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await performDeleteSubscription() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let sub = model.deleteSubscriptionTarget {
                Text("Subscription \"\(sub.name)\" and all its messages will be permanently deleted. This cannot be undone.")
            }
        }
        .navigationTitle("BusKit")
        .toolbar {
            ToolbarItem {
                Button { Task { await load() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(grpc.connectionState != .connected || model.isLoading)
            }
        }
        .task {
            if grpc.connectionState == .connected { await load() }
        }
        .onChange(of: grpc.connectionState) { _, newState in
            if newState == .connected {
                namespaceExpanded = true
                queuesExpanded    = true
                topicsExpanded    = true
                Task { await load() }
            } else {
                model.queues          = []
                model.topics          = []
                model.subscriptions   = [:]
                model.rules           = [:]
                model.expandedTopics  = []
                model.hasLoadedAllForSearch = false
                model.hasLoadedAllSubscriptionsForFilters = false
                searchText = ""
                debouncedSearchText = ""
                pendingRevealTarget = nil
            }
        }
        .onChange(of: actionStore.pendingRefresh) { _, req in
            guard let req else { return }
            Task {
                switch req.target {
                case .queue(let name):
                    await refreshQueueCounts(name: name)
                case .subscription(let topic, let sub):
                    await refreshSubscriptionCounts(topicName: topic, subName: sub)
                }
            }
        }
        .onChange(of: appStatus.autoRefreshTick) { _, _ in
            Task { await appStatus.trackRefresh { await autoRefreshLists() } }
        }
        .onChange(of: actionStore.pendingRulesRefresh) { _, req in
            guard let req else { return }
            invalidateRules(topicName: req.topicName, subName: req.subscriptionName)
        }
    }

    // MARK: - Context menu builder for queues

    @ViewBuilder
    private func queueContextMenu(for queue: QueueItem) -> some View {
        let hasData    = grpc.rbacAccessLevel.hasDataAccess
        let canManage  = grpc.capabilityMap.createResources
        let canSend    = grpc.capabilityMap.purge
        Button("Send Message") {
            model.sendMessageTarget  = .queue(queue)
            model.showSendMessageSheet = true
        }
        .disabled(!canSend)
        Divider()
        Button("Receive Messages") {
            model.contextTarget  = .queue(queue)
            model.receiveIsDLQ   = false
            model.showReceiveSheet = true
        }
        .disabled(!hasData)
        Button("Receive Deadletter Messages") {
            model.contextTarget  = .queue(queue)
            model.receiveIsDLQ   = true
            model.showReceiveSheet = true
        }
        .disabled(!hasData)
        Divider()
        Button("Purge Messages", role: .destructive) {
            model.contextTarget = .queue(queue)
            model.purgeIsDLQ    = false
            model.showPurgeAlert = true
        }
        .disabled(!hasData)
        Button("Purge Deadletter Messages", role: .destructive) {
            model.contextTarget = .queue(queue)
            model.purgeIsDLQ    = true
            model.showPurgeAlert = true
        }
        .disabled(!hasData)
        if !hasData {
            Divider()
            Text("Message operations require the Azure Service Bus Data Owner role.")
                .foregroundStyle(.secondary)
        }
        Divider()
        Menu("Set Status") {
            Button("Active") {
                Task { await performSetQueueStatus(queue: queue, status: "Active") }
            }
            .disabled(queue.status == "Active")
            Divider()
            Button("Disabled") {
                Task { await performSetQueueStatus(queue: queue, status: "Disabled") }
            }
            .disabled(queue.status == "Disabled")
            Button("Send Disabled") {
                Task { await performSetQueueStatus(queue: queue, status: "SendDisabled") }
            }
            .disabled(queue.status == "SendDisabled")
            Button("Receive Disabled") {
                Task { await performSetQueueStatus(queue: queue, status: "ReceiveDisabled") }
            }
            .disabled(queue.status == "ReceiveDisabled")
        }
        .disabled(!canManage)
        Divider()
        Button("Delete Queue", role: .destructive) {
            model.deleteQueueTarget = queue
            model.showDeleteQueueConfirm = true
        }
        .disabled(!canManage)
    }

    // MARK: - Dialog helpers

    private var purgeAlertMessage: String {
        guard let target = model.contextTarget else { return "" }
        let name: String
        let count: Int64
        switch target {
        case .queue(let q):         
            name = q.name
            count = model.purgeIsDLQ ? q.deadLetterCount : q.messageCount
        case .topic:                return ""
        case .subscription(let s):
            name = "\(s.topicName)/\(s.name)"
            count = model.purgeIsDLQ ? s.deadLetterCount : s.activeMessageCount
        case .rulesGroup, .rule:    return ""
        }
        let kind = model.purgeIsDLQ ? "dead-letter messages" : "messages"
        return "All \(count) \(kind) in \"\(name)\" will be permanently deleted. This cannot be undone."
    }

    private var purgeProgressFraction: Double? {
        guard model.purgeInitialCount > 0 else { return nil }
        let remaining = max(0, min(model.purgeCurrentCount, model.purgeInitialCount))
        return Double(model.purgeInitialCount - remaining) / Double(model.purgeInitialCount)
    }

    private var purgeProgressMessage: String {
        let kind = model.purgeIsDLQ ? "Deadletter messages" : "Messages"
        guard model.purgeInitialCount > 0 else {
            return model.purgeIsDLQ ? "Purging deadletter messages…" : "Purging messages…"
        }
        let remaining = max(0, min(model.purgeCurrentCount, model.purgeInitialCount))
        let purged = model.purgeInitialCount - remaining
        return "\(kind) purged \(purged)/\(model.purgeInitialCount)"
    }

    private func postReceiveAction() {
        guard let target = model.contextTarget else { return }
        let key: String
        switch target {
        case .queue(let q):
            key = EntityActionStore.queueKey(q.name)
            selection = .queue(q)
        case .topic:
            return
        case .subscription(let s):
            key = EntityActionStore.subscriptionKey(topic: s.topicName, sub: s.name)
            selection = .subscription(s)
        case .rulesGroup, .rule:
            return
        }
        actionStore.receive(entityKey: key, isDLQ: model.receiveIsDLQ, count: Int32(model.receiveCount))
    }

    private func cancelPurge() async {
        // Cancelling the Task cancels the underlying gRPC call (grpc-swift propagates
        // structured-concurrency cancellation), which the sidecar's purge loop observes
        // via ServerCallContext.CancellationToken and stops on. There is no separate
        // cancel RPC — the in-flight call is the only thing that needs stopping.
        model.purgeTask?.cancel()
    }

    private func performPurge() async {
        guard let target = model.contextTarget else { return }
        let isDLQ = model.purgeIsDLQ
        switch target {
        case .queue(let q):
            model.purgeInitialCount = isDLQ ? q.deadLetterCount : q.messageCount
        case .subscription(let s):
            model.purgeInitialCount = isDLQ ? s.deadLetterCount : s.activeMessageCount
        default:
            model.purgeInitialCount = 0
        }
        model.purgeCurrentCount = model.purgeInitialCount
        model.isPurging = true
        defer {
            model.isPurging = false
            model.purgeTask = nil
        }
        let pollTask = Task { await pollPurgeProgress(target: target, isDLQ: isDLQ) }
        defer { pollTask.cancel() }
        do {
            let count: Int32
            switch target {
            case .queue(let q):
                count = try await grpc.purgeMessages(queueName: q.name, isDLQ: isDLQ)
                await refreshQueueCounts(name: q.name)
            case .subscription(let s):
                count = try await grpc.purgeMessages(
                    topicName: s.topicName, subscriptionName: s.name, isDLQ: isDLQ)
                await refreshSubscriptionCounts(topicName: s.topicName, subName: s.name)
            case .topic:
                return
            case .rule:
                return
            case .rulesGroup:
                return
            }
            model.purgeResultTitle   = "Purge Complete"
            model.purgeResultMessage = "Purged \(count) message\(count == 1 ? "" : "s")."
        } catch {
            if isCancellationError(error) {
                // Some messages may already have been purged before cancellation landed,
                // so refresh counts rather than assuming nothing happened.
                switch target {
                case .queue(let q):        await refreshQueueCounts(name: q.name)
                case .subscription(let s):  await refreshSubscriptionCounts(topicName: s.topicName, subName: s.name)
                default: break
                }
                model.purgeResultTitle   = "Purge Cancelled"
                model.purgeResultMessage = "The purge operation was cancelled. Some messages may have already been deleted."
            } else {
                model.purgeResultTitle   = "Purge Failed"
                model.purgeResultMessage = error.localizedDescription
            }
        }
        model.showPurgeResult = true
    }

    /// Polls the current message count while a purge is in flight so the
    /// popup can show a live progress fraction, since purgeMessages() only
    /// resolves once fully complete and doesn't stream progress itself.
    private func pollPurgeProgress(target: SidebarSelection, isDLQ: Bool) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            switch target {
            case .queue(let q):
                guard let infos = try? await grpc.listQueues(),
                      let info = infos.first(where: { $0.name == q.name }) else { continue }
                model.purgeCurrentCount = isDLQ ? info.deadLetterCount : info.messageCount
            case .subscription(let s):
                guard let infos = try? await grpc.listSubscriptions(topicName: s.topicName),
                      let info = infos.first(where: { $0.name == s.name }) else { continue }
                model.purgeCurrentCount = isDLQ ? info.deadLetterCount : info.activeMessageCount
            default:
                return
            }
        }
    }

    private func refreshQueueCounts(name: String) async {
        guard let infos = try? await grpc.listQueues(),
              let info  = infos.first(where: { $0.name == name }),
              let idx   = model.queues.firstIndex(where: { $0.name == name })
        else { return }
        model.queues[idx] = QueueItem(name: info.name,
                                      messageCount: info.messageCount,
                                      deadLetterCount: info.deadLetterCount,
                                      status: info.status)
    }

    private func refreshSubscriptionCounts(topicName: String, subName: String) async {
        guard let infos = try? await grpc.listSubscriptions(topicName: topicName),
              let info  = infos.first(where: { $0.name == subName }),
              case .loaded(var subs) = model.subscriptions[topicName],
              let idx = subs.firstIndex(where: { $0.name == subName })
        else { return }
        subs[idx] = SubscriptionItem(topicName: topicName, name: info.name,
                                     activeMessageCount: info.activeMessageCount,
                                     deadLetterCount: info.deadLetterCount)
        model.subscriptions[topicName] = .loaded(subs)
    }

    /// Invalidates the cached rules for a subscription so the next expansion re-fetches.
    private func invalidateRules(topicName: String, subName: String) {
        model.rules["\(topicName)/\(subName)"] = nil
    }

    // MARK: - Rule operations (from sidebar context menu)

    private func performEditRule() async {
        guard let target = model.ruleOpTarget else { return }
        model.isEditingRule = true
        model.editRuleError = nil
        do {
            try await grpc.updateRule(
                topicName: target.sub.topicName,
                subscriptionName: target.sub.name,
                ruleName: target.rule.name,
                sqlFilter: model.editRuleFilter)
            model.showEditRuleSheet = false
            model.isEditingRule = false
            invalidateRules(topicName: target.sub.topicName, subName: target.sub.name)
            actionStore.requestRulesRefresh(topicName: target.sub.topicName,
                                            subscriptionName: target.sub.name)
            activityLog.log(action: .editRule, messageId: target.rule.name,
                            result: .success("Filter updated on \(target.sub.topicName)/\(target.sub.name)"))
        } catch {
            model.editRuleError = error.localizedDescription
            model.isEditingRule = false
            activityLog.log(action: .editRule, messageId: target.rule.name,
                            result: .failure(error.localizedDescription),
                            hint: "Check your SQL filter syntax and permissions.")
        }
    }

    private func performDeleteRule() async {
        guard let target = model.ruleOpTarget else { return }
        model.isDeletingRule = true
        defer { model.isDeletingRule = false }
        do {
            try await grpc.deleteRule(
                topicName: target.sub.topicName,
                subscriptionName: target.sub.name,
                ruleName: target.rule.name)
            if case .rule(let r, _) = selection, r.id == target.rule.id {
                selection = .subscription(target.sub)
            }
            invalidateRules(topicName: target.sub.topicName, subName: target.sub.name)
            actionStore.requestRulesRefresh(topicName: target.sub.topicName,
                                            subscriptionName: target.sub.name)
            activityLog.log(action: .deleteRule, messageId: target.rule.name,
                            result: .success("Deleted from \(target.sub.topicName)/\(target.sub.name)"))
        } catch {
            activityLog.log(action: .deleteRule, messageId: target.rule.name,
                            result: .failure(error.localizedDescription),
                            hint: "The rule may already have been deleted.")
        }
    }

    private func performAddRule() async {
        guard let target = model.addRuleTarget else { return }
        model.isAddingRule = true
        model.addRuleError = nil
        do {
            try await grpc.addRule(
                topicName: target.topicName,
                subscriptionName: target.name,
                ruleName: model.addRuleName,
                sqlFilter: model.addRuleFilter)
            model.showAddRuleSheet = false
            model.isAddingRule = false
            invalidateRules(topicName: target.topicName, subName: target.name)
            actionStore.requestRulesRefresh(topicName: target.topicName,
                                            subscriptionName: target.name)
            activityLog.log(action: .editRule, messageId: model.addRuleName,
                            result: .success("Rule created in \(target.topicName)/\(target.name)"))
        } catch {
            model.addRuleError = error.localizedDescription
            model.isAddingRule = false
            activityLog.log(action: .editRule, messageId: model.addRuleName,
                            result: .failure(error.localizedDescription),
                            hint: "Check the rule name and SQL filter syntax.")
        }
    }

    // MARK: - Data loading

    private func performDeleteQueue() async {
        guard let queue = model.deleteQueueTarget else { return }
        model.isDeletingQueue = true
        defer { model.isDeletingQueue = false }
        do {
            try await grpc.deleteQueue(name: queue.name)
            if case .queue(let q) = selection, q.id == queue.id {
                selection = nil
            }
            model.queues.removeAll { $0.id == queue.id }
            activityLog.log(action: .deleteQueue, messageId: queue.name,
                            result: .success("Queue \"\(queue.name)\" deleted"))
        } catch {
            activityLog.log(action: .deleteQueue, messageId: queue.name,
                            result: .failure(error.localizedDescription),
                            hint: "The queue may still have active messages or sessions.")
        }
    }

    private func performSetQueueStatus(queue: QueueItem, status: String) async {
        do {
            try await grpc.setQueueStatus(name: queue.name, status: status)
            if let idx = model.queues.firstIndex(where: { $0.id == queue.id }) {
                model.queues[idx] = QueueItem(name: queue.name,
                                              messageCount: queue.messageCount,
                                              deadLetterCount: queue.deadLetterCount,
                                              status: status)
            }
            activityLog.log(action: .setQueueStatus, messageId: queue.name,
                            result: .success("Queue \"\(queue.name)\" status set to \(status)"))
        } catch {
            activityLog.log(action: .setQueueStatus, messageId: queue.name,
                            result: .failure(error.localizedDescription),
                            hint: "Check that you have Contributor role on the namespace.")
        }
    }

    private func performDeleteTopic() async {
        guard let topic = model.deleteTopicTarget else { return }
        model.isDeletingTopic = true
        defer { model.isDeletingTopic = false }
        do {
            try await grpc.deleteTopic(name: topic.name)
            model.topics.removeAll { $0.id == topic.id }
            model.subscriptions.removeValue(forKey: topic.name)
            activityLog.log(action: .deleteTopic, messageId: topic.name,
                            result: .success("Topic \"\(topic.name)\" deleted"))
        } catch {
            activityLog.log(action: .deleteTopic, messageId: topic.name,
                            result: .failure(error.localizedDescription),
                            hint: "The topic may still have active subscriptions.")
        }
    }

    private func performSetTopicStatus(status: String) async {
        guard let topic = model.disableTopicTarget else { return }
        model.isSettingTopicStatus = true
        defer { model.isSettingTopicStatus = false }
        do {
            try await grpc.setTopicStatus(name: topic.name, status: status)
            if let idx = model.topics.firstIndex(where: { $0.id == topic.id }) {
                model.topics[idx] = TopicItem(name: topic.name, status: status)
            }
            activityLog.log(action: .setTopicStatus, messageId: topic.name,
                            result: .success("Topic \"\(topic.name)\" status set to \(status)"))
        } catch {
            activityLog.log(action: .setTopicStatus, messageId: topic.name,
                            result: .failure(error.localizedDescription),
                            hint: "Check that you have Contributor role on the namespace.")
        }
    }

    private func performDeleteSubscription() async {
        guard let sub = model.deleteSubscriptionTarget else { return }
        model.isDeletingSubscription = true
        defer { model.isDeletingSubscription = false }
        do {
            try await grpc.deleteSubscription(topicName: sub.topicName, subscriptionName: sub.name)
            if case .loaded(let subs) = model.subscriptions[sub.topicName] {
                model.subscriptions[sub.topicName] = .loaded(subs.filter { $0.id != sub.id })
            }
            activityLog.log(action: .deleteSubscription, messageId: sub.name,
                            result: .success("Subscription \"\(sub.name)\" deleted from topic \"\(sub.topicName)\""))
        } catch {
            activityLog.log(action: .deleteSubscription, messageId: sub.name,
                            result: .failure(error.localizedDescription),
                            hint: "The subscription may still have active messages or sessions.")
        }
    }

    // MARK: - Data loading

    /// Silently reloads queue/topic lists (and counts) without clearing cached subscriptions.
    private func autoRefreshLists() async {
        guard grpc.connectionState == .connected, !model.isLoading else { return }
        async let q = grpc.listQueues()
        async let t = grpc.listTopics()
        do {
            let (queueInfos, topicInfos) = try await (q, t)
            model.queues = queueInfos.map {
                QueueItem(name: $0.name, messageCount: $0.messageCount,
                          deadLetterCount: $0.deadLetterCount, status: $0.status)
            }
            model.topics = topicInfos.map { TopicItem(name: $0.name, status: $0.status) }
            appStatus.lastRefreshTime = Date()
        } catch { }
    }

    private func load() async {
        guard grpc.connectionState == .connected else { return }
        model.isLoading     = true
        model.subscriptions = [:]
        model.rules         = [:]
        model.hasLoadedAllForSearch = false
        model.hasLoadedAllSubscriptionsForFilters = false
        defer { model.isLoading = false }
        async let q = grpc.listQueues()
        async let t = grpc.listTopics()
        do {
            let (queueInfos, topicInfos) = try await (q, t)
            model.queues  = queueInfos.map {
                QueueItem(name: $0.name, messageCount: $0.messageCount,
                          deadLetterCount: $0.deadLetterCount, status: $0.status)
            }
            model.topics = topicInfos.map { TopicItem(name: $0.name, status: $0.status) }
            appStatus.lastRefreshTime = Date()
            if hasCountFilter {
                await ensureSubscriptionsLoadedForFilters()
            }
        } catch { }
    }

    /// Lazily fetches subscriptions/rules for every topic (once) so search
    /// can match names that haven't been expanded/loaded in the tree yet.
    /// Reuses already-loaded entries and is safe to call repeatedly — the
    /// `hasLoadedAllForSearch` guard makes repeat calls a no-op until the
    /// next full refresh or reconnect.
    private func ensureSearchDataLoaded() async {
        guard !model.hasLoadedAllForSearch else { return }
        for topic in model.topics {
            // The debounced `.task(id: searchText)` this runs in gets
            // cancelled and restarted on every keystroke. If we're being
            // cancelled mid-prefetch, bail out now rather than continuing
            // to burn through topics — and, critically, without caching a
            // `.failed` state below for whatever call is in flight, since
            // that would wrongly stick around and block a later retry when
            // the user actually expands the topic in the tree.
            if Task.isCancelled { return }
            if model.subscriptions[topic.name] == nil {
                do {
                    let infos = try await grpc.listSubscriptions(topicName: topic.name)
                    model.subscriptions[topic.name] = .loaded(infos.map {
                        SubscriptionItem(topicName: topic.name, name: $0.name,
                                         activeMessageCount: $0.activeMessageCount,
                                         deadLetterCount: $0.deadLetterCount)
                    })
                } catch {
                    if isCancellationError(error) { return }
                    model.subscriptions[topic.name] = .failed(error.localizedDescription)
                    continue
                }
            }
            guard case .loaded(let subs) = model.subscriptions[topic.name] else { continue }
            for sub in subs {
                if Task.isCancelled { return }
                let key = "\(sub.topicName)/\(sub.name)"
                guard model.rules[key] == nil else { continue }
                do {
                    let ruleInfos = try await grpc.listRules(topicName: sub.topicName,
                                                              subscriptionName: sub.name)
                    model.rules[key] = .loaded(ruleInfos.map {
                        RuleItem(name: $0.name, filter: $0.filter)
                    })
                } catch {
                    if isCancellationError(error) { return }
                    model.rules[key] = .failed(error.localizedDescription)
                }
            }
        }
        model.hasLoadedAllForSearch = true
        model.hasLoadedAllSubscriptionsForFilters = true
    }

    private func ensureSubscriptionsLoadedForFilters() async {
        guard hasCountFilter, !model.hasLoadedAllSubscriptionsForFilters else { return }
        for topic in model.topics {
            if Task.isCancelled { return }
            guard model.subscriptions[topic.name] == nil else { continue }
            do {
                let infos = try await grpc.listSubscriptions(topicName: topic.name)
                model.subscriptions[topic.name] = .loaded(infos.map {
                    SubscriptionItem(topicName: topic.name, name: $0.name,
                                     activeMessageCount: $0.activeMessageCount,
                                     deadLetterCount: $0.deadLetterCount)
                })
            } catch {
                if isCancellationError(error) { return }
                model.subscriptions[topic.name] = .failed(error.localizedDescription)
            }
        }
        model.hasLoadedAllSubscriptionsForFilters = true
    }

    private func clearFilters() {
        searchText = ""
        debouncedSearchText = ""
        filterHasMessages = false
        filterHasDeadletters = false
    }

    /// Expands the disclosure groups above `sel` so it becomes visible in
    /// the normal hierarchical tree once search is dismissed.
    private func revealInSidebar(_ sel: SidebarSelection) {
        namespaceExpanded = true
        switch sel {
        case .queue:
            queuesExpanded = true
        case .topic(let t):
            topicsExpanded = true
            model.expandedTopics.insert(t.name)
        case .subscription(let s), .rulesGroup(let s):
            topicsExpanded = true
            model.expandedTopics.insert(s.topicName)
            model.expandedSubscriptions.insert("\(s.topicName)/\(s.name)")
        case .rule(_, let s):
            topicsExpanded = true
            model.expandedTopics.insert(s.topicName)
            let key = "\(s.topicName)/\(s.name)"
            model.expandedSubscriptions.insert(key)
            model.expandedRuleGroups.insert(key)
        }
    }

    // MARK: - Expand/Collapse All

    private func expandAllQueues() {
        queuesExpanded = true
    }

    private func collapseAllQueues() {
        queuesExpanded = false
    }

    /// Expands the Topics group along with every topic, subscription, and
    /// rule group beneath it, fetching any data that hasn't been loaded yet.
    private func expandAllTopics() async {
        topicsExpanded = true
        for topic in model.topics {
            model.expandedTopics.insert(topic.name)

            if model.subscriptions[topic.name] == nil {
                model.subscriptions[topic.name] = .loading
                do {
                    let infos = try await grpc.listSubscriptions(topicName: topic.name)
                    model.subscriptions[topic.name] = .loaded(infos.map {
                        SubscriptionItem(topicName: topic.name, name: $0.name,
                                         activeMessageCount: $0.activeMessageCount,
                                         deadLetterCount: $0.deadLetterCount)
                    })
                } catch {
                    model.subscriptions[topic.name] = .failed(error.localizedDescription)
                    continue
                }
            }

            guard case .loaded(let subs) = model.subscriptions[topic.name] else { continue }
            for sub in subs {
                let key = "\(sub.topicName)/\(sub.name)"
                model.expandedSubscriptions.insert(key)
                model.expandedRuleGroups.insert(key)

                if model.rules[key] == nil {
                    model.rules[key] = .loading
                    do {
                        let ruleInfos = try await grpc.listRules(topicName: sub.topicName,
                                                                  subscriptionName: sub.name)
                        model.rules[key] = .loaded(ruleInfos.map {
                            RuleItem(name: $0.name, filter: $0.filter)
                        })
                    } catch {
                        model.rules[key] = .failed(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func collapseAllTopics() {
        topicsExpanded = false
        model.expandedTopics = []
        model.expandedSubscriptions = []
        model.expandedRuleGroups = []
    }
}

// MARK: - TopicRow

@available(macOS 15.0, *)
private struct TopicRow: View {
    let topic: TopicItem
    let model: SidebarModel
    let grpc: GRPCManager
    var subscriptionFilter: ((SubscriptionItem) -> Bool)? = nil

    @Environment(ActivityLogStore.self) var activityLog

    private var isExpandedBinding: Binding<Bool> {
        Binding(
            get: { model.expandedTopics.contains(topic.name) },
            set: { expanded in
                if expanded { model.expandedTopics.insert(topic.name) }
                else { model.expandedTopics.remove(topic.name) }
            }
        )
    }

    private var isExpanded: Bool { model.expandedTopics.contains(topic.name) }

    var body: some View {
        DisclosureGroup(isExpanded: isExpandedBinding) {
            switch model.subscriptions[topic.name] {
            case .none, .loading:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Loading subscriptions…").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.leading, 8)

            case .failed(let msg):
                VStack(alignment: .leading, spacing: 4) {
                    Label(msg, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                    Button("Retry") { Task { await loadSubscriptions() } }
                        .font(.caption)
                }
                .padding(.leading, 8)

            case .loaded(let subs):
                let visibleSubs = subscriptionFilter.map { subs.filter($0) } ?? subs
                if visibleSubs.isEmpty {
                    Text("No subscriptions").font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 8)
                } else {
                    ForEach(visibleSubs) { sub in
                        SubscriptionRow(sub: sub, model: model, grpc: grpc)
                            .padding(.leading, 8)
                    }
                }
            }
        } label: {
            HStack {
                Label(topic.name, systemImage: "bubble.left.and.bubble.right")
                    .foregroundStyle(topic.status == "Disabled" ? .secondary : .primary)
                if topic.status == "Disabled" {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .tag(SidebarSelection.topic(topic))
            .id(SidebarSelection.topic(topic))
            .contextMenu {
                    Button("Send Message") {
                        model.sendMessageTarget  = .topic(topic)
                        model.showSendMessageSheet = true
                    }
                    .disabled(!grpc.capabilityMap.purge)
                    Divider()
                    Button("Create Subscription") {
                        model.createSubscriptionTopic = topic
                        model.showCreateSubscriptionSheet = true
                    }
                    .disabled(!grpc.capabilityMap.createResources)
                    Divider()
                    if topic.status == "Disabled" {
                        Button("Enable Topic") {
                            model.disableTopicTarget = topic
                            Task { await performEnableTopic() }
                        }
                        .disabled(!grpc.capabilityMap.createResources)
                    } else {
                        Button("Disable Topic") {
                            model.disableTopicTarget = topic
                            model.showDisableTopicConfirm = true
                        }
                        .disabled(!grpc.capabilityMap.createResources)
                    }
                    Divider()
                    Button("Delete Topic", role: .destructive) {
                        model.deleteTopicTarget = topic
                        model.showDeleteTopicConfirm = true
                    }
                    .disabled(!grpc.capabilityMap.createResources)
                }
        }
        .onChange(of: isExpanded) { _, expanded in
            if expanded, model.subscriptions[topic.name] == nil {
                Task { await loadSubscriptions() }
            }
        }
        .onChange(of: model.subscriptions[topic.name]) { _, newValue in
            if newValue == nil, isExpanded {
                Task { await loadSubscriptions() }
            }
        }
    }

    private func loadSubscriptions() async {
        model.subscriptions[topic.name] = .loading
        do {
            let infos = try await grpc.listSubscriptions(topicName: topic.name)
            let subs = infos.map {
                SubscriptionItem(topicName: topic.name, name: $0.name,
                                 activeMessageCount: $0.activeMessageCount,
                                 deadLetterCount: $0.deadLetterCount)
            }
            model.subscriptions[topic.name] = .loaded(subs)
        } catch {
            model.subscriptions[topic.name] = .failed(error.localizedDescription)
        }
    }

    private func performEnableTopic() async {
        model.isSettingTopicStatus = true
        defer { model.isSettingTopicStatus = false }
        do {
            try await grpc.setTopicStatus(name: topic.name, status: "Active")
            if let idx = model.topics.firstIndex(where: { $0.id == topic.id }) {
                model.topics[idx] = TopicItem(name: topic.name, status: "Active")
            }
            activityLog.log(action: .setTopicStatus, messageId: topic.name,
                            result: .success("Topic \"\(topic.name)\" enabled"))
        } catch {
            activityLog.log(action: .setTopicStatus, messageId: topic.name,
                            result: .failure(error.localizedDescription),
                            hint: "Check that you have Contributor role on the namespace.")
        }
    }
}

// MARK: - SubscriptionRow

@available(macOS 15.0, *)
private struct SubscriptionRow: View {
    let sub: SubscriptionItem
    let model: SidebarModel
    let grpc: GRPCManager

    private var key: String { "\(sub.topicName)/\(sub.name)" }
    private var isExpandedBinding: Binding<Bool> {
        Binding(
            get: { model.expandedSubscriptions.contains(key) },
            set: { expanded in
                if expanded { model.expandedSubscriptions.insert(key) }
                else { model.expandedSubscriptions.remove(key) }
            }
        )
    }

    var body: some View {
        DisclosureGroup(isExpanded: isExpandedBinding) {
            RulesGroupRow(sub: sub, model: model, grpc: grpc)
        } label: {
            subLabel
        }
    }

    @ViewBuilder private var subLabel: some View {
        let hasData = grpc.rbacAccessLevel.hasDataAccess
        HStack {
            Label(sub.name, systemImage: "tray.2")
            Spacer()
            MessageCountBadge(
                active: sub.activeMessageCount,
                deadLetter: sub.deadLetterCount)
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .tag(SidebarSelection.subscription(sub))
        .id(SidebarSelection.subscription(sub))
        .contextMenu {
            Button("Receive Messages") {
                model.contextTarget    = .subscription(sub)
                model.receiveIsDLQ     = false
                model.showReceiveSheet = true
            }
            .disabled(!hasData)
            Button("Receive Deadletter Messages") {
                model.contextTarget    = .subscription(sub)
                model.receiveIsDLQ     = true
                model.showReceiveSheet = true
            }
            .disabled(!hasData)
            Divider()
            Button("Purge Messages", role: .destructive) {
                model.contextTarget  = .subscription(sub)
                model.purgeIsDLQ     = false
                model.showPurgeAlert = true
            }
            .disabled(!hasData)
            Button("Purge Deadletter Messages", role: .destructive) {
                model.contextTarget  = .subscription(sub)
                model.purgeIsDLQ     = true
                model.showPurgeAlert = true
            }
            .disabled(!hasData)
            Divider()
            Button("Delete Subscription", role: .destructive) {
                model.deleteSubscriptionTarget  = sub
                model.showDeleteSubscriptionConfirm = true
            }
            .disabled(!grpc.capabilityMap.createResources)
            if !hasData {
                Divider()
                Text("Message operations require the Azure Service Bus Data Owner role.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - RulesGroupRow

@available(macOS 15.0, *)
private struct RulesGroupRow: View {
    let sub: SubscriptionItem
    let model: SidebarModel
    let grpc: GRPCManager

    @State private var fetchTask: Task<Void, Never>? = nil

    private var ruleKey: String { "\(sub.topicName)/\(sub.name)" }

    private var isExpanded: Bool { model.expandedRuleGroups.contains(ruleKey) }
    private var isExpandedBinding: Binding<Bool> {
        Binding(
            get: { model.expandedRuleGroups.contains(ruleKey) },
            set: { expanded in
                if expanded { model.expandedRuleGroups.insert(ruleKey) }
                else { model.expandedRuleGroups.remove(ruleKey) }
            }
        )
    }

    private var canManage: Bool { grpc.capabilityMap.manageFilters }
    private var isLoading: Bool {
        if case .loading = model.rules[ruleKey] { return true }
        return false
    }

    var body: some View {
        DisclosureGroup(isExpanded: isExpandedBinding) {
            rulesContent
        } label: {
            Label("Rules", systemImage: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
                .tag(SidebarSelection.rulesGroup(sub))
                .id(SidebarSelection.rulesGroup(sub))
                .accessibilityLabel(accessibilityLabel)
                .contextMenu {
                    Button("Add New Rule") {
                        model.addRuleTarget  = sub
                        model.addRuleName    = ""
                        model.addRuleFilter  = ""
                        model.addRuleError   = nil
                        model.showAddRuleSheet = true
                    }
                    .disabled(isLoading || !canManage)
                    Button("Refresh Rules") { refresh() }
                        .disabled(isLoading)
                }
        }
        .onAppear {
            if isExpanded, fetchTask == nil {
                if model.rules[ruleKey] == nil { startFetch() }
                else if case .loading = model.rules[ruleKey] { startFetch() }
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if expanded {
                if model.rules[ruleKey] == nil { startFetch() }
                else if case .loading = model.rules[ruleKey], fetchTask == nil { startFetch() }
            } else {
                fetchTask?.cancel()
                fetchTask = nil
            }
        }
        // Re-fetch when cache is externally invalidated while expanded
        .onChange(of: model.rules[ruleKey]) { _, newState in
            if isExpanded, newState == nil { startFetch() }
        }
    }

    @ViewBuilder private var rulesContent: some View {
        switch model.rules[ruleKey] {
        case .none, .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading rules")
                Text("Loading…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)

        case .failed(let msg):
            HStack {
                Label(msg, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                Spacer()
                Button("Retry") { startFetch() }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Failed to load rules. \(msg)")
            .accessibilityHint("Activate Retry button to try again")

        case .loaded(let rules):
            if rules.isEmpty {
                Text("No rules")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rules) { rule in
                    SidebarRuleRow(rule: rule, subscription: sub, model: model, grpc: grpc)
                }
            }
        }
    }

    private var accessibilityLabel: String {
        switch model.rules[ruleKey] {
        case .none:              return "Rules"
        case .loading:           return "Rules, loading"
        case .failed:            return "Rules, failed to load"
        case .loaded(let list):  return "Rules, \(list.count) \(list.count == 1 ? "item" : "items")"
        }
    }

    private func startFetch() {
        fetchTask?.cancel()
        model.rules[ruleKey] = .loading
        fetchTask = Task {
            do {
                let infos = try await grpc.listRules(topicName: sub.topicName,
                                                     subscriptionName: sub.name)
                guard !Task.isCancelled else { return }
                model.rules[ruleKey] = .loaded(infos.map {
                    RuleItem(name: $0.name, filter: $0.filter)
                })
            } catch {
                guard !Task.isCancelled else { return }
                model.rules[ruleKey] = .failed(error.localizedDescription)
            }
        }
    }

    private func refresh() {
        fetchTask?.cancel()
        fetchTask = nil
        if isExpanded {
            startFetch()
        } else {
            model.rules[ruleKey] = nil
        }
    }
}

// MARK: - SidebarRuleRow

@available(macOS 15.0, *)
private struct SidebarRuleRow: View {
    let rule: RuleItem
    let subscription: SubscriptionItem
    let model: SidebarModel
    let grpc: GRPCManager

    private var canManage: Bool { grpc.capabilityMap.manageFilters }

    /// Strip "SQL: " prefix to expose raw expression for editing.
    private var rawFilter: String {
        rule.filter.hasPrefix("SQL: ") ? String(rule.filter.dropFirst(5)) : rule.filter
    }

    var body: some View {
        Label(rule.name, systemImage: "line.3.horizontal.decrease.circle")
            .font(.subheadline)
            .frame(height: 22)
            .tag(SidebarSelection.rule(rule, subscription))
            .id(SidebarSelection.rule(rule, subscription))
            .contextMenu {
                Button("Edit Filter") {
                    model.ruleOpTarget    = (rule, subscription)
                    model.editRuleFilter  = rawFilter
                    model.editRuleError   = nil
                    model.showEditRuleSheet = true
                }
                .disabled(!canManage)
                Divider()
                Button("Delete Rule", role: .destructive) {
                    model.ruleOpTarget          = (rule, subscription)
                    model.showDeleteRuleConfirm = true
                }
                .disabled(!canManage)
            }
    }
}

// MARK: - Edit Rule Sheet (sidebar)

@available(macOS 15.0, *)
private struct EditRuleSidebarSheet: View {
    let ruleName: String
    @Binding var filter: String
    @Binding var errorMessage: String?
    @Binding var isSaving: Bool
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var isValid: Bool {
        !filter.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Filter: \(ruleName)")
                .font(.headline)

            Divider()

            Form {
                LabeledContent("SQL Filter") {
                    TextField("e.g. Priority = 'High'", text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
            }
            .formStyle(.grouped)

            if let error = errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.escape)
                Button("Save") { onSave() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return)
                    .disabled(!isValid || isSaving)
            }
        }
        .padding()
        .frame(width: 380)
    }
}

// MARK: - Add Rule Sheet (sidebar)

@available(macOS 15.0, *)
private struct AddRuleSidebarSheet: View {
    let subscriptionPath: String
    @Binding var ruleName: String
    @Binding var filter: String
    @Binding var errorMessage: String?
    @Binding var isSaving: Bool
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var isValid: Bool {
        !ruleName.trimmingCharacters(in: .whitespaces).isEmpty &&
        !filter.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Rule — \(subscriptionPath)")
                .font(.headline)

            Divider()

            Form {
                LabeledContent("Rule Name") {
                    TextField("e.g. HighPriority", text: $ruleName)
                        .textFieldStyle(.roundedBorder)
                }
                LabeledContent("SQL Filter") {
                    TextField("e.g. Priority = 'High'", text: $filter)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
            }
            .formStyle(.grouped)

            if let error = errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.escape)
                Button("Add Rule") { onSave() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return)
                    .disabled(!isValid || isSaving)
            }
        }
        .padding()
        .frame(width: 420)
    }
}

// MARK: - Preview

@available(macOS 15.0, *)
#Preview("Sidebar – Empty") {
    @Previewable @State var selection: SidebarSelection? = nil

    NavigationSplitView {
        SidebarView(selection: $selection)
            .environment(GRPCManager())
            .environment(EntityActionStore())
    } detail: {
        Text("No selection").foregroundStyle(.secondary)
    }
    .frame(width: 700, height: 500)
}
