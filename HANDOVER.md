# Clarity Dialer: Handover for the AI Calling Agent Work

Paste this whole file into a new Claude Code session that has the repo **realmasonpalmer/Claude-dialer** attached.

## 1. Who and how

- **User:** Mason (mason@clarityconsulting.io) at Clarity Consulting. Zero coding experience.
- **Writing style:** 5th-grade plain English, short and ADHD-friendly. No em dashes. No Oxford commas. Bold only for headers.
- **Never ask for secrets in chat.** API keys, client IDs and secrets go in app Settings, which saves them to the Keychain.
- **Push flow:** commit every change. Push to both `claude/youthful-fermat-a6hrsy` and `claude/main-update`:
  ```bash
  git push -u origin claude/youthful-fermat-a6hrsy && git push origin HEAD:claude/main-update
  ```
  The app's **Update** button pulls `claude/main-update` and builds it on Mason's Mac. The cloud container is Linux, so it can't build Swift. Every change ships untested until Mason clicks Update.
- **JS checks:** the injected JS lives in normal (non-raw) Swift strings in `Aircall.swift`.
  - Never use `\'` or regex backslashes like `\s` there. Use double quotes and plain string methods.
  - To check it, extract the JS and run `node --check`. `Tests/InjectedScriptTests` parses it with JSContext.

## 2. What the app is

A macOS SwiftUI power dialer (`dialer/`).
- It runs Aircall's phone in a WKWebView and pulls leads and contacts from Salesforce.
- Lead board: kanban with a Salesforce search bar (SOSL over Lead and Contact).
- Live transcript, voicemail drop, cadences, metrics.
- No daily call limit for Contacts.

## 3. The AI agent (main work today)

When the prospect picks up, an OpenAI voice agent talks on the Aircall call. The rep hears both sides and can click **Take over**.

