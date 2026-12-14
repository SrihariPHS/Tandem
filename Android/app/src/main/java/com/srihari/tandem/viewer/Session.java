package com.srihari.tandem.viewer;

import java.io.BufferedInputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;

/**
 * One MiniCast session to one Mac: a control socket for auth and input, and a video socket
 * for H.264 frames. Reconnects with backoff until stopped. Listener calls come from session
 * threads; the UI must post them to the main thread.
 */
final class Session {
    interface Listener {
        void onStatus(String text);
        void onStreamSize(int width, int height);
        void onStreaming();
        void onStreamStopped();
    }

    private static final int CONNECT_TIMEOUT_MS = 5000;
    private static final long BACKOFF_START_MS = 2000;
    private static final long BACKOFF_MAX_MS = 30000;
    private static final long KEYFRAME_REQUEST_GAP_MS = 1000;
    private static final int MAX_PAYLOAD = 64 * 1024 * 1024;

    private final String host;
    private final int port;
    private final byte[] token;
    private final H264Decoder decoder;
    private final Listener listener;
    private final ExecutorService writer = Executors.newSingleThreadExecutor();

    private volatile boolean running;
    private volatile Socket control;
    private volatile Socket video;
    private volatile boolean controlReady;
    private Thread thread;
    private long lastKeyframeRequestMs;
    private String lastError = "unknown";

    Session(int port, String host, String token, H264Decoder decoder, Listener listener) {
        this.port = port;
        this.host = host;
        this.token = token.getBytes(StandardCharsets.UTF_8);
        this.decoder = decoder;
        this.listener = listener;
    }

    private static void checkPrivate(Socket socket) throws IOException {
        java.net.InetAddress address = socket.getInetAddress();
        byte[] a = address.getAddress();
        if (address.isLoopbackAddress() || address.isSiteLocalAddress()
                || (a.length == 4 && a[0] == 100 && (a[1] & 0xc0) == 64)
                || (a.length == 16 && (a[0] & 0xfe) == 0xfc)) return;
        throw new IOException("Choose a private LAN or Tailscale address");
    }

    void start() {
        running = true;
        thread = new Thread(this::runLoop, "minicast-session");
        thread.start();
    }

    /** Stops the session and closes both sockets. Safe from any thread. */
    void stop() {
        running = false;
        controlReady = false;
        closeQuietly(control);
        closeQuietly(video);
        writer.shutdownNow();
        if (thread != null) thread.interrupt();
    }

    /** Queues one control message. Never blocks the caller. */
    void send(int type, byte[] payload) {
        if (!running) return;
        try {
            writer.execute(() -> write(type, payload));
        } catch (RejectedExecutionException ignored) {
            // Session already stopped.
        }
    }

    private void runLoop() {
        long backoffMs = BACKOFF_START_MS;
        while (running) {
            try {
                connectOnce();
            } catch (Rejected e) {
                running = false;
                listener.onStatus("This Mac rejected the pairing token.");
                return;
            } catch (IOException e) {
                if (!running) return;
                android.util.Log.w("MiniCast", "session dropped: " + e);
                lastError = e.toString();
            }
            if (!running) return;
            listener.onStreamStopped();
            listener.onStatus("Connection lost (" + lastError + "). Reconnecting in " + (backoffMs / 1000) + "s.");
            try {
                Thread.sleep(backoffMs);
            } catch (InterruptedException e) {
                return;
            }
            backoffMs = Math.min(backoffMs * 2, BACKOFF_MAX_MS);
        }
    }

