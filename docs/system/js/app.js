// FreeFlow Web — the screens, plus DFD processes 3.0 Save Note, 4.0 Find, Export and Delete Notes,
// 5.0 Summarize Usage and 7.0 Manage Dictionary. Processes 1.0 (speech.js), 2.0 (cleanup.js)
// and 6.0 (storage.js) live in their own files.

const $ = (selector, root = document) => root.querySelector(selector);
const escapeHtml = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const formatDate = (iso) => new Date(iso).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" });
const plural = (n, word, many = word + "s") => `${n.toLocaleString()} ${n === 1 ? word : many}`;

// ---------- Messages (FR-10: a broken rule always names its ID) ----------
function say(box, text, kind = "ok") {
  box.className = `msg ${kind}`;
  box.textContent = text;
  box.hidden = false;
  box.scrollIntoView({ block: "nearest" });
}
function sayError(box, error) {
  box.className = "msg error";
  box.hidden = false;
  if (error instanceof RuleError) {
    box.innerHTML = `<strong>${error.ruleId} broken.</strong> ${escapeHtml(error.detail)}<span class="rule-text">Rule ${error.ruleId}: ${escapeHtml(Rules.TEXT[error.ruleId])}</span>`;
  } else {
    box.textContent = error.message;
  }
  box.scrollIntoView({ block: "nearest" });
}
const hide = (box) => { box.hidden = true; };

// ---------- Navigation ----------
const SCREENS = ["home", "dictate", "notes", "dictionary", "how"];
const render = {};

function show(screen) {
  if (!SCREENS.includes(screen)) screen = "home";
  for (const name of SCREENS) $(`#${name}`).hidden = name !== screen;
  document.querySelectorAll("nav [data-screen]").forEach((link) => link.toggleAttribute("aria-current", link.dataset.screen === screen));
  if (render[screen]) render[screen]();
  window.scrollTo(0, 0);
}

// Links inside the end page (#how-req, #how-bpm, ...) open the end page and scroll to that part.
function route() {
  const id = location.hash.slice(1);
  if (id.startsWith("how-") && document.getElementById(id)) {
    show("how");
    document.getElementById(id).scrollIntoView();
  } else {
    show(id);
  }
}
window.addEventListener("hashchange", route);

// =====================================================================
// Dictate screen: 1.0 Capture Speech -> 2.0 Clean Up Text -> 3.0 Save Note
// =====================================================================
const dictate = {
  title: $("#note-title"), titleCount: $("#title-count"), type: $("#note-type"),
  raw: $("#raw-text"), rawCount: $("#raw-count"), mic: $("#mic-button"), micLabel: $("#mic-label"),
  pill: $("#pill"), pillStatus: $("#pill-status"), timer: $("#pill-timer"),
  cleanButton: $("#clean-button"), clearButton: $("#clear-button"), saveButton: $("#save-button"),
  cleanedBox: $("#cleaned"), cleaned: $("#clean-text"), cleanedCount: $("#clean-count"),
  changes: $("#changes"), msg: $("#dictate-msg"), steps: $("#draft-steps"),
};
// The draft being written. "session" changes on every mic start and every Clear, so late events
// from an old microphone session are ignored instead of leaking into the next note.
const draft = { base: "", spokenWords: 0, micSeconds: 0, cleaned: null, listening: false, tick: null, session: 0 };

// Draft status (FR-12): Empty -> Raw -> Cleaned -> Saved, and back to Raw if the raw text changes.
function setDraftStatus(status) {
  dictate.steps.dataset.status = status;
  dictate.steps.querySelectorAll("li").forEach((li) => li.toggleAttribute("aria-current", li.dataset.step === status));
}

function updateCounts() {
  dictate.titleCount.textContent = `${dictate.title.value.trim().length}/${Rules.MAX_TITLE}`;
  dictate.rawCount.textContent = plural(countWords(dictate.raw.value), "word");
  dictate.cleanedCount.textContent = plural(countWords(dictate.cleaned.value), "word");
}

