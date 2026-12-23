//
//  PreferencesPresentationTests.swift
//  MeetingBarTests
//

import Defaults
import XCTest

@testable import MeetingBar

final class PreferencesPresentationTests: XCTestCase {
    func testCalendarSourcesExplainDistinctDataSourcesAndAccountScopes() {
        XCTAssertEqual(
            CalendarSourcePresentation.all.map(\.provider),
            [.macOSEventKit, .googleCalendar]
        )

        let macOSSource = CalendarSourcePresentation.make(for: .macOSEventKit)
        XCTAssertEqual(macOSSource.titleKey, "onboarding_apple_calendar_title")
        XCTAssertEqual(
            macOSSource.dataSourceKey,
            "access_screen_provider_macos_data_source"
        )
        XCTAssertEqual(
            macOSSource.accountScopeKey,
            "access_screen_provider_macos_number_of_accounts"
        )

        let googleSource = CalendarSourcePresentation.make(for: .googleCalendar)
        XCTAssertEqual(googleSource.titleKey, "onboarding_google_calendar_title")
        XCTAssertEqual(
            googleSource.dataSourceKey,
            "access_screen_provider_gcalendar_data_source"
        )
        XCTAssertEqual(
            googleSource.accountScopeKey,
            "access_screen_provider_gcalendar_number_of_accounts"
        )
    }

    func testPreferencesTabsExposeCoreProductConceptsInOrder() {
        XCTAssertEqual(
            PreferencesTab.allCases,
            [
                .general,
                .calendars,
                .meetingOpening,
                .menuBar,
                .notifications,
                .advanced
            ]
        )
        XCTAssertEqual(
            PreferencesTab.allCases.map(\.titleKey),
            [
                "preferences_tab_general",
                "preferences_tab_calendars",
                "preferences_tab_meeting_opening",
                "preferences_tab_menu_bar",
                "preferences_tab_notifications",
                "preferences_tab_advanced"
            ]
        )
        XCTAssertEqual(
            PreferencesTab.allCases.map(\.systemImage),
            [
                "gearshape",
                "calendar",
                "arrow.up.right.square",
                "menubar.rectangle",
                "bell",
                "slider.horizontal.3"
            ]
        )
    }

    func testPreferencesDefaultSelectionIsGeneral() {
        XCTAssertEqual(PreferencesTab.defaultSelection, .general)
    }

    func testPreferencesSidebarGroupsAllTabsInProductOrder() {
        XCTAssertEqual(
            PreferencesSidebarSection.allCases.map(\.titleKey),
            [
                "preferences_sidebar_setup",
                "preferences_sidebar_experience",
                "preferences_sidebar_advanced"
            ]
        )
        XCTAssertEqual(
            PreferencesSidebarSection.allCases.flatMap(\.tabs),
            PreferencesTab.allCases
        )
        XCTAssertEqual(
            PreferencesSidebarSection.allCases.map(\.tabs),
            [
                [.general, .calendars, .meetingOpening],
                [.menuBar, .notifications],
                [.advanced]
            ]
        )
    }

    func testStatusBarTimeOptionsIncludeHide() {
        XCTAssertEqual(
            PreferencesStatusBarTimeOption.allCases.map(\.format),
            [.show, .show_under_title, .hide]
        )
        XCTAssertEqual(
            PreferencesStatusBarTimeOption.allCases.map(\.titleKey),
            [
                "preferences_appearance_status_bar_time_show_value",
                "preferences_appearance_status_bar_time_show_under_title_value",
                "preferences_appearance_status_bar_time_hide_value"
            ]
        )
    }

    func testConnectedProviderPresentationUsesAppStateCounts() {
        let refreshedAt = Date(timeIntervalSince1970: 1_700_000_000)
        var state = AppState()
        state.activeProvider = .googleCalendar
        state.calendars = [
            makeFakeCalendar(id: "work"),
            makeFakeCalendar(id: "personal")
        ]
        state.selectedCalendarIDs = ["work"]
        state.providerHealth = ProviderHealth.success(attempted: refreshedAt)

        let presentation = PreferencesCalendarPresentation.make(from: state)

        XCTAssertEqual(presentation.connectionState, .connected)
        XCTAssertEqual(presentation.statusTone, .success)
        XCTAssertEqual(presentation.statusTextKey, "preferences_status_state_ok")
        XCTAssertEqual(presentation.providerTitleKey, "onboarding_google_calendar_title")
        XCTAssertEqual(
            presentation.providerDataSourceKey,
            "access_screen_provider_gcalendar_data_source"
        )
        XCTAssertEqual(
            presentation.providerAccountScopeKey,
            "access_screen_provider_gcalendar_number_of_accounts"
        )
        XCTAssertEqual(presentation.selectedCalendarCount, 1)
        XCTAssertEqual(presentation.availableCalendarCount, 2)
        XCTAssertFalse(presentation.canReconnect)
    }

