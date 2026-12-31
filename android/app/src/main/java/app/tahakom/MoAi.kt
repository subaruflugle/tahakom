package app.tahakom

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject

/**
 * His own provider: the Mo AI Cloudflare Worker (`mo-ai-api`).
 *
 * It is an ordinary provider behind [Planner]: same config, same model list, same failover.
 * Auth is a Mo AI account (username + password) that returns a bearer token; models come from
 * `GET /api/models`; turns go to `POST /api/chat`, which answers in one JSON body (the Worker does
 * not stream, so [MoAiPlanner] hands the whole answer to the callback at once).
 */
object MoAi {
    const val DEFAULT_BASE = "https://mo-ai-api.adhm60160.workers.dev"

    /** Gemma 4 is one of the two vision models on the Worker, so it is the sane default for screen control. */
    const val DEFAULT_MODEL = "@cf/google/gemma-4-26b-a4b-it"

    data class ModelInfo(val id: String, val label: String, val maker: String, val vision: Boolean)

    class AuthError(message: String) : Exception(message)

    private val JSON = "application/json; charset=utf-8".toMediaType()

    private fun baseOf(base: String): String = base.trim().trimEnd('/').ifBlank { DEFAULT_BASE }

    private fun errorOf(raw: String, code: Int, fallback: String): String {
        val msg = runCatching { JSONObject(raw).optStringOrNull("error") }.getOrNull()
        return (msg?.takeIf { it.isNotBlank() } ?: "$fallback HTTP $code").trim()
    }

    /** Signs in and returns the bearer token plus the account name. */
    suspend fun login(base: String, username: String, password: String): Pair<String, String> =
        withContext(Dispatchers.IO) {
            val body = JSONObject()
                .put("username", username.trim())
                .put("password", password)
                .toString()
            val req = Request.Builder()
                .url(baseOf(base) + "/api/auth/login")
                .post(body.toRequestBody(JSON))
                .build()
            Http.cloud.newCall(req).execute().use { res ->
                val raw = res.body?.string().orEmpty()
                if (!res.isSuccessful) throw AuthError(errorOf(raw, res.code, "Mo AI"))
                val json = runCatching { JSONObject(raw) }.getOrNull()
                    ?: throw AuthError("Mo AI: unexpected answer")
                val token = json.optStringOrNull("token")
                    ?: throw AuthError("Mo AI: no token in the answer")
                val name = json.optJSONObject("user")?.optStringOrNull("username") ?: username.trim()
                token to name
            }
        }

    /**
     * The app has no login screen: it sends the device id it made once and the Worker hands back its
     * own account and token. Nothing is asked of the person using the app.
     */
    suspend fun appSession(base: String, device: String): Pair<String, String> = withContext(Dispatchers.IO) {
        val body = JSONObject().put("device", device).toString()
        val req = Request.Builder()
            .url(baseOf(base) + "/api/app/session")
            .post(body.toRequestBody(JSON))
            .build()
        Http.cloud.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) throw AuthError(errorOf(raw, res.code, "Mo AI"))
            val json = runCatching { JSONObject(raw) }.getOrNull()
                ?: throw AuthError("Mo AI: unexpected answer")
            val token = json.optStringOrNull("token")
                ?: throw AuthError("Mo AI: no token in the answer")
            val name = json.optJSONObject("user")?.optStringOrNull("username").orEmpty()
            token to name
        }
    }

    /** Runs on launch: signs the app in by itself the first time, and does nothing after that. */
    suspend fun ensureSession(prefs: Prefs) {
        if (!prefs.moaiToken.isNullOrBlank()) return
        val device = prefs.moaiDevice.ifBlank {
            val id = java.util.UUID.randomUUID().toString().replace("-", "")
            prefs.moaiDevice = id
            id
        }
        runCatching {
            val (token, name) = appSession(prefs.moaiBaseUrl, device)
            prefs.moaiToken = token
            if (name.isNotBlank()) prefs.moaiUser = name
            runCatching { prefs.moaiModelsJson = models(prefs.moaiBaseUrl) }
        }
    }

    /** The Worker's model list, exactly as `/api/models` returns it. */
    suspend fun models(base: String): String = withContext(Dispatchers.IO) {
        val req = Request.Builder().url(baseOf(base) + "/api/models").get().build()
        Http.cloud.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) throw AuthError(errorOf(raw, res.code, "Mo AI"))
            raw
        }
    }

    fun parseModels(json: String): List<ModelInfo> {
        if (json.isBlank()) return emptyList()
        val arr = runCatching { JSONObject(json).optJSONArray("models") }.getOrNull() ?: return emptyList()
        val out = ArrayList<ModelInfo>(arr.length())
        for (i in 0 until arr.length()) {
            val m = arr.optJSONObject(i) ?: continue
            val id = m.optStringOrNull("id") ?: continue
            out += ModelInfo(
                id = id,
                label = m.optStringOrNull("label") ?: id.substringAfterLast('/'),
                maker = m.optStringOrNull("maker").orEmpty(),
                vision = m.optBoolean("vision", false),
            )
        }
        return out
    }

    /** One planning turn: the operator contract goes in `system`, the request itself in the user message. */
    suspend fun chat(
        base: String,
        token: String,
        model: String,
        system: String,
        text: String,
        image: String?,
    ): String = withContext(Dispatchers.IO) {
        val user = JSONObject().put("role", "user").put("content", text)
        if (!image.isNullOrBlank()) {
            user.put("images", JSONArray().put("data:image/jpeg;base64,$image"))
        }
        val body = JSONObject()
            .put("model", model)
            .put("messages", JSONArray().put(user))
            .put("noDraw", true) // never spend an image generation on a planning turn
            // The Worker used to answer with its own chat system prompt and the command grammar never
            // reached the model, so it replied in prose and nothing was executed. It now takes ours.
            .apply { if (system.isNotBlank()) put("system", system) }
            .toString()
        val req = Request.Builder()
            .url(baseOf(base) + "/api/chat")
            .header("Authorization", "Bearer $token")
            .post(body.toRequestBody(JSON))
            .build()
        Http.cloud.newCall(req).execute().use { res ->
            val raw = res.body?.string().orEmpty()
            if (!res.isSuccessful) throw PlannerError(errorOf(raw, res.code, "Mo AI"))
            val json = runCatching { JSONObject(raw) }.getOrNull()
                ?: throw PlannerError("Mo AI: unexpected answer")
            json.optStringOrNull("answer").orEmpty()
        }
    }
}
