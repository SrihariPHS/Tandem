package com.srihari.tandem.viewer;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;

/** MiniCast wire protocol. Mirrors src/Shared/Protocol.swift on the Mac; keep the two in step. */
final class Protocol {
    static final int CONTROL_PORT = 47474;
    static final int VIDEO_PORT = 47475;

    static final int AUTH = 0x10;
    static final int AUTH_OK = 0x11;
    static final int AUTH_FAIL = 0x12;
    static final int FRAME_KEY = 0x01;
    static final int FRAME_DELTA = 0x02;
    static final int MOUSE_MOVE = 0x20;
    static final int MOUSE_DOWN = 0x21;
    static final int MOUSE_UP = 0x22;
    static final int SCROLL = 0x23;
    static final int KEY_DOWN = 0x24;
    static final int KEY_UP = 0x25;
    static final int KEYFRAME_REQ = 0x28;

    private Protocol() {}

    /** One frame on the wire: [type u8][length u32 BE][payload]. */
    static byte[] frame(int type, byte[] payload) {
        ByteBuffer b = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.BIG_ENDIAN);
        b.put((byte) type);
        b.putInt(payload.length);
        b.put(payload);
        return b.array();
    }

    /** payload = nx:f32 ny:f32, normalized 0...1 over the picture. */
    static byte[] mouseMove(float nx, float ny) {
        return ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putFloat(nx).putFloat(ny).array();
    }

    /** payload = button:u8 nx:f32 ny:f32 clicks:u8 (used for both MouseDown and MouseUp). */
    static byte[] mouseButton(int button, float nx, float ny, int clicks) {
        return ByteBuffer.allocate(10).order(ByteOrder.BIG_ENDIAN)
                .put((byte) button).putFloat(nx).putFloat(ny).put((byte) clicks).array();
    }

    /** payload = dx:f32 dy:f32 in points; content follows the fingers. */
    static byte[] scroll(float dx, float dy) {
        return ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putFloat(dx).putFloat(dy).array();
    }

    /** payload = keyCode:u16 flags:u32 unicodeLen:u16 utf8. Text-only keys use keyCode 0. */
    static byte[] keyDown(int keyCode, int flags, String text) {
        byte[] utf8 = text.getBytes(StandardCharsets.UTF_8);
        return ByteBuffer.allocate(8 + utf8.length).order(ByteOrder.BIG_ENDIAN)
                .putShort((short) keyCode).putInt(flags).putShort((short) utf8.length).put(utf8).array();
    }

    /** payload = keyCode:u16 flags:u32. */
    static byte[] keyUp(int keyCode, int flags) {
        return ByteBuffer.allocate(6).order(ByteOrder.BIG_ENDIAN).putShort((short) keyCode).putInt(flags).array();
    }
}