    func testGoogleAuthRequiredPresentationOffersReconnect() {
        var state = AppState()
        state.activeProvider = .googleCalendar
        state.calendars = [makeFakeCalendar(id: "cached")]
        state.providerHealth = ProviderHealth(
            lastErrorDescription: "Sign in again",
            isStale: true,
            authRequired: true
        )

        let presentation = PreferencesCalendarPresentation.make(from: state)

        XCTAssertEqual(presentation.connectionState, .authRequired)
        XCTAssertEqual(presentation.statusTone, .error)
        XCTAssertTrue(presentation.canReconnect)
        XCTAssertFalse(presentation.canOpenCalendarSettings)
        XCTAssertEqual(
            presentation.emptyStateTextKey,
            "onboarding_calendar_selection_reconnect"
        )
    }

    func testInitialEventKitFailureIsPresentedAsPermissionRequired() {
        var state = AppState()
        state.activeProvider = .macOSEventKit
        state.calendars = [makeFakeCalendar(id: "cached")]
        state.providerHealth = ProviderHealth(
            lastAttemptedRefresh: Date(timeIntervalSince1970: 1_700_000_000),
            lastErrorDescription: "Access denied",
            isStale: true,
            calendarPermissionRequired: true
        )

        let presentation = PreferencesCalendarPresentation.make(from: state)

        XCTAssertEqual(presentation.connectionState, .permissionRequired)
        XCTAssertEqual(
            presentation.statusTextKey,
            "preferences_status_state_permission_required"
        )
        XCTAssertTrue(presentation.canOpenCalendarSettings)
        XCTAssertFalse(presentation.canReconnect)
    }

    func testEventKitPermissionFailureAfterSuccessfulRefreshIsExplicit() {
        var state = AppState()
        state.activeProvider = .macOSEventKit
        state.providerHealth = ProviderHealth(
            lastSuccessfulRefresh: Date(timeIntervalSince1970: 1_700_000_000),
            lastErrorDescription: "Calendar access denied",
            isStale: true,
            calendarPermissionRequired: true
        )

        let presentation = PreferencesCalendarPresentation.make(from: state)
        XCTAssertEqual(presentation.connectionState, .permissionRequired)
        XCTAssertTrue(presentation.canOpenCalendarSettings)
        XCTAssertFalse(presentation.canReconnect)
    }

    func testUnrelatedEventKitFailureDoesNotClaimMissingPermission() {
        var state = AppState()
        state.activeProvider = .macOSEventKit
        state.providerHealth = ProviderHealth(
            lastErrorDescription: "EventKit refresh failed",
            isStale: true
        )

        let presentation = PreferencesCalendarPresentation.make(from: state)
        XCTAssertEqual(presentation.connectionState, .stale)
        XCTAssertFalse(presentation.canOpenCalendarSettings)
    }

    func testFailedRefreshWithCachedDataIsPresentedAsStale() {
        let refreshedAt = Date(timeIntervalSince1970: 1_700_000_000)
        var state = AppState()
        state.activeProvider = .googleCalendar
        state.providerHealth = ProviderHealth(
            lastSuccessfulRefresh: refreshedAt,
            lastAttemptedRefresh: refreshedAt.addingTimeInterval(60),
            lastErrorDescription: "Network unavailable",
            isStale: true
        )

        let presentation = PreferencesCalendarPresentation.make(from: state)

        XCTAssertEqual(presentation.connectionState, .stale)
        XCTAssertEqual(presentation.statusTone, .warning)
        XCTAssertEqual(presentation.statusTextKey, "preferences_status_state_stale")
    }

    func testProviderPickerRequestsOnlyTransactionalProviderChanges() {
        XCTAssertFalse(
            ProviderPickerSelectionPolicy.shouldRequestChange(
                selectedProvider: .macOSEventKit,
                activeProvider: .macOSEventKit,
                providerChangeInProgress: false
            )
        )
        XCTAssertFalse(
            ProviderPickerSelectionPolicy.shouldRequestChange(
                selectedProvider: .googleCalendar,
                activeProvider: .macOSEventKit,
                providerChangeInProgress: true
            )
        )
        XCTAssertTrue(
            ProviderPickerSelectionPolicy.shouldRequestChange(
                selectedProvider: .googleCalendar,
                activeProvider: .macOSEventKit,
                providerChangeInProgress: false
            )
        )
    }

