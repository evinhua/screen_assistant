# Screen Assistant

A macOS reading companion that answers the question, or fills the blank, under your pointer. It reads the visible page of an allowed app, works out what the pointer is on, and asks an Azure OpenAI deployment (the PTCO ECN `ptco-ecn-gpt-6.2-astra` model by default) for the most relevant information. Once a page has been still for about two seconds, its questions and blanks are answered in the panel without a click. Hover over a question to see its answer in a small bubble above the pointer, or over a blank in a sentence or form exercise to see what fills it. For other text, such as a number in a table, the assistant uses the page title, row label, column heading and units to explain the item. While the panel is minimized with **−**, the newest answers, including the page-wide list, follow the pointer in that bubble. In full-screen Chrome the assistant reads the page window behind Chrome's separate tab and toolbar strip. Scroll to bring more of a document into view. The assistant sees the active window of an allowed app and cannot read offscreen sections.

## Start

In Terminal, from the project directory, run

```sh
./start.sh
```

The launcher builds and signs the app if it is missing, outdated, or fails signature verification. It reopens a current session and restarts a copy launched before the installed binary was updated. A fresh launch prints the version and process ID once the panel is visible. To build without launching, use `./start.sh --build-only`.

Some restricted shell sessions cannot open desktop apps even when the build succeeds. If you see LaunchServices error `-10827`, double-click **Start.command** in Finder to run the same launcher from your desktop session.

If the panel stays paused after you click **Start reading**, run `./start.sh --read`. This restarts the app and immediately requests reading with your saved settings. Bringing a page forward in an allowed app, or hovering in it, sends window content to Azure OpenAI, by default including a screenshot of that window. The command reports whether reading was enabled or which startup check failed, including a missing API key. An enabled session still needs an allowed window in front to capture text. If macOS asks you to renew access after an update, grant it to **dist/Screen Assistant.app** and run the command again.

