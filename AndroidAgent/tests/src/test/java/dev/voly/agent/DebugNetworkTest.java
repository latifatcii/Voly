package dev.voly.agent;

import android.os.SystemClock;
import android.os.Looper;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.Shadows;
import org.robolectric.annotation.Config;
import org.robolectric.shadows.ShadowBuild;

import java.io.InterruptedIOException;
import java.lang.reflect.Field;
import java.net.ResponseCache;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import okhttp3.Interceptor;
import okhttp3.FormBody;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Protocol;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;
import okhttp3.ResponseBody;
import okhttp3.internal.connection.RealCall;
import okhttp3.internal.http.RealInterceptorChain;

import static org.junit.Assert.*;

/** Real OkHttp chain ending at an in-memory interceptor. No DNS, sockets or sample app involved. */
@RunWith(RobolectricTestRunner.class)
@Config(sdk = 35)
public class DebugNetworkTest {
    private static final String USER_PATH = "/v2/users/alice/orders/7391";
    private static final String URL = "https://test.invalid" + USER_PATH + "?token=PRIVATE";
    private static final String JSON = "{\"name\":\"PRIVATE\",\"rows\":[{\"total\":42}]}";
    private static final String RULE = "{\"method\":\"GET\",\"host\":\"test.invalid\","
        + "\"path\":\"" + USER_PATH + "\",\"status\":429,\"rule_id\":\"scenario1\"";
    private final AtomicInteger calls = new AtomicInteger();
    private ResponseCache previous;

    @Before public void start() {
        previous = ResponseCache.getDefault();
        ShadowBuild.setHardware("ranchu");
        DebugNetwork.enable(true);
    }

    @After public void stop() {
        DebugNetwork.enable(false);
        ResponseCache.setDefault(previous);
    }

    private JSONObject run(String action, String payload) {
        JSONObject response = DebugNetwork.action(action, payload);
        assertFalse(response.toString(), response.has("error"));
        return response;
    }

    private JSONArray events() throws Exception {
        return run("trace_read", "{}").getJSONArray("events");
    }

    private Response request() throws Exception {
        return request(false);
    }

    private Response request(boolean cancelled) throws Exception {
        Request req = new Request.Builder().url(URL).header("X-Private", "PRIVATE").build();
        return request(req, cancelled);
    }

    private Response request(Request req, boolean cancelled) throws Exception {
        Interceptor app = chain -> {
            calls.incrementAndGet();
            return new Response.Builder().protocol(Protocol.HTTP_1_1).code(201).message("Created")
                .request(chain.request()).body(ResponseBody.create(JSON, MediaType.get("application/json"))).build();
        };
        RealCall call = (RealCall) new OkHttpClient().newCall(req);
        ArrayList<Interceptor> list = new ArrayList<>(Collections.singletonList(app));
        RealInterceptorChain chain = new RealInterceptorChain(call, list, 0, null, req, 1000, 1000, 1000);
        DebugOkHttp.install(chain);
        DebugOkHttp.install(chain);
        assertEquals(2, list.size());
        if (cancelled) call.cancel();
        return chain.proceed(req);
    }

    @Test public void unmodifiedResponseAndRedactedTrace() throws Exception {
        try (Response response = request()) {
            assertEquals(201, response.code());
            assertEquals(JSON, response.body().string());
        }
        assertEquals(1, calls.get());
        JSONObject event = events().getJSONObject(0);
        assertEquals("/v2/users/:id/orders/:id", event.getString("path"));
        assertEquals("test.invalid", event.getString("host"));
        assertFalse(event.toString().contains("PRIVATE"));
        assertFalse(event.has("shape"));
        assertFalse(event.has("body"));
        run("trace_pause", "{\"paused\":false,\"inspect_json\":true}");
        try (Response response = request()) {
            assertEquals(JSON, response.body().string());
        }
        String shape = events().getJSONObject(1).getString("shape");
        assertTrue(shape.contains("number"));
        assertFalse(shape.contains("PRIVATE"));
        assertFalse(shape.contains("42"));
    }