    func testProviderPickerRollsBackToActiveProviderAfterFailedChange() {
        XCTAssertEqual(
            ProviderPickerSelectionPolicy.synchronizedSelection(
                currentSelection: .googleCalendar,
                activeProvider: .macOSEventKit,
                providerChangeInProgress: true
            ),
            .googleCalendar
        )
        XCTAssertEqual(
            ProviderPickerSelectionPolicy.synchronizedSelection(
                currentSelection: .googleCalendar,
                activeProvider: .macOSEventKit,
                providerChangeInProgress: false
            ),
            .macOSEventKit
        )
    }

    func testBrowserPickerAlwaysIncludesStoredSelection() {
        let safari = Browser(
            name: "Safari",
            path: "/Applications/Safari.app"
        )
        let removedCustomBrowser = Browser(
            name: "Work Chrome",
            path: "/Applications/Google Chrome.app"
        )

        let options = BrowserPickerOptions.make(
            configured: [safari],
            selected: removedCustomBrowser
        )

        XCTAssertEqual(options.first, systemDefaultBrowser)
        XCTAssertTrue(options.contains(safari))
        XCTAssertTrue(options.contains(removedCustomBrowser))
    }

    func testBrowserPickerDoesNotDuplicateSystemOrConfiguredBrowser() {
        let safari = Browser(
            name: "Safari",
            path: "/Applications/Safari.app"
        )

        XCTAssertEqual(
            BrowserPickerOptions.make(
                configured: [systemDefaultBrowser, safari, safari],
                selected: safari
            ),
            [systemDefaultBrowser, safari]
        )
    }

    func testSystemDefaultBrowserSelectionReplacesLegacyPlaceholder() {
        let legacyDefault = Browser(
            name: "Default Browser", path: "", arguments: "", deletable: false)

        let selected = SystemDefaultBrowserSelection.normalized(legacyDefault)

        XCTAssertEqual(selected, systemDefaultBrowser)
        XCTAssertEqual(
            BrowserPickerOptions.make(configured: [], selected: selected),
            [systemDefaultBrowser]
        )
    }

    func testSystemDefaultBrowserSelectionKeepsCustomBrowser() {
        let safari = Browser(
            name: "Safari",
            path: "/Applications/Safari.app"
        )

        XCTAssertEqual(SystemDefaultBrowserSelection.normalized(safari), safari)
    }

    func testSystemDefaultBrowserOptionsSkipEmptyPathAliases() {
        let safari = Browser(
            name: "Safari",
            path: "/Applications/Safari.app"
        )
        let emptyPathAlias = Browser(name: "My Default", path: "")

        XCTAssertEqual(
            SystemDefaultBrowserSelection.options(
                configured: [emptyPathAlias, safari],
                selected: emptyPathAlias
            ),
            [systemDefaultBrowser, safari]
        )
    }

    func testSystemDefaultBrowserDisplayNameFollowsAppLanguage() {
        let oldLanguage = Defaults[.preferredLanguage]
        defer { I18N.instance.changeLanguage(to: oldLanguage) }
        let safari = Browser(
            name: "Safari",
            path: "/Applications/Safari.app"
        )
        let legacyDefault = Browser(name: "Default Browser", path: "")

        XCTAssertTrue(I18N.instance.changeLanguage(to: .english))
        let englishLabel = SystemDefaultBrowserSelection.displayName(legacyDefault)

        XCTAssertTrue(I18N.instance.changeLanguage(to: .german))
        let germanLabel = SystemDefaultBrowserSelection.displayName(legacyDefault)

        XCTAssertNotEqual(germanLabel, englishLabel)
        XCTAssertEqual(
            germanLabel,
            "preferences_services_link_default_browser_value".loco()
        )
        XCTAssertEqual(SystemDefaultBrowserSelection.displayName(safari), "Safari")
    }

