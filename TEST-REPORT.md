# Framebar test report

Tested locally on Apple silicon with macOS 26.6.2. Generated images, movies and audio were used for the media tests. The feature-by-feature inventory distinguishes checks that exercise a workflow from features identified in source. [Feature comparison](FEATURE-COMPARISON.md)

## Recording and editing in 1.2

The editor test opens a generated 16-minute movie and reads click positions from its saved recording file. It checks nearby clicks, two pauses that differ by 20 ms, 20 quick pairs on opposite sides, and a three-click burst. It also decodes zoomed and wide frames near the end with motion blur enabled. A separate background check records a generated window and takes a screenshot while the recording continues.

Generated movies with a soundtrack before, between, and after video segments exercise motion-blur previews and exports. Camera tests simulate a successful save after a timeout and exercise Keep Waiting, recovery, and cancellation. Recovery tests reopen the list and check that interrupted screen-only recordings keep their original bytes.

## Bugs and security issues fixed during review

| Area | Change |
|---|---|
| Keyboard and windows | The capture bar and picker handle keyboard focus. Settings, Record, Studio, and sharing receive focus directly when opened. Quit, save and share confirmations come forward. Studio’s capture menu uses one native button with a 38 × 32-point target. |
| Recording | The menu-bar clock starts when recording begins. Clicking it opens the capture bar, where Stop saves the recording. A failed or canceled start preserves real recoverable media, and quitting waits for cleanup of a partial camera recording. |
| Camera and sound | Generated recordings checked camera placement with a static screen and with audio starting before the first screen frame. The exported MP4 kept the sound through the end in both cases. |
| Follow clicks | An MP4 can save click positions privately alongside its History entry. The editor explains how to enable the option on the next recording when a movie has no positions. |
| Permissions and diagnostics | The Permissions tab shows which capture inputs are available and explains how to grant access. Diagnostics default to off. Tests checked local log rotation, owner-only access, and exclusion of recording content and file paths. |
| Recovery | Recovering a movie keeps its pointer data together. Saving a renamed copy inside the recovery folder preserves the new file. Recovery checks that the files it lists and removes are ordinary files in folders it owns. |
| Redaction and edits | A solid redaction covers source pixels before resizing. A flattened export cannot carry editable layers. Failed exports preserve unsaved changes. The editable project and the original saved capture still contain the original pixels. |
| Imported media | Image dimensions, animation size, and combined project complexity are checked before expensive rendering. Imported movies are restricted to media contained in the selected file. |
| Sharing | Upload asks for confirmation and sends a staged copy. Framebar limits provider replies while reading them, rejects unexpected redirects, verifies the remote file, and keeps link records consistent if two instances update them. An interrupted quit leaves sharing usable. |
| Clipboard | Automatic screenshot copying leaves movie and GIF recordings alone. Screenshot copy uses PNG data. File-copy checks use a private test clipboard. |
| Long screenshots | AppKit could report a synthetic Retina representation larger than the underlying bitmap. The editor now retains the validated pixel grid of a 32,000-pixel-tall screenshot. |
| Annotation and backgrounds | Transparent screenshot pixels reveal the chosen background, overlapping spotlights share the same bright region, and an existing project saves in place. Delayed text recognition cannot overwrite a later edit. |
| Video fidelity | An edited movie stays unsaved until History or Save As confirms the file was saved. Edited GIFs preserve rotated footage. Custom click markers sit underneath the camera inset. Exports with a muted generated tone were checked for silence. |
| Capture and history | OCR uses a free selection and preserves the last screenshot region. Active previews respond to settings. Older screenshots can be pinned, dragged, or reopened in the preview. Pin is available only for still images. |

## Verification

Local builds are verified with `python3 scripts/verify-build.py build/Framebar.app` (checking Apple's strict signature, sandbox entitlements, bundled settings, source hashes, and linked system libraries).

| Check | Observed result |
|---|---|
| Automated workflows | All 16 test groups passed (`bash scripts/test.sh`), including capture permissions, private diagnostics, use of other tools during recording, camera source recovery, MP4 encoding, video editing, screenshots, sharing and History. |
| Screenshot during a recording | ScreenCaptureKit recorded a window containing a generated color chart and captured a screenshot of the same window while recording continued. The test checked the colors in both outputs and the saved movie’s codec. |
| MP4 compression | Generated moving text stayed readable at all three compression levels. The tests decoded each output, checked its dimensions and frame rate, and measured progressively smaller files. |
| Permission setup | Tests simulate a negative preliminary check followed by a successful source request and a positive preliminary check followed by a real denial. Canceling one caller leaves a pending check usable by another. In a separate live check, macOS refused the installed app even though its screen-recording switch was on. Resetting only its screen grant, adding the installed app and reopening it changed Check Access to Allowed. |
| Installed screenshot | The signed 1.1.1 update retained screen access. Its Area tool saved a 40 × 40 PNG of a generated chart in Capture History. The saved file contained the expected green and magenta checks in both directions. |
| Interface | Seven native windows rendered, including both recording-options layouts. Studio’s menu arrow is visibly centered in the button, and both edges of its hit target passed in light and dark appearances. The capture bar, preview and Studio were also rendered separately. |
| Public links | A generated PNG and a three-frame 4K MP4 were each uploaded, locked, downloaded with identical contents, removed, and checked for removal via `--filebin-live`. |
| Earlier installed build | Manual verification confirmed Control–Shift–2 opened the bar, Escape returned focus to the prior app, and granting screen access allowed an area capture. The newer Permissions tab was checked separately as described above. |
| Physical devices and other apps | Physical webcam, microphone and live system audio, a real drag into another app, and external-monitor behavior were not exercised automatically. Media tests used generated camera images, audio, and recorded video. |

Multiple independent reviews compared 186 rows against the CleanShot X feature page and verified interface, focus, media, recovery, sharing, and annotation fixes. Remaining differences are documented in the [feature comparison](FEATURE-COMPARISON.md).
