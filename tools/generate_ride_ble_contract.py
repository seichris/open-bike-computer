#!/usr/bin/env python3
"""Generate the Swift/C++ fixed BLE contract from one reviewed JSON source."""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "protocol" / "ride-ble-contract-v1.json"
SWIFT_OUTPUT = (
    ROOT
    / "ios-app"
    / "BikeComputer"
    / "RideShared"
    / "RideBLEProtocol.generated.swift"
)
CPP_OUTPUT = (
    ROOT
    / "esp32"
    / "lib"
    / "ble_navigation"
    / "ride_ble_protocol.generated.hpp"
)


def upper(name: str) -> str:
    return name.upper()


def camel(name: str) -> str:
    parts = name.split("_")
    return parts[0] + "".join(part.title() for part in parts[1:])


def pascal(name: str) -> str:
    return "".join(part.title() for part in name.split("_"))


def load_contract() -> dict:
    contract = json.loads(SOURCE.read_text(encoding="utf-8"))
    if contract.get("schema_version") != 1:
        raise SystemExit("unsupported ride BLE contract schema")
    uuid_pattern = re.compile(
        r"^(?:[0-9A-F]{4}|[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-"
        r"[0-9A-F]{4}-[0-9A-F]{12})$"
    )
    for value in [contract["service_uuid"], *contract["characteristics"].values()]:
        if not uuid_pattern.fullmatch(value):
            raise SystemExit(f"invalid uppercase UUID: {value}")
    caps = contract["capabilities"]
    for features in (caps["features"], caps["extended_features"]):
        bits = [entry["bit"] for entry in features.values()]
        if len(bits) != len(set(bits)) or any(bit < 0 or bit > 31 for bit in bits):
            raise SystemExit("capability bits must be unique UInt32 positions per word")
        if any(not 1 <= entry["minimum_client_version"] <= caps["current_client_version"]
               for entry in features.values()):
            raise SystemExit("capabilities cannot require a future client version")
    if set(caps["features"]) & set(caps["extended_features"]):
        raise SystemExit("capability names must be unique across words")
    if set(caps["features"]) & {"extended_" + name for name in caps["extended_features"]}:
        raise SystemExit("main-word names must not collide with generated extended-word names")
    if caps["extended_feature_tlv_type"] in (1, contract["screen_configuration"]["capability_tlv_type"]):
        raise SystemExit("extended features must have a distinct TLV type")
    board_display = contract["board_display_metadata"]
    if board_display["tlv_type"] in (
        1,
        contract["screen_configuration"]["capability_tlv_type"],
        caps["extended_feature_tlv_type"],
    ):
        raise SystemExit("board display metadata must have a distinct CAP2 TLV type")
    if board_display["payload_bytes"] != 8 or board_display["version"] != 1:
        raise SystemExit("board display metadata v1 requires an eight-byte payload")
    if "board_display_metadata" not in caps["extended_features"]:
        raise SystemExit("board display metadata needs its extended capability bit")
    position_source = contract["position_source_metadata"]
    if position_source["tlv_type"] in (
        1,
        contract["screen_configuration"]["capability_tlv_type"],
        caps["extended_feature_tlv_type"],
        board_display["tlv_type"],
    ):
        raise SystemExit("position source metadata must have a distinct CAP2 TLV type")
    if position_source["payload_bytes"] != 4 or position_source["version"] != 1:
        raise SystemExit("position source metadata v1 requires a four-byte payload")
    if "position_source_metadata" not in caps["extended_features"]:
        raise SystemExit("position source metadata needs its extended capability bit")
    battery_saving = contract["navigation_battery_saving"]
    if not 1 <= battery_saving["tlv_type"] <= 255 or battery_saving["tlv_type"] in (
        1,
        contract["screen_configuration"]["capability_tlv_type"],
        caps["extended_feature_tlv_type"],
        board_display["tlv_type"],
        position_source["tlv_type"],
    ):
        raise SystemExit("navigation battery saving must have a distinct CAP2 TLV type")
    if battery_saving["payload_bytes"] != 1 or not 1 <= battery_saving["setting_id"] <= 255:
        raise SystemExit("navigation battery saving requires a byte setting ID and payload")
    language = contract["device_language"]
    if language["tlv_type"] in (
        1,
        contract["screen_configuration"]["capability_tlv_type"],
        caps["extended_feature_tlv_type"],
        board_display["tlv_type"],
        position_source["tlv_type"],
        battery_saving["tlv_type"],
    ) or not 1 <= language["tlv_type"] <= 255:
        raise SystemExit("device language must have a distinct CAP2 TLV type")
    if language["version"] != 1 or language["payload_bytes"] != 5:
        raise SystemExit("device language v1 requires a five-byte payload")
    if (not 1 <= language["setting_id"] <= 255
            or language["setting_id"] == battery_saving["setting_id"]):
        raise SystemExit("device language needs its own byte setting ID")
    if "device_language_v1" not in caps["extended_features"]:
        raise SystemExit("device language needs its extended capability bit")
    theme = contract["map_theme"]
    if theme["tlv_type"] in (
        1,
        contract["screen_configuration"]["capability_tlv_type"],
        caps["extended_feature_tlv_type"],
        board_display["tlv_type"],
        position_source["tlv_type"],
        battery_saving["tlv_type"],
        language["tlv_type"],
    ) or not 1 <= theme["tlv_type"] <= 255:
        raise SystemExit("map theme must have a distinct CAP2 TLV type")
    if (theme["payload_bytes"] != 1 or not 1 <= theme["setting_id"] <= 255
            or theme["setting_id"] in (battery_saving["setting_id"], language["setting_id"])):
        raise SystemExit("map theme requires a one-byte payload and its own byte setting ID")
    # Theme numbers are stored in NVS and sent as a setting value.
    if theme["themes"] != {"night": 0, "day": 1}:
        raise SystemExit("map theme numbers must remain unchanged")
    languages = language["languages"]
    # Language IDs are stored in NVS and sent as a setting value: append-only.
    if list(languages.items())[:7] != [("en", 0), ("de", 1), ("es", 2), ("fr", 3),
                                        ("it", 4), ("zh-Hans", 5), ("zh-Hant", 6)]:
        raise SystemExit("device language IDs 0...6 must remain unchanged")
    if sorted(languages.values()) != list(range(len(languages))) or len(languages) > 16:
        raise SystemExit("device language IDs must be dense and fit the 16-bit set")
    letter_sets = language["letter_sets"]
    if [entry["id"] for entry in letter_sets.values()] != list(range(len(letter_sets))):
        raise SystemExit("letter set IDs must be dense and in order")
    previous = None
    for name, entry in letter_sets.items():
        if entry.get("extends") != previous:
            raise SystemExit(f"letter set {name} must extend the one before it")
        if any(len(pair) != 2 or not 0x20 <= pair[0] <= pair[1] <= 0x10FFFF
               for pair in entry["ranges"]):
            raise SystemExit(f"letter set {name} has an invalid range")
        previous = name
    if language["instruction_part_separator"] not in range(0x01, 0x20) or \
            language["instruction_part_separator"] in (0x09, 0x0A, 0x0D):
        raise SystemExit("the instruction separator must be an unprintable control byte")
    if not 63 <= language["maximum_instruction_part_bytes"] <= 200:
        raise SystemExit("an instruction part must hold 63...200 bytes")
    requests = contract["device_requests"]
    for key, value in requests.items():
        if len(value.encode("ascii")) != 4:
            raise SystemExit(f"{key} must be exactly four ASCII bytes")
    reference_track = contract["route_reference_track"]
    if len(reference_track["magic"].encode("ascii")) != 4:
        raise SystemExit("route_reference_track.magic must be four ASCII bytes")
    if reference_track["magic"] in requests.values():
        raise SystemExit("route reference track frames need their own magic")
    if reference_track["version"] != 1 or reference_track["header_bytes"] != 6:
        raise SystemExit("route reference track v1 requires a six-byte header")
    if reference_track["operations"] != {"clear": 0, "set": 1}:
        raise SystemExit("route reference track operations must be clear=0, set=1")
    if not 2 <= reference_track["minimum_points"] <= reference_track["maximum_points"] <= 64:
        raise SystemExit("route reference track points must be 2...64")
    largest_frame = (reference_track["header_bytes"] + 8 +
                     4 * (reference_track["maximum_points"] - 1))
    if largest_frame > 512 - contract["protected_frame_overhead"]:
        raise SystemExit("the largest route reference track frame must fit one protected write")
    if not 23 <= reference_track["minimum_mtu"] <= 517:
        raise SystemExit("route reference track minimum MTU must be a valid ATT MTU")
    if "route_reference_track_v1" not in caps["extended_features"]:
        raise SystemExit("route reference track needs its extended capability bit")
    delivery = contract["application_delivery"]
    for key in ("command_magic", "ack_magic"):
        if len(delivery[key].encode("ascii")) != 4:
            raise SystemExit(f"{key} must be exactly four ASCII bytes")
    if delivery["command_header_bytes"] != 28 or delivery["ack_bytes"] != 32:
        raise SystemExit("application delivery v1 requires 28-byte commands and 32-byte ACKs")
    if not 1 <= delivery["maximum_group_members"] <= 8:
        raise SystemExit("application groups must contain between one and eight members")
    if delivery["completed_replay_window"] < 1:
        raise SystemExit("application replay window must retain at least one result")
    widgets = contract["ride_stats_widgets"]
    if sorted(widgets.values()) != list(range(22)):
        raise SystemExit("Ride Stats widgets must retain their append-only v1 IDs 0...21")
    screen_types = contract["screen_types"]
    legacy_screen_types = ("map", "navigation", "ride_stats",
                           "map_plus_navigation", "battery_status", "world_radio",
                           "elevation")
    if any(screen_types.get(name) != value
           for value, name in enumerate(legacy_screen_types)):
        raise SystemExit("legacy screen setting IDs 0...6 must remain unchanged")
    configurable_types = ("nearby", "speed", "power_cadence", "clock", "music")
    if any(screen_types.get(name) != value
           for value, name in enumerate(configurable_types, start=7)):
        raise SystemExit("configurable screen IDs 7 through 11 must remain unchanged")
    values = list(screen_types.values())
    if (not screen_types or len(values) != len(set(values))
            or any(type(value) is not int or not 0 <= value < 32 for value in values)
            or any(not re.fullmatch(r"[a-z][a-z0-9_]*", name) for name in screen_types)):
        raise SystemExit("screen types must have unique configurable-screen UInt32 bit positions")
    screen_configuration = contract["screen_configuration"]
    if screen_configuration["schema_version"] != 1:
        raise SystemExit("unsupported screen configuration schema")
    for key in ("request_magic", "upload_magic", "download_magic", "ack_magic"):
        if len(screen_configuration[key].encode("ascii")) != 4:
            raise SystemExit(f"screen_configuration.{key} must be four ASCII bytes")
    if not 1 <= screen_configuration["maximum_instances"] <= 16:
        raise SystemExit("screen configuration instance limit must be 1...16")
    if not 1 <= screen_configuration["maximum_name_bytes"] <= 255:
        raise SystemExit("screen configuration name limit must fit UInt8")
    if screen_configuration["ride_stats_slot_count"] != 7:
        raise SystemExit("screen configuration v1 requires seven Ride Stats slots")
    if not 1 <= screen_configuration["maximum_document_bytes"] <= 4096:
        raise SystemExit("screen configuration document limit must be 1...4096")
    if sorted(screen_configuration["results"].values()) != list(range(7)):
        raise SystemExit("screen configuration results must be stable values 0...6")
    magic_keys = ("request_magic", "upload_magic", "download_magic", "ack_magic",
                  "activation_magic", "activation_result_magic")
    for key in magic_keys[4:]:
        if len(screen_configuration[key].encode("ascii")) != 4:
            raise SystemExit(f"screen_configuration.{key} must be four ASCII bytes")
    if len({screen_configuration[key] for key in magic_keys}) != len(magic_keys):
        raise SystemExit("screen configuration frames need distinct magics")
    if not 1 <= screen_configuration["maximum_activation_types"] <= len(screen_types):
        raise SystemExit("screen activation may name at most every screen type")
    if sorted(screen_configuration["activation_actions"].values()) != list(range(3)):
        raise SystemExit("screen activation actions must be stable values 0...2")
    if sorted(screen_configuration["activation_results"].values()) != list(range(6)):
        raise SystemExit("screen activation results must be stable values 0...5")
    if "screen_activation_v1" not in contract["capabilities"]["extended_features"]:
        raise SystemExit("screen activation needs its extended capability bit")
    command = bytes.fromhex(delivery["golden"]["command_hex"])
    acknowledgement = bytes.fromhex(delivery["golden"]["ack_hex"])
    if len(command) < delivery["command_header_bytes"]:
        raise SystemExit("application command golden is shorter than its header")
    if len(acknowledgement) != delivery["ack_bytes"]:
        raise SystemExit("application ACK golden length does not match contract")
    command_types = set(delivery["command_types"].values())
    results = set(delivery["results"].values())
    if (
        command[:4] != delivery["command_magic"].encode("ascii")
        or acknowledgement[:4] != delivery["ack_magic"].encode("ascii")
        or command[4] != delivery["version"]
        or acknowledgement[4] != delivery["version"]
        or command[5] not in command_types
        or acknowledgement[5] not in command_types
        or acknowledgement[6] not in results
        or acknowledgement[7] != 0
        or command[7] == 0
        or command[7] > delivery["maximum_group_members"]
        or command[6] >= command[7]
        or not any(command[8:24])
        or not any(acknowledgement[8:24])
        or int.from_bytes(command[24:28], "little") == 0
        or int.from_bytes(acknowledgement[24:28], "little") == 0
    ):
        raise SystemExit("application delivery goldens violate the v1 layout")
    return contract