// Microphone status: Ready -> Listening -> Stopped, or Mic unavailable.
function setPill(state) {
  const listening = state === "listening";
  dictate.pill.dataset.state = state;
  dictate.pillStatus.textContent = { ready: "Ready", listening: "Listening…", stopped: "Stopped", off: "Mic unavailable" }[state];
  dictate.micLabel.textContent = listening ? "Stop" : "Start dictating";
  dictate.mic.setAttribute("aria-pressed", listening);
  dictate.raw.readOnly = listening;
  dictate.cleanButton.disabled = listening;
  dictate.clearButton.disabled = listening;
  dictate.saveButton.disabled = listening;
}

function startTimer() {
  const began = Date.now();
  dictate.timer.textContent = "0:00";
  draft.tick = setInterval(() => {
    const s = Math.floor((Date.now() - began) / 1000);
    dictate.timer.textContent = `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
  }, 250);
}

// 1.0 Capture Speech: the microphone button.
dictate.mic.addEventListener("click", () => {
  if (draft.listening) { Speech.stop(); return; }
  hide(dictate.msg);
  const session = ++draft.session;
  const current = () => session === draft.session;
  let heard = 0; // words recognized in this mic session
  draft.base = dictate.raw.value.trim();

  Speech.start({
    onText(finals, interim) {
      if (!current()) return;
      heard = countWords(finals.join(" "));
      dictate.raw.value = [draft.base, ...finals, interim].filter(Boolean).join("\n");
      dictate.raw.scrollTop = dictate.raw.scrollHeight;
      clearCleaned();
      setDraftStatus(dictate.raw.value.trim() ? "Raw" : "Empty");
      updateCounts();
    },
    onState(state, seconds) {
      if (!current()) return;
      draft.listening = state === "listening";
      if (draft.listening) {
        startTimer();
      } else {
        clearInterval(draft.tick);
        draft.micSeconds += seconds;
        draft.spokenWords += heard;
        if (heard === 0) say(dictate.msg, "No speech was heard. Check the microphone and try again, or type your text in the box.", "warn");
      }
      setPill(state);
    },
    onError(message, seconds) {
      if (!current()) return;
      draft.listening = false;
      clearInterval(draft.tick);
      draft.micSeconds += seconds;
      draft.spokenWords += heard;
      setPill("off");
      say(dictate.msg, message, "warn");
      dictate.raw.focus();
    },
  });
});

function clearCleaned() {
  if (!draft.cleaned) return;
  draft.cleaned = null;
  dictate.cleanedBox.hidden = true;
}

dictate.raw.addEventListener("input", () => {
  if (draft.cleaned) say(dictate.msg, "The raw text changed, so press Clean up again before saving.", "warn");
  clearCleaned();
  setDraftStatus(dictate.raw.value.trim() ? "Raw" : "Empty");
  updateCounts();
});
dictate.title.addEventListener("input", updateCounts);
dictate.cleaned.addEventListener("input", updateCounts);

// 2.0 Clean Up Text: the Clean up button.
dictate.cleanButton.addEventListener("click", () => {
  hide(dictate.msg);
  try {
    const result = Cleanup.clean(dictate.raw.value, Store.dictionary());
    draft.cleaned = { ...result, raw: dictate.raw.value.trim() };
    dictate.cleaned.value = result.text;
    dictate.changes.innerHTML = [
      `<li><b>${plural(result.fillersRemoved, "filler")}</b> removed <span>BR-01</span></li>`,
      `<li><b>${plural(result.repeatsRemoved, "repeated word")}</b> removed <span>FR-03</span></li>`,
      `<li><b>${plural(result.dictionaryFixes, "dictionary fix", "dictionary fixes")}</b> applied <span>D2</span></li>`,
      `<li><b>${plural(result.capitalFixes, "capital or end mark", "capitals and end marks")}</b> fixed <span>BR-05</span></li>`,
    ].join("");
    dictate.cleanedBox.hidden = false;
    setDraftStatus("Cleaned");
    updateCounts();
    if (!result.text) say(dictate.msg, "Nothing is left after removing fillers. Dictate or type the note again.", "warn");
    dictate.cleaned.focus();
  } catch (error) {
    sayError(dictate.msg, error);
  }
});

// 3.0 Save Note: the Save note button.
dictate.saveButton.addEventListener("click", () => {
  hide(dictate.msg);
  try {
    if (!draft.cleaned) throw new Error("Press Clean up first, then proofread the cleaned text.");

    // 3.1 Validate Note Details (BR-01, BR-02, BR-03, BR-05): title, type and the proofread text.
    const title = dictate.title.value.trim();
    const type = dictate.type.value;
    const text = dictate.cleaned.value.trim();
    if (title.length < 1) throw new RuleError("BR-03", "Give the note a title.");
    if (title.length > Rules.MAX_TITLE) throw new RuleError("BR-03", `The title has ${title.length} characters. Shorten it to ${Rules.MAX_TITLE} or fewer.`);
    if (!Rules.NOTE_TYPES.includes(type)) throw new RuleError("BR-03", "Choose a note type: Lecture notes, Assignment draft, or Email or message.");
    const words = countWords(text);
    if (words < 1) throw new RuleError("BR-02", "The cleaned text is empty. A note needs at least 1 word.");
    if (words > Rules.MAX_WORDS) throw new RuleError("BR-02", `The cleaned text has ${words.toLocaleString()} words. Shorten it to ${Rules.MAX_WORDS.toLocaleString()} or fewer.`);
    const filler = Cleanup.findFiller(text);
    if (filler) throw new RuleError("BR-01", `The proofread text still has the filler “${filler}”. Remove it, or press Clean up again.`);
    const capitalProblem = Cleanup.findCapitalProblem(text);
    if (capitalProblem) throw new RuleError("BR-05", capitalProblem);

    // 3.2 Build Note Record, using the cleaned draft (from 2.0) and the transcript details (from 1.0).
    const note = {
      id: Store.newId(),
      title,
      type,
      source: draft.spokenWords > 0 ? "voice" : "typed",
      rawText: draft.cleaned.raw,
      cleanText: text,
      words,
      spokenWords: draft.spokenWords,
      fillersRemoved: draft.cleaned.fillersRemoved + draft.cleaned.repeatsRemoved,
      dictionaryFixes: draft.cleaned.dictionaryFixes,
      micSeconds: Math.round(draft.micSeconds),
      createdAt: new Date().toISOString(),
    };

    // 3.3 Store Note: write to D1 freeflow-notes, newest first.
    Store.saveNotes([note, ...Store.notes()]);
    resetDictate();
    setDraftStatus("Saved");
    say(dictate.msg, `Saved “${title}” (${plural(words, "word")}). It is now on the Notes screen.`);
  } catch (error) {
    sayError(dictate.msg, error);
  }
});

function resetDictate() {
  if (draft.listening) Speech.stop();
  draft.session++; // ignore anything the old microphone session still sends
  clearInterval(draft.tick);
  Object.assign(draft, { base: "", spokenWords: 0, micSeconds: 0, cleaned: null, listening: false });
  dictate.title.value = "";
  dictate.type.value = "";
  dictate.raw.value = "";
  dictate.cleaned.value = "";
  dictate.cleanedBox.hidden = true;
  dictate.timer.textContent = "0:00";
  setPill(Speech.supported ? "ready" : "off");
  setDraftStatus("Empty");
  updateCounts();
}
dictate.clearButton.addEventListener("click", () => { resetDictate(); hide(dictate.msg); });

// =====================================================================
// Notes screen: 4.0 Find, Export and Delete Notes
// =====================================================================
const MAX_SEARCH = 100; // FR-05: search text up to 100 characters
const notesUi = { search: $("#search"), filter: $("#type-filter"), list: $("#note-list"), count: $("#note-count"), msg: $("#notes-msg") };

render.notes = () => {
  // Validate the search input: trimmed, at most 100 characters, and a known type.
  const query = notesUi.search.value.trim().toLowerCase().slice(0, MAX_SEARCH);
  const type = Rules.NOTE_TYPES.includes(notesUi.filter.value) ? notesUi.filter.value : "";
  const all = Store.notes();
  const hits = all.filter((n) =>
    (!type || n.type === type) && (!query || `${n.title} ${n.cleanText}`.toLowerCase().includes(query)));

  notesUi.count.textContent = `Showing ${hits.length} of ${plural(all.length, "note")}`;
  notesUi.list.innerHTML = hits.length ? hits.map((n) => `
    <li class="note">
      <div class="note-head">
        <h3>${escapeHtml(n.title)}</h3>
        <span class="tag">${escapeHtml(n.type)}</span>
        <span class="tag quiet">${n.source === "voice" ? "Spoken" : "Typed"}</span>
      </div>
      <p class="meta">${formatDate(n.createdAt)} · ${plural(n.words, "word")} · ${plural(n.fillersRemoved, "filler or repeat", "fillers and repeats")} removed</p>
      <p class="note-text">${escapeHtml(n.cleanText)}</p>
      <div class="actions">
        <button type="button" data-action="copy" data-id="${n.id}">Copy text</button>
        <button type="button" data-action="download" data-id="${n.id}">Download .txt</button>
        <button type="button" class="danger" data-action="delete" data-id="${n.id}">Delete</button>
      </div>
    </li>`).join("")
    : `<li class="empty">${all.length ? "No notes match that search. Try another word or type." : "No notes yet. Dictate one on the Dictate screen."}</li>`;
};
notesUi.search.addEventListener("input", () => render.notes());
notesUi.filter.addEventListener("change", () => render.notes());

async function copyText(text) {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    const area = Object.assign(document.createElement("textarea"), { value: text });
    document.body.append(area);
    area.select();
    const copied = document.execCommand("copy");
    area.remove();
    return copied;
  }
}

notesUi.list.addEventListener("click", async (event) => {
  const button = event.target.closest("button[data-action]");
  if (!button) return;
  const note = Store.notes().find((n) => n.id === button.dataset.id);
  if (!note) { say(notesUi.msg, "That note no longer exists. The list has been refreshed.", "warn"); render.notes(); return; }

  if (button.dataset.action === "copy") {
    if (await copyText(note.cleanText)) say(notesUi.msg, `Copied “${note.title}”. Paste it into Canvas, Word or your email.`);
    else say(notesUi.msg, "This browser blocked copying. Download the note instead, or select its text and copy it by hand.", "error");
  }

  if (button.dataset.action === "download") {
    const body = `${note.title}\n${note.type} · ${formatDate(note.createdAt)}\n\n${note.cleanText}\n`;
    const link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([body], { type: "text/plain" }));
    link.download = `${note.title.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "") || "note"}.txt`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
    say(notesUi.msg, `Downloaded “${note.title}” as ${link.download}.`);
  }

  if (button.dataset.action === "delete") {
    if (!confirm(`Delete “${note.title}”? This cannot be undone.`)) return;
    Store.saveNotes(Store.notes().filter((n) => n.id !== note.id));
    render.notes();
    say(notesUi.msg, `Deleted “${note.title}”.`);
  }
});

// =====================================================================
// Dictionary screen: 7.0 Manage Dictionary (BR-01, BR-04)
// =====================================================================
const dict = { form: $("#dict-form"), spoken: $("#dict-spoken"), written: $("#dict-written"), save: $("#dict-save"),
  cancel: $("#dict-cancel"), list: $("#dict-list"), msg: $("#dict-msg") };
let editingId = null;
const normalize = (s) => s.trim().replace(/\s+/g, " ");

render.dictionary = () => {
  const entries = Store.dictionary().sort((a, b) => a.spoken.localeCompare(b.spoken));
  dict.list.innerHTML = entries.length ? entries.map((e) => `
    <tr>
      <td>${escapeHtml(e.spoken)}</td>
      <td><b>${escapeHtml(e.written)}</b></td>
      <td class="row-actions">
        <button type="button" data-action="edit" data-id="${e.id}">Edit</button>
        <button type="button" class="danger" data-action="delete" data-id="${e.id}">Delete</button>
      </td>
    </tr>`).join("")
    : `<tr><td colspan="3" class="empty">No word fixes yet. Add one above.</td></tr>`;
};

function endEdit() {
  editingId = null;
  dict.form.reset();
  dict.save.textContent = "Add word fix";
  dict.cancel.hidden = true;
}

dict.form.addEventListener("submit", (event) => {
  event.preventDefault();
  hide(dict.msg);
  try {
    const spoken = normalize(dict.spoken.value);
    const written = normalize(dict.written.value);
    if (!spoken || !written) throw new Error("Fill in both boxes: what you say, and how it should be written.");
    if (spoken.length > Rules.MAX_ENTRY || written.length > Rules.MAX_ENTRY) {
      throw new RuleError("BR-04", `Each box can hold at most ${Rules.MAX_ENTRY} characters. A word fix is for a short term, not a sentence.`);
    }
    for (const word of `${spoken} ${written}`.split(" ")) {
      if (Cleanup.isFiller(word, true)) throw new RuleError("BR-01", `“${word}” is a filler sound, and fillers are always removed, so it cannot be part of a word fix.`);
    }
    const entries = Store.dictionary();
    const clash = entries.find((e) => e.id !== editingId && normalize(e.spoken).toLowerCase() === spoken.toLowerCase());
    if (clash) throw new RuleError("BR-04", `“${clash.spoken}” is already in your dictionary as “${clash.written}”. Edit that entry instead of adding it again.`);

    if (editingId) {
      Object.assign(entries.find((e) => e.id === editingId), { spoken, written });
      say(dict.msg, `Updated: saying “${spoken}” now writes “${written}”.`);
    } else {
      entries.push({ id: Store.newId(), spoken, written });
      say(dict.msg, `Added: saying “${spoken}” will write “${written}”.`);
    }
    Store.saveDictionary(entries);
    endEdit();
    render.dictionary();
  } catch (error) {
    sayError(dict.msg, error);
  }
});
dict.cancel.addEventListener("click", () => { endEdit(); hide(dict.msg); });

dict.list.addEventListener("click", (event) => {
  const button = event.target.closest("button[data-action]");
  if (!button) return;
  const entries = Store.dictionary();
  const entry = entries.find((e) => e.id === button.dataset.id);
  if (!entry) return;
  hide(dict.msg);
  if (button.dataset.action === "edit") {
    editingId = entry.id;
    dict.spoken.value = entry.spoken;
    dict.written.value = entry.written;
    dict.save.textContent = "Save changes";
    dict.cancel.hidden = false;
    dict.spoken.focus();
  } else {
    Store.saveDictionary(entries.filter((e) => e.id !== entry.id));
    if (editingId === entry.id) endEdit();
    render.dictionary();
    say(dict.msg, `Deleted the word fix for “${entry.spoken}”.`);
  }
});

// =====================================================================
// Home screen: 5.0 Summarize Usage (reads D1)
// =====================================================================
render.home = () => {
  // Validate the records: skip anything that is not a well-formed note.
  const notes = Store.notes().filter((n) => Number.isFinite(n.words) && Rules.NOTE_TYPES.includes(n.type));
  const words = notes.reduce((sum, n) => sum + n.words, 0);
  const fillers = notes.reduce((sum, n) => sum + (n.fillersRemoved || 0), 0);
  const minutes = notes.reduce((sum, n) => sum + minutesSaved(n), 0); // BR-06
  const spoken = notes.filter((n) => n.source === "voice").length;

  $("#stat-notes").textContent = notes.length.toLocaleString();
  $("#stat-words").textContent = words.toLocaleString();
  $("#stat-fillers").textContent = fillers.toLocaleString();
  $("#stat-minutes").textContent = minutes.toFixed(1);
  $("#stat-split").textContent = `${plural(spoken, "spoken note")}, ${plural(notes.length - spoken, "typed note")}`;

  const most = Math.max(1, ...Rules.NOTE_TYPES.map((t) => notes.filter((n) => n.type === t).length));
  $("#by-type").innerHTML = Rules.NOTE_TYPES.map((t) => {
    const count = notes.filter((n) => n.type === t).length;
    return `<li><span class="bar-label">${t}</span><span class="bar"><span style="width:${(count / most) * 100}%"></span></span><b>${count}</b></li>`;
  }).join("");
};

// =====================================================================
// Reset demo data: 6.0 (on every screen)
// =====================================================================
$("#reset-button").addEventListener("click", () => {
  if (!confirm("Replace all notes and dictionary entries with the sample data? Anything you added will be lost.")) return;
  const result = Store.resetDemoData();
  resetDictate();
  endEdit();
  const current = SCREENS.find((s) => !$(`#${s}`).hidden);
  if (render[current]) render[current]();
  say($("#toast"), `Demo data restored: ${plural(result.notes, "sample note")} and ${plural(result.entries, "dictionary entry", "dictionary entries")}.`);
  setTimeout(() => hide($("#toast")), 5000);
});

// ---------- Start ----------
try {
  Store.seedIfNew();
} catch {
  say($("#toast"), "This browser is blocking local storage, so notes cannot be saved here. Allow site data for this page, or try another browser.", "error");
}
resetDictate();
if (!Speech.supported) $("#mic-note").hidden = false;
route();
