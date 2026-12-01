// FreeFlow Web — DFD process 1.0 Capture Speech.
// Uses the browser's built-in Web Speech API (the "Browser Speech Service" on the DFDs).
// The browser sends the audio stream to its speech service and gets recognized words back.
// Microphone status: Ready -> Listening -> Stopped, or Mic unavailable. If the mic is missing
// or blocked, the student types or pastes into the same box instead.

const Speech = (() => {
  const Recognition = window.SpeechRecognition || window.webkitSpeechRecognition;
  let recognizer = null;   // the one microphone session that is running, if any
  let wanted = false;      // true while the student wants the mic on

  const MESSAGES = {
    "not-allowed": "Microphone access is blocked. Allow the microphone for this site in your browser settings, or type your text in the box instead.",
    "service-not-allowed": "This browser will not run speech recognition here. Type or paste your text in the box instead.",
    "audio-capture": "No microphone was found. Type or paste your text in the box instead.",
    "network": "The browser's speech service could not be reached. Check your connection, or type your text instead.",
  };

  // Cut off a session completely, so nothing it sends later can reach the next note.
  function cancel() {
    wanted = false;
    if (!recognizer) return;
    recognizer.onresult = recognizer.onerror = recognizer.onend = null;
    recognizer.abort();
    recognizer = null;
  }

  function start(handlers) {
    if (!Recognition) {
      handlers.onError("This browser has no built-in speech recognition (Chrome, Edge and recent Safari have it). Type or paste your text in the box instead.");
      return;
    }
    cancel();
    const phrases = [];    // each finished phrase is one pause, so one line
    const rec = (recognizer = new Recognition());
    rec.lang = "en-US";
    rec.continuous = true;
    rec.interimResults = true;
    wanted = true;

    rec.onresult = (event) => {
      let unfinished = "";
      for (let i = event.resultIndex; i < event.results.length; i++) {
        const words = event.results[i][0].transcript.trim();
        if (event.results[i].isFinal) { if (words) phrases.push(words); } else unfinished += words + " ";
      }
      handlers.onText(phrases.slice(), unfinished.trim());
    };
    rec.onerror = (event) => {
      if (event.error === "no-speech" || event.error === "aborted") return; // silence: keep listening
      rec.onend = null;
      cancel();
      handlers.onError(MESSAGES[event.error] || `Speech recognition stopped (${event.error}). Type your text instead.`);
    };
    // Chrome ends a session after a long silence, so restart it until the student presses Stop.
    rec.onend = () => {
      if (wanted) { try { rec.start(); return; } catch { /* fall through and stop */ } }
      recognizer = null;
      handlers.onStopped(phrases.length > 0);
    };

    rec.start();
    handlers.onListening();
  }

  function stop() {
    wanted = false;
    if (recognizer) recognizer.stop();
  }

  return { supported: Boolean(Recognition), start, stop, cancel };
})();