    @Test public void oneShotMockAndConditionalCleanup() throws Exception {
        run("mock_set", RULE + ",\"once\":true,\"body\":\"[123]\"}");
        assertTrue(DebugNetwork.action("mock_clear", "{\"rule_id\":\"wrong\"}").has("error"));
        try (Response response = request()) {
            assertEquals(429, response.code());
            assertEquals("[123]", response.body().string());
        }
        assertEquals(0, calls.get());
        assertEquals("scenario1", events().getJSONObject(0).getString("rule_id"));
        assertEquals(1, run("trace_read", "{}").getJSONObject("mock").getInt("hits"));
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertEquals(1, calls.get());
        assertFalse(events().getJSONObject(1).getBoolean("mocked"));
        assertFalse(run("mock_clear", "{\"rule_id\":\"scenario1\"}").has("mock"));
    }

    @Test public void offlineAndTimeoutNeverLeakToNetwork() throws Exception {
        run("throttle", "{\"offline\":true,\"ttl_seconds\":3}");
        assertThrows(UnknownHostException.class, this::request);
        run("mock_set", RULE + ",\"timeout\":true,\"ttl_seconds\":1}");
        assertThrows(SocketTimeoutException.class, this::request);
        assertEquals("timeout", events().getJSONObject(1).getString("error"));
        assertTrue(events().getJSONObject(1).getBoolean("mocked"));
        assertEquals("scenario1", events().getJSONObject(1).getString("rule_id"));
        assertEquals(0, calls.get());
        SystemClock.sleep(4000);
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertEquals(1, calls.get());
    }

    @Test public void turningOffJsonRemovesPriorShapesAndInvalidatesPendingInspections() throws Exception {
        run("trace_pause", "{\"paused\":false,\"inspect_json\":true}");
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertTrue(events().getJSONObject(0).has("shape"));
        DebugNetwork.Call pending = DebugNetwork.begin("GET", new URL(URL), true);
        assertTrue(DebugNetwork.shouldInspect(pending));
        run("trace_pause", "{\"paused\":false,\"inspect_json\":false}");
        assertFalse(events().getJSONObject(0).has("shape"));
        assertFalse(DebugNetwork.shouldInspect(pending));
        run("trace_pause", "{\"paused\":false,\"inspect_json\":true}");
        assertFalse(DebugNetwork.shouldInspect(pending));
        DebugNetwork.complete(pending, 200, 17, null, "{\"prior\":\"string\"}");
        assertEquals(2, events().length());
        assertFalse(events().getJSONObject(1).has("shape"));
        try (Response response = request()) { assertEquals(201, response.code()); }
        assertTrue(events().getJSONObject(2).has("shape"));
    }

    @Test public void cancelledDelayDoesNotConfirmDeliveryOrContactUpstream() throws Exception {
        run("mock_set", RULE + ",\"delay_ms\":150,\"timeout\":true}");
        assertThrows(InterruptedIOException.class, () -> request(true));
        JSONObject row = events().getJSONObject(0);
        assertEquals("interrupted", row.getString("error"));
        assertFalse(row.getBoolean("mocked"));
        assertFalse(row.has("rule_id"));
        assertEquals(0, calls.get());
        JSONObject rule = run("trace_read", "{}").getJSONObject("mock");
        assertEquals(0, rule.getInt("hits"));
        assertFalse(rule.getBoolean("active"));
    }

    @Test public void unsuccessfulMockConstructionCannotCountAsAHit() throws Exception {
        run("mock_set", RULE + "}");
        DebugNetwork.Call call = DebugNetwork.begin("GET", new URL(URL), true);
        assertNotNull(call.rule);
        DebugNetwork.complete(call, 0, 0, "request failed", null, false);
        JSONObject row = events().getJSONObject(0);
        assertFalse(row.getBoolean("mocked"));
        assertFalse(row.has("rule_id"));
        assertEquals(0, run("trace_read", "{}").getJSONObject("mock").getInt("hits"));
    }

