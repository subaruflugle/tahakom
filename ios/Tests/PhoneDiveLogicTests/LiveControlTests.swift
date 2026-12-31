import Foundation
import Testing
@testable import PhoneDiveLogic

@Suite("Live control regression replay")
struct LiveControlTests {
    private func screen(_ labels: [String], app: String = "Calculator", moved: Int? = nil,
                        disabled: Int? = nil, native: Bool = true) -> ScreenObservation {
        let elements = labels.enumerated().map { index, label in
            ScreenElement(id: index + 1, label: label, gridX: 300,
                gridY: (index + 1) * 14 + 70 + (moved == index + 1 ? 40 : 0),
                box: CGRect(x: 0.21, y: 0.15, width: 0.18, height: 0.03),
                role: "button", clickable: true, enabled: disabled != index + 1,
                flags: ["enabled"], source: native ? .axTree : .ocr)
        }
        return ScreenObservation(width: 1290, height: 2796, appHint: app, elements: elements,
            fingerprint: 1, imageBase64: nil, somAnnotated: false, hasNativeUITree: native)
    }

    @Test func scrollTurnsAFullScreenVideo() {
        #expect(Grammar.parse("scroll down")?.nums == [70])
        #expect(Grammar.parse("scroll up half")?.nums == [27])
        #expect(Grammar.parse("scroll right little")?.word == "right")
        #expect(Grammar.parse("scroll down lots") == nil)
        let down = ScrollStroke.points(direction: "down", percent: 70)
        #expect(down == (500, 850, 500, 150))
        #expect(ScrollStroke.points(direction: "up", percent: 70) == (500, 150, 500, 850))
        // The page on the right comes when the finger moves left.
        #expect(ScrollStroke.points(direction: "right", percent: 70) == (850, 500, 150, 500))
        #expect(ScrollStroke.points(direction: "left", percent: 70) == (150, 500, 850, 500))
    }

    @Test func quickSwipesTurnAPageAndSlowOrEdgeSwipesStay() {
        #expect(Grammar.parse("swipe 500 700 500 250")?.nums == [500, 840, 500, 120, 220])
        #expect(Grammar.parse("swipe 500 300 500 750 200")?.nums == [500, 160, 500, 880, 200])
        #expect(Grammar.parse("swipe 500 700 500 250 600")?.nums == [500, 700, 500, 250, 600])
        #expect(Grammar.parse("swipe 500 990 500 400")?.nums == [500, 990, 500, 400, 220])
        #expect(Grammar.parse("swipe 500 5 500 600")?.nums == [500, 5, 500, 600, 220])
        #expect(Grammar.parse("swipe 800 500 200 500")?.nums == [800, 500, 200, 500, 220])
    }

    @Test func targetSelection() throws {
        #expect(screen(["Play", "Play"]).uniqueTarget("Play") == nil)
        #expect(screen(["Playlists", "Play Next"]).uniqueTarget("Play") == nil)
        #expect(screen(["Play"], disabled: 1).uniqueTarget("Play") == nil)
        #expect(screen(["Play"]).uniqueTarget(" play ")?.id == 1)
        #expect(screen(["+", "−", "="]).uniqueTarget("−")?.id == 2)
        let mismatch = try #require(Grammar.parse("tap #1 \"Pause\""))
        #expect(screen(["Play"]).target(mismatch) == nil)
        #expect(Grammar.parse("tap 1140 1700") == nil)
        #expect(Grammar.parse("double -2 12") == nil)
        #expect(Grammar.parse("swipe 500 700 500 200 1300")?.screenChanging == true)
        #expect(Grammar.parse("scroll down")?.screenChanging == true)
    }

