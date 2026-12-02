package kr.macdroid.ime;

import android.inputmethodservice.InputMethodService;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Display;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * MacDroid 입력기 — 맥(MacDroid ImeBridge)이 보낸 글자를 지금 입력칸의 InputConnection에 직접 넣는다.
 *
 * 정책: 클립보드+Ctrl+V 붙여넣기는 터미널처럼 Ctrl+V를 붙여넣기로 받지 않는 앱에서 깨진다.
 *   InputConnection.commitText는 입력칸 종류와 무관하게 글자를 넣으므로 한글·영어·붙여넣기 텍스트를 모두 이 경로로 받는다.
 * 프로토콜(adb forward → localabstract:macdroid_ime): 연결 직후 이쪽이 'M' 1바이트(hello)를 보낸다.
 *   이후 맥 → 기기 프레임 [type 1][len 4 BE][payload]:
 *   1 = commitText(UTF-8), 2 = setComposingText(UTF-8, 빈 문자열이면 조합 지우기), 3 = finishComposingText,
 *   4 = 키 down+up(payload 4바이트 BE Android keycode), 5 = 모드(payload 1바이트: 0 데스크톱, 1 미러).
 * 안전장치: 연결된 맥이 없으면 잠시 뒤 이전 키보드로 스스로 돌아간다 —
 *   MacDroid가 비정상 종료돼도 폰 단독 사용 때 키보드가 사라진 채 남지 않게 한다.
 *
 * 변경 전 정책: 화면 키보드를 항상 숨겼다(onEvaluateInputViewShown=false). 결함(대장님 신고):
 *   DeX가 열려 있는 동안 폰 본체에서 입력칸을 눌러도 키보드가 안 열린다.
 * 변경 후 정책: 데스크톱 모드에서 폰 본체 화면(display 0)의 입력칸이면 '폰 키보드 열기' 패널을 띄운다 —
 *   누르면 이전(삼성) 키보드로 전환된다. 맥에서 다시 입력하면 ImeBridge가 이 입력기를 다시 선택한다.
 *   미러 모드(본체 화면을 그대로 쓰는 세션)에서는 패널을 띄우지 않는다. 디스플레이 판별은 IME 윈도우가
 *   붙은 디스플레이(View.getDisplay, 공개 API)로 한다.
 * 영향 범위: 폰 본체 화면에서의 입력 시작. 가상 디스플레이(DeX 창) 입력에는 패널이 뜨지 않는다.
 */
public final class MacDroidIme extends InputMethodService {

    static final String SOCKET_NAME = "macdroid_ime";
    private static final int TYPE_COMMIT = 1;
    private static final int TYPE_COMPOSING = 2;
    private static final int TYPE_FINISH = 3;
    private static final int TYPE_KEY = 4;
    private static final int TYPE_MODE = 5;
    private static final int MAX_PAYLOAD = 1 << 20;
    /** 서비스가 막 선택됐을 때 맥이 연결할 시간(설치·forward 포함). */
    private static final long FIRST_CONNECT_GRACE_MS = 15_000;
    /** 연결이 끊긴 뒤·연결 없이 입력칸이 열렸을 때 이전 키보드로 돌아가기까지. */
    private static final long IDLE_GRACE_MS = 3_000;

    private final Handler main = new Handler(Looper.getMainLooper());
    private final AtomicInteger clients = new AtomicInteger();
    private volatile boolean closed;
    private volatile LocalServerSocket server;
    /** 데스크톱 모드(맥이 모드로 알림) — 본체 화면 입력에 전환 패널을 띄울지. 미러면 false. */
    private volatile boolean allowHandoff;
    private long createdAt;

    private final Runnable fallbackCheck = () -> {
        if (clients.get() > 0) return;
        // 이전 키보드가 없으면(재부팅 직후 등) 다음 키보드로라도 넘긴다
        try {
            if (!switchToPreviousInputMethod()) switchToNextInputMethod(false);
        } catch (RuntimeException ignored) {
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        createdAt = SystemClock.uptimeMillis();
        Thread acceptor = new Thread(this::acceptLoop, "macdroid-ime-accept");
        acceptor.setDaemon(true);
        acceptor.start();
        scheduleFallback(FIRST_CONNECT_GRACE_MS);
    }

    @Override
    public void onDestroy() {
        closed = true;
        main.removeCallbacks(fallbackCheck);
        // LocalServerSocket.close()는 대기 중인 accept()를 깨우지 못하는 기기가 있어 자기 자신에게 한 번 연결한다
        try (LocalSocket wake = new LocalSocket()) {
            wake.connect(new LocalSocketAddress(SOCKET_NAME));
        } catch (IOException ignored) {
        }
        try {
            if (server != null) server.close();
        } catch (IOException ignored) {
        }
        super.onDestroy();
    }

    @Override
    public boolean onEvaluateInputViewShown() {
        // 데스크톱 모드 + 폰 본체 화면(display 0) 입력일 때만 전환 패널을 띄운다.
        // 판별: IME 윈도우가 붙은 디스플레이(시스템이 입력 대상 디스플레이에 IME 윈도우를 배치 — 공개 API).
        if (!allowHandoff) return false;
        Display display = getWindow().getWindow().getDecorView().getDisplay();
        return display != null && display.getDisplayId() == Display.DEFAULT_DISPLAY;
    }

    @Override
    public View onCreateInputView() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = (int) (16 * getResources().getDisplayMetrics().density);
        root.setPadding(pad, pad, pad, pad);
        TextView label = new TextView(this);
        label.setText("MacDroid 입력기 · 맥에서 입력하세요\nMacDroid input method · type on your Mac");
        label.setTextSize(13);
        root.addView(label);
        Button button = new Button(this);
        button.setText("폰 키보드 열기 · Phone keyboard");
        button.setAllCaps(false);
        button.setOnClickListener(v -> {
            if (!switchToPreviousInputMethod()) switchToNextInputMethod(false);
        });
        root.addView(button);
        return root;
    }

