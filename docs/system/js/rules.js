// FreeFlow Web — business rules (BR-01 to BR-06).
// A business rule is a policy that would still hold on paper with the software turned off.
// Every limit the code checks lives here, so each rule has exactly one home.

const Rules = {
  // BR-01: a note contains no filler sounds. These are the only words treated as fillers.
  FILLERS: ["um", "umm", "ummm", "uh", "uhh", "uhhh", "uhm", "er", "erm", "ah", "ahh", "hmm", "hmmm"],

  // BR-02: a transcript or note holds 1 to 2,000 words (about 15 minutes of speech).
  MAX_WORDS: 2000,

  // BR-03: every saved note has a title of 1 to 60 characters and exactly one of these types.
  MAX_TITLE: 60,
  NOTE_TYPES: ["Lecture notes", "Assignment draft", "Email or message"],

  // BR-04: a dictionary entry is a spoken phrase and a written form of 1 to 40 characters each.
  MAX_ENTRY: 40,

  // BR-05: a period after one of these does not end a sentence, so the next word keeps its case.
  ABBREVIATIONS: ["i.e.", "e.g.", "etc.", "vs.", "dr.", "mr.", "mrs.", "ms.", "prof.", "st."],

  // BR-06: time saved counts only spoken words, typed at 45 words per minute
  // (the same speed the FreeFlow Mac app uses) minus the time the microphone was on.
  TYPING_WPM: 45,

  TEXT: {
    "BR-01": "A note shall contain no filler sounds: um, uh, uhm, er, erm, ah or hmm (including stretched forms such as ummm).",
    "BR-02": "A transcript or note shall contain between 1 and 2,000 words.",
    "BR-03": "Every saved note shall have a title of 1 to 60 characters and exactly one type: Lecture notes, Assignment draft, or Email or message.",
    "BR-04": "Each dictionary entry shall have a spoken phrase and a written form of 1 to 40 characters, and a spoken phrase shall have only one written form.",
    "BR-05": "Every sentence in a note shall start with a capital letter, and the note shall end with a period, question mark or exclamation point.",
    "BR-06": "Time saved shall be counted only for spoken words: the time to type them at 45 words per minute, minus the time the microphone was on, never below zero.",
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

// BR-06 for one note, in minutes. Only words that came from speech count, never more than the note holds.
function minutesSaved(note) {
  const spoken = Number.isFinite(note.spokenWords) ? note.spokenWords : (note.source === "voice" ? note.words : 0);
  const credited = Math.min(spoken, note.words);
  if (credited <= 0) return 0;
  return Math.max(0, credited / Rules.TYPING_WPM - (note.micSeconds || 0) / 60);
}
