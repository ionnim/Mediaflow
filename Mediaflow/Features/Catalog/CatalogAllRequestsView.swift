import SwiftUI

struct CatalogAllRequestsView: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Bindable var viewModel: CatalogViewModel
    @State private var selectedMedia: SeerrMedia?
    @State private var requestPendingDecline: SeerrRequest?
    @State private var requestPendingDelete: SeerrRequest?
    @State private var requestBeingEdited: SeerrRequest?
    @State private var toastMessage: String?

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    #if os(iOS)
    @Environment(\.usesMobileSettingsAppearance) private var usesMobileSettingsAppearance
    #endif
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }

    var body: some View {
        if viewModel.requestAccess == .init(appState.activeSeerrUser) {
            requestPage
        }
    }

    private var requestPage: some View {
        page
        .catalogCover(item: $selectedMedia) { media in
            CatalogDetailView(media: media)
        }
        .overlay(alignment: .bottom) {
            if let msg = toastMessage {
                Text(msg)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 32)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        .alert(
            "catalog.allRequests.confirm.decline.title",
            isPresented: declineAlertBinding,
            presenting: requestPendingDecline
        ) { request in
            Button("common.cancel", role: .cancel) {}
            Button("catalog.allRequests.action.decline", role: .destructive) {
                Task { await viewModel.declineRequest(request) }
            }
        } message: { request in
            Text(String(
                format: String(
                    localized: "catalog.allRequests.confirm.decline.message",
                    defaultValue: "%@ will be declined. Can still be deleted later."
                ),
                viewModel.title(for: request) ?? QueueText.mediaLabel(request.type)
            ))
        }
        .alert(
            "catalog.allRequests.confirm.delete.title",
            isPresented: deleteAlertBinding,
            presenting: requestPendingDelete
        ) { request in
            Button("common.cancel", role: .cancel) {}
            Button("catalog.allRequests.action.delete", role: .destructive) {
                Task { await viewModel.deleteRequest(request) }
            }
        } message: { request in
            Text(String(
                format: String(
                    localized: "catalog.allRequests.confirm.delete.message",
                    defaultValue: "%@ will be removed from Jellyseerr. The file stays untouched if already downloaded."
                ),
                viewModel.title(for: request) ?? QueueText.mediaLabel(request.type)
            ))
        }
        .menuPresentation(item: $requestBeingEdited, panel: .plain) { request in
            SeerrRequestEditSheet(request: request, viewModel: viewModel)
        }
        .onChange(of: viewModel.lastAdminRequestOutcome) { _, outcome in
            guard let outcome else { return }
            toastMessage = toastText(for: outcome)
            viewModel.lastAdminRequestOutcome = nil
            Task {
                try? await Task.sleep(for: .seconds(3))
                if toastMessage == toastText(for: outcome) { toastMessage = nil }
            }
        }
    }

    @ViewBuilder
    private var page: some View {
        #if os(iOS)
        if usesMobileSettingsAppearance {
            MobileSettingsForm(title: "catalog.tab.allRequests") {
                Section { filterChips.mobileSettingsRow() }
                Section {
                    if viewModel.isLoadingAllRequests && viewModel.allRequests.isEmpty {
                        MobileLoadingRows().mobileSettingsRow()
                    } else if viewModel.allRequests.isEmpty, let error = viewModel.allRequestsError {
                        errorState(message: error).mobileSettingsRow()
                    } else if viewModel.allRequests.isEmpty {
                        emptyState.mobileSettingsRow()
                    } else {
                        ForEach(Array(viewModel.allRequests.enumerated()), id: \.element.id) { index, request in
                            requestRow(request, at: index).mobileSettingsRow()
                        }
                        if viewModel.isLoadingMoreAllRequests {
                            ProgressView().frame(maxWidth: .infinity).mobileSettingsRow()
                        }
                    }
                }
            }
        } else {
            catalogPage
        }
        #else
        catalogPage
        #endif
    }

    private var catalogPage: some View {
        #if os(iOS) || os(tvOS)
        MobileBrowsePage(title: Text("catalog.tab.allRequests")) {
            VStack(alignment: .leading, spacing: metrics.rowVerticalPadding) {
                filterChips
                queueContent
            }
            .padding(.horizontal, metrics.rowInset)
        }
        #else
        VStack(spacing: 0) {
            filterChips
                .padding(.leading, leadingInset)
                .padding(.trailing, metrics.rowInset)
                .padding(.vertical, metrics.rowVerticalPadding)

            ScrollView {
                queueContent
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
                    .padding(.bottom, metrics.rowVerticalPadding)
            }
        }
        #endif
    }

    // MARK: - Filter chips

    private var filterChips: some View {
        FlowLayout(spacing: 8, balanced: true) {
            ForEach(SeerrRequestFilter.allCases) { filter in
                filterButton(filter)
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func filterButton(_ filter: SeerrRequestFilter) -> some View {
        let isSelected = viewModel.allRequestsFilter == filter
        let glass = isSelected ? Glass.regular.tint(Color.primary.opacity(0.24)) : .regular
        #if os(tvOS)
        let minHeight: CGFloat = 54
        let padding: CGFloat = 18
        #else
        let minHeight: CGFloat = 44
        let padding: CGFloat = 11
        #endif
        return Button {
            Task { await viewModel.setAllRequestsFilter(filter) }
        } label: {
            HStack(spacing: 6) {
                Text(filterTitle(filter))
                if hSizeClass != .compact, let count = viewModel.allRequestsCounts[filter] {
                    Text(count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, padding)
            .frame(minWidth: minHeight, minHeight: minHeight)
            #if os(tvOS)
            .glassEffect(glass, in: .capsule)
            #else
            .glassEffect(glass.interactive(), in: .capsule)
            #endif
        }
        #if os(iOS) || os(tvOS)
        .libraryToolbarButtonStyle()
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("catalog.allRequests.filter.\(filter.rawValue)")
    }

    private func filterTitle(_ filter: SeerrRequestFilter) -> LocalizedStringKey {
        switch filter {
        case .pending:  "catalog.allRequests.filter.pending"
        case .approved: "catalog.allRequests.filter.approved"
        case .declined: "catalog.allRequests.filter.declined"
        case .all:      "catalog.allRequests.filter.all"
        }
    }

    // MARK: - List body

    @ViewBuilder
    private var queueContent: some View {
        if viewModel.isLoadingAllRequests && viewModel.allRequests.isEmpty {
            #if os(iOS) || os(tvOS)
            MobileLoadingRows()
                .padding(.top, metrics.rowVerticalPadding)
            #else
            ProgressView().frame(maxWidth: .infinity, minHeight: 160)
            #endif
        } else if viewModel.allRequests.isEmpty, let error = viewModel.allRequestsError {
            errorState(message: error)
        } else if viewModel.allRequests.isEmpty {
            emptyState
        } else {
            LazyVStack(spacing: metrics.rowVerticalPadding) {
                ForEach(Array(viewModel.allRequests.enumerated()), id: \.element.id) { index, request in
                    requestRow(request, at: index)
                }

                if viewModel.isLoadingMoreAllRequests {
                    ProgressView().padding(.vertical, metrics.rowVerticalPadding)
                }
            }
        }
    }

    private func requestRow(_ request: SeerrRequest, at index: Int) -> some View {
        let poster = viewModel.posterURL(for: request, using: dependencies.seerrImageURLs)
        let title = viewModel.title(for: request)
        let year = viewModel.year(for: request)
        return Group {
            if viewModel.requestAccess == .administrator {
                SeerrRequestAdminRow(
                    request: request, title: title, year: year, posterURL: poster,
                    onApprove: { Task { await viewModel.approveRequest(request) } },
                    onEdit:    { requestBeingEdited = request },
                    onDecline: { requestPendingDecline = request },
                    onDelete:  { requestPendingDelete = request }
                )
            } else {
                SeerrRequestRow(request: request, title: title, year: year, posterURL: poster, delivery: viewModel.delivery(for: request)) {
                    selectedMedia = request.catalogMedia
                }
            }
        }
        .onAppear {
            if index >= viewModel.allRequests.count - 5 {
                Task { await viewModel.loadMoreAllRequests() }
            }
        }
    }

    private func errorState(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)
            Button {
                Task { await viewModel.loadAllRequests() }
            } label: {
                Label("home.retry", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .tint(.primary)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "tray")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(emptyKey)
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }

    private var emptyKey: LocalizedStringKey {
        switch viewModel.allRequestsFilter {
        case .pending:  "catalog.allRequests.empty.pending"
        case .approved: "catalog.allRequests.empty.approved"
        case .declined: "catalog.allRequests.empty.declined"
        case .all:      "catalog.allRequests.empty.all"
        }
    }

    // MARK: - Toast text + alert bindings

    private func toastText(for outcome: CatalogViewModel.AdminRequestOutcome) -> String {
        switch outcome {
        case .approved:
            return String(localized: "catalog.allRequests.toast.approved", defaultValue: "Request approved")
        case .declined:
            return String(localized: "catalog.allRequests.toast.declined", defaultValue: "Request declined")
        case .deleted:
            return String(localized: "catalog.allRequests.toast.deleted", defaultValue: "Request deleted")
        case .updated:
            return String(localized: "catalog.allRequests.toast.updated", defaultValue: "Request updated")
        case .permissionDenied:
            return String(localized: "catalog.allRequests.toast.permissionDenied", defaultValue: "Server denied the action")
        case .failed(let message):
            return message
        }
    }

    private var declineAlertBinding: Binding<Bool> {
        Binding(
            get: { requestPendingDecline != nil },
            set: { if !$0 { requestPendingDecline = nil } }
        )
    }

    private var deleteAlertBinding: Binding<Bool> {
        Binding(
            get: { requestPendingDelete != nil },
            set: { if !$0 { requestPendingDelete = nil } }
        )
    }
}