    /* 정책: 하드웨어(uhid) 키는 무조건 앱으로 흘려보낸다 — ABC 입력소스의 물리 키보드 동작을
       기존과 똑같이 유지한다. 기본 구현에 맡기지 않고 명시적으로 미처리(false)를 반환해
       입력기 내부 처리(후보 탐색·뒤로가기 등)에 키가 잡히는 일이 없게 한다. */
    @Override
    public boolean onKeyDown(int keyCode, KeyEvent event) {
        return false;
    }

    @Override
    public boolean onKeyUp(int keyCode, KeyEvent event) {
        return false;
    }

    @Override
    public boolean onEvaluateFullscreenMode() {
        return false;
    }

    @Override
    public void onStartInput(EditorInfo attribute, boolean restarting) {
        super.onStartInput(attribute, restarting);
        if (clients.get() == 0) scheduleFallback(IDLE_GRACE_MS);
    }

    /** 서비스 시작 직후의 연결 유예(FIRST_CONNECT_GRACE_MS)가 남아 있으면 그보다 일찍 돌아가지 않는다 —
     *  선택 직후 열린 입력칸(onStartInput)이 맥이 연결하기도 전에 키보드를 되돌리는 것을 막는다. */
    private void scheduleFallback(long delayMs) {
        long sinceCreate = SystemClock.uptimeMillis() - createdAt;
        long delay = Math.max(delayMs, FIRST_CONNECT_GRACE_MS - sinceCreate);
        main.removeCallbacks(fallbackCheck);
        main.postDelayed(fallbackCheck, delay);
    }

    private void acceptLoop() {
        try {
            server = new LocalServerSocket(SOCKET_NAME);
        } catch (IOException e) {
            return;
        }
        while (!closed) {
            LocalSocket socket;
            try {
                socket = server.accept();
            } catch (IOException e) {
                return;
            }
            if (closed) {
                closeQuietly(socket);
                return;
            }
            clients.incrementAndGet();
            main.removeCallbacks(fallbackCheck);
            Thread reader = new Thread(() -> serve(socket), "macdroid-ime-client");
            reader.setDaemon(true);
            reader.start();
        }
    }

    private void serve(LocalSocket socket) {
        try {
            OutputStream out = socket.getOutputStream();
            out.write('M');
            out.flush();
            DataInputStream in = new DataInputStream(socket.getInputStream());
            while (!closed) {
                int type = in.read();
                if (type < 0) break;
                int length = in.readInt();
                if (length < 0 || length > MAX_PAYLOAD) break;
                byte[] payload = new byte[length];
                in.readFully(payload);
                main.post(() -> apply(type, payload));
            }
        } catch (IOException ignored) {
        } finally {
            closeQuietly(socket);
            if (clients.decrementAndGet() == 0 && !closed) scheduleFallback(IDLE_GRACE_MS);
        }
    }

    private void apply(int type, byte[] payload) {
        if (type == TYPE_MODE) {
            allowHandoff = payload.length > 0 && payload[0] == 0;
            updateInputViewShown();   // 모드 변경 시 패널 표시 여부 재평가
            return;
        }
        InputConnection ic = getCurrentInputConnection();
        if (ic == null) return;
        switch (type) {
            case TYPE_COMMIT:
                ic.commitText(new String(payload, StandardCharsets.UTF_8), 1);
                break;
            case TYPE_COMPOSING:
                ic.setComposingText(new String(payload, StandardCharsets.UTF_8), 1);
                break;
            case TYPE_FINISH:
                ic.finishComposingText();
                break;
            case TYPE_KEY:
                if (payload.length == 4) {
                    int keycode = ((payload[0] & 0xff) << 24) | ((payload[1] & 0xff) << 16)
                            | ((payload[2] & 0xff) << 8) | (payload[3] & 0xff);
                    sendDownUpKeyEvents(keycode);
                }
                break;
            default:
                break;
        }
    }

    private static void closeQuietly(LocalSocket socket) {
        try {
            socket.close();
        } catch (IOException ignored) {
        }
    }
}
