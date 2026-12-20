import Cocoa
import InputMethodKit
import XCTest
@testable import UVieMac

/// KeyInput(event:) extraction, the IMKClientAdapter forwarding, the
/// identity strings that must match InputMethod/Info.plist for macOS to
/// load the input method, and the bundle packaging script.
final class InputSourcePlumbingTests: XCTestCase {
    private var savedDefaults: [String: Any?] = [:]
    private let savedDefaultsKeys = [
        DefaultsKey.engineEnabled,
        DefaultsKey.inputMethod,
        DefaultsKey.inputSourceStyle,
        DefaultsKey.uppercaseFirstChar,
        DefaultsKey.macroEnabled,
        DefaultsKey.checkSpelling,
    ]

    override func setUp() {
        super.setUp()
        for key in savedDefaultsKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
    }

    override func tearDown() {
        for (key, value) in savedDefaults {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedDefaults = [:]
        super.tearDown()
    }

    // MARK: - KeyInput(event:)

    private func keyEvent(keyCode: UInt16, characters: String,
                          flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters,
                         charactersIgnoringModifiers: characters.lowercased(),
                         isARepeat: false, keyCode: keyCode)!
    }

    func test_keyInput_mapsPlainKey() {
        let input = KeyInput(event: keyEvent(keyCode: 0, characters: "a"))
        XCTAssertEqual(input.keyCode, 0)
        XCTAssertEqual(input.characters, "a")
        XCTAssertFalse(input.command)
        XCTAssertFalse(input.control)
        XCTAssertFalse(input.option)
    }

    func test_keyInput_shiftKeyKeepsUppercaseCharacter() {
        let input = KeyInput(event: keyEvent(keyCode: 0, characters: "A",
                                             flags: .shift))
        XCTAssertEqual(input.characters, "A")
        XCTAssertFalse(input.command)
    }

    func test_keyInput_chordModifiersMap() {
        let cmd = KeyInput(event: keyEvent(keyCode: 8, characters: "c", flags: .command))
        XCTAssertTrue(cmd.command)
        XCTAssertFalse(cmd.control)
        let ctrl = KeyInput(event: keyEvent(keyCode: 8, characters: "c", flags: .control))
        XCTAssertTrue(ctrl.control)
        XCTAssertFalse(cmd.option)
        let opt = KeyInput(event: keyEvent(keyCode: 8, characters: "ç", flags: .option))
        XCTAssertTrue(opt.option)
        XCTAssertEqual(opt.characters, "ç")
    }

    // MARK: - IMKClientAdapter

    /// Minimal IMKTextInput fake - every call is recorded, nothing else is
    /// needed for the adapter's forwards.
    private final class FakeIMKClient: NSObject, IMKTextInput {
        var bundleID: String? = "com.example.fakeimk"
        var clientID = "test-client"
        var lastMarkedText: String?
        var markedStyles = [Int?]()
        var lastMarkedSelection = NSRange(location: NSNotFound, length: 0)
        var lastMarkedReplacement = NSRange(location: NSNotFound, length: 0)
        var lastInsertText: String?
        var lastInsertRange = NSRange(location: NSNotFound, length: 0)
        var selection = NSRange(location: 7, length: 2)
        var selectionOverride: NSRange?
        var field: NSTextView?
        var reportedRange: NSRange?

        func insertText(_ string: Any!, replacementRange: NSRange) {
            lastInsertText = string as? String
            lastInsertRange = replacementRange
            if selectionOverride == nil {
                field?.insertText(string as Any, replacementRange: replacementRange)
            }
        }

        func setMarkedText(_ string: Any!, selectionRange: NSRange,
                           replacementRange: NSRange) {
            let attributed = string as? NSAttributedString
            lastMarkedText = attributed?.string ?? string as? String
            // Chrome draws even style zero, so count attributed and plain calls.
            let attributes = (attributed?.length ?? 0) > 0
                ? attributed?.attributes(at: 0, effectiveRange: nil) : nil
            markedStyles.append(attributes?[.underlineStyle] as? Int)
            lastMarkedSelection = selectionRange
            lastMarkedReplacement = replacementRange
        }

