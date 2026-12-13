# Framebar

Framebar is a native Mac menu-bar app for screenshots, screen recording, and annotation. It uses Apple’s built-in capture, media, and text-recognition frameworks.

## First capture

1. Open Framebar and click **Area** on the floating bar. Allow screen recording if macOS asks. If macOS declines the capture, Framebar opens **Settings → Permissions**, where you can check screen access and open the matching privacy setting for this copy of Framebar. If macOS asks you to quit and reopen after approval, do that and try **Area** again.
2. Drag around what you want to capture. Framebar copies the screenshot automatically, so you can paste it with **⌘V**. With sound effects on, you’ll hear the shutter followed by a copy click. The corner preview still lets you save, drag, share, or edit the image. The original stays in **Capture History**.
3. Press **Control–Shift–2** to open the floating capture bar from another app. Choose **More** for scrolling capture, text recognition, a timer, or fixed dimensions. Click anywhere outside the bar or press Escape to dismiss it.

With the capture bar open, press **1** for Fullscreen, **2** for Window, **3** for Area, **4** for Record (or Stop while recording), and **5** for More. Fullscreen captures the display under your pointer. Window captures the front window of the app you were using before Framebar. Both work with a single click or number key.

Click the menu-bar icon to show the capture bar, including while recording. You can take screenshots, grab text, or open other tools while the movie continues. Choose **Stop** on the bar to save the recording. Right-click the menu-bar icon for the full menu, including floating pins and recovery. Global shortcuts are configurable in Settings. Open File also works without permission to capture the screen.

## Capture and edit

| Tool | What you can do |
| --- | --- |
| Screenshots | Capture a display, a window with optional shadow, a frozen area, or the previous area. Set a timer, include the pointer, or hide desktop icons in the capture. |
| Scrolling | Select one region, choose down or right, and scroll manually. Finish saves the stitched image. Slow down or return to the last matched view if there is too little overlap. |
| Text and QR | Select a region or use a preview’s Copy Text action. Recognition runs on the Mac. |
| Annotation | Mark up, crop, resize, rotate, compose images, change backgrounds, and export a flattened PNG. A solid redaction covers sensitive pixels. Editable projects and the original history entry retain the original pixels. To remove the original, move that entry to the Trash. |
| Floating references | Pin a screenshot, resize it, change opacity, or lock it to click through. Unlock Floating Screenshots in the menu bar restores interaction. |
| Recording | Choose an area, window, or display, MP4 or GIF, frame rate, resolution, pointer, and click highlights. Microphone, computer audio, and camera are opt-in. Stop using the visible recording controls. |
| Video editing | Trim, mute, add a background, set an aspect ratio, and add a manual or timed zoom. To use Follow clicks, turn on Save click positions before recording an MP4 and click inside the recorded area. Follow clicks keeps nearby controls steady, widens for quick jumps between targets, and eases back during pauses. Adjust motion blur, background and shadow, then export a new MP4 or GIF. |
| History | Browse and filter saved captures. Retention defaults to 30 days and is adjustable. Moving a capture to the Trash includes its private click-position file. |

In Recording or the Video Editor, choose **Save these settings** to make the current choices the default for that screen on this Mac. Open **Settings → Saved** to reset either one. Trim points and zoom timing belong to each video.

## Privacy and free sharing

Framebar saves captures and editable projects on this Mac. Screenshots also replace the contents of the system clipboard by default. To turn this off, uncheck **Settings → Capture → After capture → Automatically copy screenshots**. Recordings and GIFs only copy when you choose Copy.

The installed app runs in Apple’s App Sandbox. Open **Settings → Permissions** to check access or approve it ahead of time. Microphone and camera are optional and only used when enabled for a recording. Granting access in Settings starts no capture. Using the same signing identity for local builds helps macOS recognize updates. macOS can still ask you to renew access.

