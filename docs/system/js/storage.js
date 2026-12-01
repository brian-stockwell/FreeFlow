// FreeFlow Web — the two data stores and DFD process 6.0 Reset Demo Data.
// Both stores live in this browser's localStorage. Their keys are the store names on the DFDs.
//   D1 "freeflow-notes":      id, title, type, source, rawText, cleanText, words, spokenWords,
//                             fillersRemoved, dictionaryFixes, micSeconds, createdAt
//   D2 "freeflow-dictionary": id, spoken, written

const Store = (() => {
  const NOTES = "freeflow-notes";            // D1
  const DICTIONARY = "freeflow-dictionary";  // D2

  function read(key) {
    try {
      const value = JSON.parse(localStorage.getItem(key));
      return Array.isArray(value) ? value : [];
    } catch {
      return [];
    }
  }
  const write = (key, list) => localStorage.setItem(key, JSON.stringify(list));
  const newId = () => Date.now().toString(36) + Math.random().toString(36).slice(2, 7);

  // Synthetic sample data only: no real people, contact details or payment information.
  // Dictionary samples avoid everyday words, because an entry replaces its phrase everywhere.
  const SAMPLE_DICTIONARY = [
    ["e bit da", "EBITDA"],
    ["e v", "EV"],
    ["cap m", "CAPM"],
    ["wack", "WACC"],
    ["p e ratio", "P/E ratio"],
    ["thursday", "Thursday"],
  ];

  const SAMPLE_NOTES = [
    {
      title: "Cost accounting lecture: cost behavior", type: "Lecture notes", source: "voice", micSeconds: 45,
      createdAt: "2026-11-17T14:05:00",
      rawText: "um so today we covered fixed and variable costs\nuh a fixed cost stays the same in total when activity changes like rent on the factory\nvariable cost changes in total but stays the same per unit\nthe the professor said the high low method is on the exam\nwe use the highest and lowest activity levels to estimate the variable cost per unit",
    },
    {
      title: "Corporate finance post: capital structure", type: "Assignment draft", source: "voice", micSeconds: 50,
      createdAt: "2026-11-19T20:30:00",
      rawText: "i think a company should use some debt because interest is tax deductible\num but too much debt raises the risk of financial distress\nuh so the best mix is where the wack is lowest\nyou can estimate the cost of equity with cap m using the risk free rate beta and the market risk premium\nso in my view moderate leverage creates the most value for shareholders",
    },
    {
      title: "Email to study group about Thursday", type: "Email or message", source: "voice", micSeconds: 18,
      createdAt: "2026-11-20T09:12:00",
      rawText: "hey everyone um can we meet thursday at 6 in the library\ni will bring the practice problems from chapter 7\nlet me know if that time works",
    },
    {
      title: "Valuation lecture: multiples", type: "Lecture notes", source: "typed", micSeconds: 0,
      createdAt: "2026-11-24T15:40:00",
      rawText: "comparable companies are valued with multiples like e v to e bit da and the p e ratio\npick peers in the same industry and size\num take the median multiple not the average because outliers skew it",
    },
    {
      title: "Strategy essay introduction", type: "Assignment draft", source: "voice", micSeconds: 30,
      createdAt: "2026-11-27T19:55:00",
      rawText: "uh competitive advantage comes from doing something rivals can't easily copy\nin this essay i will compare cost leadership and differentiation\nand and explain why focus strategies work for small firms",
    },
  ];

  // 6.0 Reset Demo Data: replace both stores with the sample data.
  // The built-in sample notes are cleaned with the same rules as process 2.0, so they look like real notes.
  function resetDemoData() {
    const dictionary = SAMPLE_DICTIONARY.map(([spoken, written]) => ({ id: newId(), spoken, written }));
    const notes = SAMPLE_NOTES.map((sample) => {
      const cleaned = Cleanup.clean(sample.rawText, dictionary);
      return {
        id: newId(),
        title: sample.title,
        type: sample.type,
        source: sample.source,
        rawText: sample.rawText,
        cleanText: cleaned.text,
        words: countWords(cleaned.text),
        spokenWords: sample.source === "voice" ? countWords(sample.rawText) : 0,
        fillersRemoved: cleaned.fillersRemoved + cleaned.repeatsRemoved,
        dictionaryFixes: cleaned.dictionaryFixes,
        micSeconds: sample.micSeconds,
        createdAt: sample.createdAt,
      };
    }).reverse(); // newest first
    write(DICTIONARY, dictionary);
    write(NOTES, notes);
    return { notes: notes.length, entries: dictionary.length };
  }

  // First visit: seed the sample data once. A store the student emptied on purpose stays empty.
  function seedIfNew() {
    if (localStorage.getItem(NOTES) === null || localStorage.getItem(DICTIONARY) === null) resetDemoData();
  }

  return {
    notes: () => read(NOTES),
    saveNotes: (list) => write(NOTES, list),
    dictionary: () => read(DICTIONARY),
    saveDictionary: (list) => write(DICTIONARY, list),
    newId,
    resetDemoData,
    seedIfNew,
  };
})();
