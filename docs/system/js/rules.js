// FreeFlow Web — business rules (BR-01 to BR-04).
// A business rule is a policy that would still hold on paper with the software turned off.
// Every limit the code checks lives here.

const Rules = {
  // BR-01: a note contains no filler sounds: um, uh, uhm, er, erm, ah, hmm.
  // Any letter may be stretched ("ummm", "hmmmm"), but "er" must be exact, so "err" is kept.
  FILLER: /^(u+m+|u+h+|u+h+m+|er|e+r+m+|a+h+|h+m+)$/,

  // BR-02: a note holds 1 to 2,000 words (about 15 minutes of speech).
  MAX_WORDS: 2000,

  // BR-03: every note has a title of 1 to 60 characters and exactly one of these types.
  MAX_TITLE: 60,
  NOTE_TYPES: ["Lecture notes", "Assignment draft", "Email or message"],

  // BR-04: a word fix has a spoken phrase and a written form of 1 to 40 characters each.
  MAX_ENTRY: 40,

  TEXT: {
    "BR-01": "A note shall contain no filler sounds: um, uh, er, erm, ah or hmm (including stretched forms such as ummm).",
    "BR-02": "A note shall contain between 1 and 2,000 words.",
    "BR-03": "Every note shall have a title of 1 to 60 characters and exactly one type: Lecture notes, Assignment draft, or Email or message.",
    "BR-04": "Each dictionary entry shall have a spoken phrase and a written form of 1 to 40 characters, and a spoken phrase shall have only one written form.",
  },
};

// An error that names the business rule it enforces (FR-07).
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
