package app.tahakom

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Mo AI provider parses the Worker's own /api/models payload and stays behind the Planner interface. */
class MoAiTest {

    private val payload = """
        {"models":[
          {"id":"@cf/google/gemma-4-26b-a4b-it","label":"Gemma 4","vision":true,"maker":"Google"},
          {"id":"@cf/meta/llama-3.3-70b-instruct-fp8-fast","label":"Llama 3.3 70B","maker":"Meta"},
          {"id":"@cf/mistralai/mistral-small-3.1-24b-instruct","label":"Mistral Small 3.1","vision":true,"maker":"Mistral"}
        ],"dailyLimit":1000}
    """.trimIndent()

    @Test
    fun parsesTheWorkerModelList() {
        val models = MoAi.parseModels(payload)
        assertEquals(3, models.size)
        assertEquals("@cf/google/gemma-4-26b-a4b-it", models[0].id)
        assertEquals("Gemma 4", models[0].label)
        assertTrue(models[0].vision)
        assertFalse(models[1].vision)
        assertTrue(models[2].vision)
        assertTrue(models.any { it.id == MoAi.DEFAULT_MODEL })
    }

    @Test
    fun emptyOrBrokenPayloadGivesNoModels() {
        assertTrue(MoAi.parseModels("").isEmpty())
        assertTrue(MoAi.parseModels("not json").isEmpty())
        assertTrue(MoAi.parseModels("{}").isEmpty())
    }

    @Test
    fun defaultBaseIsHisWorker() {
        assertEquals("https://mo-ai-api.adhm60160.workers.dev", MoAi.DEFAULT_BASE)
    }
}