    @Test public void clearExposesLastPriorIdAndPreservesExclusiveCursorOrder() throws Exception {
        URL url = new URL(URL);
        long initial = run("trace_read", "{}").getLong("cleared_through");
        DebugNetwork.complete(DebugNetwork.begin("GET", url, true), 200, 0, null, null);
        long previous = events().getJSONObject(0).getLong("id");
        assertTrue(previous > initial);
        assertEquals(previous, run("trace_clear", "{}").getLong("cleared_through"));
        for (int i = 0; i < 3; i++)
            DebugNetwork.complete(DebugNetwork.begin("GET", url, true), 200, i, null, null);
        JSONObject first = run("trace_read", "{\"after\":0,\"limit\":1}");
        long cursor = first.getJSONArray("events").getJSONObject(0).getLong("id");
        assertEquals(previous + 1, cursor);
        assertEquals(previous, first.getLong("cleared_through"));
        JSONObject second = run("trace_read", "{\"after\":" + cursor + ",\"limit\":1}");
        assertEquals(previous, second.getLong("cleared_through"));
        assertEquals(cursor + 1, second.getJSONArray("events").getJSONObject(0).getLong("id"));
        assertEquals(cursor + 2, run("trace_read", "{\"limit\":1}")
            .getJSONArray("events").getJSONObject(0).getLong("id"));
    }

    @Test public void concurrentRequestsConsumeOneShotExactlyOnce() throws Exception {
        run("mock_set", RULE + "}");
        int workers = 16;
        ExecutorService pool = Executors.newFixedThreadPool(workers);
        CountDownLatch ready = new CountDownLatch(workers), gate = new CountDownLatch(1);
        ArrayList<Future<Integer>> results = new ArrayList<>();
        try {
            for (int i = 0; i < workers; i++) results.add(pool.submit(() -> {
                ready.countDown();
                gate.await();
                try (Response response = request()) { return response.code(); }
            }));
            assertTrue(ready.await(5, TimeUnit.SECONDS));
            gate.countDown();
            int mocked = 0;
            for (Future<Integer> result : results) {
                int code = result.get(10, TimeUnit.SECONDS);
                if (code == 429) mocked++;
                else assertEquals(201, code);
            }
            assertEquals(1, mocked);
            assertEquals(workers - 1, calls.get());
            JSONArray rows = events();
            assertEquals(workers, rows.length());
            for (int i = 1; i < workers; i++)
                assertEquals(rows.getJSONObject(i - 1).getLong("id") + 1, rows.getJSONObject(i).getLong("id"));
            assertFalse(run("trace_read", "{}").getJSONObject("mock").getBoolean("active"));
        } finally {
            gate.countDown();
            pool.shutdownNow();
        }
    }

    @Test public void clearDiscardsInFlightAndCursorReadsOldestFirst() throws Exception {
        URL url = new URL(URL);
        DebugNetwork.Call previousCall = DebugNetwork.begin("GET", url, true);
        run("trace_clear", "{}");
        DebugNetwork.complete(previousCall, 200, 0, null, null);
        assertEquals(0, events().length());
        for (int i = 0; i < 520; i++)
            DebugNetwork.complete(DebugNetwork.begin("GET", url, true), 200, i, null, null);
        JSONArray latest = events();
        assertEquals(200, latest.length());
        assertEquals(320, latest.getJSONObject(0).getInt("bytes"));
        assertEquals(519, latest.getJSONObject(199).getInt("bytes"));
        JSONObject page = run("trace_read", "{\"after\":0,\"limit\":2}");
        assertEquals(8, page.getInt("dropped"));
        assertEquals(8, page.getJSONArray("events").getJSONObject(0).getInt("bytes"));
        run("trace_pause", "{\"paused\":true}");
        assertNull(DebugNetwork.begin("GET", url, true));
    }

    @Test public void invalidRulesPreserveExistingMock() throws Exception {
        run("mock_set", RULE + "}");
        for (String bad : new String[]{",\"delay_ms\":-1}", ",\"delay_ms\":0.5}", ",\"ttl_seconds\":0}",
                ",\"delay_ms\":10001}", ",\"ttl_seconds\":301}", ",\"once\":\"no\"}",
                ",\"body\":\"bad JSON\"}", ",\"path\":\"/session/*\"}",
                ",\"path\":\"/private?token\"}", ",\"rule_id\":\"bad id\"}"})
            assertTrue(DebugNetwork.action("mock_set", RULE + bad).has("error"));
        assertEquals("scenario1", run("trace_read", "{}").getJSONObject("mock").getString("rule_id"));
        DebugNetwork.enable(false);
        assertTrue(DebugNetwork.action("trace_read", "{}").has("error"));
        DebugNetwork.enable(true);
        assertFalse(run("trace_read", "{}").has("mock"));
    }

