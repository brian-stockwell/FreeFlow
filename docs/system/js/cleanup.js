// FreeFlow Web — DFD process 2.0 Clean Up Text.
// Four steps, one function each, in the same order as the Level-1 DFD (2.1 to 2.4).
// No AI: steps 2.3 and 2.4 walk through the words one at a time and apply fixed rules.

const Cleanup = (() => {
  // A word without punctuation at either end: "um," -> "um", "(Hello)" -> "Hello".
  const bare = (word) => word.replace(/^[^\w']+|[^\w']+$/g, "");
  // Does the word end with . ? or ! (perhaps followed by a closing quote or bracket)?
  const hasEndMark = (word) => /[.?!]["'”’)]*$/.test(word);
  const isAbbreviation = (word) => Rules.ABBREVIATIONS.includes(word.toLowerCase().replace(/^[("'“‘]+/, ""));
  // A sentence ends after an end mark, except after an abbreviation such as "e.g." or "vs.".
  const endsSentence = (word) => hasEndMark(word) && !isAbbreviation(word);

  // A filler is a word on the BR-01 list written in lowercase, or capitalized at the start of a sentence.
  // So "the ER was busy" and "a 5 Ah battery" keep their words, but "Um, so" loses "Um,".
  function isFiller(word, sentenceStart) {
    const letters = bare(word);
    if (!Rules.FILLERS.includes(letters.toLowerCase())) return false;
    const lowercase = letters === letters.toLowerCase();
    const capitalized = letters === letters[0].toUpperCase() + letters.slice(1).toLowerCase();
    return lowercase || (sentenceStart && capitalized);
  }

  // 2.1 Check Length (BR-02): stop here if the transcript is empty or too long.
  function checkLength(raw) {
    const words = countWords(raw);
    if (words < 1) throw new RuleError("BR-02", "There is nothing to clean yet. Dictate or type at least 1 word.");
    if (words > Rules.MAX_WORDS) {
      throw new RuleError("BR-02", `A transcript can hold at most ${Rules.MAX_WORDS.toLocaleString()} words. This one has ${words.toLocaleString()}. Split it into two notes.`);
    }
    return raw;
  }

  // 2.2 Apply Dictionary (reads D2 freeflow-dictionary): "e bit da" becomes "EBITDA".
  // Phrases match as whole words, ignoring capitals. Longer phrases go first.
  // A fix is counted only when the text really changes ("Canvas" written as "Canvas" is not a fix).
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

  // 2.3 Remove Fillers and Repeats (BR-01): "um so the the test" becomes "so the test".
  // Works one line (one pause) at a time and keeps each word that is not a filler or a repeat.
  function removeFillers(text) {
    let fillers = 0;
    let repeats = 0;
    const lines = text.split("\n").map((line) => {
      const kept = [];
      for (const word of line.split(/\s+/).filter(Boolean)) {
        const previous = kept[kept.length - 1];
        if (!bare(word)) {                                   // a lone comma or dash joins the word before it
          if (previous) kept[kept.length - 1] = previous + word;
          continue;
        }
        if (isFiller(word, !previous || endsSentence(previous))) {
          fillers++;
          const mark = word.match(/[.?!]+$/);                // "we left uh." keeps its period: "we left."
          if (mark && previous && !hasEndMark(previous)) kept[kept.length - 1] = previous.replace(/[,;:]+$/, "") + mark[0];
          continue;
        }
        if (previous && bare(previous) === previous && previous.toLowerCase() === bare(word).toLowerCase()) {
          repeats++;                                         // "the the." becomes "the."
          kept[kept.length - 1] = previous + word.slice(word.indexOf(bare(word)) + bare(word).length);
          continue;
        }
        kept.push(word);
      }
      return kept.join(" ");
    });
    return { text: lines.join("\n"), fillers, repeats };
  }

  // 2.4 Fix Capitals and Punctuation (BR-05).
  // Each line is one pause, so a line ends a sentence, unless it ends with a comma (as in "Hi Professor,").
  // A blank line starts a new paragraph. A lone "i" always becomes "I".
  function fixCapitals(text) {
    let fixes = 0;
    const paragraphs = text.split(/\n[ \t]*\n/).map((p) => p.split("\n").map((l) => l.trim()).filter(Boolean)).filter((p) => p.length);
    const result = paragraphs.map((lines, p) => {
      const out = [];
      let sentenceStart = true;
      lines.forEach((line, i) => {
        const words = line.split(/\s+/);
        words.forEach((word, j) => {
          let w = word;
          if (/^i(?:['’](?:m|ve|ll|d))?$/.test(bare(w))) w = w.replace("i", "I");
          if (sentenceStart) {
            const capital = w.replace(/^([("'“‘]*)([a-z])/, (m, before, letter) => before + letter.toUpperCase());
            if (capital !== w) { fixes++; w = capital; }
          }
          const lastOfLine = j === words.length - 1;
          const lastOfNote = lastOfLine && i === lines.length - 1 && p === paragraphs.length - 1;
          if (lastOfLine && !hasEndMark(w) && (!w.endsWith(",") || lastOfNote)) {
            w = w.replace(/[,;:]+$/, "") + ".";
            fixes++;
          }
          out.push(w);
          sentenceStart = lastOfLine ? !w.endsWith(",") : endsSentence(w);
        });
      });
      return out.join(" ");
    });
    return { text: result.join("\n\n"), fixes };
  }

  // The whole of process 2.0: raw transcript in, cleaned draft out.
  function clean(raw, dictionaryEntries) {
    checkLength(raw);
    const dict = applyDictionary(raw, dictionaryEntries);
    const trimmed = removeFillers(dict.text);
    const capitals = fixCapitals(trimmed.text);
    return {
      text: capitals.text,
      dictionaryFixes: dict.fixes,
      fillersRemoved: trimmed.fillers,
      repeatsRemoved: trimmed.repeats,
      capitalFixes: capitals.fixes,
    };
  }

  // Used by 3.1 Validate Note Details, so proofreading cannot bring back a filler (BR-01)...
  function findFiller(text) {
    for (const line of text.split("\n")) {
      let previous = null;
      for (const word of line.split(/\s+/).filter(Boolean)) {
        if (isFiller(word, !previous || endsSentence(previous))) return bare(word);
        previous = word;
      }
    }
    return null;
  }

  // ...or a sentence without a capital or end mark (BR-05). Returns a short description, or null.
  function findCapitalProblem(text) {
    const oneLinePerParagraph = text.split(/\n[ \t]*\n/).map((p) => p.trim().replace(/\s*\n\s*/g, " ")).filter(Boolean).join("\n\n");
    const fixed = fixCapitals(oneLinePerParagraph);
    if (fixed.fixes === 0) return null;
    const before = oneLinePerParagraph.split(/\s+/);
    const after = fixed.text.split(/\s+/);
    const i = before.findIndex((w, k) => w !== after[k]);
    if (i === -1) return "The note is missing its final end mark (. ? or !).";
    const where = `“${before.slice(Math.max(0, i - 3), i + 1).join(" ")}”`;
    return after[i].toLowerCase() === before[i].toLowerCase() && after[i].length === before[i].length
      ? `A sentence starts with a lowercase letter at ${where}.`
      : `A sentence is missing its end mark (. ? or !) at ${where}.`;
  }

  return { checkLength, applyDictionary, removeFillers, fixCapitals, clean, findFiller, findCapitalProblem, isFiller };
})();