### Turning it on
- Outbound Settings: check **Use AI Agent for Calling**.
- **AI SDR Script / Instructions** button: the prompt. It supports `{{Script}}` (the on-screen script) and merge fields `{{FirstName}} {{Name}} {{Company}} {{Title}} {{City}} {{Rep}} {{Email}} {{Phone}}`.
- AI voice picker: default `meridian` (Spruce isn't in the API).

### The model: GPT-Live only, no fallback
- Model `gpt-live-1.1`. Endpoint `POST https://api.openai.com/v1/live/sessions`, connected over WebRTC.
- Mason's rule: **never fall back to gpt-realtime.** If GPT-Live fails, hang up.
- The Swift side POSTs with the real key, so the key never enters the web page. The body is:
  ```
  {session:{model:"gpt-live-1.1", instructions, audio:{output:{voice}}, input:[developer greeting],
    delegation:{type:"responses", responses:{model:"gpt-6-luna", instructions, tools:[book_meeting], tool_choice:"auto"}}},
   transport:{type:"webrtc", sdp}}
  ```
  The reply is HTTP 201 `{session:{id}, transport:{sdp}}`.
- Events arrive on the `oai-events` data channel. Backend events come wrapped as `response.event`.
- Tool calls arrive as nested `response.output_item.done` with `item.type=="function_call"`.
- Tool results go back as `response.item.create {item:{type:"function_call_output",call_id,output}}`, then `response.create`. Closing sends `session.close`.
- **`tool_choice` must stay `"auto"`.** `"required"` made the backend loop after booking and ended in "Responses handoff incomplete."
- Backend instructions say: always call book_meeting when asked to book. This made it work.

### Audio routing (Aircall.swift JS)
- A hook on RTCPeerConnection captures the call's audio sender and the remote (prospect) track.
- `window.__clarityAI` does the work:
  - `prepare()` builds the GPT-Live offer and feeds it the prospect's audio.
  - `answer(sdp)` connects the session.
  - `mixAmbience` builds the audio graph.
  - `replaceTrack` puts the AI voice on the call.
  - `stop()` puts the rep's mic back.
- JS is called with `callAsyncJavaScript(in: callFrame, contentWorld: .page)`.
- Outgoing voice processing only (kept separate from the mic):
  - Mic gain drift with dips. Treble follows the level.
  - Tone wander, small room echo.
  - Office ambience loop: `Resources/office-ambience.mp3`, low-pass 3500 Hz, equal-power crossfade.
- Sliders live in **Voice naturalness tuning**. Mic 25%, tone 20%, room 5% and ambience 5% are the suggested values.
- Prompt-level policies: backchannels, interruptions and silence. The app has no voice-activity cutoffs.

### Script flexibility (new today)
- Five more sliders in the same panel. They become plain rules in the prompt via `AIAgent.flexibility()`:
  - Script adherence 90
  - Wording 80
  - Improvisation 65
  - Repetition avoidance 90
  - Off-topic 25
- The rules always include "script is a roadmap, not a transcript": never re-ask an answered question, handle an interruption first, and so on.

### Email
- The prompt includes the lead's Salesforce email.
- The AI reads it back and confirms. If there's none, it asks and spells it back.

### Booking (works as of the last test)
- Oliver's free times come from Google:
  - `GoogleCalendar.busy` (freeBusy) when signed in.
  - Otherwise the public ICS feed of oliver@clarityconsulting.io.
  - Slots: 9 to 5 Pacific, weekdays, next 5 working days, at least 2 hours out. Refreshed every 5 minutes. See `OliverCalendar.swift`.
- Google OAuth runs in Settings → Google Calendar.
  - Loopback on port 53682, PKCE.
  - Scopes: calendar.events, calendarlist.readonly and freebusy.
- Mason has **reader-only** access on Oliver's calendar.
  - `canBook=false`, so the event goes on **Mason's primary calendar**.
  - Attendees: the prospect, Oliver and mason@clarityconsulting.io (deduped). If `canBook` is true, it goes on Oliver's calendar instead.
- Event details:
  - Google Meet link, `sendUpdates=all`.
  - Title: `TEST {Company} + Clarity`. The test-mode toggle in Settings defaults on.
  - Description: just the phone and email lines.
- The tool re-checks that the slot is still open before booking.
- The Calendly backup only runs if Google isn't connected.

### AI call repository (new today, untested)
- `AICallLog.swift` saves one `.txt` per AI call to `~/Documents/Clarity Dialer/AI Calls/`. Example name: `2026-12-03 1058 Mason Palmer.txt`.
- Each file holds:
  - A header: name, company, phone, email, time, length and booked yes or no.
  - **TRANSCRIPT:** AI and Them lines with times, plus booking and google lines.
  - **INSTRUCTIONS THE AI WAS GIVEN:** the full prompt.
- **Purpose:** hand the folder to an AI later to score calls and improve the script.
- Transcript lines come from the JS `flushTx()`. It joins the `session.output_transcript.delta` and `session.input_transcript.delta` text per speaker and posts `dbg('aicall', ...)`.
  - The delta field name is guessed (`m.delta || m.text || m.transcript`). If transcript lines come out empty, log one raw delta event to find the right field.
- "AI call history" button in the Live log window opens the folder.

### Live log window
- Open it with the ActionBar **Live log** button or ⇧⌘L (`LiveLogWindow.swift`).
- Filters, plus buttons: Check audio, Start AI now, Stop AI, AI call history, Copy.
- Areas: rtc, route, openai, ai, ambience, stats, outlevel, google, transcript, call, aicall.

## 4. Open issues and next steps

1. **The prospect's phone didn't hear the AI on the last test.** Mason heard it on the Mac, but not on the cell phone.
   - Status: waiting for the log.
   - Check `replaceTrack OK`, `[stats] call is sending:` (should be `MediaStreamAudioDestinationNode`) and the `outlevel` levels (about -25 dB while speaking).
   - The last change only touched transcript code (`flushTx`, called inside `stop()`). Rule out a JS error first. The "audio hooks loaded" line must appear.
2. **Voicemail gate (not built yet).** Don't start the AI unless a human answered. Plan:
   - On `status=answered`, wait instead of starting the AI right away (`Session.swift` calls `AIAgent.start` on answer).
   - Listen to the live transcript of "Them" for up to about 4 seconds.
   - Start the AI only on a short human greeting: "hello", "this is ___", "yeah?" or under about 5 words, then a pause.
   - If voicemail words are heard ("leave a message", "not available", "voicemail", "after the tone", "the number you have reached") or a beep, don't start the AI. Use the existing voicemail flow instead. Session already has `voicemailHeard`, `isVoicemail` and `ScreenerListener`.
   - If 6 seconds pass in silence, have the AI say a short "Hello?" and only continue if a person answers. Or leave it to the rep.
   - Log each choice: `[ai] gate: human` or `[ai] gate: voicemail`.
3. Booking picked `2026-12-03T10:30` after "whatever the earlier." Check that the AI only offers listed times.
4. Leftover dead code: the realtime `clientSecret`, `probeLive`, `model`/`backupModel` constants, `OliverCalendar.calendlyTimes` and the `CalendarSettingsButton` struct.
5. Optional: Oliver gives mason@ "Make changes to events" so booking goes straight onto his calendar.

## 5. Key files

| File | What |
|---|---|
| `AIAgent.swift` | start/stop, prompt (`instructions`, `flexibility`), `startLive` POST, `tool()` booking |
| `Aircall.swift` | injected JS (hooks, `__clarityAI`, audio graph, `flushTx`), message handlers, `liveOffer`/`liveAnswer` |
| `AICallLog.swift` | per-call text files |
| `GoogleCalendar.swift` | OAuth, freeBusy, `checkAccess`, `book`, `attendees` |
| `OliverCalendar.swift` | free slot calculation |
| `Models.swift` | `OutboundSettings` (all agent settings, custom decoder), `Merge` fields |
| `OutboundPanel.swift` | AI checkbox, instructions sheet, Voice tuning sheet |
| `SettingsView.swift` | OpenAI key, Google sign-in, test-mode toggle |
| `Session.swift` | call state machine, voicemail detection, starts and stops the agent |
| `LiveLogWindow.swift` / `Log.swift` | live log |