    func testSystemDefaultBrowserSelectionKeepsLegacyAppSentinel() {
        let legacyZoom = Browser(name: "Zoom", path: "")

        XCTAssertFalse(SystemDefaultBrowserSelection.isSystemDefault(legacyZoom))
        XCTAssertEqual(SystemDefaultBrowserSelection.normalized(legacyZoom), legacyZoom)
        XCTAssertEqual(SystemDefaultBrowserSelection.displayName(legacyZoom), "Zoom")
        XCTAssertEqual(
            SystemDefaultBrowserSelection.options(configured: [], selected: legacyZoom),
            [systemDefaultBrowser, legacyZoom]
        )
    }

    func testRegexDraftDoesNotMutateOriginalListBeforeSave() {
        let regexes = ["meet\\.google\\.com", "zoom\\.us"]

        let draft = RegexEditDraft.editing(regexes[0])

        XCTAssertEqual(draft.originalValue, regexes[0])
        XCTAssertEqual(draft.value, regexes[0])
        XCTAssertEqual(regexes, ["meet\\.google\\.com", "zoom\\.us"])
    }

    func testSavingRegexDraftReplacesOriginalInPlace() {
        var draft = RegexEditDraft.editing("meet\\.google\\.com")
        draft.value = "teams\\.microsoft\\.com"

        XCTAssertEqual(
            RegexListEditingPolicy.saving(
                draft,
                in: ["meet\\.google\\.com", "zoom\\.us"]
            ),
            .saved(["teams\\.microsoft\\.com", "zoom\\.us"])
        )
    }

    func testSavingRegexDraftPreventsDuplicates() {
        var draft = RegexEditDraft.editing("meet\\.google\\.com")
        draft.value = "zoom\\.us"

        XCTAssertEqual(
            RegexListEditingPolicy.saving(
                draft,
                in: ["meet\\.google\\.com", "zoom\\.us"]
            ),
            .duplicate
        )
    }

    func testSavingNewRegexAppendsWithoutChangingExistingValues() {
        var draft = RegexEditDraft.adding()
        draft.value = "teams\\.microsoft\\.com"

        XCTAssertEqual(
            RegexListEditingPolicy.saving(draft, in: ["zoom\\.us"]),
            .saved(["zoom\\.us", "teams\\.microsoft\\.com"])
        )
    }

    func testMeetingProviderBrowserSelectionPersistsAndClearsOverrides() {
        let chrome = Browser(
            name: "Google Chrome",
            path: "/Applications/Google Chrome.app"
        )
        let providerID = "Google Meet"

        XCTAssertEqual(
            MeetingProviderBrowserSelection.selectedBrowser(
                providerID: providerID,
                providerBrowsers: [:]
            ),
            systemDefaultBrowser
        )

        let configured = MeetingProviderBrowserSelection.updating(
            providerID: providerID,
            browser: chrome,
            providerBrowsers: [:]
        )
        XCTAssertEqual(configured[providerID], chrome)

        let reset = MeetingProviderBrowserSelection.updating(
            providerID: providerID,
            browser: systemDefaultBrowser,
            providerBrowsers: configured
        )
        XCTAssertNil(reset[providerID])
    }

    func testMeetingProviderOpeningSelectionRestoresLegacySentinel() {
        let provider = MeetingProvider.provider(for: .zoom)!

        XCTAssertEqual(
            MeetingProviderOpeningSelectionPolicy.selected(
                provider: provider,
                providerBrowsers: [provider.id: zoomAppBrowser],
                providerOpeningModes: [:]
            ),
            .mode(.zoomApp)
        )
    }

    func testMeetingProviderOpeningSelectionPersistsModeAndBrowserFallback() {
        let provider = MeetingProvider.provider(for: .zoom)!
        let chrome = Browser(
            name: "Google Chrome",
            path: "/Applications/Google Chrome.app"
        )

        let updated = MeetingProviderOpeningSelectionPolicy.updating(
            provider: provider,
            selection: .mode(.zoomWebApp),
            providerBrowsers: [provider.id: chrome],
            providerOpeningModes: [:]
        )

        XCTAssertEqual(updated.providerBrowsers[provider.id], chrome)
        XCTAssertEqual(
            updated.providerOpeningModes[provider.id],
            MeetingOpeningMode.zoomWebApp.rawValue
        )
        XCTAssertEqual(
            MeetingProviderOpeningSelectionPolicy.selected(
                provider: provider,
                providerBrowsers: updated.providerBrowsers,
                providerOpeningModes: updated.providerOpeningModes
            ),
            .mode(.zoomWebApp)
        )
    }

