@testable import PingScope
import AppKit
import PingScopeCore
import SwiftUI
import XCTest

@MainActor
final class UnitNumberFieldTests: XCTestCase {
    @MainActor
    private struct Editor {
        let window: NSWindow
        let field: NSTextField
        let textView: NSTextView

        func type(_ text: String, afterCharacter: () -> Void = {}) {
            for character in text {
                textView.insertText(String(character), replacementRange: textView.selectedRange())
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                afterCharacter()
            }
        }
    }

    private func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.editableField(in: $0) }.first
    }

    private func assertDisplayedText(
        _ text: String,
        in editor: Editor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while editor.field.stringValue != text, ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(editor.field.stringValue, text, file: file, line: line)
    }

    private func makeEditor(
        value: Binding<Double>, warningChanged: @escaping (String?) -> Void = { _ in }
    ) throws -> Editor {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentView = NSHostingView(
            rootView: UnitNumberField(value: value, unit: "ms", width: 100, warningChanged: warningChanged)
        )
        window.orderFrontRegardless()
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        do {
            let field = try XCTUnwrap(editableField(in: XCTUnwrap(window.contentView)))
            if field.currentEditor() == nil { XCTAssertTrue(window.makeFirstResponder(field)) }
            let textView = try XCTUnwrap(field.currentEditor() as? NSTextView)
            textView.selectAll(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            return Editor(window: window, field: field, textView: textView)
        } catch {
            window.close()
            throw error
        }
    }

    func testFocusResignationCommitsCurrentTextBeforeReturning() throws {
        var value = 2000.0
        let editor = try makeEditor(value: Binding(get: { value }, set: { value = $0 }))
        defer { editor.window.close() }

        editor.type("500")
        XCTAssertEqual(value, 2000, "the draft stays local while editing")
        XCTAssertTrue(editor.window.makeFirstResponder(nil))

        // Test and Save read their model immediately after this AppKit call.
        XCTAssertEqual(value, 500, "the action must see the committed value without another run-loop turn")
    }

    func testRejectedDraftKeepsEditorOpenAndClearsWarningAfterValidCorrection() throws {
        let suite = "UnitNumberFieldTests." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let runtime = PingRuntime(scheduler: MeasurementScheduler(probeFactory: DefaultProbeFactory()))
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite, runtimeOverride: runtime)
        model.beginAddingHost()
        model.draftHostName = "Sample"
        model.draftHostAddress = "example.com"
        model.showsAdvancedHostFields = true
        XCTAssertTrue(model.canAddDraftHost)
        let editor = try makeEditor(value: Binding(
            get: { model.draftTimeoutMilliseconds },
            set: { model.draftTimeoutMilliseconds = $0 }
        )) { message in
            model.draftNumberWarnings["Timeout"] = message
        }
        defer { editor.window.close() }
        editor.type("1,5")
        XCTAssertTrue(editor.window.makeFirstResponder(nil))
        model.testDraftHost()
        XCTAssertFalse(model.isTestingDraftHost)
        XCTAssertNil(model.draftTestResultText)
        model.addDraftHost()
        XCTAssertTrue(model.isCreatingHost)
        XCTAssertTrue(model.draftNumberWarnings["Timeout"]?.contains("period for decimals") == true)
        XCTAssertTrue(editor.window.makeFirstResponder(editor.field))
        let input = try XCTUnwrap(editor.field.currentEditor() as? NSTextView)
        input.selectAll(nil)
        input.insertText("1500.5", replacementRange: input.selectedRange())
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(editor.window.makeFirstResponder(nil))
        XCTAssertTrue(model.draftNumberWarnings.isEmpty)
        XCTAssertEqual(model.draftTimeoutMilliseconds, 1500.5)
        assertDisplayedText("1500.5", in: editor)
    }

    func testPlainDecimalsRoundTripAndNonDecimalSyntaxKeepsPreviousValue() throws {
        for input in ["1.5", "0x10", "1e3"] {
            var value = 60.0
            let editor = try makeEditor(value: Binding(get: { value }, set: { value = $0 }))
            defer { editor.window.close() }
            editor.type(input)
            XCTAssertTrue(editor.window.makeFirstResponder(nil))
            XCTAssertEqual(value, input == "1.5" ? 1.5 : 60)
            assertDisplayedText(input == "1.5" ? "1.5" : "60", in: editor)
        }
    }

    func testAmbiguousCommaCannotSilentlyMultiplyTheValue() throws {
        var value = 60.0
        let editor = try makeEditor(value: Binding(get: { value }, set: { value = $0 }))
        defer { editor.window.close() }
        editor.type("1,5")
        XCTAssertTrue(editor.window.makeFirstResponder(nil))
        XCTAssertEqual(value, 60)
        assertDisplayedText("60", in: editor)
    }

    func testInvalidEditKeepsOriginalValueAcrossValidPrefixes() throws {
        var value = 60.0
        let editor = try makeEditor(value: Binding(get: { value }, set: { value = $0 }))
        defer { editor.window.close() }

        editor.type("1e10") {
            XCTAssertEqual(value, 60, "valid prefixes of an invalid edit must not replace the original value")
        }
        XCTAssertEqual(editor.field.stringValue, "1e10")
        XCTAssertTrue(editor.window.makeFirstResponder(nil))
        XCTAssertEqual(value, 60)
        assertDisplayedText("60", in: editor)
    }

    func testNotificationCooldownClampsOnlyWhenEditingEnds() throws {
        var rules = NotificationRuleSet(cooldown: .seconds(60))
        let editor = try makeEditor(value: Binding(
            get: { rules.cooldown.seconds },
            set: { rules.commitCooldown(.seconds($0)) }
        ))
        defer { editor.window.close() }

        editor.type("86401") {
            XCTAssertEqual(rules.cooldown, .seconds(60), "typing must not commit or clamp a prefix")
        }
        XCTAssertEqual(editor.field.stringValue, "86401")
        XCTAssertTrue(editor.window.makeFirstResponder(nil))
        XCTAssertEqual(rules.cooldown, .seconds(86400))
        assertDisplayedText("86400", in: editor)
    }

    func testReturnCommitsOnce() throws {
        var value = 60.0
        var writes: [Double] = []
        let editor = try makeEditor(value: Binding(
            get: { value },
            set: {
                value = $0
                writes.append($0)
            }
        ))
        defer { editor.window.close() }
        writes.removeAll()

        editor.type("1200")
        XCTAssertTrue(writes.isEmpty)
        editor.textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))

        XCTAssertEqual(value, 1200)
        XCTAssertEqual(writes, [1200], "Return must not persist or schedule the same edit twice")
    }

    func testPendingDisplayNormalizationDoesNotReplaceANewEdit() throws {
        var value = 60.0
        let editor = try makeEditor(value: Binding(get: { value }, set: { value = $0 }))
        defer { editor.window.close() }

        editor.type("1e10")
        XCTAssertTrue(editor.window.makeFirstResponder(nil))
        XCTAssertTrue(editor.window.makeFirstResponder(editor.field))
        let resumedEditor = try XCTUnwrap(editor.field.currentEditor() as? NSTextView)
        resumedEditor.selectAll(nil)
        // Begin the same raw edit before the previous completion's queued work.
        // Pumping between characters would mask an insufficient text-only guard.
        resumedEditor.insertText("1e10", replacementRange: resumedEditor.selectedRange())
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(editor.field.stringValue, "1e10")
        XCTAssertEqual(value, 60)
    }
}
