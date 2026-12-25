import json
import plistlib
import re
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
IOS_PROJECT = REPO_ROOT / "ios-app" / "BikeComputer"
PRIVACY_POLICY_URL = (
    "https://github.com/seichris/open-bike-computer/blob/main/ios-app/PRIVACY_POLICY.md"
)


def load_plist(path: Path) -> dict:
    with path.open("rb") as handle:
        return plistlib.load(handle)


def load_xcconfig(path: Path, ancestors: tuple[Path, ...] = ()) -> dict[str, str]:
    path = path.resolve()
    if path in ancestors:
        raise AssertionError(f"recursive xcconfig include: {path}")
    values = {}
    for line in path.read_text().splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        include = re.fullmatch(r'#include "([^"\n]+)"', stripped)
        if include:
            included = (path.parent / include.group(1)).resolve()
            if included.parent != path.parent:
                raise AssertionError(f"xcconfig include escapes Configuration: {included}")
            values.update(load_xcconfig(included, (*ancestors, path)))
            continue
        assignment = re.fullmatch(r"([A-Z_][A-Z_0-9]*(?:\[[^\]]+\])*)\s*=\s*(.*)", stripped)
        if assignment is None:
            raise AssertionError(f"invalid xcconfig line in {path}: {line}")
        # Retain selectors as keys; identity tests don't simulate an SDK choice.
        values[assignment.group(1)] = assignment.group(2).strip()
    return values


def project_object(project: str, object_id: str) -> str:
    match = re.search(
        rf"^\t\t{re.escape(object_id)} /\* [^\n]+ \*/ = \{{\n"
        rf"(?P<body>.*?)^\t\t\}};$",
        project,
        re.MULTILINE | re.DOTALL,
    )
    if match is None:
        raise AssertionError(f"missing Xcode project object {object_id}")
    return match.group("body")


def target_build_configurations(project: str, target_name: str) -> dict[str, str]:
    target_matches = re.finditer(
        rf"^\t\t[A-F0-9]+ /\* {re.escape(target_name)} \*/ = \{{\n"
        rf"(?P<body>.*?)^\t\t\}};$",
        project,
        re.MULTILINE | re.DOTALL,
    )
    target_body = next(
        (
            match.group("body")
            for match in target_matches
            if "isa = PBXNativeTarget;" in match.group("body")
        ),
        None,
    )
    if target_body is None:
        raise AssertionError(f"missing Xcode target {target_name}")

    configuration_list_match = re.search(
        r"buildConfigurationList = ([A-F0-9]+) /\*", target_body
    )
    if configuration_list_match is None:
        raise AssertionError(f"missing configuration list for {target_name}")

    configuration_list = project_object(
        project, configuration_list_match.group(1)
    )
    configuration_ids = re.findall(
        r"^\s+([A-F0-9]+) /\* (Debug|Release) \*/,$",
        configuration_list,
        re.MULTILINE,
    )
    if {name for _, name in configuration_ids} != {"Debug", "Release"}:
        raise AssertionError(
            f"expected Debug and Release configurations for {target_name}"
        )
    return {
        name: project_object(project, configuration_id)
        for configuration_id, name in configuration_ids
    }