    func testMeetingProviderOpeningSelectionReplacesLegacySentinelWithMode() {
        let provider = MeetingProvider.provider(for: .meet)!

        let updated = MeetingProviderOpeningSelectionPolicy.updating(
            provider: provider,
            selection: .mode(.googleMeetPWA),
            providerBrowsers: [provider.id: meetInOneBrowser],
            providerOpeningModes: [:]
        )

        XCTAssertNil(updated.providerBrowsers[provider.id])
        XCTAssertEqual(
            updated.providerOpeningModes[provider.id],
            MeetingOpeningMode.googleMeetPWA.rawValue
        )
    }

    func testMeetingProviderOpeningSelectionBrowserClearsMode() {
        let provider = MeetingProvider.provider(for: .facebook_workspace)!
        let safari = Browser(
            name: "Safari",
            path: "/Applications/Safari.app"
        )

        let updated = MeetingProviderOpeningSelectionPolicy.updating(
            provider: provider,
            selection: .browser(safari),
            providerBrowsers: [:],
            providerOpeningModes: [
                provider.id: MeetingOpeningMode.workplaceApp.rawValue
            ]
        )

        XCTAssertEqual(updated.providerBrowsers[provider.id], safari)
        XCTAssertNil(updated.providerOpeningModes[provider.id])
    }

    func testMeetingProviderOpeningSelectionDefaultClearsOverrides() {
        let provider = MeetingProvider.provider(for: .zoom)!

        let updated = MeetingProviderOpeningSelectionPolicy.updating(
            provider: provider,
            selection: .browser(systemDefaultBrowser),
            providerBrowsers: [provider.id: zoomAppBrowser],
            providerOpeningModes: [
                provider.id: MeetingOpeningMode.zoomWebApp.rawValue
            ]
        )

        XCTAssertNil(updated.providerBrowsers[provider.id])
        XCTAssertNil(updated.providerOpeningModes[provider.id])
    }

    func testMeetingProviderOpeningSelectionIgnoresUnknownStoredMode() {
        let provider = MeetingProvider.provider(for: .zoom)!
        let chrome = Browser(
            name: "Google Chrome",
            path: "/Applications/Google Chrome.app"
        )

        XCTAssertEqual(
            MeetingProviderOpeningSelectionPolicy.selected(
                provider: provider,
                providerBrowsers: [provider.id: chrome],
                providerOpeningModes: [provider.id: "removed-mode"]
            ),
            .browser(chrome)
        )
    }
}

@MainActor
final class MissingCalendarPreferencesRecoveryTests: XCTestCase {
    func testMissingSavedCalendarVisibleEvenWhenFreshInventoryIsEmpty() {
        let health = ProviderHealth.failure(
            previous: ProviderHealth(),
            attempted: Date(),
            error: CalendarSyncError.eventFetchFailed(
                EventKitCalendarSelectionError.selectedCalendarsUnavailable
            )
        )
        XCTAssertEqual(
            unavailableSelectedCalendarIDs(
                selectedIDs: ["removed-calendar"],
                calendars: [],
                provider: .macOSEventKit,
                health: health
            ),
            ["removed-calendar"]
        )
    }

    func testPartiallyMissingSelectionOffersOnlyRemovedCalendar() {
        let health = ProviderHealth.failure(
            previous: ProviderHealth(),
            attempted: Date(),
            error: CalendarSyncError.eventFetchFailed(
                EventKitCalendarSelectionError.selectedCalendarsUnavailable
            )
        )
        XCTAssertEqual(
            unavailableSelectedCalendarIDs(
                selectedIDs: ["available", "lost"],
                calendars: [makeFakeCalendar(id: "available")],
                provider: .macOSEventKit,
                health: health
            ),
            ["lost"]
        )
    }

    func testHealthyOrGoogleCalendarsNeverShowMissingSelectionRecovery() {
        let health = ProviderHealth.success(attempted: Date())
        XCTAssertTrue(unavailableSelectedCalendarIDs(
            selectedIDs: ["old"],
            calendars: [],
            provider: .macOSEventKit,
            health: health
        ).isEmpty)
        let stale = ProviderHealth.failure(
            previous: health,
            attempted: Date(),
            error: CalendarSyncError.eventFetchFailed(
                EventKitCalendarSelectionError.selectedCalendarsUnavailable
            )
        )
        XCTAssertTrue(unavailableSelectedCalendarIDs(
            selectedIDs: ["old"],
            calendars: [],
            provider: .googleCalendar,
            health: stale
        ).isEmpty)
    }
}