def render_swift(contract: dict) -> str:
    caps = contract["capabilities"]
    delivery = contract["application_delivery"]
    screen_configuration = contract["screen_configuration"]
    lines = [
        "// Generated by tools/generate_ride_ble_contract.py. Do not edit.",
        "import Foundation",
        "",
        "nonisolated enum RideBLEGeneratedProtocolV1 {",
        f'    static let serviceUUID = "{contract["service_uuid"]}"',
    ]
    for name, value in contract["characteristics"].items():
        lines.append(f'    static let {camel(name)}UUID = "{value}"')
    lines.extend(
        [
            f"    static let protectedFrameOverhead = {contract['protected_frame_overhead']}",
            f'    static let capabilityRequestMagic = "{caps["request_magic"]}"',
            f'    static let capabilityResponseMagic = "{caps["response_magic"]}"',
            f"    static let capabilitySchemaVersion: UInt8 = {caps['response_schema_version']}",
            f"    static let currentClientVersion: UInt8 = {caps['current_client_version']}",
        ]
    )
    lines.append(f"    static let extendedFeatureTLVType: UInt8 = {caps['extended_feature_tlv_type']}")
    board_display = contract["board_display_metadata"]
    lines.extend(
        [
            f"    static let boardDisplayTLVType: UInt8 = {board_display['tlv_type']}",
            f"    static let boardDisplayVersion: UInt8 = {board_display['version']}",
            f"    static let boardDisplayPayloadBytes: UInt8 = {board_display['payload_bytes']}",
        ]
    )
    battery_saving = contract["navigation_battery_saving"]
    lines.extend(
        [
            f"    static let navigationBatterySavingTLVType: UInt8 = {battery_saving['tlv_type']}",
            f"    static let navigationBatterySavingPayloadBytes: UInt8 = {battery_saving['payload_bytes']}",
            f"    static let navigationBatterySavingSettingID: UInt8 = {battery_saving['setting_id']}",
        ]
    )
    position_source = contract["position_source_metadata"]
    lines.extend(
        [
            f"    static let positionSourceTLVType: UInt8 = {position_source['tlv_type']}",
            f"    static let positionSourceVersion: UInt8 = {position_source['version']}",
            f"    static let positionSourcePayloadBytes: UInt8 = {position_source['payload_bytes']}",
        ]
    )
    language = contract["device_language"]
    lines.extend(
        [
            f"    static let deviceLanguageTLVType: UInt8 = {language['tlv_type']}",
            f"    static let deviceLanguageVersion: UInt8 = {language['version']}",
            f"    static let deviceLanguagePayloadBytes: UInt8 = {language['payload_bytes']}",
            f"    static let deviceLanguageSettingID: UInt8 = {language['setting_id']}",
            f"    static let instructionPartSeparator: UInt8 = {language['instruction_part_separator']}",
            f"    static let maximumInstructionPartBytes = {language['maximum_instruction_part_bytes']}",
        ]
    )
    theme = contract["map_theme"]
    lines.extend(
        [
            f"    static let mapThemeTLVType: UInt8 = {theme['tlv_type']}",
            f"    static let mapThemePayloadBytes: UInt8 = {theme['payload_bytes']}",
            f"    static let mapThemeSettingID: UInt8 = {theme['setting_id']}",
        ]
    )
    for name, entry in caps["features"].items():
        lines.append(
            f"    static let {camel(name)}Feature: UInt32 = 1 << {entry['bit']}"
        )
        lines.append(
            f"    static let {camel(name)}MinimumClientVersion: UInt8 = "
            f"{entry['minimum_client_version']}"
        )
    # Extended-word bits restart at zero, so their names carry a distinct prefix:
    # an extended flag can never be mistaken for the main word's same-valued bit.
    for name, entry in caps["extended_features"].items():
        lines.append(
            f"    static let {camel('extended_' + name)}Feature: UInt32 = 1 << {entry['bit']}"
        )
        lines.append(
            f"    static let {camel('extended_' + name)}MinimumClientVersion: UInt8 = "
            f"{entry['minimum_client_version']}"
        )
    lines.extend(
        [
            f"    static let screenConfigurationSchemaVersion: UInt8 = {screen_configuration['schema_version']}",
            f"    static let screenConfigurationCapabilityTLVType: UInt8 = {screen_configuration['capability_tlv_type']}",
            f"    static let maximumScreenConfigurationInstances = {screen_configuration['maximum_instances']}",
            f"    static let maximumScreenConfigurationNameBytes = {screen_configuration['maximum_name_bytes']}",
            f"    static let rideStatsConfigurationSlotCount = {screen_configuration['ride_stats_slot_count']}",
            f"    static let maximumScreenConfigurationDocumentBytes = {screen_configuration['maximum_document_bytes']}",
            f'    static let screenConfigurationRequestMagic = "{screen_configuration["request_magic"]}"',
            f'    static let screenConfigurationUploadMagic = "{screen_configuration["upload_magic"]}"',
            f'    static let screenConfigurationDownloadMagic = "{screen_configuration["download_magic"]}"',
            f'    static let screenConfigurationAcknowledgementMagic = "{screen_configuration["ack_magic"]}"',
            f'    static let screenActivationMagic = "{screen_configuration["activation_magic"]}"',
            f'    static let screenActivationResultMagic = "{screen_configuration["activation_result_magic"]}"',
            f"    static let maximumScreenActivationTypes = {screen_configuration['maximum_activation_types']}",
        ]
    )
    requests = contract["device_requests"]
    lines.extend(
        [
            f'    static let workoutStartRequestMagic = "{requests["workout_start_magic"]}"',
            f'    static let destinationRequestMagic = "{requests["destination_magic"]}"',
            f'    static let worldRadioRequestMagic = "{requests["world_radio_request_magic"]}"',
            f'    static let worldRadioStatusMagic = "{requests["world_radio_status_magic"]}"',
            f'    static let routeElevationMagic = "{requests["route_elevation_magic"]}"',
            f'    static let routeElevationAcknowledgementMagic = "{requests["route_elevation_ack_magic"]}"',
            f'    static let applicationCommandMagic = "{delivery["command_magic"]}"',
            f'    static let applicationAcknowledgementMagic = "{delivery["ack_magic"]}"',
            f"    static let applicationDeliveryVersion: UInt8 = {delivery['version']}",
            f"    static let applicationCommandHeaderBytes = {delivery['command_header_bytes']}",
            f"    static let applicationAcknowledgementBytes = {delivery['ack_bytes']}",
            f"    static let maximumApplicationGroupMembers = {delivery['maximum_group_members']}",
            f"    static let completedApplicationReplayWindow = {delivery['completed_replay_window']}",
            f'    static let applicationCommandGoldenHex = "{delivery["golden"]["command_hex"]}"',
            f'    static let applicationAcknowledgementGoldenHex = "{delivery["golden"]["ack_hex"]}"',
            f'    static let routeReferenceTrackMagic = "{contract["route_reference_track"]["magic"]}"',
            f"    static let routeReferenceTrackVersion: UInt8 = {contract['route_reference_track']['version']}",
            f"    static let routeReferenceTrackHeaderBytes = {contract['route_reference_track']['header_bytes']}",
            f"    static let routeReferenceTrackMinimumPoints = {contract['route_reference_track']['minimum_points']}",
            f"    static let routeReferenceTrackMaximumPoints = {contract['route_reference_track']['maximum_points']}",
            f"    static let routeReferenceTrackMinimumMTU = {contract['route_reference_track']['minimum_mtu']}",
            "}",
            "",
            "enum RideBLEGeneratedProtectedChannelV1: UInt8, Sendable {",
        ]
    )
    for name, value in contract["protected_channels"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "enum RideBLEGeneratedControllerRoleV1: UInt8, Sendable {"])
    for name, value in contract["controller_roles"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "enum RideBLEApplicationCommandTypeV1: UInt8, Equatable, Sendable {"])
    for name, value in delivery["command_types"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "enum RideBLEApplicationResultV1: UInt8, Equatable, Sendable {"])
    for name, value in delivery["results"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "enum RideBLEScreenConfigurationResultV1: UInt8, Equatable, Sendable {"])
    for name, value in screen_configuration["results"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "nonisolated enum RideBLEScreenActivationActionV1: UInt8, Equatable, Sendable {"])
    for name, value in screen_configuration["activation_actions"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "nonisolated enum RideBLEScreenActivationResultV1: UInt8, Equatable, Sendable {"])
    for name, value in screen_configuration["activation_results"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", "", "nonisolated enum RideBLERouteReferenceTrackOperationV1: UInt8, Equatable, Sendable {"])
    for name, value in contract["route_reference_track"]["operations"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", ""])
    lines.append("nonisolated enum RideBLEMapThemeV1: UInt8, CaseIterable, Sendable {")
    for name, value in contract["map_theme"]["themes"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", ""])
    # Language IDs travel in CAP2 record 7 and map setting 42 (docs/ble-protocol.md).
    lines.append("nonisolated enum RideBLEDeviceLanguageV1: UInt8, CaseIterable, Codable, Sendable {")
    for code, value in contract["device_language"]["languages"].items():
        lines.append(f"    case {camel(code.replace('-', '_'))} = {value}")
    lines.extend(["", "    var code: String {", "        switch self {"])
    for code in contract["device_language"]["languages"]:
        lines.append(f'        case .{camel(code.replace("-", "_"))}: return "{code}"')
    lines.extend(["        }", "    }", "}", ""])
    # Each set holds the code points of the one it extends plus its own ranges.
    lines.append("nonisolated enum RideBLEDeviceLetterSetV1: UInt8, CaseIterable, Codable, Sendable {")
    for name, entry in contract["device_language"]["letter_sets"].items():
        lines.append(f"    case {camel(name)} = {entry['id']}")
    lines.extend(["", "    /// The code points the device's fonts hold for this set.",
                  "    var codePointRanges: [ClosedRange<UInt32>] {", "        switch self {"])
    accumulated = []
    for name, entry in contract["device_language"]["letter_sets"].items():
        accumulated = accumulated + [f"{low}...{high}" for low, high in entry["ranges"]]
        lines.append(f"        case .{camel(name)}: return [{', '.join(accumulated)}]")
    lines.extend(["        }", "    }", "}", ""])
    # The legacy screen-settings channel carries the released screens through
    # Elevation. Newer types are configurable-screen only and must never leak
    # into the old screen-settings channel.
    legacy_screen_types = ("map", "navigation", "ride_stats",
                           "map_plus_navigation", "battery_status", "world_radio",
                           "elevation")
    for enum_name, raw_type in (("RideBLEScreenTypeV1", "UInt8"),
                                ("RideBLELegacyScreenV1", "Int")):
        lines.append(f"nonisolated enum {enum_name}: {raw_type}, CaseIterable, Codable, Sendable {{")
        names = contract["screen_types"] if raw_type == "UInt8" else legacy_screen_types
        for name in names:
            value = contract["screen_types"][name]
            lines.append(f"    case {camel(name)} = {value}")
        if raw_type == "Int":
            lines.extend(["", "    var wireType: RideBLEScreenTypeV1 {", "        switch self {"])
            for name in legacy_screen_types:
                lines.append(f"        case .{camel(name)}: return .{camel(name)}")
            lines.extend(["        }", "    }"])
        lines.extend(["}", ""])
    # The transport layer also needs queue-expiry constants without importing
    # HealthKit or the higher-level workout model. Both projections share input.
    lines.extend(["", "extension RideBLEGeneratedProtocolV1 {"])
    for name, value in contract["workout_zones"].items():
        if type(value) is int:
            lines.append(f"    static let workoutZone{pascal(name)} = {value}")
    for name, value in contract["workout_zones"]["offsets"].items():
        lines.append(f"    static let workoutZoneOffset{pascal(name)} = {value}")
    lines.extend(["}", ""])
    lines.extend(["nonisolated enum RideBLERideStatsWidgetV1: UInt8, CaseIterable, Codable, Sendable {"])
    for name, value in contract["ride_stats_widgets"].items():
        lines.append(f"    case {camel(name)} = {value}")
    lines.extend(["}", ""])
    return "\n".join(lines)


def render_cpp(contract: dict) -> str:
    caps = contract["capabilities"]
    delivery = contract["application_delivery"]
    screen_configuration = contract["screen_configuration"]
    lines = [
        "// Generated by tools/generate_ride_ble_contract.py. Do not edit.",
        "#pragma once",
        "",
        "#include <cstddef>",
        "#include <cstdint>",
        "",
        "namespace ride_ble_protocol_generated {",
        f'inline constexpr char SERVICE_UUID[] = "{contract["service_uuid"]}";',
    ]
    for name, value in contract["characteristics"].items():
        lines.append(f'inline constexpr char {upper(name)}_UUID[] = "{value}";')
    lines.extend(
        [
            f"inline constexpr std::size_t PROTECTED_FRAME_OVERHEAD = {contract['protected_frame_overhead']};",
            f"inline constexpr uint8_t CAPABILITY_SCHEMA_VERSION = {caps['response_schema_version']};",
            f"inline constexpr uint8_t CURRENT_CLIENT_VERSION = {caps['current_client_version']};",
        ]
    )
    lines.append(f"inline constexpr uint8_t EXTENDED_FEATURE_TLV_TYPE = {caps['extended_feature_tlv_type']};")
    for name in ("tlv_type", "version", "payload_bytes"):
        lines.append(f"inline constexpr uint8_t BOARD_DISPLAY_{upper(name)} = {contract['board_display_metadata'][name]};")
    for name in ("tlv_type", "version", "payload_bytes"):
        lines.append(f"inline constexpr uint8_t POSITION_SOURCE_{upper(name)} = {contract['position_source_metadata'][name]};")
    for name in ("tlv_type", "payload_bytes", "setting_id"):
        lines.append(f"inline constexpr uint8_t NAVIGATION_BATTERY_SAVING_{upper(name)} = {contract['navigation_battery_saving'][name]};")
    for name in ("tlv_type", "version", "payload_bytes", "setting_id"):
        lines.append(f"inline constexpr uint8_t DEVICE_LANGUAGE_{upper(name)} = {contract['device_language'][name]};")
    for name in ("tlv_type", "payload_bytes", "setting_id"):
        lines.append(f"inline constexpr uint8_t MAP_THEME_{upper(name)} = {contract['map_theme'][name]};")
    lines.append(f"inline constexpr uint8_t DEVICE_LANGUAGE_COUNT = {len(contract['device_language']['languages'])};")
    lines.append(f"inline constexpr char INSTRUCTION_PART_SEPARATOR = '\\x{contract['device_language']['instruction_part_separator']:02X}';")
    lines.append(f"inline constexpr std::size_t MAXIMUM_INSTRUCTION_PART_BYTES = {contract['device_language']['maximum_instruction_part_bytes']};")
    for name, entry in caps["features"].items():
        lines.append(
            f"inline constexpr uint32_t {upper(name)}_FEATURE = 1UL << {entry['bit']};"
        )
        lines.append(
            f"inline constexpr uint8_t {upper(name)}_MINIMUM_CLIENT_VERSION = "
            f"{entry['minimum_client_version']};"
        )
    # Extended-word bits restart at zero; the EXTENDED_ prefix keeps them from
    # being OR'd into the main CAP2 word, where the same value means another feature.
    for name, entry in caps["extended_features"].items():
        lines.append(
            f"inline constexpr uint32_t EXTENDED_{upper(name)}_FEATURE = 1UL << {entry['bit']};"
        )
        lines.append(
            f"inline constexpr uint8_t EXTENDED_{upper(name)}_MINIMUM_CLIENT_VERSION = "
            f"{entry['minimum_client_version']};"
        )
    # Every allocated bit, so board policies must classify each new feature.
    all_features = " | ".join(f"{upper(name)}_FEATURE" for name in caps["features"])
    all_extended = " | ".join(f"EXTENDED_{upper(name)}_FEATURE" for name in caps["extended_features"])
    lines.append(f"inline constexpr uint32_t ALL_FEATURES = {all_features};")
    lines.append(f"inline constexpr uint32_t ALL_EXTENDED_FEATURES = {all_extended};")
    requests = contract["device_requests"]
    lines.extend(
        [
            f'inline constexpr char WORKOUT_START_REQUEST_MAGIC[] = "{requests["workout_start_magic"]}";',
            f'inline constexpr char DESTINATION_REQUEST_MAGIC[] = "{requests["destination_magic"]}";',
            f'inline constexpr char WORLD_RADIO_REQUEST_MAGIC[] = "{requests["world_radio_request_magic"]}";',
            f'inline constexpr char WORLD_RADIO_STATUS_MAGIC[] = "{requests["world_radio_status_magic"]}";',
            f'inline constexpr char ROUTE_ELEVATION_MAGIC[] = "{requests["route_elevation_magic"]}";',
            f'inline constexpr char ROUTE_ELEVATION_ACK_MAGIC[] = "{requests["route_elevation_ack_magic"]}";',
            f"inline constexpr uint8_t SCREEN_CONFIGURATION_SCHEMA_VERSION = {screen_configuration['schema_version']};",
            f"inline constexpr uint8_t SCREEN_CONFIGURATION_CAPABILITY_TLV_TYPE = {screen_configuration['capability_tlv_type']};",
            f"inline constexpr std::size_t MAXIMUM_SCREEN_CONFIGURATION_INSTANCES = {screen_configuration['maximum_instances']};",
            f"inline constexpr std::size_t MAXIMUM_SCREEN_CONFIGURATION_NAME_BYTES = {screen_configuration['maximum_name_bytes']};",
            f"inline constexpr std::size_t RIDE_STATS_CONFIGURATION_SLOT_COUNT = {screen_configuration['ride_stats_slot_count']};",
            f"inline constexpr std::size_t MAXIMUM_SCREEN_CONFIGURATION_DOCUMENT_BYTES = {screen_configuration['maximum_document_bytes']};",
            f'inline constexpr char SCREEN_CONFIGURATION_REQUEST_MAGIC[] = "{screen_configuration["request_magic"]}";',
            f'inline constexpr char SCREEN_CONFIGURATION_UPLOAD_MAGIC[] = "{screen_configuration["upload_magic"]}";',
            f'inline constexpr char SCREEN_CONFIGURATION_DOWNLOAD_MAGIC[] = "{screen_configuration["download_magic"]}";',
            f'inline constexpr char SCREEN_CONFIGURATION_ACK_MAGIC[] = "{screen_configuration["ack_magic"]}";',
            f'inline constexpr char SCREEN_ACTIVATION_MAGIC[] = "{screen_configuration["activation_magic"]}";',
            f'inline constexpr char SCREEN_ACTIVATION_RESULT_MAGIC[] = "{screen_configuration["activation_result_magic"]}";',
            f"inline constexpr std::size_t MAXIMUM_SCREEN_ACTIVATION_TYPES = {screen_configuration['maximum_activation_types']};",
        ]
    )
    lines.extend(
        [
            f"inline constexpr uint16_t SOURCE_HEALTH_MASK = {sum(1 << bit for bit in contract['automation_source_health'].values())};",
            *[f"inline constexpr uint16_t SOURCE_HEALTH_{upper(name)} = 1U << {bit};" for name, bit in contract['automation_source_health'].items()],
            f'inline constexpr char APPLICATION_COMMAND_MAGIC[] = "{delivery["command_magic"]}";',
            f'inline constexpr char APPLICATION_ACK_MAGIC[] = "{delivery["ack_magic"]}";',
            f"inline constexpr uint8_t APPLICATION_DELIVERY_VERSION = {delivery['version']};",
            f"inline constexpr std::size_t APPLICATION_COMMAND_HEADER_BYTES = {delivery['command_header_bytes']};",
            f"inline constexpr std::size_t APPLICATION_ACK_BYTES = {delivery['ack_bytes']};",
            f"inline constexpr uint8_t MAXIMUM_APPLICATION_GROUP_MEMBERS = {delivery['maximum_group_members']};",
            f"inline constexpr std::size_t COMPLETED_APPLICATION_REPLAY_WINDOW = {delivery['completed_replay_window']};",
            f'inline constexpr char APPLICATION_COMMAND_GOLDEN_HEX[] = "{delivery["golden"]["command_hex"]}";',
            f'inline constexpr char APPLICATION_ACK_GOLDEN_HEX[] = "{delivery["golden"]["ack_hex"]}";',
            f'inline constexpr char ROUTE_REFERENCE_TRACK_MAGIC[] = "{contract["route_reference_track"]["magic"]}";',
            f"inline constexpr uint8_t ROUTE_REFERENCE_TRACK_VERSION = {contract['route_reference_track']['version']};",
            f"inline constexpr std::size_t ROUTE_REFERENCE_TRACK_HEADER_BYTES = {contract['route_reference_track']['header_bytes']};",
            f"inline constexpr std::size_t ROUTE_REFERENCE_TRACK_MINIMUM_POINTS = {contract['route_reference_track']['minimum_points']};",
            f"inline constexpr std::size_t ROUTE_REFERENCE_TRACK_MAXIMUM_POINTS = {contract['route_reference_track']['maximum_points']};",
            f"inline constexpr uint16_t ROUTE_REFERENCE_TRACK_MINIMUM_MTU = {contract['route_reference_track']['minimum_mtu']};",
            "",
            "enum class ProtectedChannel : uint8_t {",
        ]
    )
    for name, value in contract["protected_channels"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class ControllerRole : uint8_t {"])
    for name, value in contract["controller_roles"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class ApplicationCommandType : uint8_t {"])
    for name, value in delivery["command_types"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class ApplicationResult : uint8_t {"])
    for name, value in delivery["results"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class ScreenConfigurationResult : uint8_t {"])
    for name, value in screen_configuration["results"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class ScreenActivationAction : uint8_t {"])
    for name, value in screen_configuration["activation_actions"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class ScreenActivationResult : uint8_t {"])
    for name, value in screen_configuration["activation_results"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class RouteReferenceTrackOperation : uint8_t {"])
    for name, value in contract["route_reference_track"]["operations"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class MapTheme : uint8_t {"])
    for name, value in contract["map_theme"]["themes"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "enum class DeviceLanguage : uint8_t {"])
    for code, value in contract["device_language"]["languages"].items():
        lines.append(f"  {pascal(code.replace('-', '_'))} = {value},")
    lines.extend(["};", "", "enum class DeviceLetterSet : uint8_t {"])
    for name, entry in contract["device_language"]["letter_sets"].items():
        lines.append(f"  {pascal(name)} = {entry['id']},")
    lines.extend(["};", "", "enum class ScreenType : uint8_t {"])
    for name, value in contract["screen_types"].items():
        lines.append(f"  {pascal(name)} = {value},")
    # Existing configuration payload code uses this spelling. It is an alias,
    # not an independently assigned wire value.
    lines.append("  MapNavigation = MapPlusNavigation,")
    lines.extend(["};", "", "enum class RideStatsWidget : uint8_t {"])
    for name, value in contract["ride_stats_widgets"].items():
        lines.append(f"  {pascal(name)} = {value},")
    lines.extend(["};", "", "} // namespace ride_ble_protocol_generated", ""])
    return "\n".join(lines)


def render_zone_contract(contract: dict, swift: bool) -> str:
    zone = contract["workout_zones"]
    if (zone["header_bytes"] != 32 or zone["minimum_zones"] != 3 or zone["maximum_zones"] != 9
            or zone["maximum_frame_bytes"] != 132 or zone["version"] != 1 or zone["frame_kind"] != 5
            or zone["flags"] != {"final": 1, "lower_bound_zero": 2, "durations": 4}
            or zone["metrics"] != {"heart_rate": 1, "cycling_power": 2}
            or zone["offsets"]["boundaries"] != zone["header_bytes"]):
        raise SystemExit("workout zone wire v1 requires its reviewed fixed layout")
    values = {key: value for key, value in zone.items() if type(value) is int}
    for category in ("flags", "metrics", "sources", "offsets"):
        values.update({category.rstrip("s") + "_" + key: value for key, value in zone[category].items()})
    if swift:
        return ("// Generated by tools/generate_ride_ble_contract.py. Do not edit.\n"
                "nonisolated enum WorkoutZoneWireV1 {\n"
                + "".join(f"    static let {camel(key)} = {value}\n" for key, value in values.items())
                + "}\n")
    # Firmware defines VERSION as its build-identity string. A namespace does
    # not protect a C++ identifier from preprocessor macro expansion.
    cpp_values = {("zone_wire_version" if key == "version" else key): value
                  for key, value in values.items()}
    return ("// Generated by tools/generate_ride_ble_contract.py. Do not edit.\n"
            "#pragma once\n#include <cstddef>\n#include <cstdint>\n"
            "namespace workout_zone_wire {\n"
            + "".join(f"inline constexpr uint32_t {upper(key)} = {value};\n" for key, value in cpp_values.items())
            + "} // namespace workout_zone_wire\n")


def update(path: Path, content: str, check: bool) -> bool:
    existing = path.read_text(encoding="utf-8") if path.exists() else None
    if existing == content:
        return True
    if check:
        print(f"generated BLE contract is stale: {path.relative_to(ROOT)}")
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    print(f"generated {path.relative_to(ROOT)}")
    return True


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    contract = load_contract()
    outputs = (
        (ROOT / "ios-app/BikeComputer/WorkoutShared/WorkoutZoneWire.generated.swift", render_zone_contract(contract, True)),
        (ROOT / "esp32/lib/ble_navigation/workout_zone_wire.generated.hpp", render_zone_contract(contract, False)),
        (SWIFT_OUTPUT, render_swift(contract)),
        (CPP_OUTPUT, render_cpp(contract)),
        (ROOT / "ios-app/BikeComputer/WorkoutShared/RideAutomationSourceHealth.generated.swift",
         "// Generated by tools/generate_ride_ble_contract.py. Do not edit.\n"
         "nonisolated enum RideAutomationSourceHealth {\n"
         + "".join(f"    static let {camel(name)}: UInt16 = 1 << {bit}\n"
                   for name, bit in contract["automation_source_health"].items())
         + f"    static let mask: UInt16 = {sum(1 << bit for bit in contract['automation_source_health'].values())}\n"
         + "}\n"),
    )
    results = [update(path, content, args.check) for path, content in outputs]
    return 0 if all(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
