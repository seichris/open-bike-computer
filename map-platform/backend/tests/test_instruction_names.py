from __future__ import annotations

import unittest

from map_platform.instruction_names import InstructionNames, language_scripts


def read(reader: str, narrative: str, maneuvers: list[dict]) -> list[str]:
    """Each maneuver's instruction as a rider of ``reader`` gets it."""

    names = InstructionNames(maneuvers, reader, narrative)
    return [names.instruction(index, maneuver["instruction"]) for index, maneuver in enumerate(maneuvers)]


def step(instruction: str, names: list[str] | None = None, begin: list[str] | None = None) -> dict:
    maneuver: dict = {"instruction": instruction}
    if names is not None:
        maneuver["street_names"] = names
    if begin is not None:
        maneuver["begin_street_names"] = begin
    return maneuver


# Instructions and name lists as Valhalla 3.9.2 gave them on 2026-12-09 from
# the planet graph of 2026-12-01 (Everyday bicycle legs, "en-US" unless said).
TOKYO = [
    step("Turn right at 東京駅南口/Tokyo Station South Exit.", ["丸の内室町線", "Marunouchi-Muromachi Line", "407"]),
    step(
        "Turn right onto 錦町有楽町線/Nishikichō-Yūrakuchō Line/402/特例都道錦町有楽町線."
        " Continue on 錦町有楽町線/402/特例都道錦町有楽町線.",
        ["錦町有楽町線", "402", "特例都道錦町有楽町線"],
        ["錦町有楽町線", "Nishikichō-Yūrakuchō Line", "402", "特例都道錦町有楽町線"],
    ),
    step("Turn right onto 内堀通り/Uchibori Street/301.", ["内堀通り", "Uchibori Street"],
         ["内堀通り", "Uchibori Street", "301"]),
    step("Turn left onto 外堀通り/Sotobori Street/405.", ["外堀通り", "Sotobori Street", "405"]),
    step("Turn right at 四谷見附/Yotsuya Mitsuke.", ["20", "新宿通り", "Shinjuku-dori Ave."]),
    step("Bear right at 四谷四丁目/Yotsuya 4-chome.", ["新宿通り", "Shinjuku-dori Ave."]),
    step("Turn left at 梅田ランプ東/Umedaranpu E..", ["市道梅田線"]),
    step("Turn right at 大阪駅前西/Osaka Sta. W..", ["市道梅田線"]),
    step("Turn left onto 京町堀通.", ["京町堀通"]),
    step("Turn left at 道頓堀橋南詰.", ["道頓堀", "Dōtonbori"]),
]
TOKYO_IN_JAPANESE = [
    step("東京駅南口/Tokyo Station South Exitを右方向です。", ["丸の内室町線", "Marunouchi-Muromachi Line", "407"]),
    step(
        "右方向、錦町有楽町線/Nishikichō-Yūrakuchō Line/402/特例都道錦町有楽町線です。"
        "その先、錦町有楽町線/402/特例都道錦町有楽町線です。",
        ["錦町有楽町線", "402", "特例都道錦町有楽町線"],
        ["錦町有楽町線", "Nishikichō-Yūrakuchō Line", "402", "特例都道錦町有楽町線"],
    ),
    step("右方向です。その先内堀通り/Uchibori Street/301です。", ["内堀通り", "Uchibori Street"],
         ["内堀通り", "Uchibori Street", "301"]),
    step("左方向です。その先代官町通り/Daikanchō Streetです。", ["代官町通り", "Daikanchō Street"]),
]
GULF = [
    step("Bike southwest on طريق العروبة/Al Uaroba Road.", ["طريق العروبة", "Al Uaroba Road"]),
    step("Turn right onto طريق فلسطين/Palestine Road/294.", ["طريق فلسطين", "Palestine Road", "294"]),
    step("Turn left onto شارع عرفات/ِArafat Street.", ["شارع عرفات", "ِArafat Street"]),
    step("Turn left toward العروبة.", ["طريق العروبة", "Al Uaroba Road"]),
    step("Bear right onto شارع المركز المالي/D71.", ["شارع المركز المالي", "D71"]),
    step(
        "Turn right toward Souk Al Bahar/Sheikh Mohammed bin Rashid Boulevard/سوق البحار/بوليفارد الشيخ محمد بن راشد.",
        ["شارع الشيخ محمد بن راشد"],
    ),
    step("Bear right toward Al Safa Street/شارع الصفا."),
    step("Bike south on 91b شارع.", ["91b شارع"]),
]
EAST = [
    step("Turn right onto Sheares Link/薛尔思连路.", ["Sheares Link", "薛尔思连路"]),
    step("Bike northwest on 長沙灣道 Cheung Sha Wan Road/長沙灣道.", ["長沙灣道 Cheung Sha Wan Road", "長沙灣道"]),
    step("Enter the roundabout and take the 2nd exit onto 海泓道 Hoi Wang Road/海泓道."),
    step("Exit the roundabout onto 海泓道 Hoi Wang Road/海泓道.", ["海泓道 Hoi Wang Road", "海泓道"]),
]
ONE_SCRIPT = [
    step("Turn left onto 남산남측순환로/남산공원길.", ["남산남측순환로", "남산공원길"]),
    step("Continue on Rue de la Colline/Heuvelstraat.", ["Rue de la Colline", "Heuvelstraat"]),
    step("Bike southwest on праспект Незалежнасці/проспект Независимости.",
         ["праспект Незалежнасці", "проспект Независимости"]),
    step("Turn left onto Βασιλίσσης Αμαλίας/ΕΟ91.", ["Βασιλίσσης Αμαλίας", "ΕΟ91"]),
    step("Turn right onto Παναγή Τσαλδάρη/ΕΟ8. Continue on ΕΟ8.", ["ΕΟ8"], ["Παναγή Τσαλδάρη", "ΕΟ8"]),
    step("Bike south on Kingsway/A4161.", ["Kingsway", "A4161"]),
    step("Turn left.", None),
]


