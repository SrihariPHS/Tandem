package com.srihari.tandem.viewer;

import android.media.MediaCodec;
import android.media.MediaFormat;
import android.view.Surface;

import java.nio.ByteBuffer;

/**
 * Hardware H.264 decode straight onto the video Surface. Each frame renders as soon as it
 * decodes: no presentation clock, no queue. SPS/PPS arrive in-band with each keyframe, so
 * the codec needs no separate csd buffers.
 */
final class H264Decoder {
    private static final int MAX_INPUT_BYTES = 4 * 1024 * 1024;
    private static final long INPUT_WAIT_US = 2000;

    private Surface surface;
    private int width;
    private int height;
    private MediaCodec codec;

    /** Called from the UI thread when the SurfaceView's surface appears or goes away. */
    synchronized void setSurface(Surface s) {
        if (s != surface) release();
        surface = s;
    }

    /** Frame size from AuthOK. A new size needs a new codec. */
    synchronized void setSize(int w, int h) {
        if (w != width || h != height) release();
        width = w;
        height = h;
    }

    synchronized boolean isOpen() {
        return codec != null;
    }

    /** Opens a codec bound to the current surface. False until a surface and a size exist. */
    synchronized boolean open() {
        release();
        if (surface == null || !surface.isValid() || width <= 0 || height <= 0) return false;
        try {
            MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height);
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, MAX_INPUT_BYTES);
            format.setInteger(MediaFormat.KEY_PRIORITY, 0); // real time
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1); // ignored before Android 11
            MediaCodec c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            c.configure(format, surface, null, 0);
            c.start();
            codec = c;
            return true;
        } catch (Exception e) {
            release();
            return false;
        }
    }

    /**
     * Feeds one Annex-B access unit and renders whatever comes out. False means the frame
     * was not decoded and the caller should ask the Mac for a keyframe.
     */
    synchronized boolean submit(byte[] annexB, long ptsUs) {
        MediaCodec c = codec;
        if (c == null) return false;
        try {
            drain(c);
            int in = c.dequeueInputBuffer(INPUT_WAIT_US);
            if (in < 0) return false;
            ByteBuffer buf = c.getInputBuffer(in);
            if (buf == null || buf.capacity() < annexB.length) {
                c.queueInputBuffer(in, 0, 0, 0, 0); // hand the slot back empty
                return false;
            }
            buf.clear();
            buf.put(annexB);
            c.queueInputBuffer(in, 0, annexB.length, ptsUs, 0);
            drain(c);
            return true;
        } catch (IllegalStateException e) { // CodecException extends this
            release();
            return false;
        }
    }

    synchronized void close() {
        release();
    }

    /** Renders every decoded frame that is ready. Never blocks. */
    private void drain(MediaCodec c) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        while (true) {
            int out = c.dequeueOutputBuffer(info, 0);
            if (out == MediaCodec.INFO_TRY_AGAIN_LATER) return;
            if (out >= 0) c.releaseOutputBuffer(out, true);
            // Format-changed and buffers-changed events need no handling with a Surface.
        }
    }

    private void release() {
        if (codec == null) return;
        try {
            codec.stop();
        } catch (Exception ignored) {
            // Already broken; releasing below is what matters.
        }
        try {
            codec.release();
        } catch (Exception ignored) {
        }
        codec = null;
    }
}