If macOS shows Framebar enabled but **Check Access** says **Denied**, quit and reopen the installed copy. If the denial persists, remove only Framebar under **Privacy & Security → Screen & System Audio Recording**. If the remove button is disabled, run `tccutil reset ScreenCapture local.framebar.capture` in Terminal to clear only Framebar’s screen approval. Use the **+** button in that same list to add the copy you run from Applications, choose **Quit & Reopen**, then try **Check Access** again.

Diagnostics are off by default. When enabled for a local installation, **Show Diagnostic Logs** in the menu-bar menu opens its private log folder. The two rotating files contain recording settings, processing stages, and error codes. Captured images, audio, video, click positions, file paths, and window titles are excluded. The logs stay on that Mac.

Click **Upload link** in the corner preview to upload that capture to Filebin over HTTPS. The same preview shows progress, copies the verified public link, and lets you copy it again. Choosing **Upload to Filebin & Copy Public Link** in History uses the same preview. Sharing the same unchanged capture again checks its existing link before sending the file again. Filebin requires no account or payment. Its operator and anyone with the link can read the file. Anyone with the link can also delete it. Filebin records network addresses for abuse handling. Use **Shared Links** to copy or remove a link and see its actual expiration. Removing it cannot recall a downloaded copy. Service capacity and availability can vary. [Filebin](https://filebin.net/) · [Privacy](https://filebin.net/privacy)

Framebar is an independent implementation of the workflows described on the CleanShot X features page. It has its own interface and editable project format. CleanShot Cloud team administration, permanent branded hosting, transcription, and compatibility with CleanShot project files are outside this build. The video editor supports click-following zoom. Full cursor replacement, smoothing the recorded pointer, typed-key overlays, and automatic macOS Focus changes are additional differences. [CleanShot X features](https://cleanshot.com/features)

Recording uses the Mac’s default camera and microphone. The camera inset is added after recording. Choose MP4 or GIF before starting. Pause/resume and a live camera preview are unavailable. Captures save to private history until you export them. There is no custom autosave folder or launch-at-login setting. The desktop-icon setting targets Finder icons; desktop widgets can still appear.

In the Video Editor, choose **Save** or press **⌘S**. Framebar keeps the original, saves the edit in History, and shows the edited MP4 or GIF in the corner. Choose **Copy** or drag the thumbnail into another app. Use **Save As…** on the corner preview if you want a separate file in a folder of your choice.

MP4 recordings and edited copies default to high-quality compression. Choose **Balanced** or **Compact** for smaller files at the same resolution, or **Compatible** for older H.264 players. The quality menu is under **Advanced** when recording and above **Save** in the video editor. The menu bar shows saving progress after you stop recording. The editor shows progress when saving an edited copy. A percentage appears for steps Framebar can measure.

## Build locally

Requires macOS 15 or newer and Apple Command Line Tools (`xcode-select --install`, with macOS 26 SDK or newer). Run these from the repository root:

```sh
bash scripts/build.sh
bash scripts/test.sh
```

The build produces `build/Framebar.app`. By default it uses an ad-hoc signature. If you have an Apple Development certificate, you can run `git config --local framebar.signingIdentity "Apple Development"` before building to keep the same signing identity across updates. This setting stays in your checkout.

To install Framebar in your user Applications folder:

```sh
cp -R build/Framebar.app ~/Applications/
```

To verify an installed copy, run `python3 scripts/verify-build.py ~/Applications/Framebar.app`. There are no package downloads. The default tests use generated media and mock HTTP responses. They do not record the desktop, open a camera, or upload a file. A separate opt-in provider check, `build/FramebarTests --filebin-live`, uploads a generated one-pixel image and a three-frame 4K test movie, downloads each, and verifies removal.

Two optional macOS checks, `build/FramebarTests --own-window` and `build/FramebarTests --own-recording`, capture a generated color chart in the test process’s own window. They verify the resulting pixels without capturing the rest of the display or enabling audio or cameras.

The [feature comparison](FEATURE-COMPARISON.md) covers each advertised CleanShot workflow. The [test report](TEST-REPORT.md) records which checks ran on this Mac.