        func unmarkText() {}
        func hasMarkedText() -> Bool { false }
        func selectedRange() -> NSRange { selectionOverride ?? field?.selectedRange() ?? selection }
        func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
        func attributedSubstring(fromProposedRange range: NSRange,
                                 actualRange: NSRangePointer?) -> NSAttributedString! { nil }
        func length() -> Int { 0 }
        func firstRect(forCharacterRange range: NSRange,
                       actualRange: NSRangePointer?) -> NSRect { .zero }
        func characterIndex(for point: NSPoint) -> Int { 0 }
        func doCommand(by aSelector: Selector!) {}
        func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
        func attributedSubstring(from range: NSRange) -> NSAttributedString! { nil }
        func characterIndex(for point: NSPoint,
                            tracking mode: IMKLocationToOffsetMappingMode,
                            inMarkedRange inMarked: UnsafeMutablePointer<ObjCBool>?) -> Int { 0 }
        func attributes(forCharacterIndex index: Int,
                        lineHeightRectangle rect: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? { nil }
        func validAttributesForMarkedText() -> [Any]? { nil }
        func selectMode(_ mode: String?) {}
        func supportsUnicode() -> Bool { true }
        func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
        func uniqueClientIdentifierString() -> String? { clientID }
        func string(from range: NSRange, actualRange: NSRangePointer?) -> String? {
            let result = field?.attributedSubstring(forProposedRange: range, actualRange: actualRange)
            if let reportedRange { actualRange?.pointee = reportedRange }
            return result?.string
        }
        func windowLevel() -> CGWindowLevel { 0 }
        func bundleIdentifier() -> String! { bundleID }
    }

    func test_adapter_setMarkedTextPassesCaretAtEndSelection() {
        let fake = FakeIMKClient()
        let adapter = IMKClientAdapter(fake)
        adapter.setMarkedText("việt")
        XCTAssertEqual(fake.lastMarkedText, "việt")
        XCTAssertEqual(fake.lastMarkedSelection, NSRange(location: 4, length: 0),
                       "selection must be a caret at the end, in UTF-16 units")
        XCTAssertEqual(fake.lastMarkedReplacement.location, NSNotFound)
    }

    func test_adapter_insertTextForwardsRangeUntouched() {
        let fake = FakeIMKClient()
        let adapter = IMKClientAdapter(fake)
        adapter.insertText("được", replacementRange: NSRange(location: 2, length: 4))
        XCTAssertEqual(fake.lastInsertText, "được")
        XCTAssertEqual(fake.lastInsertRange, NSRange(location: 2, length: 4))
    }

    func test_adapter_selectionAndBundleID() {
        let fake = FakeIMKClient()
        let adapter = IMKClientAdapter(fake)
        XCTAssertEqual(adapter.selectedRange(), NSRange(location: 7, length: 2))
        XCTAssertEqual(adapter.clientBundleID, "com.example.fakeimk")
        fake.bundleID = nil
        XCTAssertEqual(adapter.clientBundleID, "", "nil bundle ID must fall back to empty")
    }

    // MARK: - UVieInputController callbacks