    @Test func keypadBatch() throws {
        let keys = ["1","2","3","4","5","6","7","8","9","0","−","+","×","÷",".","="]
        let original = screen(keys)
        let cmds = ["tap #7","tap #12","tap #5","tap #16"].compactMap(Grammar.parse)
        #expect(cmds.count == 4)
        let pairs = zip(cmds, cmds.dropFirst())
        #expect(pairs.filter { original.allowsKeyPair($0, $1, fresh: screen(keys)) }.count == 3)
        for changed in [screen(keys, app: "Notes"), screen(keys, moved: 12), screen(keys, disabled: 12),
                        screen(keys + ["Dismiss"]), screen(keys, native: false)] {
            #expect(!original.allowsKeyPair(cmds[0], cmds[1], fresh: changed))
        }
        let coords = try #require(Grammar.parse("tap 300 700"))
        #expect(!original.allowsKeyPair(cmds[0], coords, fresh: original))
        #expect(!original.sameTarget(77, as: original))
    }

    private func form(title: String, role: String = "text_field", native: Bool = true) -> ScreenObservation {
        func element(_ id: Int, _ label: String, _ role: String, value: String = "", enabled: Bool = true) -> ScreenElement {
            ScreenElement(id: id, label: label, gridX: 500, gridY: id * 60, box: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.03),
                role: role, value: value, clickable: role == "button", editable: role != "button", enabled: enabled,
                source: native ? .axTree : .ocr)
        }
        return ScreenObservation(width: 1320, height: 2868, appHint: "Calendar",
            elements: [element(1, "Done", "button", enabled: !title.isEmpty), element(2, "Title", role, value: title)],
            fingerprint: 1, imageBase64: nil, somAnnotated: false, hasNativeUITree: native)
    }

    // Calendar, build 5: the app said typed "المستشفى" while the Title field stayed empty and Done stayed disabled.
    @Test func reportsTextThatDidNotReachTheField() throws {
        let type = try #require(Grammar.parse("type \"المستشفى\" #2"))
        #expect(TypedTextCheck.warning(for: type, after: form(title: "")) != nil)
        #expect(TypedTextCheck.warning(for: type, after: form(title: "المستشفى")) == nil)
        let phone = try #require(Grammar.parse("type \"0791234567\""))
        #expect(TypedTextCheck.warning(for: phone, after: form(title: "079 123 4567")) == nil)
        // The screen cannot prove these cases, so there is no warning.
        #expect(TypedTextCheck.warning(for: type, after: form(title: "", role: "secure_text_field")) == nil)
        #expect(TypedTextCheck.warning(for: type, after: form(title: "", native: false)) == nil)
        #expect(TypedTextCheck.warning(for: type, after: nil) == nil)
        let emoji = try #require(Grammar.parse("type \"🎉\""))
        #expect(TypedTextCheck.warning(for: emoji, after: form(title: "")) == nil)
    }

    // WhatsApp: Return came before the text and pressed "Don't Allow Paste". The app then said that it sent the message.
    @Test func aMessageThatIsStillInTheBoxWasNotSent() throws {
        let send = try #require(Grammar.parse("type_enter \"كيف حالكم؟ شو أخباركم؟\""))
        #expect(TypedTextCheck.warning(for: send, after: form(title: "كيف حالكم؟ شو أخباركم؟"))?.contains("NOT sent") == true)
        #expect(TypedTextCheck.warning(for: send, after: form(title: "")) == nil)
        // An old message with the same words does not prove that the field has the text.
        var chat = form(title: "").elements
        chat.append(ScreenElement(id: 3, label: "Your message, كيف حالكم؟ شو أخباركم؟", gridX: 500, gridY: 300, box: .zero, source: .axTree))
        chat[1] = ScreenElement(id: 2, label: "Compose message", gridX: 500, gridY: 900, box: .zero, role: "text_field", editable: true, focused: true, source: .axTree)
        let screen = ScreenObservation(width: 1320, height: 2868, appHint: "WhatsApp", elements: chat, fingerprint: 2,
            imageBase64: nil, somAnnotated: false, hasNativeUITree: true)
        #expect(TypedTextCheck.check("كيف حالكم؟ شو أخباركم؟", in: screen) == .missing)
    }

    @Test func doesNotPressReturnWhileThePasteQuestionIsOpen() {
        func screen(_ labels: [String], native: Bool = true) -> ScreenObservation {
            ScreenObservation(width: 1320, height: 2868, appHint: "WhatsApp", elements: labels.enumerated().map {
                ScreenElement(id: $0.offset, label: $0.element, gridX: 500, gridY: 500, box: .zero, role: "button", source: .axTree)
            }, fingerprint: 3, imageBase64: nil, somAnnotated: false, hasNativeUITree: native)
        }
        let focused = ScreenObservation(width: 1320, height: 2868, appHint: "WhatsApp", elements: [
            ScreenElement(id: 1, label: "Message", gridX: 500, gridY: 900, box: .zero, role: "text_field", editable: true, focused: true, source: .axTree)
        ], fingerprint: 4, imageBase64: nil, somAnnotated: false, hasNativeUITree: true)
        let english = screen(["Don’t Allow Paste", "Allow Paste"])
        #expect(TypedTextCheck.pasteQuestion(in: english)?.id == 1)
        #expect(TypedTextCheck.checkPaste("مرحبا", before: nil, after: english) == .missing)
        #expect(TypedTextCheck.checkPaste("مرحبا", before: nil, after: screen(["Don’t Allow Paste", "Allow Paste"], native: false)) == .missing)
        #expect(TypedTextCheck.checkPaste("Bonjour", before: focused, after: screen(["Refuser", "Autoriser"])) == .missing)
        #expect(TypedTextCheck.checkPaste("مرحبا", before: nil, after: screen(["Home"])) == .unknown)
    }

    @Test func pastesWhenThePhoneHasASecondKeyboard() {
        #expect(TypingLayout.keysAreAmbiguous(inputModes: ["en-US", "ar", "emoji"]))
        #expect(TypingLayout.keysAreAmbiguous(inputModes: ["en-US", "fr-FR"]))
        #expect(!TypingLayout.keysAreAmbiguous(inputModes: ["en-US", "en-GB", "emoji", "dictation"]))
    }

    @Test func namesADisabledButton() {
        #expect(form(title: "").disabledTarget("Done")?.id == 1)
        #expect(form(title: "المستشفى").disabledTarget("Done") == nil)
        #expect(form(title: "").disabledTarget("Save") == nil)
    }

    @Test func acceptsABareElementNumberAfterText() {
        #expect(Grammar.parse("type \"المستشفى\" 3")?.ref == 3)
        #expect(Grammar.parse("type \"المستشفى\" #3")?.ref == 3)
        #expect(Grammar.parse("type \"hello\" 3 4") == nil)
        #expect(Grammar.parse("type \"hello\" 0") == nil)
        #expect(Grammar.parse("type \"hello\" #3 4") == nil)
    }

    @Test func completeTable() {
        let table = screen((1...60).map { "Sample item number \($0)" }).describe()
        #expect(table.count > 2200)
        #expect(table.split(separator: "\n").count == 60)
        #expect(table.hasSuffix("#60 button \"Sample item number 60\" (300,910) [enabled]"))
    }

    @Test func reasoningLifecycle() {
        #expect(LiveReasoning.level(model: "unknown", preference: "LOW") == "MINIMAL")
        #expect(LiveReasoning.level(model: "gemini-live-1", preference: "MEDIUM") == "MEDIUM")
        #expect(LiveReasoning.finished(level: "MINIMAL", status: nil, turnComplete: true))
        #expect(!LiveReasoning.finished(level: "LOW", status: "IN_PROGRESS", turnComplete: true))
        #expect(LiveReasoning.finished(level: "LOW", status: "IDLE", turnComplete: false))
        let prompt = ModelPrompts.systemPrompt(for: .geminiLive, languageMode: "auto")
        #expect(prompt.contains("mixed-language"))
        #expect(!prompt.contains("NO MIXING"))
        let rtPrompt = ModelPrompts.systemPrompt(for: .openaiRealtime, languageMode: "en")
        #expect(!rtPrompt.contains("Never refuse by saying you cannot control a phone"))
    }

    @Test func uiTreePrioritizerKeepsFocusedFieldsAndBottomControlsUnderDenseLimit() {
        var dense: [ScreenElement] = []
        // 95 passive middle text rows that would normally push out bottom actions at a raw prefix(75) cap
        for i in 1...95 {
            dense.append(ScreenElement(
                id: i, label: "Row \(i)", gridX: 400, gridY: 200 + (i * 5),
                box: CGRect(x: 0.1, y: 0.2 + Double(i) * 0.005, width: 0.8, height: 0.01),
                role: "text", clickable: false, enabled: true, source: .axTree
            ))
        }
        // Bottom Send button & focused search field at indices 96 and 97
        dense.append(ScreenElement(
            id: 96, label: "Search", gridX: 500, gridY: 120,
            box: CGRect(x: 0.1, y: 0.10, width: 0.8, height: 0.04),
            role: "search_field", clickable: true, editable: true, enabled: true, focused: true, source: .axTree
        ))
        dense.append(ScreenElement(
            id: 97, label: "Send", gridX: 900, gridY: 920,
            box: CGRect(x: 0.85, y: 0.90, width: 0.12, height: 0.05),
            role: "button", clickable: true, enabled: true, source: .axTree
        ))
        let chosen = UITreePrioritizer.select(dense, budget: 40)
        #expect(chosen.count == 40)
        #expect(chosen.contains { $0.label == "Search" })
        #expect(chosen.contains { $0.label == "Send" })
    }

    @Test func targetResolverRejectsAmbiguousContactsAndPicksUniqueExact() {
        let contacts = ["Ahmad Ali", "Ahmad Hasan", "Omar Tamimi"]
        let amb = TargetResolver.resolve(query: "Ahmad", in: contacts, label: { $0 })
        if case .ambiguous(let matches) = amb {
            #expect(matches.count == 2)
        } else {
            Issue.record("Expected ambiguous match for two Ahmads")
        }
        let uniq = TargetResolver.resolve(query: "Omar", in: contacts, label: { $0 })
        if case .unique(let hit) = uniq {
            #expect(hit == "Omar Tamimi")
        } else {
            Issue.record("Expected unique match for Omar")
        }
    }

    @Test func batchPolicyExtendsBeyondCalculatorToFormsAndDrawing() throws {
        let field = ScreenElement(
            id: 1, label: "To", gridX: 500, gridY: 200,
            box: CGRect(x: 0.1, y: 0.18, width: 0.8, height: 0.05),
            role: "text_field", clickable: true, editable: true, enabled: true, source: .axTree
        )
        let field2 = ScreenElement(
            id: 2, label: "Subject", gridX: 500, gridY: 320,
            box: CGRect(x: 0.1, y: 0.30, width: 0.8, height: 0.05),
            role: "text_field", clickable: true, editable: true, enabled: true, source: .axTree
        )
        let before = ScreenObservation(width: 1290, height: 2796, appHint: "Mail", elements: [field, field2],
            fingerprint: 10, imageBase64: nil, somAnnotated: false, hasNativeUITree: true, keyboard: false, screenRevision: 1)
        let afterFocus = ScreenObservation(width: 1290, height: 2796, appHint: "Mail", elements: [field, field2],
            fingerprint: 11, imageBase64: nil, somAnnotated: false, hasNativeUITree: true, keyboard: true, screenRevision: 2)
        let tapField1 = try #require(Grammar.parse("tap #1"))
        let typeText = try #require(Grammar.parse("type \"hello\""))
        let tapField2 = try #require(Grammar.parse("tap #2"))
        let pressEnter = try #require(Grammar.parse("enter"))
        #expect(BatchPolicy.canContinue(after: tapField1, next: typeText, before: before, fresh: afterFocus))
        #expect(BatchPolicy.canContinue(after: typeText, next: pressEnter, before: afterFocus, fresh: afterFocus))
        #expect(BatchPolicy.canContinue(after: typeText, next: tapField2, before: afterFocus, fresh: afterFocus))

        let switchedApp = ScreenObservation(width: 1290, height: 2796, appHint: "Safari", elements: [],
            fingerprint: 12, imageBase64: nil, somAnnotated: false, hasNativeUITree: true, keyboard: false, screenRevision: 3)
        #expect(!BatchPolicy.canContinue(after: tapField1, next: typeText, before: before, fresh: switchedApp))
    }

    @Test func outcomeVerifierSuggestsSingleRetryOnUnchangedTap() throws {
        let btn = ScreenElement(
            id: 1, label: "Next", gridX: 500, gridY: 700,
            box: CGRect(x: 0.3, y: 0.68, width: 0.4, height: 0.05),
            role: "button", clickable: true, enabled: true, source: .axTree
        )
        let obs = ScreenObservation(width: 1290, height: 2796, appHint: "Settings", elements: [btn],
            fingerprint: 42, imageBase64: nil, somAnnotated: false, hasNativeUITree: true, screenRevision: 5)
        let tap = try #require(Grammar.parse("tap #1"))
        let check = ActionOutcomeVerifier.verify(cmd: tap, before: obs, after: obs, visuallyChanged: false, allowRetry: true)
        #expect(check == .retryTarget(btn))
        let changed = ActionOutcomeVerifier.verify(cmd: tap, before: obs, after: obs, visuallyChanged: true, allowRetry: true)
        if case .verified = changed {} else { Issue.record("Expected verified when visually changed") }
    }

    @Test func liveQuestionDetectorAndExecutionHealthGate() {
        #expect(LiveQuestionDetector.isClarifyingQuestion("Which Ahmad do you mean"))
        #expect(LiveQuestionDetector.isClarifyingQuestion("أي أحمد تقصد"))
        #expect(LiveQuestionDetector.isClarifyingQuestion("Send it now?"))
        #expect(!LiveQuestionDetector.isClarifyingQuestion("Opened Notes."))

        #expect(ExecutionHealthGate.check(screenReady: true, inputReady: true, voiceRequired: false, micHealthy: false) == .ready)
        #expect(!ExecutionHealthGate.check(screenReady: true, inputReady: true, voiceRequired: true, micHealthy: false).isReady)
        #expect(!ExecutionHealthGate.check(screenReady: false, inputReady: true, voiceRequired: false, micHealthy: true).isReady)
    }

    @Test @MainActor func sessionNoticesCoalescesDeduplicatesAndRateLimitsIssues() async {
        var events: [SessionNotices.Event] = []
        var fakeNow: TimeInterval = 100
        let notices = SessionNotices(
            delay: .milliseconds(40),
            retryDelay: .milliseconds(80),
            issueCooldownSeconds: 60,
            now: { fakeNow },
            post: { events.append($0) }
        )

        // Streaming answer fragments coalesce into one notification.
        notices.answer("Which Ahmad")
        notices.answer("Which Ahmad do you mean?")
        try? await Task.sleep(for: .milliseconds(80))
        #expect(events == [.answer(text: "Which Ahmad do you mean?", isQuestion: true)])

        // Duplicate answer is suppressed; Arabic question flushes immediately when requested.
        notices.answer("Which Ahmad do you mean?", immediate: true)
        #expect(events.count == 1)
        notices.answer("أي أحمد تقصد؟", immediate: true)
        #expect(events.last == .answer(text: "أي أحمد تقصد؟", isQuestion: true))

        // Issue notices respect the 60s cooldown until recovered + elapsed.
        notices.issue("Connection dropped")
        notices.issue("Connection dropped again")
        #expect(events.filter { if case .issue = $0 { return true }; return false }.count == 1)

        notices.recovered()
        fakeNow += 61
        notices.issue("Still offline")
        #expect(events.last == .issue("Still offline"))

        notices.finish("Session ended")
        #expect(events.last == .issue("Session ended"))
    }
}
