// FreeFlow Web — business rules (BR-01 to BR-06).
// A business rule is a policy that would still hold on paper with the software turned off.
// Every limit the code checks lives here, so each rule has exactly one home.

const Rules = {
  // BR-01: filler sounds and words said twice in a row are removed.
  // Each pattern is one whole word: um, uh, er, erm, ah, hmm, mm, plus stretched versions such as "ummm".
  FILLER_PATTERN: "u+m+|u+h+|uhm|e+r+m+|e+r+|a+h+|h+m+|m{2,}",

  // BR-02: a note holds 1 to 2,000 words.
  MAX_WORDS: 2000,

  // BR-03: every saved note has a title of 1 to 60 characters and exactly one of these types.
  MAX_TITLE: 60,
  NOTE_TYPES: ["Lecture notes", "Assignment draft", "Email or message"],

  // BR-06: time saved counts only for spoken notes, typing at 45 words per minute
  // (the same speed the FreeFlow Mac app uses) minus the time the microphone was on.
  TYPING_WPM: 45,

  TEXT: {
    "BR-01": "Filler sounds (um, uh, er, ah, hmm) and words said twice in a row are removed from every cleaned note.",
    "BR-02": "A note must contain between 1 and 2,000 words.",
    "BR-03": "Every saved note has a title of 1 to 60 characters and exactly one type: Lecture notes, Assignment draft, or Email or message.",
    "BR-04": "Each spoken phrase in the dictionary has exactly one written form, so the same phrase cannot be added twice.",
    "BR-05": "Every cleaned sentence starts with a capital letter and ends with a period, question mark or exclamation point.",
    "BR-06": "Time saved is counted only for spoken notes: the time to type the words at 45 words per minute, minus the time the microphone was on, never below zero.",
  },
};

// An error that names the business rule it enforces (FR-10).
class RuleError extends Error {
  constructor(ruleId, detail) {
    super(`${ruleId}: ${detail}`);
    this.ruleId = ruleId;
    this.detail = detail;
  }
}

// Word count used everywhere: runs of non-space characters.
function countWords(text) {
  const t = (text || "").trim();
  return t ? t.split(/\s+/).length : 0;
}

// BR-06 for one note, in minutes.
function minutesSaved(note) {
  if (note.source !== "voice") return 0;
  return Math.max(0, note.words / Rules.TYPING_WPM - (note.micSeconds || 0) / 60);
}