    /** One control connection: auth, then read messages until it drops. */
    private void connectOnce() throws IOException {
        listener.onStatus("Connecting to " + host + "…");
        Socket c = new Socket();
        control = c;
        try {
            c.setTcpNoDelay(true);
            c.connect(new InetSocketAddress(host, port), CONNECT_TIMEOUT_MS);
            checkPrivate(c);
            OutputStream out = c.getOutputStream();
            out.write(Protocol.frame(Protocol.AUTH, token));
            out.flush();
            DataInputStream in = new DataInputStream(new BufferedInputStream(c.getInputStream(), 64 * 1024));
            while (running) {
                Frame f = Frame.read(in);
                if (f.type == Protocol.AUTH_OK) {
                    if (controlReady || f.payload.length < 4) throw new IOException("short AuthOK");
                    ByteBuffer p = ByteBuffer.wrap(f.payload).order(ByteOrder.BIG_ENDIAN);
                    int w = p.getShort() & 0xFFFF;
                    int h = p.getShort() & 0xFFFF;
                    if (w == 0 || h == 0 || w > 8192 || h > 8192) throw new IOException("Invalid display size");
                    decoder.setSize(w, h);
                    controlReady = true;
                    listener.onStreamSize(w, h);
                    startVideo();
                } else if (f.type == Protocol.AUTH_FAIL) {
                    throw new Rejected();
                }
            }
        } finally {
            controlReady = false;
            closeQuietly(c);
            closeQuietly(video);
        }
    }

    private void startVideo() {
        Thread t = new Thread(this::videoLoop, "minicast-video");
        t.start();
    }

    /** Video connection: auth, then decode frames until it drops. */
    private void videoLoop() {
        Socket v = new Socket();
        video = v;
        try {
            v.setTcpNoDelay(true);
            v.connect(new InetSocketAddress(host, port + 1), CONNECT_TIMEOUT_MS);
            checkPrivate(v);
            OutputStream out = v.getOutputStream();
            out.write(Protocol.frame(Protocol.AUTH, token));
            out.flush();
            DataInputStream in = new DataInputStream(new BufferedInputStream(v.getInputStream(), 256 * 1024));
            while (running) {
                Frame f = Frame.read(in);
                if (f.type == Protocol.AUTH_OK) {
                    if (!decoder.open()) {
                        listener.onStatus("Waiting for the screen to be ready…");
                    }
                    listener.onStreaming();
                    requestKeyframe();
                } else if (f.type == Protocol.AUTH_FAIL) {
                    listener.onStatus("The video connection rejected the pairing token.");
                    return;
                } else if (f.type == Protocol.FRAME_KEY || f.type == Protocol.FRAME_DELTA) {
                    handleFrame(f);
                }
            }
        } catch (IOException ignored) {
            // Control loop handles the reconnect; this thread just ends.
        } finally {
            closeQuietly(v);
            if (video == v) closeQuietly(control);
        }
    }

    private void handleFrame(Frame f) {
        if (f.payload.length <= 8) return;
        ByteBuffer p = ByteBuffer.wrap(f.payload).order(ByteOrder.BIG_ENDIAN);
        long ptsUs = p.getLong();
        byte[] annexB = new byte[f.payload.length - 8];
        p.get(annexB);
        boolean key = f.type == Protocol.FRAME_KEY;
        if (key && !decoder.isOpen()) decoder.open();
        if (!decoder.submit(annexB, ptsUs)) requestKeyframe();
    }

    private void requestKeyframe() {
        long now = System.currentTimeMillis();
        if (now - lastKeyframeRequestMs < KEYFRAME_REQUEST_GAP_MS) return;
        lastKeyframeRequestMs = now;
        send(Protocol.KEYFRAME_REQ, new byte[0]);
    }

    /** Runs on the writer thread only, so frames never interleave on the socket. */
    private void write(int type, byte[] payload) {
        Socket c = control;
        if (c == null || !controlReady || c.isClosed()) return;
        try {
            OutputStream out = c.getOutputStream();
            out.write(Protocol.frame(type, payload));
            out.flush();
        } catch (IOException ignored) {
            // The control loop sees the dead socket and reconnects.
        }
    }

    private static void closeQuietly(Socket s) {
        if (s == null) return;
        try {
            s.close();
        } catch (IOException ignored) {
        }
    }

    /** Auth was refused. Not retried. */
    private static final class Rejected extends IOException {
        Rejected() {
            super("token rejected");
        }
    }

    private static final class Frame {
        final int type;
        final byte[] payload;

        Frame(int type, byte[] payload) {
            this.type = type;
            this.payload = payload;
        }

        static Frame read(DataInputStream in) throws IOException {
            int type = in.readUnsignedByte();
            int len = in.readInt();
            if (len < 0 || len > MAX_PAYLOAD) throw new IOException("bad frame length " + len);
            byte[] payload = new byte[len];
            in.readFully(payload);
            return new Frame(type, payload);
        }
    }
}
