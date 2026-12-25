#!/usr/bin/env python3
"""Where the PWR-key deep-sleep wake hooks into the firmware.

The decisions of the feature run on the host (test_pwr_key_wake_policy.cpp,
test_pmu_key_poll_program.cpp). What those cannot see is the order of a few
calls in target-only code, and every one of them is a safety property:

- the PMU is armed while the I2C driver still owns the bus, and the bus pins
  are lent to the coprocessor only after the driver released them;
- BOOT is configured as a wake input first and on its own, so a failure of the
  PWR-key path leaves the board waking exactly as it did before;
- the pins come back before anything else in setup() configures a pin;
- every reader of the PMIC key events passes the wake-press gate;
- the feature has no PMIC access of its own and no second way into sleep.
"""

import pathlib
import re
import unittest

ESP32 = pathlib.Path(__file__).resolve().parents[2]


def source(relative: str) -> str:
    """The file without comments, so prose cannot satisfy a check."""
    text = (ESP32 / relative).read_text()
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def body(text: str, signature: str) -> str:
    """The brace block of the one function defined with this signature."""
    assert text.count(signature) == 1, (signature, text.count(signature))
    opening = text.index("{", text.index(signature))
    depth = 0
    for position in range(opening, len(text)):
        if text[position] == "{":
            depth += 1
        elif text[position] == "}":
            depth -= 1
            if depth == 0:
                return text[opening + 1:position]
    raise AssertionError(f"unterminated body of {signature}")


def statements(block: str) -> list[str]:
    return [part.strip() for part in block.split(";") if part.strip()]