    private void capture() {
        run("curl_capture", "{\"enabled\":true,\"host\":\"TEST.invalid\",\"ttl_seconds\":30}");
    }

    private JSONObject export(Request req) throws Exception {
        try (Response response = request(req, false)) {
            assertSame(req, response.request());
            assertEquals(201, response.code());
        }
        JSONArray events = events();
        long id = events.getJSONObject(events.length() - 1).getLong("id");
        return DebugNetwork.action("export_curl", "{\"id\":" + id + "}");
    }

    @Test public void exportIsScopedToNewOkHttpCallsAndSanitizesAllFields() throws Exception {
        Request req = new Request.Builder()
            .url("https://PRIVATE:PRIVATE@test.invalid:8042/v1/orders?item=a%2Bb&%74oken=PRIVATE&item=3#PRIVATE")
            .header("X-Public", "value").header("Authorization", "Bearer PRIVATE")
            .header("Cookie", "PRIVATE").header("X-API-Key", "PRIVATE")
            .post(RequestBody.create("{\"items\":[{\"card\":5,\"password\":\"PRIVATE\",\"valid\":true}],"
                + "\"details\":{\"access_token\":\"PRIVATE\"}}", MediaType.get("application/my+json"))).build();
        assertTrue(export(req).has("error"));
        assertFalse(run("trace_read", "{}").has("curl_ids"));
        capture();
        assertTrue(export(req.newBuilder().url("https://sub.test.invalid/orders").build()).has("error"));
        JSONObject out = export(req);
        assertEquals("POST", out.getString("method"));
        assertEquals("https://test.invalid:8042/v1/orders?item=a%2Bb&%74oken=REDACTED&item=3", out.getString("url"));
        assertTrue(out.getBoolean("redacted"));
        assertFalse(out.toString().contains("PRIVATE"));
        assertEquals("value", out.getJSONObject("headers").getString("X-Public"));
        assertTrue(out.getJSONObject("headers").getString("Content-Type").startsWith("application/my+json"));
        JSONObject body = new JSONObject(out.getString("body"));
        assertEquals("REDACTED", body.getJSONObject("details").getString("access_token"));
        assertEquals(5, body.getJSONArray("items").getJSONObject(0).getInt("card"));
        assertEquals("REDACTED", body.getJSONArray("items").getJSONObject(0).getString("password"));
        DebugNetwork.complete(DebugNetwork.begin("GET", new URL(URL), false), 200, 50, null, null);
        JSONObject trace = run("trace_read", "{}");
        assertEquals("test.invalid", trace.getString("curl_host"));
        assertEquals(1, trace.getJSONArray("curl_ids").length());
        assertTrue(trace.getInt("curl_seconds") > 0 && trace.getInt("curl_seconds") <= 30);
        assertFalse(trace.toString().contains("PRIVATE"));
        assertFalse(trace.toString().contains("X-Public"));
        assertFalse(trace.toString().contains("item="));
        assertEquals(3, calls.get());
        JSONObject reset = export(new Request.Builder().url("https://test.invalid/re%73et/PRIVATE/PRIVATE").build());
        assertEquals("https://test.invalid/re%73et/REDACTED/REDACTED", reset.getString("url"));
        assertTrue(reset.getBoolean("redacted"));
        assertFalse(events().toString().contains("PRIVATE"));
    }

