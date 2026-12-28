package dev.voly.netfixture;

import android.app.Application;
import android.content.Context;
import android.util.Log;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.Proxy;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;

/** Standalone debuggable app. It has no Voly dependency and uses only loopback. */
public final class Fixture extends Application {
    private static final String TAG = "VolyNetTest";
    private String base;
    private OkHttpClient client;

    @Override protected void attachBaseContext(Context context) {
        super.attachBaseContext(context);
        new Thread(this::run, TAG).start();
    }

    private void run() {
        try (ServerSocket server = new ServerSocket(0, 64, InetAddress.getByName("127.0.0.1"))) {
            base = "http://127.0.0.1:" + server.getLocalPort() + "/";
            new Thread(() -> serve(server), TAG + "-server").start();
            client = new OkHttpClient.Builder().proxy(Proxy.NO_PROXY).callTimeout(5, TimeUnit.SECONDS).build();
            pair("startup");

            CountDownLatch start = new CountDownLatch(1), done = new CountDownLatch(16);
            for (int i = 0; i < 16; i++) {
                new Thread(() -> {
                    try {
                        start.await();
                        pair("burst");
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                    } finally {
                        done.countDown();
                    }
                }, TAG + "-burst-" + i).start();
            }
            start.countDown();
            done.await();

            // Give late attach, reconnect and intervention tests periodic traffic.
            for (int i = 0; i < 90; i++) {
                Thread.sleep(1000);
                pair("orders");
            }
        } catch (Exception e) {
            Log.e(TAG, "Loopback test failed", e);
        }
    }

    private static void serve(ServerSocket server) {
        byte[] body = "{\"id\":873,\"name\":\"fixture-value\",\"access_token\":\"fixture-secret\"}".getBytes(StandardCharsets.UTF_8);
        byte[] headers = ("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + body.length
            + "\r\nCache-Control: max-age=0\r\nSet-Cookie: id=fixture-secret\r\nConnection: close\r\n\r\n").getBytes(StandardCharsets.US_ASCII);
        while (!server.isClosed()) {
            try (Socket peer = server.accept()) {
                peer.setSoTimeout(3000);
                BufferedReader reader = new BufferedReader(new InputStreamReader(
                    peer.getInputStream(), StandardCharsets.US_ASCII));
                String line;
                do { line = reader.readLine(); } while (line != null && !line.isEmpty());
                peer.getOutputStream().write(headers);
                peer.getOutputStream().write(body);
            } catch (IOException e) {
                if (!server.isClosed()) Log.e(TAG, "Loopback server failed", e);
            }
        }
    }

    private void pair(String path) {
        Request request = new Request.Builder().url(base + path + "?test=fixture-query&operationName=FixtureOp")
            .header("X-Test", "fixture-header").build();
        try (Response response = client.newCall(request).execute()) {
            Log.i(TAG, path + " OkHttp " + response.code());
            // Voly must wait for the application to read the response.
            String received = response.body().string();
            if (response.code() == 200 && !received.contains("fixture-secret"))
                throw new AssertionError("Response body was modified before delivery");
            if (response.code() == 429 && (!received.contains("fixture-mock")
                || !"fixture-debug".equals(response.header("X-Fixture"))))
                throw new AssertionError("Mock headers or body missing");
        } catch (IOException failure) {
            Log.i(TAG, path + " OkHttp " + failure.getClass().getSimpleName());
        }
        try {
            HttpURLConnection connection = (HttpURLConnection) new URL(
                base + "platform/" + path + "?test=fixture-query").openConnection(Proxy.NO_PROXY);
            try {
                connection.setConnectTimeout(5000);
                connection.setReadTimeout(5000);
                Log.i(TAG, path + " platform " + connection.getResponseCode());
                connection.getInputStream().close();
            } finally {
                connection.disconnect();
            }
        } catch (IOException failure) {
            Log.e(TAG, "Loopback platform request failed", failure);
        }
    }
}