    func test_chromePlainThroughControllerAndAppKit() {
        pinComposerDefaults()
        UserDefaults.standard.set("plain", forKey: DefaultsKey.inputSourceStyle)
        let controller = UVieInputController()
        let client = FakeIMKClient()
        client.bundleID = "com.google.Chrome"
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 80))
        field.isAutomaticSpellingCorrectionEnabled = false
        client.field = field
        let prefix = String(repeating: "🧑‍💻 ", count: 32)
        field.string = prefix + "URL"
        field.setSelectedRange(NSRange(location: prefix.utf16.count, length: 3))
        for (code, ch) in zip([9, 34, 14, 14, 17, 38, 49], "vieetj ") {
            let event = keyEvent(keyCode: UInt16(code), characters: String(ch))
            if !controller.handle(event, client: client) {
                field.insertText(String(ch), replacementRange: field.selectedRange())
            }
        }
        XCTAssertEqual(field.string, prefix + "việt ")
        XCTAssertEqual(field.selectedRange(), NSRange(location: prefix.utf16.count + 5, length: 0))
        XCTAssertEqual(client.lastInsertRange, NSRange(location: prefix.utf16.count + 2, length: 2))
        XCTAssertTrue(client.markedStyles.isEmpty, "Unexpected marked styles: \(client.markedStyles)")
        XCTAssertFalse(field.hasMarkedText())
    }

    func test_chromePlainNeverMarksThroughHelperOrLegacyFallback() {
        pinComposerDefaults()
        for (bundleID, style) in [
            ("com.google.Chrome.helper", "plain"),
            ("com.google.Chrome.helper.renderer", "plain"),
            ("com.google.Chrome.beta", "plain"),
            ("com.google.Chrome.dev", "plain"),
            ("com.google.Chrome.canary", "plain"),
            ("org.chromium.Chromium", "plain"),
            ("com.google.Chrome", "direct"),
        ] {
            UserDefaults.standard.set(style, forKey: DefaultsKey.inputSourceStyle)
            let controller = UVieInputController()
            let client = FakeIMKClient()
            client.bundleID = bundleID
            // A failed selection read must not switch subsequent keys to marked text.
            client.selection = NSRange(location: NSNotFound, length: 0)
            XCTAssertFalse(controller.handle(keyEvent(keyCode: 0, characters: "a"), client: client), bundleID)
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
            client.field = field
            for (code, ch) in zip([0, 1], "as") {
                if !controller.handle(keyEvent(keyCode: UInt16(code), characters: String(ch)), client: client) {
                    field.insertText(String(ch), replacementRange: field.selectedRange())
                }
            }
            XCTAssertTrue(client.markedStyles.isEmpty, "\(bundleID): \(client.markedStyles)")
            XCTAssertEqual(field.string, "á", bundleID)
        }
    }

    func test_plainDoesNotChangeOtherClientsWithSimilarNames() {
        pinComposerDefaults()
        UserDefaults.standard.set("plain", forKey: DefaultsKey.inputSourceStyle)
        let client = FakeIMKClient()
        client.bundleID = "com.google.ChromeOther"
        XCTAssertTrue(UVieInputController().handle(keyEvent(keyCode: 0, characters: "a"), client: client))
        XCTAssertEqual(client.markedStyles, [0])
    }

    func test_chromePlainRejectsUnknownSelectionAndSubstitutedReadRange() {
        pinComposerDefaults()
        UserDefaults.standard.set("plain", forKey: DefaultsKey.inputSourceStyle)
        let controller = UVieInputController()
        let client = FakeIMKClient()
        client.bundleID = "com.google.Chrome"
        client.selection = NSRange(location: NSNotFound, length: NSNotFound)
        XCTAssertFalse(controller.handle(keyEvent(keyCode: 0, characters: "a"), client: client))
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        client.field = field
        XCTAssertFalse(controller.handle(keyEvent(keyCode: 0, characters: "a"), client: client))
        field.insertText("a", replacementRange: field.selectedRange())
        client.reportedRange = NSRange(location: 1, length: 1)
        XCTAssertFalse(controller.handle(keyEvent(keyCode: 1, characters: "s"), client: client))
        XCTAssertNil(client.lastInsertText)
        XCTAssertEqual(field.string, "a")
    }

    func test_chromeNewClientAtIdenticalTextAndCaretStartsFresh() {
        pinComposerDefaults()
        UserDefaults.standard.set("plain", forKey: DefaultsKey.inputSourceStyle)
        for (prefix, keys, expected) in [("a", "s", "as"), ("https://", "vieetj", "https://việt")] {
            let controller = UVieInputController()
            let first = FakeIMKClient()
            let second = FakeIMKClient()
            for client in [first, second] {
                client.bundleID = "com.google.Chrome"
                client.field = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 60))
            }
            second.clientID = "another-client"
            second.field?.string = prefix
            second.field?.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
            for (client, sequence) in [(first, prefix), (second, keys)] {
                for ch in sequence {
                    if !controller.handle(keyEvent(keyCode: 0, characters: String(ch)), client: client) {
                        client.field?.insertText(String(ch), replacementRange: client.selectedRange())
                    }
                }
                XCTAssertTrue(client.markedStyles.isEmpty)
            }
            XCTAssertEqual(first.field?.string, prefix)
            XCTAssertEqual(second.field?.string, expected)
        }
    }

    func test_chromeRefusesOutOfBoundsCompletion() {
        pinComposerDefaults()
        UserDefaults.standard.set("plain", forKey: DefaultsKey.inputSourceStyle)
        let controller = UVieInputController()
        let client = FakeIMKClient()
        client.bundleID = "com.google.Chrome"
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 60))
        client.field = field
        XCTAssertFalse(controller.handle(keyEvent(keyCode: 0, characters: "a"), client: client))
        field.string = "a"
        client.selectionOverride = NSRange(location: 1, length: 40)
        XCTAssertFalse(controller.handle(keyEvent(keyCode: 1, characters: "s"), client: client))
        XCTAssertNil(client.lastInsertText)
        XCTAssertTrue(client.markedStyles.isEmpty)
    }

    func test_chromePlainBurstThroughAppKitAndEngine() {
        pinComposerDefaults()
        UserDefaults.standard.set("plain", forKey: DefaultsKey.inputSourceStyle)
        let controller = UVieInputController()
        let client = FakeIMKClient()
        client.bundleID = "com.google.Chrome"
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 240))
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isContinuousSpellCheckingEnabled = false
        client.field = field
        let prefix = String(repeating: "a\u{301} 🧑‍💻 ", count: 150)
        field.string = prefix
        field.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
        var expected = prefix
        for (method, keys, output) in [
            ("telex", "Xin chaof! tieengs Vieetj, asstra passkey ", "Xin chào! tiếng Việt, astra passkey "),
            ("simpleTelex", "Xin chaof! tieengs Vieetj ", "Xin chào! tiếng Việt "),
            ("vni", "Xin chao2! tieng61 Viet65 ", "Xin chào! tiếng Việt "),
            ("telex", "https://www.example.org/dd/ow?a=aa vieetj ", "https://www.example.org/dd/ow?a=aa việt "),
        ] {
            UserDefaults.standard.set(method, forKey: DefaultsKey.inputMethod)
            InputSourceRuntime.settingsDidChange()
            for _ in 0..<12 {
                for ch in keys {
                    let event = keyEvent(keyCode: ch == " " ? 49 : 0, characters: String(ch))
                    if !controller.handle(event, client: client) {
                        field.insertText(String(ch), replacementRange: field.selectedRange())
                    }
                }
                expected += output
                guard field.string.utf16.elementsEqual(expected.utf16) else {
                    return XCTFail("\(method): unexpected text ending in \(field.string.suffix(65))")
                }
                XCTAssertEqual(field.selectedRange(), NSRange(location: expected.utf16.count, length: 0))
            }
        }
        XCTAssertTrue(client.markedStyles.isEmpty)
    }

    func test_interleavedSessionsCannotEditEachOthersWords() {
        pinComposerDefaults()
        let first = UVieInputController()
        let second = UVieInputController()
        let left = FakeIMKClient()
        let right = FakeIMKClient()
        _ = first.handle(keyEvent(keyCode: 0, characters: "a"), client: left)
        _ = second.handle(keyEvent(keyCode: 14, characters: "e"), client: right)
        _ = first.handle(keyEvent(keyCode: 1, characters: "s"), client: left)
        XCTAssertEqual(right.lastMarkedText, "e")
        XCTAssertEqual(left.lastMarkedText, "á")
    }

    func test_controller_handleTranslatesEventThroughComposer() {
        pinComposerDefaults()
        let controller = UVieInputController()
        let fake = FakeIMKClient()
        XCTAssertEqual(controller.recognizedEvents(fake),
                       Int(NSEvent.EventTypeMask.keyDown.rawValue))

        for (code, ch) in zip([9, 8, 4, 4, 17], "vieet") {
            let event = keyEvent(keyCode: UInt16(code), characters: String(ch))
            XCTAssertTrue(controller.handle(event, client: fake))
        }
        XCTAssertEqual(fake.lastMarkedText, "viêt")
    }

    /// commitComposition/deactivateServer call `super`, which requires a
    /// live IMK session (crashes outside one) - a system boundary, untested
    /// here. Their only logic is `composer.abandonWord`, covered by
    /// InputSourceComposerTests.test_abandonWordTwice.

    /// The production per-key adapter lifetime: a settings reload after a
    /// half-typed word cannot finalize through the (per-key, never
    /// retained) client, so the shown word is finalized by the NEXT handle
    /// call - before that key is interpreted under the new settings.
    func test_controller_languageOffMidWord_finalizesOnNextKey() {
        pinComposerDefaults()
        let controller = UVieInputController()
        let fake = FakeIMKClient()
        for (code, ch) in zip([9, 8, 4, 4, 38], "vieej") {
            _ = controller.handle(keyEvent(keyCode: UInt16(code), characters: String(ch)),
                                  client: fake)
        }
        XCTAssertEqual(fake.lastMarkedText, "việ")

        // Language off via a distributed-notification style reload: no
        // client is involved.
        UserDefaults.standard.set(false, forKey: DefaultsKey.engineEnabled)
        InputSourceRuntime.settingsDidChange()

        let consumed = controller.handle(
            keyEvent(keyCode: 17, characters: "t"), client: fake)
        XCTAssertFalse(consumed, "language off - the key passes through")
        XCTAssertEqual(fake.lastInsertText, "việ",
                       "the interrupted word is finalized exactly as shown")
    }

    /// Same deferred finalize, but on the feedable-key path: switching the
    /// input method mid-word finalizes the shown word before the next key
    /// is fed under the new method.
    func test_controller_methodSwitchMidWord_finalizesOnNextKey() {
        pinComposerDefaults()
        let controller = UVieInputController()
        let fake = FakeIMKClient()
        for (code, ch) in zip([17, 8, 4, 4], "tiee") {
            _ = controller.handle(keyEvent(keyCode: UInt16(code), characters: String(ch)),
                                  client: fake)
        }
        XCTAssertEqual(fake.lastMarkedText, "tiê")

        UserDefaults.standard.set("vni", forKey: DefaultsKey.inputMethod)
        InputSourceRuntime.settingsDidChange()

        _ = controller.handle(keyEvent(keyCode: 0, characters: "a"), client: fake)
        _ = controller.handle(keyEvent(keyCode: 18, characters: "1"), client: fake)
        XCTAssertEqual(fake.lastInsertText, "tiê")
        XCTAssertEqual(fake.lastMarkedText, "á")
    }

    /// A non-IMK sender or non-keyDown event is declined.
    func test_controller_handleDeclinesForeignInput() {
        let controller = UVieInputController()
        let fake = FakeIMKClient()
        XCTAssertFalse(controller.handle(keyEvent(keyCode: 0, characters: "a"),
                                         client: NSObject()))
        let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [],
                                  timestamp: 0, windowNumber: 0, context: nil,
                                  characters: "a", charactersIgnoringModifiers: "a",
                                  isARepeat: false, keyCode: 0)!
        XCTAssertFalse(controller.handle(up, client: fake))
    }

    /// Pin the session settings independent of the host's defaults.
    private func pinComposerDefaults() {
        UserDefaults.standard.set(true, forKey: DefaultsKey.engineEnabled)
        UserDefaults.standard.set(false, forKey: DefaultsKey.uppercaseFirstChar)
        UserDefaults.standard.set(false, forKey: DefaultsKey.macroEnabled)
        UserDefaults.standard.set(true, forKey: DefaultsKey.checkSpelling)
        UserDefaults.standard.set("telex", forKey: DefaultsKey.inputMethod)
        UserDefaults.standard.set("marked", forKey: DefaultsKey.inputSourceStyle)
    }

    // MARK: - Identity strings vs InputMethod/Info.plist

    /// The IM bundle loads only if the plist's identifier, TIS ID,
    /// connection name and controller class name match what the code uses.
    func test_identityMatchesImBundlePlist() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/UVieMacTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let plistURL = repoRoot
            .appendingPathComponent("InputMethod")
            .appendingPathComponent("Info.plist")
        let plist = try NSDictionary(contentsOf: plistURL, error: ())

        XCTAssertEqual(plist["CFBundleIdentifier"] as? String,
                       InputSourceIdentity.bundleID)
        XCTAssertEqual(plist["TISInputSourceID"] as? String,
                       InputSourceIdentity.bundleID)
        XCTAssertEqual(plist["InputMethodConnectionName"] as? String,
                       InputSourceIdentity.connectionName)
        let className = try XCTUnwrap(plist["InputMethodServerControllerClass"] as? String)
        let cls: AnyClass = try XCTUnwrap(NSClassFromString(className),
                              "\(className) must resolve to the IMK controller class")
        XCTAssertTrue(cls == UVieInputController.self)
        XCTAssertFalse(InputSourceRuntime.isInputMethodProcess,
                       "the test host is the app, not the IM process")
    }

    // MARK: - build-im-bundle.sh

    /// Assemble a real UVieIM.app around a dummy executable and check the
    /// layout, version substitution and ad-hoc signature.
    func test_buildImBundleScript_producesSignedBundle() throws {
        guard let codesign = try? Process.run(URL(fileURLWithPath: "/usr/bin/which"),
                                              arguments: ["codesign"]) else {
            throw XCTSkip("codesign not available")
        }
        _ = codesign
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = repoRoot.appendingPathComponent("scripts/build-im-bundle.sh")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("uvieim-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let build = Process()
        build.executableURL = URL(fileURLWithPath: script.path)
        build.arguments = ["/usr/bin/true", tmp.path]
        try build.run()
        build.waitUntilExit()
        XCTAssertEqual(build.terminationStatus, 0)

        let app = tmp.appendingPathComponent("UVieIM.app")
        let contents = app.appendingPathComponent("Contents")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: contents.appendingPathComponent("MacOS/UVieMac").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: contents.appendingPathComponent("Resources/UVieIM.icns").path))

        func plistString(_ key: String, _ url: URL) throws -> String {
            let dict = try NSDictionary(contentsOf: url, error: ())
            return try XCTUnwrap(dict[key] as? String)
        }
        let rootPlist = repoRoot.appendingPathComponent("Info.plist")
        let imPlist = contents.appendingPathComponent("Info.plist")
        try XCTAssertEqual(plistString("CFBundleShortVersionString", imPlist),
                           plistString("CFBundleShortVersionString", rootPlist))
        try XCTAssertEqual(plistString("CFBundleVersion", imPlist),
                           plistString("CFBundleVersion", rootPlist))
        try XCTAssertEqual(plistString("CFBundleIdentifier", imPlist),
                           InputSourceIdentity.bundleID)

        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", app.path]
        try verify.run()
        verify.waitUntilExit()
        XCTAssertEqual(verify.terminationStatus, 0,
                       "ad-hoc signed bundle must pass codesign --verify")
    }
}