class WorkoutReleaseAssetsTests(unittest.TestCase):
    def test_background_audio_serves_spoken_directions_in_both_builds(self):
        # Production dropped background audio after the 2026-10-20 App Review
        # rejection, when only development-firmware World Radio used it. Spoken
        # Directions is a production feature that keeps speaking while the
        # iPhone is locked, so Debug and Release declare it again.
        production = load_plist(IOS_PROJECT / "BikeComputer" / "Info.plist")
        development = load_plist(
            IOS_PROJECT / "BikeComputer" / "Info-Development.plist"
        )
        self.assertEqual(
            set(production["UIBackgroundModes"]),
            {"audio", "location", "bluetooth-central"},
        )
        self.assertEqual(
            development.pop("BGTaskSchedulerPermittedIdentifiers"),
            ["$(PRODUCT_BUNDLE_IDENTIFIER).strava-refresh"],
        )
        self.assertNotIn("BGTaskSchedulerPermittedIdentifiers", production)
        development["UIBackgroundModes"].remove("fetch")
        self.assertEqual(development, production, "Other shared app metadata must stay aligned")
        settings = (
            IOS_PROJECT / "BikeComputer" / "Views" / "SpokenDirectionsSettingsSection.swift"
        ).read_text()
        self.assertIn('Toggle("Spoken Directions"', settings)

        project = (IOS_PROJECT / "BikeComputer.xcodeproj/project.pbxproj").read_text()
        configurations = target_build_configurations(project, "BikeComputer")
        self.assertIn(
            "INFOPLIST_FILE = BikeComputer/Info-Development.plist;",
            configurations["Debug"],
        )
        self.assertIn("INFOPLIST_FILE = BikeComputer/Info.plist;", configurations["Release"])

    def test_gpx_files_open_in_bicino_as_an_alternate_viewer(self):
        # "Open in Bicino" for GPX from Komoot, Files or Safari. Bicino imports
        # a copy, so it never claims the type or opens documents in place.
        for name in ("Info.plist", "Info-Development.plist"):
            info = load_plist(IOS_PROJECT / "BikeComputer" / name)
            self.assertEqual(
                info["CFBundleDocumentTypes"],
                [{
                    "CFBundleTypeName": "GPX Route",
                    "CFBundleTypeRole": "Viewer",
                    "LSHandlerRank": "Alternate",
                    "LSItemContentTypes": ["com.topografix.gpx"],
                }],
                name,
            )
            self.assertIs(info["LSSupportsOpeningDocumentsInPlace"], False, name)
            self.assertNotIn("UTExportedTypeDeclarations", info, name)
            (gpx_type,) = info["UTImportedTypeDeclarations"]
            self.assertEqual(gpx_type["UTTypeIdentifier"], "com.topografix.gpx", name)
            self.assertEqual(gpx_type["UTTypeConformsTo"], ["public.xml"], name)
            self.assertEqual(
                gpx_type["UTTypeTagSpecification"],
                {
                    "public.filename-extension": ["gpx"],
                    "public.mime-type": ["application/gpx+xml"],
                },
                name,
            )

    def test_development_and_production_identities_are_separate(self):
        project = (
            IOS_PROJECT / "BikeComputer.xcodeproj" / "project.pbxproj"
        ).read_text()
        release_notes = (
            REPO_ROOT
            / "docs"
            / "releases"
            / "watchos-workout-companion.md"
        ).read_text()
        release_candidate = re.search(
            r"Release candidate: \*\*(?P<version>[^ ]+) \((?P<build>\d+)\)\*\*",
            release_notes,
        )
        self.assertIsNotNone(release_candidate)
        assert release_candidate is not None
        expected_version = release_candidate.group("version")
        expected_build = release_candidate.group("build")

        development = load_xcconfig(
            IOS_PROJECT / "Configuration" / "Development.xcconfig"
        )
        production = load_xcconfig(
            IOS_PROJECT / "Configuration" / "Production.xcconfig"
        )
        expected_development = {
            "BICINO_IOS_BUNDLE_IDENTIFIER": "LetItRide.BikeComputer.dev",
            "BICINO_WATCH_BUNDLE_IDENTIFIER": (
                "LetItRide.BikeComputer.dev.watchkitapp"
            ),
            "BICINO_WATCH_COMPLICATION_BUNDLE_IDENTIFIER": (
                "LetItRide.BikeComputer.dev.watchkitapp.complications"
            ),
            "BICINO_LIVE_ACTIVITY_BUNDLE_IDENTIFIER": (
                "LetItRide.BikeComputer.dev.WorkoutLiveActivity"
            ),
            "BICINO_APP_DISPLAY_NAME": "Bicino Dev",
            "BICINO_COMPLICATION_DISPLAY_NAME": "Start Ride Dev",
            "BICINO_URL_SCHEME": "bikecomputer-dev",
            "BICINO_APP_ICON_NAME": "AppIconDev",
            "BICINO_APP_ATTEST_ENVIRONMENT": "development",
            "BICINO_MAP_SERVICE_HOST": "maps-dev.8o.vc",
            # Bicino Dev shows Bike Lanes from the same CyclOSM Lite
            # endpoint as Bicino, so the layer can be tested before release.
            "BICINO_BIKE_LANES_TILE_HOST": "a.tile-cyclosm.openstreetmap.fr",
            "BICINO_BIKE_LANES_TILE_PATH": "/cyclosm-lite/{z}/{x}/{y}.png",
            "BICINO_MAP_CATALOG_HOST": "maps-share.8o.vc",
            "BICINO_MAP_R2_DOWNLOAD_HOST": (
                "5834cd65d5f197557149dbc10074d37f."
                "r2.cloudflarestorage.com"
            ),
            "BICINO_MAP_DEVELOPMENT_SIGNING_KEY_ID": "map-dev-2026-08",
            "BICINO_MAP_DEVELOPMENT_SIGNING_PUBLIC_KEY_X963_HEX": (
                "04a3b3bec1db96a28ca372e203af005936427e20ddba7dc7e955dfb42ec701e91"
                "a99b1d9dc45dd3565aecf2f165cce3a5292c22066e5494fe002660bb08f0b1241"
            ),
        }
        expected_production = {
            "BICINO_IOS_BUNDLE_IDENTIFIER": "LetItRide.BikeComputer",
            "BICINO_WATCH_BUNDLE_IDENTIFIER": (
                "LetItRide.BikeComputer.watchkitapp"
            ),
            "BICINO_WATCH_COMPLICATION_BUNDLE_IDENTIFIER": (
                "LetItRide.BikeComputer.watchkitapp.complications"
            ),
            "BICINO_LIVE_ACTIVITY_BUNDLE_IDENTIFIER": (
                "LetItRide.BikeComputer.WorkoutLiveActivity"
            ),
            "BICINO_APP_DISPLAY_NAME": "Bicino",
            "BICINO_COMPLICATION_DISPLAY_NAME": "Start Ride",
            "BICINO_URL_SCHEME": "bikecomputer",
            "BICINO_APP_ICON_NAME": "AppIcon",
            "BICINO_APP_ATTEST_ENVIRONMENT": "production",
            "BICINO_MAP_SERVICE_HOST": "maps.8o.vc",
            "BICINO_BIKE_LANES_TILE_HOST": "a.tile-cyclosm.openstreetmap.fr",
            "BICINO_BIKE_LANES_TILE_PATH": "/cyclosm-lite/{z}/{x}/{y}.png",
            "BICINO_MAP_CATALOG_HOST": "maps-share.8o.vc",
            "BICINO_MAP_R2_DOWNLOAD_HOST": (
                "5834cd65d5f197557149dbc10074d37f."
                "r2.cloudflarestorage.com"
            ),
            "BICINO_MAP_DEVELOPMENT_SIGNING_KEY_ID": "",
            "BICINO_MAP_DEVELOPMENT_SIGNING_PUBLIC_KEY_X963_HEX": "",
        }
        expected_zone_flags = {
            "BICINO_HEALTHKIT_ZONE_FLAGS": "",
            "BICINO_HEALTHKIT_ZONE_FLAGS[sdk=watchos27*]": "BICINO_HEALTHKIT_WORKOUT_ZONES",
            "BICINO_HEALTHKIT_ZONE_FLAGS[sdk=watchsimulator27*]": "BICINO_HEALTHKIT_WORKOUT_ZONES",
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited) $(BICINO_HEALTHKIT_ZONE_FLAGS)",
        }
        self.assertEqual(
            load_xcconfig(IOS_PROJECT / "Configuration" / "HealthKitZones.xcconfig"),
            expected_zone_flags,
        )
        # Firebase's public client identities must match the app family; neither
        # build requires an external feature switch to expose account features.
        expected_development_social = {
            "BICINO_FIREBASE_API_KEY": "AIzaSyAqEA5LP16RFDQcPXBMeqEvGOPsuIEZ1b0",
            "BICINO_FIREBASE_APP_ID": "1:508574122896:ios:6edaa42944894d22b86915",
            "BICINO_FIREBASE_PROJECT_ID": "bicino-dev",
            "BICINO_FIREBASE_SENDER_ID": "508574122896",
            "BICINO_GOOGLE_CLIENT_ID": "508574122896-bg7ciq6ecdsq0j450mduvnfp9c7ubsko.apps.googleusercontent.com",
            "BICINO_GOOGLE_REVERSED_CLIENT_ID": "com.googleusercontent.apps.508574122896-bg7ciq6ecdsq0j450mduvnfp9c7ubsko",
        }
        expected_production_social = {
            "BICINO_FIREBASE_APP_ID": "1:578330303218:ios:fcc893df60771bd1d60e6b",
            "BICINO_FIREBASE_SENDER_ID": "578330303218",
            "BICINO_FIREBASE_API_KEY": "AIzaSyAt1IoeVRCF8lGTO5tkXfKyaXXAnMFrtFw",
            "BICINO_FIREBASE_PROJECT_ID": "bicino-prod",
            "BICINO_GOOGLE_CLIENT_ID": "578330303218-qbvs9sa1nuvk8rf3ufqe1lmf8adrv2mi.apps.googleusercontent.com",
            "BICINO_GOOGLE_REVERSED_CLIENT_ID": "com.googleusercontent.apps.578330303218-qbvs9sa1nuvk8rf3ufqe1lmf8adrv2mi",
        }
        self.assertEqual(development, {
            **expected_zone_flags, **expected_development,
            **expected_development_social, "BICINO_APNS_ENVIRONMENT": "development",
        })
        self.assertEqual(production, {
            **expected_zone_flags, **expected_production,
            **expected_production_social, "BICINO_APNS_ENVIRONMENT": "production",
        })

        development_key_id = development[
            "BICINO_MAP_DEVELOPMENT_SIGNING_KEY_ID"
        ]
        development_public_key = development[
            "BICINO_MAP_DEVELOPMENT_SIGNING_PUBLIC_KEY_X963_HEX"
        ]
        self.assertRegex(development_key_id, r"^[A-Za-z0-9._-]{1,64}$")
        self.assertRegex(development_public_key, r"^04[0-9a-f]{128}$")
        self.assertEqual(
            production["BICINO_MAP_DEVELOPMENT_SIGNING_KEY_ID"], ""
        )
        self.assertEqual(
            production[
                "BICINO_MAP_DEVELOPMENT_SIGNING_PUBLIC_KEY_X963_HEX"
            ],
            "",
        )

        info = load_plist(IOS_PROJECT / "BikeComputer" / "Info.plist")
        self.assertEqual(
            info["BicinoMapDevelopmentSigningKeyID"],
            "$(BICINO_MAP_DEVELOPMENT_SIGNING_KEY_ID)",
        )
        self.assertEqual(
            info["BicinoMapDevelopmentSigningPublicKeyX963Hex"],
            "$(BICINO_MAP_DEVELOPMENT_SIGNING_PUBLIC_KEY_X963_HEX)",
        )

        entitlements = load_plist(
            IOS_PROJECT / "BikeComputer" / "BikeComputer.entitlements"
        )
        self.assertEqual(
            entitlements["com.apple.developer.associated-domains"],
            [
                "applinks:bicino.com",
                "applinks:$(BICINO_MAP_CATALOG_HOST)",
            ],
        )
        self.assertEqual(
            entitlements[
                "com.apple.developer.devicecheck.appattest-environment"
            ],
            "$(BICINO_APP_ATTEST_ENVIRONMENT)",
        )

        self.assertIn(
            "baseConfigurationReference = D3A000012F10000100000001 "
            "/* Development.xcconfig */;",
            project,
        )
        self.assertIn(
            "baseConfigurationReference = D3A000022F10000100000001 "
            "/* Production.xcconfig */;",
            project,
        )
        target_variables = {
            "BikeComputer": "BICINO_IOS_BUNDLE_IDENTIFIER",
            "BikeComputerWatch": "BICINO_WATCH_BUNDLE_IDENTIFIER",
            "BikeComputerWatchComplications": (
                "BICINO_WATCH_COMPLICATION_BUNDLE_IDENTIFIER"
            ),
            "BikeComputerLiveActivity": (
                "BICINO_LIVE_ACTIVITY_BUNDLE_IDENTIFIER"
            ),
        }
        for target_name, variable in target_variables.items():
            configurations = target_build_configurations(project, target_name)
            for configuration_name, settings in configurations.items():
                with self.subTest(
                    target=target_name, configuration=configuration_name
                ):
                    self.assertIn(
                        f"CURRENT_PROJECT_VERSION = {expected_build};", settings
                    )
                    self.assertIn(
                        f"MARKETING_VERSION = {expected_version};", settings
                    )
                    self.assertIn(
                        f'PRODUCT_BUNDLE_IDENTIFIER = "$({variable})";',
                        settings,
                    )

    def test_privacy_policy_is_reachable_and_covers_release_obligations(self):
        shared_policy = (
            IOS_PROJECT / "WorkoutShared" / "AppPrivacyPolicy.swift"
        ).read_text()
        ios_settings = (
            IOS_PROJECT / "BikeComputer" / "Views" / "SettingsView.swift"
        ).read_text()
        public_policy = (REPO_ROOT / "ios-app" / "PRIVACY_POLICY.md").read_text()
        normalized_policy = " ".join(public_policy.split())
        disclosures = (
            REPO_ROOT / "docs" / "app-store-privacy-disclosures.md"
        ).read_text()

        self.assertIn(PRIVACY_POLICY_URL, shared_policy)
        self.assertIn("AppPrivacyPolicy.url", ios_settings)
        self.assertIn(".listRowBackground(Color.clear)", ios_settings)
        self.assertNotIn(
            "Opens the Bike Computer 2.0 privacy policy in your browser.",
            ios_settings,
        )
        self.assertIn("same or equivalent privacy protection", normalized_policy)
        self.assertIn("30 days after a map job becomes ready", normalized_policy)
        self.assertIn("renaming or downloading a map does not extend", normalized_policy)
        self.assertIn("scheduled maintenance process", normalized_policy)
        self.assertIn("until you request its deletion", normalized_policy)
        self.assertIn(PRIVACY_POLICY_URL, disclosures)

    def test_privacy_names_one_device_and_no_connection_history(self):
        policy = " ".join((REPO_ROOT / "ios-app/PRIVACY_POLICY.md").read_text().split())
        disclosures = " ".join((REPO_ROOT / "docs/app-store-privacy-disclosures.md").read_text().split())
        self.assertIn(
            "names the recording device as Bicino One for every ride, including rides"
            " recorded with only your iPhone or Apple Watch", policy,
        )
        for text in (policy, disclosures):
            for gone in ("Bicino otherwise", "when a Bicino was connected", "connection times", "35 days"):
                self.assertNotIn(gone, text)
        # What the texts promise: one name in the file, no log in the record.
        services = IOS_PROJECT / "BikeComputer" / "Services"
        self.assertIn(
            "static let creator = StravaRideCreator.bicinoOne",
            (services / "StravaRideUploadFile.swift").read_text(),
        )
        self.assertIn(
            "var spans: [String] = []", (services / "StravaRideUploadStore.swift").read_text(),
        )

    def test_privacy_distinguishes_server_and_device_lifetimes(self):
        policy = " ".join((REPO_ROOT / "ios-app/PRIVACY_POLICY.md").read_text().split())
        checks = " ".join((REPO_ROOT / "docs/app-store-privacy-disclosures.md").read_text().split())
        for text in (policy, checks):
            self.assertIn("indefinitely until", text)
            self.assertIn("seven days", text)
            self.assertIn("bicino.com", text)
            self.assertIn("one-use enrollment file expires within 24 hours", text)
            self.assertIn("pairing lasts until", text.lower())
        views = REPO_ROOT / "ios-app/BikeComputer/BikeComputer/Views"
        for name in ("StravaRouteImportView", "SavedRoutesLibraryView"):
            screen = (views / (name + ".swift")).read_text()
            self.assertIn("bicino.com", screen)
            self.assertIn("until deleted", screen)
        sheet = (views / "StravaRouteImportView.swift").read_text()
        self.assertLess(sheet.index("connectSection"), sheet.index("if coordinator.canDisconnect"))
        self.assertIn("Retry cleanup", sheet)
        self.assertLess(sheet.index("privacySection"), sheet.index("routeCatalogSection"))
        self.assertIn("disconnectAndDeleteData(confirmedTarget: confirmedTarget)", sheet)
        privacy = (views / "SocialPrivacySettingsSections.swift").read_text()
        self.assertIn("friendLive.pendingIDs", privacy)
        self.assertIn("friendLive.stopSharingWithAll()", privacy)
        self.assertNotIn("until you choose to share it in a group ride", privacy)
        app_delegate = (IOS_PROJECT / "BikeComputer" / "BikeComputerApp.swift").read_text()
        self.assertIn("social.onAccountDeleted =", app_delegate)
        self.assertIn("routeLibrarySync?.retireDeletedAccount(owner: accountUID)", app_delegate)
        self.assertIn("routeLibrarySync.onBindingsChanged =", app_delegate)
        social_coordinator = (IOS_PROJECT / "BikeComputer" / "Managers" / "SocialCoordinator.swift").read_text()
        self.assertIn("deletion.onConfirmed =", social_coordinator)
        recovery = social_coordinator.split("func recoverDeletion() async {", 1)[1].split("private func retireDeletedAccount", 1)[0]
        self.assertLess(recovery.index("guard session.state != .restoring"), recovery.index("await deletion.recoverPending()"))
        changes = social_coordinator.split("private func sessionChanged(", 1)[1]
        for state in ("signedIn", "signedOut"):
            self.assertIn("await recoverDeletion()", changes.split(f"case .{state}:", 1)[1].split("case .", 1)[0])
        finish = social_coordinator.split("private func finishDeletion(", 1)[1].split("func handleLink(", 1)[0]
        self.assertLess(finish.index("retireDeletedAccount("), finish.index("SocialAccountDeletion.shouldSignOut("))
        sign_out = social_coordinator.split("func signOut() async throws {", 1)[1].split("func deleteAccount()", 1)[0]
        self.assertNotIn("retireDeletedAccount", sign_out)

    def test_watch_settings_exposes_version_and_privacy_policy(self):
        watch_root = (
            IOS_PROJECT
            / "BikeComputerWatch"
            / "Views"
            / "WatchWorkoutRootView.swift"
        ).read_text()
        watch_start = (
            IOS_PROJECT
            / "BikeComputerWatch"
            / "Views"
            / "WorkoutStartView.swift"
        ).read_text()
        watch_settings = (
            IOS_PROJECT
            / "BikeComputerWatch"
            / "Views"
            / "WatchSettingsView.swift"
        ).read_text()

        self.assertIn("NavigationStack", watch_root)
        self.assertIn("WatchSettingsView(", watch_start)
        self.assertIn("manager: manager", watch_start)
        self.assertIn("navigationSettings: navigationSettings", watch_start)
        self.assertIn('Image(systemName: "gearshape")', watch_start)
        self.assertIn('accessibilityLabel("Settings")', watch_start)
        self.assertNotIn("AppPrivacyPolicy.url", watch_start)
        self.assertIn("AppPrivacyPolicy.url", watch_settings)
        self.assertIn(".listRowBackground(Color.clear)", watch_settings)
        self.assertIn('LabeledContent("Version"', watch_settings)
        self.assertIn('"CFBundleShortVersionString"', watch_settings)
        self.assertIn('"CFBundleVersion"', watch_settings)

    def test_permission_copy_and_entitlements_match_workout_ownership(self):
        ios_info = load_plist(IOS_PROJECT / "BikeComputer" / "Info.plist")
        watch_info = load_plist(IOS_PROJECT / "BikeComputerWatch" / "Info.plist")
        ios_entitlements = load_plist(
            IOS_PROJECT / "BikeComputer" / "BikeComputer.entitlements"
        )
        watch_entitlements = load_plist(
            IOS_PROJECT
            / "BikeComputerWatch"
            / "BikeComputerWatch.entitlements"
        )

        self.assertIn("Apple Watch", ios_info["NSHealthShareUsageDescription"])
        self.assertIn("HealthKit", ios_info["NSHealthUpdateUsageDescription"])
        self.assertIn("cycling workouts", watch_info["NSHealthUpdateUsageDescription"])
        self.assertIn("cycling metrics", watch_info["NSHealthShareUsageDescription"])
        self.assertIn("route", watch_info["NSLocationWhenInUseUsageDescription"])
        self.assertIn("workout-processing", watch_info["WKBackgroundModes"])
        self.assertTrue(watch_info["WKRunsIndependentlyOfCompanionApp"])
        self.assertEqual(
            watch_info["WKCompanionAppBundleIdentifier"],
            "$(BICINO_IOS_BUNDLE_IDENTIFIER)",
        )
        self.assertEqual(watch_info["BicinoURLScheme"], "$(BICINO_URL_SCHEME)")
        self.assertEqual(
            watch_info["CFBundleURLTypes"][0]["CFBundleURLSchemes"],
            ["$(BICINO_URL_SCHEME)"],
        )
        self.assertEqual(
            ios_info["BicinoMapServiceHost"],
            "$(BICINO_MAP_SERVICE_HOST)",
        )
        self.assertEqual(
            ios_info["BicinoURLScheme"],
            "$(BICINO_URL_SCHEME)",
        )
        self.assertEqual(
            sorted(scheme for entry in ios_info["CFBundleURLTypes"]
                   for scheme in entry["CFBundleURLSchemes"]),
            ["$(BICINO_GOOGLE_REVERSED_CLIENT_ID)", "$(BICINO_URL_SCHEME)"],
        )
        self.assertEqual(
            ios_info["LSApplicationQueriesSchemes"],
            ["strava"],
        )
        self.assertNotIn("aps-environment", ios_entitlements)
        self.assertNotIn("com.apple.developer.applesignin", ios_entitlements)
        self.assertEqual(ios_entitlements["keychain-access-groups"], ["$(AppIdentifierPrefix)LetItRide.BikeComputer.map-library"])
        social_entitlements = load_plist(IOS_PROJECT / "BikeComputer" / "BikeComputerSocial.entitlements")
        self.assertEqual(social_entitlements["aps-environment"], "$(BICINO_APNS_ENVIRONMENT)")
        self.assertEqual(social_entitlements["com.apple.developer.applesignin"], ["Default"])
        self.assertEqual(social_entitlements["keychain-access-groups"], [
            "$(AppIdentifierPrefix)LetItRide.BikeComputer.map-library",
            "$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)",
        ])
        for variant in (ios_entitlements, social_entitlements):
            self.assertTrue(variant["com.apple.developer.healthkit.background-delivery"])
        self.assertTrue(ios_entitlements["com.apple.developer.healthkit"])
        self.assertTrue(watch_entitlements["com.apple.developer.healthkit"])

    def test_live_activity_is_enabled_without_push_or_frequent_updates(self):
        ios_info = load_plist(IOS_PROJECT / "BikeComputer" / "Info.plist")
        extension_info = load_plist(
            IOS_PROJECT / "BikeComputerLiveActivity" / "Info.plist"
        )
        project = (
            IOS_PROJECT / "BikeComputer.xcodeproj" / "project.pbxproj"
        ).read_text()

        self.assertTrue(ios_info["NSSupportsLiveActivities"])
        self.assertNotIn("NSSupportsLiveActivitiesFrequentUpdates", ios_info)
        self.assertEqual(
            extension_info["NSExtension"]["NSExtensionPointIdentifier"],
            "com.apple.widgetkit-extension",
        )
        self.assertIn(
            "PRODUCT_BUNDLE_IDENTIFIER = "
            '"$(BICINO_LIVE_ACTIVITY_BUNDLE_IDENTIFIER)";',
            project,
        )
        self.assertEqual(
            project.count("IPHONEOS_DEPLOYMENT_TARGET = 17.0;"),
            2,
            "the Live Activity extension must be iOS 17 in Debug and Release",
        )

    def test_variant_runtime_helpers_are_wired_to_the_main_bundle(self):
        launch_request = (
            IOS_PROJECT.parent
            / "BikeComputer"
            / "WorkoutShared"
            / "WatchWorkoutLaunchRequest.swift"
        ).read_text()
        offline_map_platform = (
            IOS_PROJECT
            / "BikeComputer"
            / "Models"
            / "OfflineMapPlatform.swift"
        ).read_text()

        self.assertIn(
            'let configuredScheme = Bundle.main.object(\n'
            '            forInfoDictionaryKey: "BicinoURLScheme"\n'
            "        ) as? String",
            launch_request,
        )
        self.assertIn(
            "static let startOutdoorCyclingURL: URL = {\n"
            "        startOutdoorCyclingURL(urlScheme: urlScheme)\n"
            "    }()",
            launch_request,
        )
        self.assertIn(
            "static let sessionIdentifier = "
            "BackgroundMapUploadSessionNamespace.identifier(\n"
            "        bundleIdentifier: Bundle.main.bundleIdentifier\n"
            "    )",
            offline_map_platform,
        )

    def test_app_intent_descriptions_avoid_reserved_product_names(self):
        intent_source = (
            IOS_PROJECT
            / "WorkoutLiveActivityShared"
            / "WorkoutLiveActivityIntents.swift"
        ).read_text()
        descriptions = re.findall(
            r'IntentDescription\(\s*"([^"]+)"\s*\)',
            intent_source,
        )

        self.assertGreaterEqual(len(descriptions), 3)
        for description in descriptions:
            with self.subTest(description=description):
                self.assertNotRegex(description.lower(), r"\bapple\b")

    def test_privacy_manifests_distinguish_backend_collection_from_healthkit(self):
        ios_privacy = load_plist(
            IOS_PROJECT / "BikeComputer" / "PrivacyInfo.xcprivacy"
        )
        watch_privacy = load_plist(
            IOS_PROJECT / "BikeComputerWatch" / "PrivacyInfo.xcprivacy"
        )

        self.assertFalse(ios_privacy["NSPrivacyTracking"])
        self.assertEqual(ios_privacy["NSPrivacyTrackingDomains"], [])
        collected = {
            entry["NSPrivacyCollectedDataType"]: entry
            for entry in ios_privacy["NSPrivacyCollectedDataTypes"]
        }
        self.assertEqual(
            set(collected),
            {
                "NSPrivacyCollectedDataTypePreciseLocation",
                "NSPrivacyCollectedDataTypeDeviceID",
                "NSPrivacyCollectedDataTypeUserID",
                "NSPrivacyCollectedDataTypeOtherUserContent",
                "NSPrivacyCollectedDataTypeProductInteraction",
                "NSPrivacyCollectedDataTypeName",
                "NSPrivacyCollectedDataTypeEmailAddress",
                "NSPrivacyCollectedDataTypePhotosorVideos",
                "NSPrivacyCollectedDataTypeFitness",
                "NSPrivacyCollectedDataTypeContacts",
            },
        )
        for entry in collected.values():
            self.assertTrue(entry["NSPrivacyCollectedDataTypeLinked"])
            self.assertFalse(entry["NSPrivacyCollectedDataTypeTracking"])
            self.assertEqual(
                entry["NSPrivacyCollectedDataTypePurposes"],
                ["NSPrivacyCollectedDataTypePurposeAppFunctionality"],
            )

        accessed = {
            entry["NSPrivacyAccessedAPIType"]: set(
                entry["NSPrivacyAccessedAPITypeReasons"]
            )
            for entry in ios_privacy["NSPrivacyAccessedAPITypes"]
        }
        self.assertEqual(
            accessed,
            {
                "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
                "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1"},
            },
        )
        self.assertFalse(watch_privacy["NSPrivacyTracking"])
        self.assertEqual(watch_privacy["NSPrivacyCollectedDataTypes"], [])
        self.assertEqual(watch_privacy["NSPrivacyAccessedAPITypes"], [])

    def test_watch_app_has_a_platform_icon_and_release_assets(self):
        icon_contents = json.loads(
            (
                IOS_PROJECT
                / "BikeComputer"
                / "Assets.xcassets"
                / "AppIcon.appiconset"
                / "Contents.json"
            ).read_text()
        )
        watch_icons = [
            image
            for image in icon_contents["images"]
            if image.get("platform") == "watchos"
        ]
        self.assertEqual(len(watch_icons), 1)
        self.assertEqual(watch_icons[0]["size"], "1024x1024")
        self.assertTrue(watch_icons[0].get("filename"))
        assets = IOS_PROJECT / "BikeComputer" / "Assets.xcassets"
        family_icons = {}
        for family in ("AppIcon", "AppIconDev"):
            folder = assets / (family + ".appiconset")
            images = json.loads((folder / "Contents.json").read_text())["images"]
            phone = [image for image in images if image.get("platform") == "ios"]
            watch = [image for image in images if image.get("platform") == "watchos"]
            self.assertEqual(len(watch), 1)
            self.assertEqual(len({image["filename"] for image in phone}), 1,
                             "Each app family keeps its artwork in every iPhone appearance")
            data = (folder / watch[0]["filename"]).read_bytes()
            self.assertEqual(data[:8], b"\x89PNG\r\n\x1a\n", "Watch launcher artwork must be PNG")
            self.assertEqual(int.from_bytes(data[16:20], "big"), 1024)
            self.assertEqual(int.from_bytes(data[20:24], "big"), 1024)
            stored = {path.name for path in folder.iterdir()
                      if path.name != "Contents.json" and not path.name.startswith(".")}
            self.assertEqual(stored, {image["filename"] for image in images},
                             "Icon sets contain only artwork they assign")
            family_icons[family] = data
        self.assertNotEqual(family_icons["AppIcon"], family_icons["AppIconDev"],
                            "Production and Dev must have distinct Watch launcher artwork")

        project = (
            IOS_PROJECT / "BikeComputer.xcodeproj" / "project.pbxproj"
        ).read_text()
        self.assertIn("Assets.xcassets in Resources", project)
        self.assertEqual(
            project.count(
                "CODE_SIGN_ENTITLEMENTS = "
                "BikeComputer/BikeComputerSocial.entitlements;"
            ),
            2,
            "iPhone Debug and Release must include Apple sign-in, push and private social Keychain access",
        )
        self.assertEqual(
            project.count(
                "CODE_SIGN_ENTITLEMENTS = "
                "BikeComputerWatch/BikeComputerWatch.entitlements;"
            ),
            2,
            "Watch Debug and Release must both reference HealthKit entitlements",
        )
        self.assertEqual(
            project.count(
                'ASSETCATALOG_COMPILER_APPICON_NAME = "$(BICINO_APP_ICON_NAME)";'
            ),
            4,
            "iPhone and Watch Debug and Release must select their configured app icon",
        )
        self.assertEqual(
            project.count("ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;"),
            0,
            "Watch must inherit the app-family icon instead of hardcoding production",
        )

        required_files = [
            REPO_ROOT / "ios-app" / "PRIVACY_POLICY.md",
            REPO_ROOT / "ios-app" / "README.md",
            REPO_ROOT / "docs" / "app-store-privacy-disclosures.md",
            REPO_ROOT
            / "docs"
            / "releases"
            / "watchos-workout-companion.md",
            REPO_ROOT
            / "ios-app"
            / "AppStoreScreenshots"
            / "public"
            / "screenshots"
            / "watch"
            / "01-live-ride-stats.png",
            REPO_ROOT
            / "ios-app"
            / "AppStoreScreenshots"
            / "public"
            / "screenshots"
            / "watch"
            / "02-performance-stats.png",
        ]
        for path in required_files:
            self.assertTrue(path.is_file(), path)

        validation_issue_url = (
            "https://github.com/seichris/open-bike-computer/issues/117"
        )
        self.assertIn(
            validation_issue_url,
            (REPO_ROOT / "ios-app" / "README.md").read_text(),
        )
        self.assertIn(
            validation_issue_url,
            (
                REPO_ROOT
                / "docs"
                / "releases"
                / "watchos-workout-companion.md"
            ).read_text(),
        )

    def test_screenshot_release_package_is_available_for_manual_verification(self):
        screenshot_root = REPO_ROOT / "ios-app" / "AppStoreScreenshots"
        provenance = json.loads(
            (
                screenshot_root
                / "exports"
                / "app-store-screenshots"
                / "_provenance.json"
            ).read_text()
        )
        source_paths = {entry["path"] for entry in provenance["sources"]}
        self.assertEqual(provenance["schemaVersion"], 1)
        self.assertIn("src/app/page.tsx", source_paths)
        self.assertIn("src/app/styles.css", source_paths)
        self.assertIn(
            "public/screenshots/watch/01-live-ride-stats.png",
            source_paths,
        )
        self.assertIn(
            "public/screenshots/watch/02-performance-stats.png",
            source_paths,
        )
        self.assertIn("scripts/export-playwright.ts", source_paths)
        self.assertIn("scripts/release-package.ts", source_paths)

        package = json.loads((screenshot_root / "package.json").read_text())
        self.assertEqual(
            package["scripts"]["verify:release"],
            "tsx scripts/release-package.ts",
        )
        workflow = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text()
        self.assertNotIn("app-store-screenshots:", workflow)


if __name__ == "__main__":
    unittest.main()
