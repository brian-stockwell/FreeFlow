// FreeFlow Web — DFD process 2.0 Clean Up Text.
// Four simple steps, one function each, in the same order as the Level-1 DFD (2.1 to 2.4).
// No AI: each step is a fixed rule.

const Cleanup = (() => {
  // A word without punctuation at either end: "um," -> "um".
  const bare = (word) => word.replace(/^[^\w']+|[^\w']+$/g, "");
  // A new sentence starts at the first word, or after a word ending in . ? or !
  const startsSentence = (previousWord) => !previousWord || /[.?!]["'”’)]*$/.test(previousWord);

  // BR-01: a filler is a filler sound written in lowercase ("um"), or capitalized at the start
  // of a sentence ("Um,"). So "the ER was busy" and "a 5 Ah battery" keep their words.
  function isFiller(word, sentenceStart) {
    const letters = bare(word);
    if (!Rules.FILLER.test(letters.toLowerCase())) return false;
    const lowercase = letters === letters.toLowerCase();
    const capitalized = letters === letters[0].toUpperCase() + letters.slice(1).toLowerCase();
    return lowercase || (sentenceStart && capitalized);
  }

  // 2.1 Check Length (BR-02): stop here if the transcript is empty or too long.
  function checkLength(raw) {
    const words = countWords(raw);
    if (words < 1) throw new RuleError("BR-02", "There is nothing to clean yet. Dictate or type at least 1 word.");
    if (words > Rules.MAX_WORDS) {
      throw new RuleError("BR-02", `A note can hold at most ${Rules.MAX_WORDS.toLocaleString()} words. This text has ${words.toLocaleString()}. Split it into two notes.`);
    }
  }

  // 2.2 Apply Dictionary (reads D2 freeflow-dictionary): "e bit da" becomes "EBITDA".
  // A phrase matches as whole words, ignoring capitals. A fix counts only if the text really changes.
  function applyDictionary(text, entries) {
    let fixes = 0;
    const longestFirst = [...entries].sort((a, b) => b.spoken.length - a.spoken.length);
    for (const entry of longestFirst) {
      const phrase = entry.spoken.trim().split(/\s+/).map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("[ \\t]+");
      const pattern = new RegExp(`(?<![\\w'-])${phrase}(?![\\w'-])`, "gi");
      text = text.replace(pattern, (found) => {
        if (found !== entry.written) fixes++;
        return entry.written;
      });
    }
    return { text, fixes };
  }

  // 2.3 Remove Fillers (BR-01): drop every filler word. A line left empty is dropped too.
  function removeFillers(text) {
    let removed = 0;
    const lines = text.split(/\r?\n/).map((line) => {
      const kept = [];
      for (const word of line.split(/\s+/).filter(Boolean)) {
        if (isFiller(word, startsSentence(kept[kept.length - 1]))) removed++;
        else kept.push(word);
      }
      return kept.join(" ");
    });
    return { text: lines.filter(Boolean).join("\n"), removed };
  }

  // 2.4 Fix Capitals and Periods: each line is one pause, so each line becomes one sentence.
  // Its first word gets a capital (only if the word is all lowercase, so "iPhone" is left alone),
  // and the line ends with a period unless it already ends with . ? or !. A lone "i" becomes "I".
  function fixCapitals(text) {
    if (!text) return { text: "", fixes: 0 };
    let fixes = 0;
    const sentences = text.split("\n").map((line) => {
      const words = line.split(" ").map((w) => (/^i(['’](m|ve|ll|d))?$/.test(bare(w)) ? w.replace("i", "I") : w));
      if (/^[a-z][a-z'-]*$/.test(bare(words[0]))) {
        words[0] = words[0].replace(/[a-z]/, (letter) => letter.toUpperCase());
        fixes++;
      }
      let sentence = words.join(" ");
      if (!/[.?!]["'”’)]*$/.test(sentence)) {
        sentence = sentence.replace(/[,;:]+$/, "") + ".";
        fixes++;
      }
      return sentence;
    });
    return { text: sentences.join(" "), fixes };
  }

  // The whole of process 2.0: raw transcript in, cleaned text out.
  function clean(raw, dictionaryEntries) {
    checkLength(raw);
    const fixed = applyDictionary(raw, dictionaryEntries);
    const trimmed = removeFillers(fixed.text);
    const capitals = fixCapitals(trimmed.text);
    return { text: capitals.text, dictionaryFixes: fixed.fixes, fillersRemoved: trimmed.removed, capitalFixes: capitals.fixes };
  }

  // Used by 3.1 Validate Note, so proofreading cannot bring a filler back (BR-01).
  function findFiller(text) {
    const words = text.split(/\s+/).filter(Boolean);
    const hit = words.find((word, i) => isFiller(word, startsSentence(words[i - 1])));
    return hit ? bare(hit) : null;
  }

  return { checkLength, applyDictionary, removeFillers, fixCapitals, clean, findFiller };
})();