def texts(maneuvers: list[dict]) -> list[str]:
    return [maneuver["instruction"] for maneuver in maneuvers]


def streets(reader: str, narrative: str, maneuvers: list[dict]) -> list[str | None]:
    """The street each maneuver turns onto, as a rider of ``reader`` gets it."""

    names = InstructionNames(maneuvers, reader, narrative)
    return [names.street(index) for index in range(len(maneuvers))]


class StreetTests(unittest.TestCase):
    """The ``street`` of each maneuver: the names its instruction prints after "onto"."""

    def test_a_latin_reader_gets_the_latin_names_of_a_japanese_street(self):
        self.assertEqual(streets("en-US", "en-US", TOKYO), [
            # A junction or a sign says where to turn; the street still is
            # the one the maneuver goes on along.
            "Marunouchi-Muromachi Line/407",
            # Named otherwise at the turn: the name there, as after "onto".
            "Nishikichō-Yūrakuchō Line/402",
            "Uchibori Street/301",
            "Sotobori Street/405",
            "20/Shinjuku-dori Ave.",
            "Shinjuku-dori Ave.",
            # No readable name: the only one stays.
            "市道梅田線",
            "市道梅田線",
            "京町堀通",
            "Dōtonbori",
        ])
        for reader in ("en_AE", "de-DE", "fr-FR"):
            with self.subTest(reader=reader):
                self.assertEqual(streets(reader, "en-US", TOKYO), streets("en-US", "en-US", TOKYO))

    def test_a_japanese_reader_gets_the_japanese_names(self):
        self.assertEqual(streets("ja-JP", "ja-JP", TOKYO_IN_JAPANESE), [
            "丸の内室町線/407",
            "錦町有楽町線/402/特例都道錦町有楽町線",
            "内堀通り/301",
            "代官町通り",
        ])

    def test_a_street_is_the_name_its_instruction_prints(self):
        for reader, narrative, maneuvers in (
            ("en-US", "en-US", TOKYO),
            ("ja-JP", "ja-JP", TOKYO_IN_JAPANESE),
            ("en-AE", "en-US", GULF),
            ("ar", "ar", GULF),
            ("en-US", "en-US", EAST),
            ("zh-CN", "en-US", EAST),
            ("en-US", "en-US", ONE_SCRIPT),
        ):
            names = InstructionNames(maneuvers, reader, narrative)
            for index, maneuver in enumerate(maneuvers):
                street = names.street(index)
                instruction = names.instruction(index, maneuver["instruction"])
                if street is not None and any(word in instruction for word in (" onto ", " on ", "、", "先")):
                    with self.subTest(reader=reader, instruction=instruction):
                        self.assertIn(street, instruction)

    def test_arabic_and_latin_names_in_the_gulf(self):
        self.assertEqual(streets("en-AE", "en-US", GULF), [
            "Al Uaroba Road",
            "Palestine Road/294",
            "ِArafat Street",
            "Al Uaroba Road",
            # A road number never takes a name's place.
            "شارع المركز المالي/D71",
            "شارع الشيخ محمد بن راشد",
            # Only a sign names this turn's direction: Valhalla lists no street.
            None,
            "91b شارع",
        ])
        self.assertEqual(streets("ar-AE", "ar", GULF), [
            "طريق العروبة",
            "طريق فلسطين/294",
            "شارع عرفات",
            "طريق العروبة",
            "شارع المركز المالي/D71",
            "شارع الشيخ محمد بن راشد",
            None,
            "91b شارع",
        ])

    def test_chinese_and_latin_names(self):
        self.assertEqual(streets("en-US", "en-US", EAST), [
            "Sheares Link",
            "Cheung Sha Wan Road",
            # Entering a roundabout lists no names; the route takes the
            # street from the exit maneuver after it (see valhalla_bicycle).
            None,
            "Hoi Wang Road",
        ])
        for reader in ("zh-CN", "zh-Hant-HK", "zh-Hans"):
            with self.subTest(reader=reader):
                self.assertEqual(streets(reader, "en-US", EAST), ["薛尔思连路", "長沙灣道", None, "海泓道"])

    def test_two_names_written_as_one(self):
        morocco = [
            step("Turn right onto Rue 12 زنقة/زنقة 12.", ["Rue 12 زنقة", "زنقة 12"]),
            step("Turn left onto 海輝道 Hoi Fai Road/海輝道. Continue on 海輝道.", ["海輝道"],
                 ["海輝道 Hoi Fai Road", "海輝道"]),
            step("Turn left onto Main Street/Main/大街.", ["Main Street", "Main", "大街"]),
        ]
        self.assertEqual(streets("fr-MA", "fr-FR", morocco), ["Rue 12", "Hoi Fai Road", "Main Street/Main"])
        self.assertEqual(streets("ar-MA", "ar", morocco), ["زنقة 12", "Hoi Fai Road", "Main Street/Main"])
        self.assertEqual(streets("zh-Hant-HK", "en-US", morocco)[1:], ["海輝道", "大街"])

    def test_names_in_one_script_are_all_kept(self):
        self.assertEqual(streets("en-US", "en-US", ONE_SCRIPT), [
            "남산남측순환로/남산공원길",
            "Rue de la Colline/Heuvelstraat",
            "праспект Незалежнасці/проспект Независимости",
            "Βασιλίσσης Αμαλίας/ΕΟ91",
            "Παναγή Τσαλδάρη/ΕΟ8",
            "Kingsway/A4161",
            None,
        ])


