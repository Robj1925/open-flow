import Testing
import OpenFlowCore

@Suite struct SpokenPunctuationTests {
    private func run(_ s: String) -> String { SpokenPunctuation.apply(s) }

    @Test func dictatedMarks() {
        #expect(run("hello comma how are you question mark") == "hello, how are you?")
        #expect(run("Send it today period Thanks.") == "Send it today. Thanks.")
        #expect(run("Note colon Buy milk.") == "Note: buy milk.")
        #expect(run("That is great exclamation point") == "That is great!")
    }

    @Test func engineAttachedPunctuationIsCleaned() {
        #expect(run("Hello, period.") == "Hello.")
        #expect(run("Okay comma, then we go.") == "Okay, then we go.")
    }

    @Test func wordsTalkedAboutStayWords() {
        #expect(run("The trial period ends Friday.") == "The trial period ends Friday.")
        #expect(run("It lasted a period of time.") == "It lasted a period of time.")
        #expect(run("Press the slash key.") == "Press the slash key.")
        #expect(run("Put a comma there.") == "Put a comma there.")
    }

    @Test func slashJoinsOrStartsCommands() {
        #expect(run("and slash or") == "and/or")
        #expect(run("input slash output is fine") == "input/output is fine")
        #expect(run("type slash compact") == "type /compact")
        #expect(run("slash help") == "/help")
        #expect(run("Run it. Slash Init now") == "Run it. /init now")
    }

    @Test func plainTextUnchanged() {
        let text = "Let's go ahead and check Kimi code."
        #expect(run(text) == text)
    }
}
