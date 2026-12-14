package com.srihari.tandem.viewer;

import android.app.Activity;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * Connect screen plus full-screen remote picture. Touch input follows the iOS app:
 *   one finger moves; a quick tap clicks (two quick taps double-click);
 *   press and hold, then drag, to drag; two-finger tap right-clicks; two-finger drag scrolls.
 * The keyboard button types into the Mac.
 */
public final class ViewerActivity extends Activity implements Session.Listener, SurfaceHolder.Callback {
    private static final String PREFS = "minicast";
    private static final String PREF_HOST = "host";

    private static final char SENTINEL = '​';
    private static final int MAC_KEY_RETURN = 36;
    private static final int MAC_KEY_TAB = 48;
    private static final int MAC_KEY_DELETE = 51;
    private static final int MAC_KEY_ESCAPE = 53;
    private static final int MAC_KEY_LEFT = 123;
    private static final int MAC_KEY_RIGHT = 124;
    private static final int MAC_KEY_DOWN = 125;
    private static final int MAC_KEY_UP = 126;

    private static final long HOLD_MS = 300;
    private static final long TAP_MS = 300;
    private static final long DOUBLE_TAP_MS = 350;
    private static final int SLOP_DP = 12;
    private static final long MOVE_INTERVAL_NS = 1_000_000_000L / 60;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private H264Decoder decoder;
    private Session session;
    private boolean streaming;
    private boolean remoteOn = false;
    private CheckBox legacy;
    private android.widget.ScrollView form;
    private int streamW;
    private int streamH;
    private float slopPx;

    private FrameLayout root;
    private SurfaceView screen;
    private LinearLayout panel;
    private LinearLayout overlay;
    private EditText hostField;
    private EditText tokenField;
    private CheckBox remoteBox;
    private Button connectButton;
    private Button remoteButton;
    private TextView statusView;
    private EditText keyboard;
    private boolean resettingKeyboard;

    // Touch state, UI thread only.
    private float downX;
    private float downY;
    private long downAt;
    private boolean moved;
    private boolean dragging;
    private boolean twoFinger;
    private boolean twoMoved;
    private float twoDownX;
    private float twoDownY;
    private float twoLastX;
    private float twoLastY;
    private long twoDownAt;
    private long lastTapAt;
    private float lastTapX;
    private float lastTapY;
    private long lastMoveAt;

    private final Runnable holdRunnable = new Runnable() {
        @Override
        public void run() {
            if (!moved && !twoFinger && !dragging) {
                dragging = true;
                sendButton(true, 0, downX, downY, 1);
            }
        }
    };

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        decoder = new H264Decoder();
        slopPx = dp(SLOP_DP);

        SharedPreferences prefs = getSharedPreferences(PREFS, MODE_PRIVATE);

        root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        root.setFitsSystemWindows(true);