    @Test public void exportPreservesBuiltInFormsByteStringsAndByteRanges() throws Exception {
        capture();
        Request.Builder builder = new Request.Builder().url("http://test.invalid/orders?color=blue");
        FormBody form = new FormBody.Builder().add("filter", "red & blue").add("session_id", "PRIVATE").build();
        JSONObject out = export(builder.post(form).build());
        assertEquals("filter=red%20%26%20blue&session_id=REDACTED", out.getString("body"));
        assertEquals("application/x-www-form-urlencoded", out.getJSONObject("headers").getString("Content-Type"));
        assertTrue(out.getBoolean("redacted"));
        MediaType json = MediaType.get("application/json");
        String original = "{ \"text\": \"don't change this\" }";
        JSONObject string = export(builder.post(RequestBody.create(okio.ByteString.encodeUtf8(original), json)).build());
        assertEquals(original, string.getString("body"));
        assertFalse(string.getBoolean("redacted"));
        byte[] raw = "PRIVATE[1,2]PRIVATE".getBytes(java.nio.charset.StandardCharsets.UTF_8);
        JSONObject range = export(builder.post(RequestBody.create(raw, json, 7, 5)).build());
        assertEquals("[1,2]", range.getString("body"));
        assertFalse(range.toString().contains("PRIVATE"));
    }

    @Test public void exportNeverTouchesCustomStreamingBodiesOrPretendsToHaveBinaryData() throws Exception {
        capture();
        Request.Builder builder = new Request.Builder().url(URL);
        AtomicInteger accessed = new AtomicInteger();
        RequestBody custom = new RequestBody() {
            @Override public boolean isOneShot() { accessed.incrementAndGet(); return true; }
            @Override public boolean isDuplex() { accessed.incrementAndGet(); return true; }
            @Override public long contentLength() { accessed.incrementAndGet(); return 100; }
            @Override public MediaType contentType() { accessed.incrementAndGet(); return MediaType.get("application/json"); }
            @Override public void writeTo(okio.BufferedSink ignored) { accessed.incrementAndGet(); }
        };
        assertTrue(export(builder.post(custom).build()).has("error"));
        assertEquals(0, accessed.get());
        MediaType json = MediaType.get("application/json");
        for (RequestBody body : new RequestBody[]{RequestBody.create(new byte[16385], json),
                RequestBody.create(new byte[]{(byte) 0xff}, json),
                RequestBody.create("PRIVATE", json), RequestBody.create("{}", MediaType.get("text/plain"))}) {
            JSONObject error = export(builder.post(body).build());
            assertTrue(error.has("error"));
            assertFalse(error.toString().contains("PRIVATE"));
        }
        assertEquals(5, calls.get());
    }

    @Test public void exportExpiresWhenIdleAndErasesInFlightAndCompletedDetails() throws Exception {
        for (String invalid : new String[]{"{}", "{\"enabled\":true,\"host\":\"*\"}",
                "{\"enabled\":true,\"host\":\"test.invalid:443\"}", "{\"enabled\":true,\"host\":\"a\",\"ttl_seconds\":301}"})
            assertTrue(DebugNetwork.action("curl_capture", invalid).has("error"));
        Request req = new Request.Builder().url(URL).build();
        capture();
        DebugNetwork.Call previousCall = DebugNetwork.begin("GET", new URL(URL), true, req);
        run("curl_capture", "{\"enabled\":false}");
        capture();
        DebugNetwork.complete(previousCall, 200, 0, null, null);
        assertEquals(0, run("trace_read", "{}").getJSONArray("curl_ids").length());
        for (int i = 0; i < 21; i++) assertFalse(export(req).has("error"));
        JSONArray ids = run("trace_read", "{}").getJSONArray("curl_ids");
        assertEquals(20, ids.length());
        String first = "{\"id\":" + events().getJSONObject(1).getLong("id") + "}";
        assertTrue(DebugNetwork.action("export_curl", first).has("error"));
        run("trace_pause", "{\"paused\":true}");
        assertFalse(run("trace_read", "{}").has("curl_ids"));
        assertTrue(DebugNetwork.action("curl_capture", "{\"enabled\":true,\"host\":\"test.invalid\"}").has("error"));
        run("trace_pause", "{\"paused\":false}");
        capture();
        run("trace_clear", "{}");
        assertFalse(run("trace_read", "{}").has("curl_host"));
        run("curl_capture", "{\"enabled\":true,\"host\":\"test.invalid\",\"ttl_seconds\":1}");
        assertFalse(export(req).has("error"));
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(2, TimeUnit.SECONDS);
        Field buffer = DebugNetwork.class.getDeclaredField("export");
        buffer.setAccessible(true);
        assertNull(buffer.get(null));
        assertFalse(run("trace_read", "{}").has("curl_seconds"));
    }
}
