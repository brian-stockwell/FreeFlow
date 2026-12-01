// FreeFlow Web — the two data stores and DFD process 5.0 Reset Demo Data.
// Both stores live in this browser's localStorage. Their keys are the store names on the DFDs.
//   D1 "freeflow-notes":      id, title, type, cleanText, words, fillersRemoved, createdAt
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
  // Word fixes are course terms, never everyday words, because a fix replaces its phrase everywhere.
  const SAMPLE_DICTIONARY = [
    ["e bit da", "EBITDA"],
    ["e v", "EV"],
    ["cap m", "CAPM"],
    ["w a c c", "WACC"],
    ["p e ratio", "P/E ratio"],
    ["thursday", "Thursday"],
  ];

  // Each sample is written the way speech comes in: lowercase, fillers, one line per pause.
  const SAMPLE_NOTES = [
    ["Cost accounting lecture: cost behavior", "Lecture notes", "2026-11-17T14:05:00",
      "um so today we covered fixed and variable costs\nuh a fixed cost stays the same in total when activity changes like rent on the factory\nvariable cost changes in total but stays the same per unit\nthe professor said the high low method is on the exam"],
    ["Corporate finance post: capital structure", "Assignment draft", "2026-11-19T20:30:00",
      "i think a company should use some debt because interest is tax deductible\num but too much debt raises the risk of financial distress\nuh so the best mix is where the w a c c is lowest\nyou can estimate the cost of equity with cap m"],
    ["Email to study group about Thursday", "Email or message", "2026-11-20T09:12:00",
      "hey everyone um let's meet thursday at 6 in the library\ni will bring the practice problems from chapter 7"],
    ["Valuation lecture: multiples", "Lecture notes", "2026-11-24T15:40:00",
      "comparable companies are valued with multiples like e v to e bit da and the p e ratio\num take the median multiple not the average because outliers skew it"],
    ["Strategy essay introduction", "Assignment draft", "2026-11-27T19:55:00",
      "uh competitive advantage comes from doing something rivals can't easily copy\nin this essay i will compare cost leadership and differentiation"],
  ];

  // 5.0 Reset Demo Data: replace both stores with the sample data.
  // The samples are cleaned with the same rules as process 2.0, so they look like real notes.
  function resetDemoData() {
    const dictionary = SAMPLE_DICTIONARY.map(([spoken, written]) => ({ id: newId(), spoken, written }));
    const notes = SAMPLE_NOTES.map(([title, type, createdAt, raw]) => {
      const cleaned = Cleanup.clean(raw, dictionary);
      return { id: newId(), title, type, cleanText: cleaned.text, words: countWords(cleaned.text), fillersRemoved: cleaned.fillersRemoved, createdAt };
    }).reverse(); // newest first
    write(DICTIONARY, dictionary);
    write(NOTES, notes);
    return { notes: notes.length, entries: dictionary.length };
  }

  // First visit: load the sample data once. A store the student emptied on purpose stays empty.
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