        screen = new SurfaceView(this);
        root.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob) -> fitScreen());
        screen.getHolder().addCallback(this);
        screen.setOnTouchListener((v, e) -> onTouch(e));
        root.addView(screen, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));

        // Hidden input that brings up the soft keyboard. It always holds one zero-width
        // sentinel so that deleting it is seen as a Delete keypress.
        keyboard = new EditText(this);
        keyboard.setSingleLine(false);
        keyboard.setAlpha(0f);
        keyboard.setText(String.valueOf(SENTINEL));
        keyboard.setSelection(1);
        keyboard.addTextChangedListener(keyboardWatcher);
        root.addView(keyboard, new FrameLayout.LayoutParams(dp(1), dp(1)));

        buildPanel(prefs);
        buildOverlay();
        form = new android.widget.ScrollView(this);
        form.setBackgroundColor(Color.parseColor("#0F1621"));
        form.addView(panel);
        root.addView(form, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));
        root.addView(overlay, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.END));

        setContentView(root);
        showPanel();
    }

    private void fitScreen() {
        int w = root.getWidth() - root.getPaddingLeft() - root.getPaddingRight();
        int h = root.getHeight() - root.getPaddingTop() - root.getPaddingBottom();
        if (streamW <= 0 || streamH <= 0 || w <= 0 || h <= 0) return;
        double f = Math.min((double) w / streamW, (double) h / streamH);
        screen.setLayoutParams(new FrameLayout.LayoutParams((int)(streamW * f), (int)(streamH * f), Gravity.CENTER));
    }

    private void buildPanel(SharedPreferences prefs) {
        panel = new LinearLayout(this);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setGravity(Gravity.CENTER_HORIZONTAL);
        panel.setBackgroundColor(Color.parseColor("#0F1621"));
        int pad = dp(24);
        panel.setPadding(pad, pad, pad, pad);

        TextView title = new TextView(this);
        title.setText("View a Mac");
        title.setTextColor(Color.WHITE);
        title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 30);
        title.setPadding(0, 0, 0, dp(8));
        panel.addView(title);

        TextView hint = new TextView(this);
        hint.setText("For USB, keep 127.0.0.1. For Wi-Fi, use a trusted LAN or Tailscale address. The video and token travel unencrypted.");
        hint.setTextColor(Color.parseColor("#B4C3D8"));
        hint.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        hint.setPadding(0, 0, 0, dp(20));
        panel.addView(hint);

        hostField = new EditText(this);
        hostField.setHint("Mac address, e.g. 100.x.y.z");
        hostField.setSingleLine(true);
        hostField.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        hostField.setText(prefs.getString(PREF_HOST, "127.0.0.1"));
        hostField.setTextColor(Color.WHITE);
        panel.addView(hostField, matchWidth());
        Button usb = new Button(this);
        usb.setText("Use USB");
        usb.setOnClickListener(v -> { hostField.setText("127.0.0.1"); legacy.setChecked(false); });
        panel.addView(usb, matchWidth());

        tokenField = new EditText(this);
        tokenField.setHint("Pairing token");
        tokenField.setSingleLine(true);
        tokenField.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        tokenField.setTextColor(Color.WHITE);
        tokenField.setHintTextColor(Color.LTGRAY);
        tokenField.setSaveEnabled(false);
        panel.addView(tokenField, matchWidth());
        legacy = new CheckBox(this);
        legacy.setText("Connect to an older MiniCast host");
        legacy.setTextColor(Color.WHITE);
        panel.addView(legacy, matchWidth());

        remoteBox = new CheckBox(this);
        remoteBox.setText("Remote control (send mouse and keyboard)");
        remoteBox.setTextColor(Color.WHITE);
        remoteBox.setChecked(remoteOn);
        remoteBox.setOnCheckedChangeListener((b, checked) -> setRemoteOn(checked));
        panel.addView(remoteBox, matchWidth());

        connectButton = new Button(this);
        connectButton.setText("Connect");
        connectButton.setOnClickListener(v -> {
            if (session != null) disconnect();
            else connect();
        });
        panel.addView(connectButton, matchWidth());

        statusView = new TextView(this);
        statusView.setTextColor(Color.parseColor("#B4C3D8"));
        statusView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        statusView.setPadding(0, dp(16), 0, 0);
        panel.addView(statusView, matchWidth());
    }

    private void buildOverlay() {
        overlay = new LinearLayout(this);
        overlay.setOrientation(LinearLayout.HORIZONTAL);
        overlay.setPadding(dp(8), dp(8), dp(8), 0);
        overlay.setVisibility(View.GONE);

        Button keys = new Button(this);
        keys.setText("Keyboard");
        keys.setOnClickListener(v -> showKeyboard());
        overlay.addView(keys);

        remoteButton = new Button(this);
        remoteButton.setOnClickListener(v -> setRemoteOn(!remoteOn));
        overlay.addView(remoteButton);
        updateRemoteButton();

        Button bye = new Button(this);
        bye.setText("Disconnect");
        bye.setOnClickListener(v -> disconnect());
        overlay.addView(bye);
    }

    private LinearLayout.LayoutParams matchWidth() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(10);
        return lp;
    }

    // MARK: Connect and disconnect

    private void connect() {
        String host = hostField.getText().toString().trim();
        String token = tokenField.getText().toString().trim();
        if (host.isEmpty() || token.isEmpty()) {
            statusView.setText("Enter the Mac's address and the pairing token.");
            return;
        }
        getSharedPreferences(PREFS, MODE_PRIVATE).edit()
                .putString(PREF_HOST, host)
                .apply();
        disconnect();
        session = new Session(legacy.isChecked() ? 47474 : 48474, host, token, decoder, this);
        connectButton.setText("Disconnect");
        statusView.setText("Connecting to " + host + "…");
        session.start();
    }

    private void disconnect() {
        if (session != null) {
            session.stop();
            session = null;
        }
        streaming = false;
        ui.removeCallbacks(holdRunnable);
        decoder.close();
        connectButton.setText("Connect");
        showPanel();
    }

    private void showPanel() {
        form.setVisibility(View.VISIBLE);
        overlay.setVisibility(View.GONE);
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_VISIBLE);
    }

    private void showStreaming() {
        form.setVisibility(View.GONE);
        overlay.setVisibility(View.VISIBLE);
    }

    @Override
    public void onBackPressed() {
        if (session != null) disconnect();
        else super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        disconnect();
        super.onDestroy();
    }

    // MARK: Session.Listener (session threads; post to the UI)

    @Override
    public void onStatus(String text) {
        ui.post(() -> statusView.setText(text));
    }

    @Override
    public void onStreamSize(int width, int height) {
        ui.post(() -> {
            streamW = width;
            streamH = height;
            fitScreen();
        });
    }

    @Override
    public void onStreaming() {
        ui.post(() -> {
            if (session == null) return;
            streaming = true;
            showStreaming();
            screen.requestFocus();
            InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
            if (imm != null) imm.hideSoftInputFromWindow(root.getWindowToken(), 0);
        });
    }

    @Override
    public void onStreamStopped() {
        ui.post(() -> {
            streaming = false;
            showPanel();
        });
    }

    // MARK: Surface lifecycle

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        decoder.setSurface(holder.getSurface());
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        decoder.setSurface(null);
    }

    // MARK: Touch

    private boolean onTouch(MotionEvent e) {
        if (!streaming) return false;
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                downX = e.getX();
                downY = e.getY();
                downAt = e.getEventTime();
                moved = false;
                dragging = false;
                twoFinger = false;
                twoMoved = false;
                sendMove(downX, downY, true);
                ui.postDelayed(holdRunnable, HOLD_MS);
                break;

            case MotionEvent.ACTION_POINTER_DOWN:
                if (e.getPointerCount() == 2) {
                    ui.removeCallbacks(holdRunnable);
                    if (dragging) {
                        sendButton(false, 0, downX, downY, 1);
                        dragging = false;
                    }
                    twoFinger = true;
                    twoMoved = false;
                    twoDownAt = e.getEventTime();
                    twoDownX = midX(e);
                    twoDownY = midY(e);
                    twoLastX = twoDownX;
                    twoLastY = twoDownY;
                }
                break;

            case MotionEvent.ACTION_MOVE:
                if (twoFinger) {
                    if (e.getPointerCount() >= 2) {
                        float mx = midX(e);
                        float my = midY(e);
                        if (Math.abs(mx - twoDownX) > slopPx || Math.abs(my - twoDownY) > slopPx) {
                            twoMoved = true;
                        }
                        float dx = mx - twoLastX;
                        float dy = my - twoLastY;
                        if (Math.abs(dx) >= 1f || Math.abs(dy) >= 1f) {
                            sendScroll(dx, dy);
                            twoLastX = mx;
                            twoLastY = my;
                        }
                    }
                } else {
                    float dx = e.getX() - downX;
                    float dy = e.getY() - downY;
                    if (!moved && Math.hypot(dx, dy) > slopPx) {
                        moved = true;
                        if (!dragging) ui.removeCallbacks(holdRunnable);
                    }
                    sendMove(e.getX(), e.getY(), false);
                }
                break;

            case MotionEvent.ACTION_POINTER_UP:
                if (twoFinger && !twoMoved && e.getEventTime() - twoDownAt < TAP_MS) {
                    rightClick(midX(e), midY(e));
                    twoMoved = true; // one right-click per two-finger tap
                }
                break;

            case MotionEvent.ACTION_UP:
                ui.removeCallbacks(holdRunnable);
                if (dragging) {
                    sendButton(false, 0, e.getX(), e.getY(), 1);
                    dragging = false;
                } else if (!twoFinger && !moved && e.getEventTime() - downAt < TAP_MS) {
                    tap(e.getX(), e.getY());
                }
                twoFinger = false;
                break;

            case MotionEvent.ACTION_CANCEL:
                ui.removeCallbacks(holdRunnable);
                if (dragging) {
                    sendButton(false, 0, downX, downY, 1);
                    dragging = false;
                }
                twoFinger = false;
                break;

            default:
                break;
        }
        return true;
    }

    private void tap(float x, float y) {
        long now = System.currentTimeMillis();
        boolean isDouble = now - lastTapAt < DOUBLE_TAP_MS
                && Math.hypot(x - lastTapX, y - lastTapY) < slopPx * 2;
        // A third quick tap starts a new click instead of a triple click.
        lastTapAt = isDouble ? 0 : now;
        lastTapX = x;
        lastTapY = y;
        int clicks = isDouble ? 2 : 1;
        sendButton(true, 0, x, y, clicks);
        sendButton(false, 0, x, y, clicks);
    }

    private void rightClick(float x, float y) {
        sendButton(true, 1, x, y, 1);
        sendButton(false, 1, x, y, 1);
    }

    private static float midX(MotionEvent e) {
        return (e.getX(0) + e.getX(1)) / 2f;
    }

    private static float midY(MotionEvent e) {
        return (e.getY(0) + e.getY(1)) / 2f;
    }

    // MARK: Input sending

    private boolean sending() {
        return session != null && remoteOn;
    }

    private void sendMove(float x, float y, boolean force) {
        if (!sending()) return;
        long now = System.nanoTime();
        if (!force && now - lastMoveAt < MOVE_INTERVAL_NS) return;
        lastMoveAt = now;
        float[] n = normalize(x, y);
        session.send(Protocol.MOUSE_MOVE, Protocol.mouseMove(n[0], n[1]));
    }

    private void sendButton(boolean down, int button, float x, float y, int clicks) {
        if (!sending()) return;
        float[] n = normalize(x, y);
        session.send(down ? Protocol.MOUSE_DOWN : Protocol.MOUSE_UP,
                Protocol.mouseButton(button, n[0], n[1], clicks));
    }

    private void sendScroll(float dx, float dy) {
        if (!sending()) return;
        session.send(Protocol.SCROLL, Protocol.scroll(dx, dy));
    }

    private void sendKey(boolean down, int keyCode, String text) {
        if (!sending()) return;
        if (down) session.send(Protocol.KEY_DOWN, Protocol.keyDown(keyCode, 0, text));
        else session.send(Protocol.KEY_UP, Protocol.keyUp(keyCode, 0));
    }

    private void sendKeyTap(int keyCode, String text) {
        sendKey(true, keyCode, text);
        sendKey(false, keyCode, "");
    }

    /** Where a view point lands on the picture, 0...1 in each axis (aspect fit, like the Mac). */
    private float[] normalize(float x, float y) {
        int vw = screen.getWidth();
        int vh = screen.getHeight();
        if (vw <= 0 || vh <= 0 || streamW <= 0 || streamH <= 0) {
            return new float[] {clamp01(x / Math.max(vw, 1)), clamp01(y / Math.max(vh, 1))};
        }
        float s = Math.min(vw / (float) streamW, vh / (float) streamH);
        float w = streamW * s;
        float h = streamH * s;
        float left = (vw - w) / 2f;
        float top = (vh - h) / 2f;
        return new float[] {clamp01((x - left) / w), clamp01((y - top) / h)};
    }

    private static float clamp01(float v) {
        return Math.max(0f, Math.min(1f, v));
    }

    // MARK: Keyboard

    private void showKeyboard() {
        keyboard.requestFocus();
        InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
        if (imm != null) imm.showSoftInput(keyboard, InputMethodManager.SHOW_IMPLICIT);
    }

    private final TextWatcher keyboardWatcher = new TextWatcher() {
        @Override
        public void beforeTextChanged(CharSequence s, int start, int count, int after) {
        }

        @Override
        public void onTextChanged(CharSequence s, int start, int before, int count) {
        }

        @Override
        public void afterTextChanged(Editable e) {
            if (resettingKeyboard) return;
            String text = e.toString();
            if (text.isEmpty()) {
                sendKeyTap(MAC_KEY_DELETE, "");
            } else {
                for (int i = 0; i < text.length(); i++) {
                    char ch = text.charAt(i);
                    if (ch == SENTINEL) continue;
                    if (ch == '\n') sendKeyTap(MAC_KEY_RETURN, "");
                    else sendKeyTap(0, String.valueOf(ch));
                }
            }
            resettingKeyboard = true;
            keyboard.setText(String.valueOf(SENTINEL));
            keyboard.setSelection(1);
            resettingKeyboard = false;
        }
    };

    /** Hardware keyboard: arrows, Escape and Tab go to the Mac; text comes through the keyboard field. */
    @Override
    public boolean dispatchKeyEvent(KeyEvent e) {
        if (streaming && sending()) {
            int mac = macKeyCode(e.getKeyCode());
            if (mac >= 0) {
                if (e.getAction() == KeyEvent.ACTION_DOWN) sendKey(true, mac, "");
                else if (e.getAction() == KeyEvent.ACTION_UP) sendKey(false, mac, "");
                return true;
            }
        }
        return super.dispatchKeyEvent(e);
    }

    private static int macKeyCode(int androidKey) {
        switch (androidKey) {
            case KeyEvent.KEYCODE_DPAD_LEFT: return MAC_KEY_LEFT;
            case KeyEvent.KEYCODE_DPAD_RIGHT: return MAC_KEY_RIGHT;
            case KeyEvent.KEYCODE_DPAD_DOWN: return MAC_KEY_DOWN;
            case KeyEvent.KEYCODE_DPAD_UP: return MAC_KEY_UP;
            case KeyEvent.KEYCODE_ESCAPE: return MAC_KEY_ESCAPE;
            case KeyEvent.KEYCODE_TAB: return MAC_KEY_TAB;
            default: return -1;
        }
    }

    // MARK: Remote control switch

    private void setRemoteOn(boolean on) {
        remoteOn = on;
        if (remoteBox.isChecked() != on) remoteBox.setChecked(on);
        updateRemoteButton();
    }

    private void updateRemoteButton() {
        remoteButton.setText(remoteOn ? "Control: on" : "View only");
    }

    private int dp(int v) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }
}