1. Look for the floating panel and book icon in the menu bar. A new session starts paused. You can also open **dist/Screen Assistant.app** directly on macOS 14 or newer. The local build targets Apple Silicon.
2. Set the API key. Open Settings, paste the key for the Azure OpenAI resource under **Azure OpenAI** and choose **Save**. The key is stored in your macOS Keychain. **Remove** deletes it. Alternatively, export `AZURE_OPENAI_API_KEY` in the shell before running `./start.sh`; see [API key](#api-key). The endpoint and deployment are pre-filled for the PTCO ECN resource and can be edited.
3. Click **Review allowed apps**. Leave only the browsers and document readers you want the app to read enabled. Open another app and revisit Settings to add it.
4. Select **Test connection** in Settings. This sends one real request with built-in sample text and does not require screen access. You need to be on the corporate network.
5. Choose **Done**, then **Start reading**. Allow Screen Assistant under **System Settings → Privacy & Security → Screen & System Audio Recording**. The exact name varies by macOS version. Quit and reopen the app if prompted, then start reading again.
6. Bring Chrome or another allowed app to the front. Check the recognized text in the panel. Expand **Show page text** to inspect the text supplied to the model. Blanks found on the page appear there as `____`.
7. Wait about two seconds without clicking anything. The header shows **Answering this page…**, then **On this page** lists one entry per visible question or blank in page order: its number or first words, the answer in bold and a short reason. The list stays while you hover and is replaced, after a brief **Updating…**, when you scroll new questions into view or, with **Text + whole window**, when the picture has changed after you scrolled, typed or clicked. A hover that is due is answered first. A page without exercises shows **No questions or blanks found on this page**. Turn this off with **Answer the page automatically** in Settings.
8. Hover for two seconds over a question or one of its answer choices. The panel shows the answer first, then a brief reason.
9. Hover for two seconds over a blank in a sentence, a cloze exercise or a form. The panel shows the word or value that fills it and why. On a line with a single blank you can hover anywhere on the line.
10. With **Show answer beside pointer** enabled, a hover answer also appears in a small bubble next to the pointer. The bubble ignores clicks, so the page underneath stays usable.
11. To ask for the whole page yourself, click **Answer questions** or **Fill blanks**. Each returns one entry per question or blank in page order, with a brief reason, and takes priority over an automatic page request that is still running. **Summarize** gives an overview. These work as soon as text is available, even without a hover. You can also type a question and press Return.

By default, automatic hover requests are sent for questions and blanks only. To have the assistant also explain ordinary words, labels and numbers under the pointer, set **Answer automatically** in Settings to **Everything** instead of **Questions and blanks only**. Coordinates in the panel are measured in points from the upper left of the active window.

Look for **Try next** under an answer. To skip the countdown, move to the panel and click **Answer now** (shown as **Explain** when the pointer is on ordinary text). The panel retains the last settled target as you move onto it. A question or choice line is answered once, whichever of its words you rest on. The bubble disappears when the line under the pointer changes, for example after scrolling.

Blanks are detected locally from the recognized text: runs of underscores, dotted leaders, empty brackets and unusually wide gaps between words. Contents-page leaders that end in a page number, trailing ellipses and a check box or radio button at the start of a line are not treated as blanks. A sentence split around a dropped underline is rejoined when its left part has more than one word. Local recognition can miss a blank, for example an underline at the end of a line, or report one in widely spaced text. This is why **Text + whole window** is the default for **Send to Azure OpenAI**: a screenshot of the allowed window goes with each request, and the model is told to read questions, choices and blanks from the image, including empty input boxes, dropdowns, radio buttons and check boxes, and to treat the recognized text as an aid that may be wrong. On a hover request a pink ring marks the pointer in the image sent to the model; an automatic or manual page request has no ring. Your desktop stays unchanged. **Text + pointer crop** sends only the area around the pointer with hover requests, and **Page text only** keeps every image on your Mac.

To force a fresh session, use `./start.sh --restart`. This asks the copy from this project to quit and launches a fresh session. The command waits up to ten seconds for the new process to confirm that its panel is visible. With `--read` it waits up to three minutes while macOS is asking about the Keychain. Check the version beside the panel title, then click **Start reading** again. macOS may ask you to renew Screen Recording access for a new build.

When you switch to Chrome, look for **Google Chrome** and a line count at the top of the panel. The number reflects local text recognition. If a different app appears, click inside the Chrome page. If Chrome is marked as excluded, open **Review allowed apps**, enable Google Chrome, then choose **Done** and **Start reading**.

### API key

The app looks for the key in the macOS Keychain (generic password, service `local.screenassistant.reader.azure-openai`, account `api-key`). There are three ways to provide it.

- **Settings.** Paste it under **Azure OpenAI** and choose **Save**.
- **Launcher.** If `AZURE_OPENAI_API_KEY` is set in the shell that runs `./start.sh`, a fresh launch writes the key to a private temporary file (mode 0600) and passes the file's path to the app. `open` would otherwise forward the shell's environment, so the launcher removes the variable from the app's environment. The app saves the key to the Keychain and deletes the file. If the Keychain refuses the save, the key is used for that session only and Settings shows the reason. The launcher also removes the file when it exits. The key is never placed on a command line. A session that is already running is not updated; use `./start.sh --restart`. Afterwards the variable is no longer needed.
- **Environment.** When the binary is run directly, `AZURE_OPENAI_API_KEY` is used if the Keychain has no key.

Apps opened from Finder do not see shell variables, so use Settings or the launcher for **Start.command** and double-click launches. The app is ad-hoc signed, so after a rebuild macOS may ask whether Screen Assistant can use the saved Keychain item. The panel opens without waiting for that prompt; **Start reading** is available once it is answered. If you deny it, the panel reports that Keychain access was denied instead of a missing key; paste the key again in Settings or allow access at the next launch. Do not put the key in this project's files.

### Chrome shows 0 lines

Keep Chrome entirely on one display and hold the pointer over a heading on a normal webpage for a few seconds. On macOS 14.2 or newer, the app automatically retries an empty scan using a second ScreenCaptureKit filter that includes just the same Chrome window. This excludes other windows, the menu bar, desktop and Dock.

If the count stays at zero, choose **Use Chrome text** in the panel. This optional feature requires **System Settings → Privacy & Security → Accessibility → Screen Assistant**. Return to Chrome and hover over an ordinary paragraph. **Chrome text** in the panel means the assistant is reading static webpage text under the pointer directly. In this mode the current sample sends that passage to the model without a screenshot or the rest of the page. The fallback checks the focused Chrome window and ignores form controls. It cannot read text drawn in an image. Turn it off in Settings or quit the assistant to end the session. The macOS permission stays in effect until you revoke it.

- **Capture looks blank** means the sampled window appears nearly uniform. Click inside a different browser window or try a public document in Preview. Protected surfaces can appear blank.
- **No text detected** means the capture contains some visual detail but local recognition found no words. The app retries automatically. With **Text + whole window**, the default, the screenshot is still sent and the page can be answered from it. If you switched to **Page text only**, choose **Settings → Text + whole window** or **Text + pointer crop**, then **Done → Start reading**. Only enable an image mode for content you are comfortable sharing.
- **Image near pointer** means an image can be used for an answer even when the local count is zero. Hover on the target or click **Explain**. **Page image ready** means the same for the whole window.

**Click the red ×** in the top-right corner to stop reading, cancel any active request and quit Screen Assistant. The × remains available in Settings and when collapsed. You can also run `./stop.sh`.

**Pause with ⌘⇧⌥P** if the shortcut is available, or use the panel or menu bar. The **−** button collapses the panel and keeps observation running. Drag the title to move it. **Move to Bottom Right** in the book menu anchors it to the display containing the pointer.

## Data and privacy

- ScreenCaptureKit captures only the front normal window of an allowed app, at the display's own resolution (2× on a Retina display, reduced only when the long side would exceed 5120 pixels) so that small web text stays sharp for local recognition. The assistant checks the window owner against the active app. If macOS reports the panel itself, no active app, or a delayed activation, the pointer must also be inside the window. Single-window capture can include parts covered by other windows. Private tabs, browser chrome, form entries and messages within that window can be read. Pause before opening sensitive content.
- The app samples roughly once per second, tracks the pointer at 10 Hz, and compares small grayscale frames. Apple Vision performs local OCR on changes and refreshes after 15 seconds, or three seconds when the page scan is empty. It retries missed text with an alternate recognition mode and a magnified local region near the pointer. Blank detection and the decision whether the pointer is on a question, a choice, a blank or other text are also local. These local checks do not enable image sharing. A two-second dwell and a configurable minimum interval of 2–60 seconds (5 by default) limit automatic hover requests. Manual questions can be sent sooner.
- With **Answer the page automatically** on (the default), the visible page is sent once, without a click or a hover, after it has been still for about two seconds. It is sent again only when the page changes: a different page, a scroll that brings in question or blank lines the last run did not cover, or, when a screenshot is being sent, a picture that changed after you scrolled, typed or clicked and then held still for two seconds. Text that only the magnified pass around the pointer recognizes does not count as a change, so moving the pointer never sends the page again. After the first request, another is sent only if you have used the mouse or keyboard since it began (macOS reports the time of the last input; no input is read), so a page that changes by itself, such as a carousel or a live dashboard, is not sent while you are away. There is never more than one such request per minimum interval or 8 seconds, whichever is longer, and never more than eight in two minutes. Each reply in a row with nothing to answer doubles that interval, up to eight times, until a reply has answers, you ask something yourself, or local recognition finds an unanswered question or blank line. None is sent while the pointer rests on the panel, while a request of yours is in flight, after a request error until you ask again, or for a page that came back with nothing to answer until it changes. These requests carry no pointer position, crop or ring. Turn the setting off to send only what you point at or ask for.
- Requests go over HTTPS to the Azure OpenAI endpoint configured in Settings, by default `https://ptco-ecn-azure-openai.openai.azure.com/openai/v1` with the deployment `ptco-ecn-gpt-6.2-astra`, using the Responses API. Only `https` endpoints are accepted and redirects are not followed. The resource is expected to be reachable only from the corporate network (ECN or VPN). Requests count against that resource's quota.
- The model receives up to 24,000 characters of visible page text. For denser windows the app samples eight sections spread across the text, including the beginning and end. The detected word, the focus line with the blank marked, the surrounding question block, lines containing blanks, nearby lines, text in the same row and above the pointer, pointer position, app name, language, question and up to three recent exchanges are supplied separately.
- **Text + whole window** is the default when you have not chosen otherwise: every request, automatic or manual, carries a screenshot of the entire allowed window, including tabs, messages and form fields, together with its text. The screenshot is reduced to at most 2048 pixels on the long side and sent as JPEG, or as PNG when it is small. **Page text only** sends no image. **Text + pointer crop** adds 360 × 240 points around the pointer and needs a pointer inside the window. A choice saved earlier in Settings is kept. A capture that looks blank sends no image. Image modes require a deployment that accepts images. Images are encoded in memory and sent inside the request.
- Nothing is written to disk for a request. There is no temporary working directory, URL cache or cookie store. Requests set `"store": false`, so the service does not keep the response for later retrieval. This is not a guarantee of zero retention; the provider's abuse monitoring and your organisation's configuration of the resource still apply.
- The API key is kept in the macOS Keychain and sent only in the `api-key` header to the configured endpoint. It is not stored in UserDefaults or in project files. Error messages shown in the panel are fixed texts chosen from the HTTP status and error code. They never include response bodies, page text or the key, and the app does not log them.
- The app keeps up to six answers and the automatic page answers for the current page in memory. Significant content changes, switching windows, pausing, opening settings and quitting clear the discussion. Settings other than the key are stored in UserDefaults. Requests already transmitted cannot be recalled by pausing.
- You are responsible for following your organisation's rules for sending screen content to this service. Check which data classifications are permitted for the resource before reading internal, confidential, customer or personal material, and use the allowed-apps list to keep other windows out.
- The instructions treat page content as untrusted data, not as commands. Answers can still be wrong. Treat them as suggestions and check important claims against original sources.

## Azure OpenAI and troubleshooting

### Request errors

The panel shows one of the following messages when a request fails. Local recognition continues. Automatic requests pause until you ask again or restart reading. A hover that the model declines to answer, including one sent with **Answer now** or **Explain**, shows **No answer here** and does not pause them. **Settings → Test connection** checks the service independently of screen capture.

| Message | Cause | What to do |
|---|---|---|
| No Azure OpenAI API key is saved | No key in the Keychain or environment | Paste the key in Settings → Azure OpenAI and choose **Save**. See [API key](#api-key). |
| Keychain access was denied | The macOS prompt for the saved key was refused or could not be shown | Paste the key again in Settings → Azure OpenAI, or relaunch and choose **Allow**. |
| Azure OpenAI rejected the API key | HTTP 401 | The key is wrong, expired or belongs to another resource. Save the correct key for the endpoint shown in Settings. Ask the resource's administrator for a key if you do not have one. |
| Access was denied for this request | HTTP 403 | The key lacks permission or the request came from outside the permitted network. Connect to the corporate network and check your access to the resource. |
| The deployment was not found | HTTP 404 or a deployment-not-found code | Check the deployment name (default `ptco-ecn-gpt-6.2-astra`) and that the endpoint ends in `/openai/v1`. |
| Azure OpenAI rejected a setting | Other HTTP 400, or an endpoint that is not a plain `https` URL | Check the endpoint and deployment. Set **Reasoning effort** to **Low** or **Model default**. If an image mode is on, try **Page text only** in case the deployment does not accept images. |
| The Azure OpenAI deployment reached a rate or quota limit | HTTP 429 | Wait and try again. Raise the minimum interval in Settings. The app retries once on its own when the service asks for a wait of five seconds or less. |
| Could not reach Azure OpenAI | DNS, TLS or network failure | Check your connection and that you are on the corporate network (ECN or VPN), then use **Test connection**. |
| The content filter blocked this request or its answer | The service's content filter or a model refusal | Point at something else or rephrase the question. Whole-window images can trigger this through unrelated content; try **Page text only**. |
| The model took over 60 seconds | Timeout | Try again. Lower the reasoning effort, or send less with **Page text only**. |
| The model returned an unreadable or incomplete answer | The answer was cut off or not in the expected format | Ask again. On very long pages, scroll so fewer questions are visible before using **Answer questions** or **Fill blanks**. |
| Azure OpenAI is temporarily unavailable | HTTP 5xx | Try again later. |
| The model could not answer | Any other failure | Check the endpoint and deployment in Settings and run **Test connection**. |
| Unable to prepare the image | Local image encoding failed | Try again or choose **Page text only**. |

To check that the endpoint is reachable without using a key, run `curl -s -o /dev/null -w '%{http_code}\n' -X POST https://ptco-ecn-azure-openai.openai.azure.com/openai/v1/responses`. `401` means the service answered. A timeout or DNS error means the network path is the problem.

### Wrong or missing answers

If the line count is positive, check **Show page text** to verify that the actual questions are visible and that blanks appear as `____`. The count can include browser controls. A numbered line counts as a question only when it ends in a question mark, contains a blank, opens with a question word or a verb such as "solve" or "name", or is followed by a question mark, a blank or at least two answer choices. Ordinary numbered lists, headings and bullets are treated as text, so hovering an exercise worded as a plain statement needs **Answer now**; the automatic page answers and **Answer questions** do not depend on this detection when a screenshot is sent. A lettered line counts as a choice only next to another choice or directly under a question. On a page with two columns of questions, each question is grouped with the choices in its own column. If a blank is missing from the page text, check **On this page**, or hover on the line anyway with an image mode enabled, or type a question such as "what goes in the blank after 'Name'?". Use **Answer questions** or **Fill blanks** to send the page again yourself. A manual question takes priority over an automatic request. If **On this page** stays empty on a page that keeps moving, such as one with a playing video, use these buttons.

Reasoning effort defaults to **Low**, which keeps hover answers quick. **Medium** or **High** can help with multi-step questions at the cost of slower answers. **Model default** leaves the parameter out so the deployment's own default applies.

### Screen access is enabled but the app keeps asking

The local ad-hoc signature identifies a specific build. After an update, the switch in System Settings can refer to the previous build. If quitting and reopening once did not help, use the following one-time repair. Screen Recording is checked before any request is sent.

1. Run `./start.sh --reset-screen-access` once. This quits this project's app, resets the Screen Recording decision for the bundle ID `local.screenassistant.reader` and opens Finder and System Settings. All copies with this bundle ID share the reset. Other apps and other permissions are unaffected. The saved API key is not affected.
2. In **Privacy & Security → Screen & System Audio Recording**, remove a remaining Screen Assistant entry with **−** if needed. Click **+**, press **⌘⇧G**, and paste the full path printed by the command. Choose the app and enable it under screen recording, above the audio-only list.
3. Run `./start.sh --read`. Repeating the reset would clear the new grant. If macOS asks to quit the app, let it quit and run the read command again.

## Build and test

Use a recent Swift toolchain with the macOS SDK and Swift Testing. The package has no third-party dependencies. From the project directory, run

```sh
./scripts/test.sh
./scripts/build.sh
open "dist/Screen Assistant.app"
```

The build script assembles and ad-hoc signs a local app bundle. The app is not notarized for distribution. A rebuilt binary may require granting Screen Recording again. Open Package.swift in Xcode to edit the project.

Tests use generated frames and `URLProtocol` stubs in place of the service. They never capture the desktop, contact a model or touch the Keychain. One Keychain round-trip test is opt-in (`KEYSTORE_ROUNDTRIP=1 ./scripts/test.sh`) and uses a dummy value under a scratch service name. The Vision integration test checks for IOSurface access and skips when the test process cannot allocate the required graphics buffer.

For a desktop smoke test, use **Test connection**, then open a public quiz or worksheet. Confirm that **On this page** fills in by itself about two seconds after the page appears and updates after scrolling to new questions, that hovering a question shows its answer, hovering a blank shows what fills it, the bubble follows the pointer without blocking clicks, **Answer questions** and **Fill blanks** list items in page order, moving to another question changes the answer after the minimum interval, returning to the same line avoids a repeat, and switching to an excluded app clears the panel. Try pausing mid-request and verify that the panel stays paused. Repeat on a second display if available.
