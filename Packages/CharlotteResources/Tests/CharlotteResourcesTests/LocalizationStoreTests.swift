import Foundation
import Testing
@testable import CharlotteResources

@Suite("LocalizationStore")
struct LocalizationStoreTests {
    @Test func `All 8 locales have 100 percent key and placeholder completeness across CLI, GUI, and macOS overrides`() throws {
        #expect(SupportedLocale.allCases.count == 8)

        for domain in LocalizationDomain.allCases {
            let englishBase = try #require(LocalizationStore.rawBundledTable(domain: domain, locale: .enUS))
            let englishOverrides = try #require(LocalizationStore.rawMacOSOverridesTable(domain: domain, locale: .enUS))
            #expect(!englishBase.isEmpty)
            #expect(!englishOverrides.isEmpty)

            for locale in SupportedLocale.allCases {
                let base = try #require(LocalizationStore.rawBundledTable(domain: domain, locale: locale))
                let overrides = try #require(LocalizationStore.rawMacOSOverridesTable(domain: domain, locale: locale))

                // 1. Upstream Crowdin JSON completeness (keys + placeholders + non-empty)
                #expect(Set(base.keys) == Set(englishBase.keys), "Base key mismatch in \(domain)/\(locale.rawValue)")
                for (key, value) in base {
                    #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty value for \(domain)/\(locale.rawValue)/\(key)")
                    #expect(
                        LocalizationStore.placeholderNames(in: value)
                            == LocalizationStore.placeholderNames(in: englishBase[key]!),
                        "Base placeholder mismatch in \(domain)/\(locale.rawValue)/\(key)"
                    )
                }

                // 2. macOS overrides completeness (keys + placeholders + non-empty)
                // Every key in macos-overrides/en-US.json must exist across all 8 locales with matching
                // placeholders. Keys must either override an upstream base key or use the `MAC_` prefix
                // for macOS-specific UI strings.
                #expect(Set(overrides.keys) == Set(englishOverrides.keys), "Override key mismatch in \(domain)/\(locale.rawValue)")
                for (key, value) in overrides {
                    #expect(
                        englishBase[key] != nil || key.hasPrefix("MAC_"),
                        "Unknown override key (must match upstream base key or start with MAC_): \(domain)/\(locale.rawValue)/\(key)"
                    )
                    #expect(!value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty override value for \(domain)/\(locale.rawValue)/\(key)")
                    #expect(
                        LocalizationStore.placeholderNames(in: value)
                            == LocalizationStore.placeholderNames(in: englishOverrides[key]!),
                        "Override placeholder mismatch in \(domain)/\(locale.rawValue)/\(key)"
                    )
                }
            }
        }
    }

    @Test func `Resolved macOS tables include v3.0.2 Not encoded status and remove Windows-only strings`() {
        let store = LocalizationStore(initialLocale: .enUS)

        // Upstream v3.0.2 Not encoded status in English & Chinese
        #expect(store.gui("STATUS_NOT_ENCODED") == "Not encoded")
        #expect(store.gui("SETTINGS_TIP") == "Settings (⌘,)")
        #expect(store.gui("EMPTY_QUEUE_HINT").contains("⌘O"))
        #expect(store.cli("HELP_UPSCALE").contains("Apple Silicon Metal / MPSGraph"))

        store.setLocale(.zhCN)
        #expect(store.gui("STATUS_NOT_ENCODED") == "未编码")
        #expect(store.gui("SETTINGS_TIP") == "设置 (⌘,)")
        #expect(store.gui("MAC_SETTINGS_TAB_GENERAL") == "常规")
        #expect(store.gui("MAC_SETTINGS_TAB_GAME_ASSETS") == "游戏与资源")
        #expect(store.gui("MAC_SETTINGS_TAB_OUTPUT_MKV") == "输出 & MKV")
        #expect(store.gui("MAC_SETTINGS_TAB_VIDEO_ENCODING") == "视频与编码")
        #expect(store.gui("MAC_MENU_QUIT_APP") == "退出 Charlotte")

        store.setLocale(.jaJP)
        #expect(store.gui("MAC_MENU_QUIT_APP") == "Charlotte を終了")

        store.setLocale(.koKR)
        #expect(store.gui("MAC_MENU_QUIT_APP") == "Charlotte 종료")

        let forbiddenWindowsSubstrings = [
            "Ctrl+",
            "DirectX 12",
            "ffmpeg.exe",
            "charlotte-cli.exe",
            "charlotte-gui.exe",
            "PktMonApi.dll",
            "Disable-NetAdapterRsc",
        ]

        for locale in SupportedLocale.allCases {
            for domain in LocalizationDomain.allCases {
                let resolved = store.resolvedTable(for: domain, locale: locale)
                for (key, text) in resolved {
                    for forbidden in forbiddenWindowsSubstrings {
                        #expect(
                            !text.contains(forbidden),
                            "Windows-specific string '\(forbidden)' leaked into \(domain)/\(locale.rawValue)/\(key): \(text)"
                        )
                    }
                }
            }
        }
    }

    @Test(arguments: [
        ("zh-Hans", SupportedLocale.zhCN),
        ("zh-Hans-CN", SupportedLocale.zhCN),
        ("zh-SG", SupportedLocale.zhCN),
        ("zh_CN", SupportedLocale.zhCN),
        ("zh-Hant", SupportedLocale.zhTW),
        ("zh-Hant-HK", SupportedLocale.zhTW),
        ("zh-HK", SupportedLocale.zhTW),
        ("zh-MO", SupportedLocale.zhTW),
        ("en-GB", SupportedLocale.enUS),
        ("pt-BR", SupportedLocale.ptPT),
        ("es-MX", SupportedLocale.esES),
        ("ja", SupportedLocale.jaJP),
        ("ko-KR", SupportedLocale.koKR),
        ("ru-BY", SupportedLocale.ruRU),
        ("fr-FR", nil),
    ])
    func `Resolves BCP-47 lineage fallback accurately`(
        requested: String,
        expected: SupportedLocale?
    ) {
        #expect(LocalizationStore.closestLocale(for: requested) == expected)
    }

    @Test func `Resolves Locale.preferredLanguages ordered list with fallback to en-US`() {
        #expect(LocalizationStore.resolvePreferredLocale(from: ["fr-FR", "zh-Hans-US", "en-US"]) == .zhCN)
        #expect(LocalizationStore.resolvePreferredLocale(from: ["de-DE", "fr-CA"]) == .enUS)
    }

    @Test func `Fills missing or empty translations from en-US key by key`() {
        let store = LocalizationStore(
            initialLocale: .jaJP,
            baseCLI: [
                .enUS: [
                    "PRESENT": "English Present",
                    "MISSING": "English Missing",
                    "EMPTY": "English Empty",
                ],
                .jaJP: [
                    "PRESENT": "日本語あり",
                    "EMPTY": "",
                ],
            ],
            baseGUI: [:]
        )

        #expect(store.cli("PRESENT") == "日本語あり")
        #expect(store.cli("MISSING") == "English Missing")
        #expect(store.cli("EMPTY") == "English Empty")
    }

    @Test func `Single-pass placeholder substitution never re-expands inserted values`() {
        let rendered = LocalizationStore.substitutePlaceholders(
            in: "A={first} B={second} Raw={unknown} Attr={first.__class__}",
            values: [
                "first": "{second}",
                "second": "SECRET",
            ]
        )
        #expect(rendered == "A={second} B=SECRET Raw={unknown} Attr={first.__class__}")
    }

    @Test func `Live language switch updates translations and posts notification and AsyncStream event`() async {
        let store = LocalizationStore(initialLocale: .enUS)
        let stream = store.localeChanges()

        await confirmation("Receives charlotteLocaleDidChange notification") { confirm in
            let token = NotificationCenter.default.addObserver(
                forName: .charlotteLocaleDidChange,
                object: store,
                queue: nil
            ) { notification in
                if let locale = notification.userInfo?[LocalizationStore.localeUserInfoKey] as? SupportedLocale,
                   locale == .jaJP
                {
                    confirm()
                }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            store.setLocale(.jaJP)
        }

        var iterator = stream.makeAsyncIterator()
        let streamedLocale = await iterator.next()
        #expect(streamedLocale == .jaJP)
        #expect(store.currentLocale == .jaJP)
        #expect(store.gui("STATUS_DONE") == "完了")
    }
}
