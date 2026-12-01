// FreeFlow Web — DFD process 2.0 Clean Up Text.
// Four steps, one function each, in the same order as the Level-1 DFD (2.1 to 2.4).
// No AI: every change is a fixed rule the student can see and explain.

const Cleanup = (() => {
  // A whole word or phrase: not touching another letter, digit or apostrophe on either side.
  const wordBoundary = (body) => new RegExp(`(?<![\\w'])(?:${body})(?![\\w'])`, "gi");
  const escapeRegex = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

  // 2.1 Check Length (BR-02): stop here if the transcript is empty or too long.
  function checkLength(raw) {
    const words = countWords(raw);
    if (words < 1) throw new RuleError("BR-02", "There is nothing to clean yet. Dictate or type at least 1 word.");
    if (words > Rules.MAX_WORDS) {
      throw new RuleError("BR-02", `A note can hold at most ${Rules.MAX_WORDS.toLocaleString()} words. This text has ${words.toLocaleString()}. Split it into two notes.`);
    }
    return raw;
  }

  // 2.2 Apply Dictionary (reads D2 freeflow-dictionary): "e bit da" becomes "EBITDA".
  // Longer phrases go first so "e bit da" wins over a shorter phrase inside it.
  function applyDictionary(text, entries) {
    let fixes = 0;
    const sorted = [...entries].sort((a, b) => b.spoken.length - a.spoken.length);
    for (const entry of sorted) {
      const phrase = entry.spoken.trim().split(/\s+/).map(escapeRegex).join("\\s+");
      text = text.replace(wordBoundary(phrase), () => { fixes++; return entry.written; });
    }
    return { text, fixes };
  }

  // 2.3 Remove Fillers and Repeats (BR-01): "um so the the test" becomes "so the test".
  function removeFillers(text) {
    let fillers = 0, repeats = 0;
    text = text.replace(new RegExp(`(?<![\\w'])(?:${Rules.FILLER_PATTERN})(?![\\w'])[,.]?`, "gi"), () => { fillers++; return ""; });
    text = text.replace(/(?<![\w'])([\w']+)(?:[ \t]+\1)+(?![\w'])/gi, (match, word) => { repeats++; return word; });
    text = text
      .split("\n")
      .map((line) => line.replace(/[ \t]+/g, " ").replace(/\s+([,.;:?!])/g, "$1").replace(/,(\s*,)+/g, ",").replace(/^[\s,;:.]+/, "").trim())
      .join("\n");
    return { text, fillers, repeats };
  }

  // 2.4 Fix Capitals and Punctuation (BR-05). Each line is one pause in speech, so each line is a sentence.
  function fixCapitals(text) {
    return text
      .split(/\n+/)
      .map((line) => line.trim())
      .filter(Boolean)
      .map((line) => {
        let s = line.replace(/(^|[.?!]\s+)([a-z])/g, (m, before, letter) => before + letter.toUpperCase());
        s = s.replace(/(?<![\w'])i(?![\w])/g, "I");
        if (!/[.?!]$/.test(s)) s = s.replace(/[,;:]+$/, "") + ".";
        return s;
      })
      .join(" ");
  }

  // The whole of process 2.0: raw transcript in, cleaned draft out.
  function clean(raw, dictionaryEntries) {
    checkLength(raw);
    const dict = applyDictionary(raw, dictionaryEntries);
    const trimmed = removeFillers(dict.text);
    const text = fixCapitals(trimmed.text);
    return {
      text,
      dictionaryFixes: dict.fixes,
      fillersRemoved: trimmed.fillers,
      repeatsRemoved: trimmed.repeats,
    };
  }

  return { checkLength, applyDictionary, removeFillers, fixCapitals, clean };
})();
