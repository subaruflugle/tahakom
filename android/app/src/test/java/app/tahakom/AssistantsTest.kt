package app.tahakom

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AssistantsTest {
    @Test fun modelIdsBecomeReadableNames() {
        assertEquals("DeepSeek Flash", Assistants.displayName("deepseek", "deepseek-flash"))
        assertEquals("Gemini 4 Live", Assistants.displayName("gemini_live", "gemini-4-live"))
        assertEquals("GPT Realtime 2.1 Mini", Assistants.displayName("openai_realtime", "gpt-realtime-2.1-mini"))
        assertEquals("Claude Sonnet", Assistants.displayName("claude", "sonnet"))
        assertEquals("Gemini 2.5 Flash", Assistants.displayName("openrouter", "google/gemini-2.5-flash"))
        assertEquals("Skydive", Assistants.displayName("skydive", ""))
    }

    @Test fun everyProviderHasItsOwnId() {
        // Unique ids, and the provider list only grows when one is really added.
        assertEquals(Assistants.all.size, Assistants.all.map { it.id }.toSet().size)
        assertEquals(9, Assistants.all.size)
    }

    @Test fun onlyHisOwnProviderIsOffered() {
        assertEquals(listOf("moai"), Assistants.offered.map { it.id })
        assertTrue(Assistants.all.any { it.id == "moai" })
    }
}