class PwrKeyWakeContract(unittest.TestCase):
    def test_feature_is_off_unless_a_profile_asks_for_it(self):
        policy = (ESP32 / "lib/power/pwr_key_wake_policy.hpp").read_text()
        self.assertIn(
            "#ifndef PWR_KEY_DEEP_SLEEP_WAKE\n"
            "#define PWR_KEY_DEEP_SLEEP_WAKE 0\n"
            "#endif\n",
            policy,
        )
        # The target-only file is one conditional block from top to bottom.
        lines = [
            line for line in source("lib/power/pwr_key_wake.cpp").splitlines()
            if line.strip()
        ]
        self.assertEqual(lines[0], '#include "pwr_key_wake.hpp"')
        self.assertEqual(lines[1], "#if PWR_KEY_DEEP_SLEEP_WAKE")
        self.assertEqual(lines[-1].strip(), "#endif")
        depth = 0
        for index, line in enumerate(lines[1:], start=1):
            directive = line.strip()
            if re.match(r"#\s*if", directive):
                depth += 1
            elif re.match(r"#\s*endif", directive):
                depth -= 1
                if depth == 0:
                    self.assertEqual(index, len(lines) - 1, line)
        self.assertEqual(depth, 0)
        # A disabled build gets empty inline functions, not declarations.
        header = source("lib/power/pwr_key_wake.hpp")
        disabled = header[header.index("#else"):header.index("#endif")]
        for name in ("reclaimPinsAtBoot", "reportBoot", "bootWokenByPowerKey",
                     "prepareBeforeBusRelease", "armAfterBusRelease"):
            self.assertRegex(disabled, rf"inline \w+ {name}\(\) {{")

    def test_pmu_is_armed_before_the_bus_is_released(self):
        power = source("lib/power/power.cpp")
        peripherals = body(power, "void Power::powerOffPeripherals()")
        self.assertLess(
            peripherals.index("pwr_key_wake::prepareBeforeBusRelease()"),
            peripherals.index("i2c::closeForShutdown()"),
        )
        self.assertIn("shutdownBarrier_.failBusRelease()", peripherals)
        close = body(source("lib/waveshare_board/i2c_bus.cpp"), "bool closeForShutdown()")
        self.assertLess(close.index("BusLock lock"), close.index("Wire.end()"))
        self.assertLess(close.index("busClosed = true"), close.index("Wire.end()"))

    def test_boot_wake_is_configured_first_and_unconditionally(self):
        power = source("lib/power/power.cpp")
        deep_sleep = body(power, "void Power::powerDeepSleep()")
        steps = statements(deep_sleep)
        # The storage, recording and radio barrier still guards the entry.
        self.assertEqual(steps[0], "if (!shutdownBarrier_.permit()) return")
        boot = re.search(
            r"esp_sleep_enable_ext1_wakeup\(\s*1ull << BOARD_BOOT_PIN,\s*"
            r"ESP_EXT1_WAKEUP_ANY_LOW\)",
            deep_sleep,
        )
        self.assertIsNotNone(boot)
        arm = deep_sleep.index("pwr_key_wake::armAfterBusRelease()")
        sleep = deep_sleep.index("esp_deep_sleep_start()")
        self.assertLess(boot.start(), arm)
        self.assertLess(arm, sleep)
        self.assertEqual(deep_sleep.count("esp_sleep_enable_ext1_wakeup("), 1)
        # No branch between the BOOT wake and the sleep call can skip it.
        between = deep_sleep[boot.start():sleep]
        self.assertNotRegex(between, r"\b(if|return|goto|while|for)\b")
        # The audit names BOOT plus whatever the key path added.
        self.assertRegex(
            deep_sleep, r"\(1ull << BOARD_BOOT_PIN\) \| powerKeyWakeMask")
        # Sleep is entered only through the shutdown pipeline: bus release,
        # then the wake sources.
        shutdown = [
            step for step in statements(power)
            if step.endswith(("powerOffPeripherals()", "powerDeepSleep()"))
            and "::" not in step
        ]
        self.assertEqual(shutdown, ["powerOffPeripherals()", "powerDeepSleep()"])

    def test_pins_are_reclaimed_before_anything_else_in_setup(self):
        main = source("src/main.cpp")
        setup = statements(body(main, "void setup()"))
        self.assertEqual(setup[0], "pwr_key_wake::reclaimPinsAtBoot()")
        setup_text = body(main, "void setup()")
        reclaim = setup_text.index("pwr_key_wake::reclaimPinsAtBoot()")
        self.assertLess(reclaim,
                        setup_text.index("pinMode(BOARD_BOOT_PIN, INPUT_PULLUP)"))
        self.assertLess(reclaim, setup_text.index("pwr_key_wake::reportBoot()"))
        self.assertEqual(main.count("pwr_key_wake::reclaimPinsAtBoot()"), 1)

    def test_every_key_event_reader_passes_the_wake_press_gate(self):
        startup = source("lib/board_startup/amoled.cpp")
        gate = body(startup, "bool readPowerButtonEvents(")
        self.assertLess(gate.index("!initializeWakePressGate()"),
                        gate.index("readAndClearPowerButtonEvents(events)"))
        self.assertRegex(
            gate,
            r"wakePressGate\.swallow\(events\.negativeEdge, events\.positiveEdge,"
            r"\s*millis\(\)\)",
        )
        for reader in ("bool takePowerButtonEvents(",
                       "bool discardStalePairingInput()"):
            reader_body = body(startup, reader)
            self.assertIn("readPowerButtonEvents(", reader_body)
            self.assertNotIn("readAndClearPowerButtonEvents(", reader_body)
        # The gate's reader, and the one read that starts the gate on a
        # PWR-key wake boot. Nothing else takes events past it.
        self.assertEqual(startup.count("readAndClearPowerButtonEvents("), 2)
        wake_boot = body(startup, "bool initializeWakePressGate()")
        self.assertRegex(
            wake_boot,
            r"^\s*if \(wakePressGateInitialized \|\| "
            r"!pwr_key_wake::bootWokenByPowerKey\(\)\) {\s*return true;",
        )
        self.assertLess(wake_boot.index("enablePowerButtonEventsKeepingLatched()"),
                        wake_boot.index("readAndClearPowerButtonEvents(latched)"))
        self.assertRegex(
            wake_boot,
            r"wakePressGate\.begin\(true, read, latched\.negativeEdge,\s*"
            r"latched\.positiveEdge,\s*millis\(\)\);\s*"
            r"wakePressGateInitialized = true;",
        )
        self.assertNotIn("setPowerButtonEventMonitoring", wake_boot)
        audio = body(startup, "void beginAudio()")
        self.assertLess(audio.index("initializeWakePressGate()"),
                        audio.index("waveshare_board::speaker::begin()"))
        self.assertRegex(
            audio,
            r"!wokenByPowerKey &&\s*"
            r"!waveshare_board::axp2101::setPowerButtonEventMonitoring\(true\)",
        )

    def test_both_key_routes_require_an_armed_pmu_latch(self):
        arm = body(source("lib/power/pwr_key_wake.cpp"), "uint64_t armAfterBusRelease()")
        rejection = re.search(
            r"if \(!pmuEventsArmed\) {\s*"
            r"remember\(policy::ArmResult::PmuEventsUnavailable\);\s*return 0;",
            arm,
        )
        self.assertIsNotNone(rejection)
        for route in ("armLevelGpio()", "armPmuEventPoll()"):
            self.assertLess(rejection.end(), arm.index(route))

    def test_feature_has_no_pmic_or_sleep_access_of_its_own(self):
        wake = source("lib/power/pwr_key_wake.cpp")
        # Its one PMIC call is the allowlisted arming helper.
        self.assertEqual(
            sorted(set(re.findall(r"axp2101::(\w+)\(", wake))),
            ["armPowerButtonWakeEvents"],
        )
        # No register access of a bus device (the names also occur as ULP
        # opcode constants, hence the call syntax).
        self.assertIsNone(re.search(r"\b(write|read)Register\w*\s*\(", wake))
        for forbidden in ("Wire", "POWER_BUTTON_CONFIG_REGISTER",
                          "esp_deep_sleep",
                          "esp_light_sleep", "esp_restart",
                          "esp_sleep_enable_ext1_wakeup",
                          "esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_ALL"):
            self.assertFalse(forbidden in wake, forbidden)
        # board::i2c names the two pins; the bus driver is not used here.
        self.assertEqual(re.findall(r"(?<!board::)i2c::\w+", wake), [])
        self.assertEqual(sorted(set(re.findall(r"board::i2c::(\w+)", wake))),
                         ["scl", "sda"])
        # The coprocessor program and its encoder are plain C++.
        for portable in ("lib/power/pmu_key_poll_program.hpp",
                         "lib/power/ulp_fsm_encoding.hpp",
                         "lib/power/pwr_key_wake_policy.hpp"):
            includes = re.findall(r'#include\s+([<"][^>"]+[>"])',
                                  source(portable))
            for include in includes:
                self.assertIn(
                    include,
                    ("<array>", "<cstddef>", "<cstdint>",
                     '"ulp_fsm_encoding.hpp"', '"../board/board_power_key.hpp"'),
                    (portable, include),
                )

    def test_bus_pads_are_released_open_drain_in_sleep(self):
        wake = source("lib/power/pwr_key_wake.cpp")
        setup = " ".join(body(wake, "bool lendBusPin(gpio_num_t pin)").split())
        operations = [
            "rtc_gpio_init(pin)",
            "rtc_gpio_set_level(pin, 1)",
            "rtc_gpio_set_direction(pin, RTC_GPIO_MODE_INPUT_OUTPUT_OD)",
            "rtc_gpio_set_direction_in_sleep(pin, RTC_GPIO_MODE_DISABLED)",
        ]
        positions = [setup.index(op + " == ESP_OK") for op in operations]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(setup.count("rtc_gpio_set_direction_in_sleep("), 1)
        self.assertEqual(setup.count("rtc_gpio_set_direction("), 1)

    def test_pmu_helpers_write_only_the_key_event_registers(self):
        pmu = source("lib/waveshare_board/axp2101.cpp")
        enable = body(pmu, "bool writePowerButtonEventEnable(bool enabled)")
        self.assertEqual(
            re.findall(r"writeRegister\(\s*register_policy::(\w+)", enable),
            ["INTERRUPT_ENABLE_1"],
        )
        keep = body(pmu, "bool enablePowerButtonEventsKeepingLatched()")
        self.assertNotIn("writeRegister(", keep)
        self.assertNotIn("INTERRUPT_STATUS_1", keep)
        self.assertIn("writePowerButtonEventEnable(true)", keep)
        arm = body(pmu, "bool armPowerButtonWakeEvents()")
        self.assertNotIn("writeRegister(", arm)
        self.assertIn("setPowerButtonEventMonitoring(true)", arm)
        # Arming is confirmed by reading the enable bits back.
        self.assertRegex(
            arm, r"readRegister\(register_policy::INTERRUPT_ENABLE_1")
        monitoring = body(pmu, "bool setPowerButtonEventMonitoring(bool enabled)")
        self.assertEqual(
            re.findall(r"writeRegister\(\s*register_policy::(\w+)", monitoring),
            ["INTERRUPT_STATUS_1"],
        )
        # A board without a qualified route gets neither helper.
        for helper in (keep, arm):
            self.assertIn(
                "board::buttons::powerKeyWake == board::PowerKeyWake::None",
                helper,
            )


if __name__ == "__main__":
    unittest.main()