class InstructionNamesTests(unittest.TestCase):
    def test_a_latin_reader_keeps_the_latin_names_of_a_street(self):
        self.assertEqual(read("en-US", "en-US", TOKYO), [
            "Turn right at Tokyo Station South Exit.",
            # The stretch after the turn lists no English name: it takes the
            # one the same maneuver gives that name where the turn starts.
            "Turn right onto Nishikichō-Yūrakuchō Line/402. Continue on Nishikichō-Yūrakuchō Line/402.",
            "Turn right onto Uchibori Street/301.",
            "Turn left onto Sotobori Street/405.",
            "Turn right at Yotsuya Mitsuke.",
            "Bear right at Yotsuya 4-chome.",
            "Turn left at Umedaranpu E..",
            "Turn right at Osaka Sta. W..",
            # No readable name: the only name stays, and so does a junction
            # name that merely starts like a listed street.
            "Turn left onto 京町堀通.",
            "Turn left at 道頓堀橋南詰.",
        ])

    def test_a_region_does_not_change_the_script(self):
        self.assertEqual(read("en_AE", "en-US", TOKYO), read("en-US", "en-US", TOKYO))
        self.assertEqual(read("de-DE", "de-DE", TOKYO), read("en-US", "en-US", TOKYO))

    def test_a_reader_of_the_local_script_keeps_the_local_names(self):
        self.assertEqual(read("ja-JP", "ja-JP", TOKYO_IN_JAPANESE), [
            # A junction name is not listed, and Latin is never read out of
            # the text: both names stay.
            "東京駅南口/Tokyo Station South Exitを右方向です。",
            "右方向、錦町有楽町線/402/特例都道錦町有楽町線です。その先、錦町有楽町線/402/特例都道錦町有楽町線です。",
            "右方向です。その先内堀通り/301です。",
            "左方向です。その先代官町通りです。",
        ])

    def test_a_road_number_stays_and_never_replaces_a_name(self):
        self.assertEqual(read("en-AE", "en-US", GULF), [
            "Bike southwest on Al Uaroba Road.",
            "Turn right onto Palestine Road/294.",
            "Turn left onto ِArafat Street.",
            "Turn left toward العروبة.",
            "Bear right onto شارع المركز المالي/D71.",
            "Turn right toward Souk Al Bahar/Sheikh Mohammed bin Rashid Boulevard.",
            "Bear right toward Al Safa Street.",
            "Bike south on 91b شارع.",
        ])
        self.assertEqual(
            read("en-US", "en-US", [step("Bear left toward شارع الصفا/E11."), step("Turn right at 四谷見附/20.")]),
            ["Bear left toward شارع الصفا/E11.", "Turn right at 四谷見附/20."],
        )

    def test_the_local_reader_of_a_half_translated_wording(self):
        # Valhalla's "ar" wording is part English.
        arabic = [
            step("Turn اليمين onto شارع العليا/Al Olaya Street.", ["شارع العليا", "Al Olaya Street"]),
            step("Turn اليمين onto طريق فلسطين/Palestine Road/294.", ["طريق فلسطين", "Palestine Road", "294"]),
            step("Bear right toward Al Safa Street/شارع الصفا."),
        ]
        self.assertEqual(read("ar", "ar", arabic), [
            "Turn اليمين onto شارع العليا.",
            "Turn اليمين onto طريق فلسطين/294.",
            "Bear right toward Al Safa Street/شارع الصفا.",
        ])

    def test_a_reader_valhalla_has_no_wording_for_gets_their_names_in_english_wording(self):
        # "zh-CN" comes back in English.
        self.assertEqual(read("zh-CN", "en-US", EAST), [
            "Turn right onto 薛尔思连路.",
            "Bike northwest on 長沙灣道.",
            "Enter the roundabout and take the 2nd exit onto 海泓道.",
            "Exit the roundabout onto 海泓道.",
        ])
        self.assertEqual(read("zh-Hant-HK", "en-US", EAST), read("zh-CN", "en-US", EAST))
        # Neither script is theirs: Latin before any other.
        self.assertEqual(read("zh-CN", "en-US", GULF), read("en-AE", "en-US", GULF))
        self.assertEqual(read("ru-RU", "ru-RU", [
            step("Поверните направо на شارع المركز المالي/Financial Centre Road/D71.",
                 ["شارع المركز المالي", "Financial Centre Road", "D71"]),
            step("Поверните направо на улица Охотный Ряд/Okhotny Ryad Street.",
                 ["улица Охотный Ряд", "Okhotny Ryad Street"]),
        ]), [
            "Поверните направо на Financial Centre Road/D71.",
            "Поверните направо на улица Охотный Ряд.",
        ])

    def test_a_name_in_two_scripts_loses_the_part_that_repeats_a_dropped_name(self):
        self.assertEqual(read("en-US", "en-US", EAST), [
            "Turn right onto Sheares Link.",
            "Bike northwest on Cheung Sha Wan Road.",
            # Listed only by the maneuver that leaves the roundabout.
            "Enter the roundabout and take the 2nd exit onto Hoi Wang Road.",
            "Exit the roundabout onto Hoi Wang Road.",
        ])

    def test_two_names_written_as_one_in_any_order(self):
        # Casablanca, as recorded: the Arabic name's words are in the other one too.
        morocco = [
            step("Turn right onto Rue 12 زنقة/زنقة 12.", ["Rue 12 زنقة", "زنقة 12"]),
            step("Bike south on Rue 97 زنقة/97 زنقة.", ["Rue 97 زنقة", "97 زنقة"]),
            step("Exit the roundabout onto Boulevard Panoramique شارع بانوراميك/شارع بانوراميك.",
                 ["Boulevard Panoramique شارع بانوراميك", "شارع بانوراميك"]),
            # Hong Kong: the stretch after the turn lists only the Chinese name.
            step("Turn left onto 海輝道 Hoi Fai Road/海輝道. Continue on 海輝道.", ["海輝道"],
                 ["海輝道 Hoi Fai Road", "海輝道"]),
            # One script: a name is never cut by another name of its own script.
            step("Turn left onto Main Street/Main/大街.", ["Main Street", "Main", "大街"]),
        ]
        self.assertEqual(read("fr-MA", "fr-FR", morocco), [
            "Turn right onto Rue 12.",
            "Bike south on Rue 97.",
            "Exit the roundabout onto Boulevard Panoramique.",
            "Turn left onto Hoi Fai Road. Continue on Hoi Fai Road.",
            "Turn left onto Main Street/Main.",
        ])
        self.assertEqual(read("ar-MA", "ar", morocco), [
            "Turn right onto زنقة 12.",
            "Bike south on 97 زنقة.",
            "Exit the roundabout onto شارع بانوراميك.",
            "Turn left onto Hoi Fai Road. Continue on Hoi Fai Road.",
            "Turn left onto Main Street/Main.",
        ])
        self.assertEqual(read("zh-Hant-HK", "en-US", morocco)[3:], [
            "Turn left onto 海輝道. Continue on 海輝道.",
            "Turn left onto 大街.",
        ])

    def test_names_in_one_script_and_plain_text_are_left_alone(self):
        for reader, narrative in (("en-US", "en-US"), ("zh-CN", "en-US"), ("ar", "ar"), ("ja-JP", "ja-JP")):
            with self.subTest(reader=reader):
                self.assertEqual(read(reader, narrative, ONE_SCRIPT), texts(ONE_SCRIPT))

    def test_an_unlisted_name_goes_only_when_it_is_a_whole_name(self):
        self.assertEqual(read("en-US", "en-US", [
            # The Latin start belongs to the name: taking the rest out would
            # leave "91b 91b Street".
            step("Turn right toward 91b شارع/91b Street."),
            step("Turn right at Tokyo東京駅/Tokyo Station."),
            # Listed, the same names are exact.
            step("Bike south on 91b شارع/91b Street.", ["91b شارع", "91b Street"]),
            # A sentence after the names keeps its full stop.
            step("Bear right toward Al Safa Street/شارع الصفا. Continue on D71."),
            step("Bear right toward شارع الصفا/Al Safa Street, then turn left."),
        ]), [
            "Turn right toward 91b شارع/91b Street.",
            "Turn right at Tokyo東京駅/Tokyo Station.",
            "Bike south on 91b Street.",
            "Bear right toward Al Safa Street. Continue on D71.",
            "Bear right toward Al Safa Street, then turn left.",
        ])

    def test_spaces_around_a_slash_and_a_slash_inside_a_name(self):
        self.assertEqual(read("en-US", "en-US", [
            # Belgrade and Macau, as recorded.
            step("Exit the roundabout toward Аутопут/Autoput/Центар /Centar/Центар."),
            step(
                "Turn left onto 青洲大馬路 (青洲新路) Avenida do Conselheiro Borja/青洲大馬路 (青洲新路)/青洲大馬路 / 青洲新路.",
                ["青洲大馬路 (青洲新路) Avenida do Conselheiro Borja", "青洲大馬路 (青洲新路)", "青洲大馬路 / 青洲新路"],
            ),
            step("Bear left toward Centar / Центар."),
            step("Bear left toward Центар / Centar, then turn right."),
        ]), [
            "Exit the roundabout toward Autoput/Centar.",
            "Turn left onto Avenida do Conselheiro Borja.",
            "Bear left toward Centar.",
            "Bear left toward Centar, then turn right.",
        ])

    def test_odd_input_is_left_alone(self):
        maneuvers = [
            "not a maneuver",
            {"instruction": "Turn left onto 外堀通り/Sotobori Street.", "street_names": "外堀通り",
             "begin_street_names": [7, "", "a/b", None]},
        ]
        names = InstructionNames(maneuvers, None, None)
        self.assertEqual(names.instruction(1, "Turn left onto 外堀通り/Sotobori Street."),
                         "Turn left onto Sotobori Street.")
        self.assertEqual(names.instruction(0, "/"), "/")
        self.assertEqual(names.instruction(0, "外堀通り/"), "外堀通り/")
        self.assertEqual(names.instruction(0, "/外堀通り/A/"), "/A/")
        self.assertEqual(names.instruction(0, "外堀通り/Sotobori Street"), "外堀通り/Sotobori Street")

    def test_odd_input_has_no_street(self):
        maneuvers = [
            "not a maneuver",
            {"street_names": "外堀通り", "begin_street_names": [7, "", " ", None]},
            {"street_names": ["Kingsway"], "begin_street_names": [7, "", "a/b", None]},
            {"street_names": [f"Kingsway{chr(0xE000)}"]},
        ]
        names = InstructionNames(maneuvers, "en-US", "en-US")
        self.assertEqual([names.street(index) for index in range(len(maneuvers))], [None, None, "a/b", None])

    def test_language_scripts(self):
        self.assertEqual(language_scripts("en-US"), ("LATIN",))
        self.assertEqual(language_scripts("ja_JP"), ("HAN", "KANA"))
        self.assertEqual(language_scripts("sr-Latn-RS"), ("LATIN",))
        self.assertEqual(language_scripts("sr-RS"), ("CYRILLIC",))
        self.assertEqual(language_scripts("zh-Hant-HK"), ("HAN",))
        self.assertEqual(language_scripts(None), ("LATIN",))
        self.assertEqual(language_scripts("tlh"), ("LATIN",))


if __name__ == "__main__":
    unittest.main()
