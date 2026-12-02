**MacDroid — a native DeX for macOS.** Mirror your Android phone, or use it as a desktop on your Mac: Android apps open as windows inside MacDroid's own desktop (dock, status bar, desktop icons, folders, window snapping). English / 한국어.

### What's new in <version>
- **Korean/CJK input, your Mac's way** — switch languages on your Mac and text lands directly in the phone's focused field, terminals included. A tiny dedicated input method (no internet permission) is auto-installed for the session and your previous keyboard is restored when it ends. No clipboard involved.
- **Phone keyboard handoff** — while DeX is open, tapping a text field on the phone itself shows an "open phone keyboard" panel; typing from the Mac again switches back automatically.
- **Connection status in the DeX status bar** — virtual-display & input-method icons with a details panel (retry / switch to Mac input).

### Download
- `MacDroid-<version>-macos-arm64.zip` — the app (Apple Silicon, macOS 14+). adb and scrcpy are bundled; nothing else to install.
- `macdroid-cli-<version>-macos-arm64.zip` — optional CLI for agents and scripts (uses the tools bundled in `/Applications/MacDroid.app`).

### First launch
MacDroid is notarized by Apple, so it opens with a normal double-click:
1. Unzip and move **MacDroid.app** to **Applications**
2. Allow **Local Network** access when asked (needed for Wi-Fi devices)

On the phone: Developer options → **USB debugging** (and **Wireless debugging** for Wi-Fi). See the [README](https://github.com/wjchoi87/MacDroid#readme) for details.

---

**<version> 새로운 기능:** 한글 등 조합 입력을 맥 입력기 그대로 사용합니다(터미널 포함, 클립보드 미사용) — 세션 동안 폰에 전용 입력기(인터넷 권한 없음)가 자동 설치되고, 끝나면 원래 키보드로 복구됩니다. DeX 중 폰에서 입력칸을 누르면 '폰 키보드 열기' 패널이 뜨고, 맥에서 다시 입력하면 자동 복귀합니다. DeX 상태바에 가상 디스플레이·입력기 연결 상태와 상세 패널(재시도/전환)이 추가됐습니다.

**처음 실행:** Apple 공증이 완료되어 일반 앱처럼 더블클릭으로 바로 실행할 수 있습니다. 압축을 풀어 **응용 프로그램** 폴더로 옮기고, 와이파이 기기를 쓰려면 **로컬 네트워크** 접근을 허용해 주세요. 자세한 내용은 [한국어 README](https://github.com/wjchoi87/MacDroid/blob/main/README.ko.md)를 참고하세요.
