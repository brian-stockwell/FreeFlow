// FreeFlow Web — DFD process 1.0 Capture Speech.
// Uses the browser's built-in Web Speech API (the "Browser Speech Service" on the DFDs).
// Chrome and Edge send the audio stream to their speech service and return recognized words.
// Status changes: Ready -> Listening -> Stopped. If the mic is missing or blocked, the
// student types or pastes into the same box instead (FR-02).

const Speech = (() => {
  const Recognition = window.SpeechRecognition || window.webkitSpeechRecognition;
  let recognizer = null;
  let wanted = false;      // true while the student wants the mic on
  let failed = false;      // true after an error: the error already reported the mic time, so no "Stopped"
  let startedAt = 0;
  let finals = [];         // each finished phrase is one pause, so one line
  let handlers = {};

  const MESSAGES = {
    "not-allowed": "Microphone access is blocked. Allow the microphone for this site in your browser settings, or type your text in the box instead.",
    "service-not-allowed": "This browser will not run speech recognition here. Type or paste your text in the box instead.",
    "audio-capture": "No microphone was found. Type or paste your text in the box instead.",
    "network": "The browser's speech service could not be reached. Check your connection, or type your text instead.",
  };

  function start(h) {
    handlers = h;
    if (!Recognition) {
      handlers.onError("This browser has no built-in speech recognition (Chrome, Edge and recent Safari have it). Type or paste your text in the box instead.", 0);
      return false;
    }
    finals = [];
    wanted = true;
    failed = false;
    startedAt = Date.now();
    recognizer = new Recognition();
    recognizer.lang = "en-US";
    recognizer.continuous = true;
    recognizer.interimResults = true;

    recognizer.onresult = (event) => {
      let interim = "";
      for (let i = event.resultIndex; i < event.results.length; i++) {
        const words = event.results[i][0].transcript.trim();
        if (event.results[i].isFinal) {
          if (words) finals.push(words);
        } else {
          interim += words + " ";
        }
      }
      handlers.onText(finals.slice(), interim.trim());
    };

    recognizer.onerror = (event) => {
      if (event.error === "no-speech" || event.error === "aborted") return; // silence: keep listening
      wanted = false;
      failed = true;
      handlers.onError(MESSAGES[event.error] || `Speech recognition stopped (${event.error}). Type your text instead.`, (Date.now() - startedAt) / 1000);
    };

    // Chrome ends a session after a long silence. Restart it until the student presses Stop.
    recognizer.onend = () => {
      if (wanted) {
        try { recognizer.start(); return; } catch { wanted = false; }
      }
      if (!failed) handlers.onState("stopped", (Date.now() - startedAt) / 1000);
    };

    recognizer.start();
    handlers.onState("listening", 0);
    return true;
  }

  function stop() {
    wanted = false;
    if (recognizer) recognizer.stop();
  }

  return { supported: Boolean(Recognition), start, stop };
})();
