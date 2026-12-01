// FreeFlow Web — the screens, plus DFD processes 3.0 Save Note, 4.0 Review Notes and
// 6.0 Manage Dictionary. Process 1.0 is in speech.js, 2.0 in cleanup.js, 5.0 in storage.js.

const $ = (selector) => document.querySelector(selector);
const escapeHtml = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const formatDate = (iso) => new Date(iso).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric" });
const plural = (n, word, many = word + "s") => `${n.toLocaleString()} ${n === 1 ? word : many}`;

// ---------- Status messages (FR-07: a broken rule always names its ID) ----------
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

// ---------- Navigation between the five screens ----------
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
const ui = {
  title: $("#note-title"), titleCount: $("#title-count"), type: $("#note-type"),
  raw: $("#raw-text"), rawCount: $("#raw-count"), mic: $("#mic-button"), micLabel: $("#mic-label"),
  pill: $("#pill"), pillStatus: $("#pill-status"),
  cleanButton: $("#clean-button"), clearButton: $("#clear-button"), saveButton: $("#save-button"),
  cleanedBox: $("#cleaned"), cleaned: $("#clean-text"), cleanedCount: $("#clean-count"),
  changes: $("#changes"), msg: $("#dictate-msg"),
};
let listening = false;
let cleanResult = null; // the last Clean up result; Save needs it

function updateCounts() {
  ui.titleCount.textContent = `${ui.title.value.trim().length}/${Rules.MAX_TITLE}`;
  ui.rawCount.textContent = plural(countWords(ui.raw.value), "word");
  ui.cleanedCount.textContent = plural(countWords(ui.cleaned.value), "word");
}

// Microphone status (FR-01): Ready -> Listening -> Stopped, or Mic unavailable.
function setMic(state) {
  listening = state === "listening";
  ui.pill.dataset.state = state;
  ui.pillStatus.textContent = { ready: "Ready", listening: "Listening…", stopped: "Stopped", off: "Mic unavailable" }[state];
  ui.micLabel.textContent = listening ? "Stop" : "Start dictating";
  ui.mic.setAttribute("aria-pressed", listening);
  ui.raw.readOnly = listening;
  for (const button of [ui.cleanButton, ui.clearButton, ui.saveButton]) button.disabled = listening;
}

function forgetCleanResult() {
  cleanResult = null;
  ui.cleanedBox.hidden = true;
}

// 1.0 Capture Speech: the microphone button.
ui.mic.addEventListener("click", () => {
  if (listening) { Speech.stop(); return; }
  hide(ui.msg);
  const before = ui.raw.value.trim();
  Speech.start({
    onListening() { setMic("listening"); },
    onText(phrases, unfinished) {
      ui.raw.value = [before, ...phrases, unfinished].filter(Boolean).join("\n");
      ui.raw.scrollTop = ui.raw.scrollHeight;
      forgetCleanResult();
      updateCounts();
    },
    onStopped(heardSomething) {
      setMic("stopped");
      if (!heardSomething) say(ui.msg, "No speech was heard. Check the microphone and try again, or type your text in the box.", "warn");
    },
    onError(message) {
      setMic("off");
      say(ui.msg, message, "warn");
      ui.raw.focus();
    },
  });
});

ui.raw.addEventListener("input", () => {
  if (cleanResult) say(ui.msg, "The raw text changed, so press Clean up again before saving.", "warn");
  forgetCleanResult();
  updateCounts();
});
ui.title.addEventListener("input", updateCounts);
ui.cleaned.addEventListener("input", updateCounts);

// 2.0 Clean Up Text: the Clean up button.
ui.cleanButton.addEventListener("click", () => {
  hide(ui.msg);
  try {
    cleanResult = Cleanup.clean(ui.raw.value, Store.dictionary());
    ui.cleaned.value = cleanResult.text;
    ui.changes.innerHTML = [
      `<li><b>${plural(cleanResult.fillersRemoved, "filler")}</b> removed <span>BR-01</span></li>`,
      `<li><b>${plural(cleanResult.dictionaryFixes, "dictionary fix", "dictionary fixes")}</b> applied</li>`,
      `<li><b>${plural(cleanResult.capitalFixes, "capital or period", "capitals and periods")}</b> added</li>`,
    ].join("");
    ui.cleanedBox.hidden = false;
    updateCounts();
    if (!cleanResult.text) say(ui.msg, "Nothing is left after removing fillers. Dictate or type the note again.", "warn");
    ui.cleaned.focus();
  } catch (error) {
    sayError(ui.msg, error);
  }
});

// 3.0 Save Note: the Save note button.
ui.saveButton.addEventListener("click", () => {
  hide(ui.msg);
  try {
    if (!cleanResult) throw new Error("Press Clean up first, then proofread the cleaned text.");

    // 3.1 Validate Note (BR-01, BR-02, BR-03): the title, the type and the proofread text.
    const title = ui.title.value.trim();
    const type = ui.type.value;
    const text = ui.cleaned.value.trim();
    if (title.length < 1) throw new RuleError("BR-03", "Give the note a title.");
    if (title.length > Rules.MAX_TITLE) throw new RuleError("BR-03", `The title has ${title.length} characters. Shorten it to ${Rules.MAX_TITLE} or fewer.`);
    if (!Rules.NOTE_TYPES.includes(type)) throw new RuleError("BR-03", "Choose a note type: Lecture notes, Assignment draft, or Email or message.");
    const words = countWords(text);
    if (words < 1) throw new RuleError("BR-02", "The cleaned text is empty. A note needs at least 1 word.");
    if (words > Rules.MAX_WORDS) throw new RuleError("BR-02", `The text has ${words.toLocaleString()} words. Shorten it to ${Rules.MAX_WORDS.toLocaleString()} or fewer.`);
    const filler = Cleanup.findFiller(text);
    if (filler) throw new RuleError("BR-01", `The text still has the filler “${filler}”. Remove it, or press Clean up again.`);

    // 3.2 Build Note Record.
    const note = { id: Store.newId(), title, type, cleanText: text, words, fillersRemoved: cleanResult.fillersRemoved, createdAt: new Date().toISOString() };

    // 3.3 Store Note: write it to D1 freeflow-notes, newest first.
    Store.saveNotes([note, ...Store.notes()]);
    clearDraft();
    say(ui.msg, `Saved “${title}” (${plural(words, "word")}). It is now on the Notes screen.`);
  } catch (error) {
    sayError(ui.msg, error);
  }
});

function clearDraft() {
  Speech.cancel();
  forgetCleanResult();
  ui.title.value = "";
  ui.type.value = "";
  ui.raw.value = "";
  ui.cleaned.value = "";
  setMic(Speech.supported ? "ready" : "off");
  updateCounts();
}
ui.clearButton.addEventListener("click", () => { clearDraft(); hide(ui.msg); });

// =====================================================================
// Notes screen and Home summary: 4.0 Review Notes (reads and deletes in D1)
// =====================================================================
const notesUi = { search: $("#search"), filter: $("#type-filter"), list: $("#note-list"), count: $("#note-count"), msg: $("#notes-msg") };

render.notes = () => {
  // Check the search input: trimmed, at most 100 characters, and a known type.
  const query = notesUi.search.value.trim().toLowerCase().slice(0, 100);
  const type = Rules.NOTE_TYPES.includes(notesUi.filter.value) ? notesUi.filter.value : "";
  const all = Store.notes();
  const hits = all.filter((n) => (!type || n.type === type) && (!query || `${n.title} ${n.cleanText}`.toLowerCase().includes(query)));

  notesUi.count.textContent = `Showing ${hits.length} of ${plural(all.length, "note")}`;
  notesUi.list.innerHTML = hits.length ? hits.map((n) => `
    <li class="note">
      <div class="note-head"><h3>${escapeHtml(n.title)}</h3><span class="tag">${escapeHtml(n.type)}</span></div>
      <p class="meta">${formatDate(n.createdAt)} · ${plural(n.words || 0, "word")} · ${plural(n.fillersRemoved || 0, "filler")} removed</p>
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
  if (!note) { render.notes(); return; }

  if (button.dataset.action === "copy") {
    if (await copyText(note.cleanText)) say(notesUi.msg, `Copied “${note.title}”. Paste it into Canvas, Word or your email.`);
    else say(notesUi.msg, "This browser blocked copying. Download the note instead, or select its text and copy it by hand.", "error");
  }
  if (button.dataset.action === "download") {
    const link = document.createElement("a");
    link.href = URL.createObjectURL(new Blob([`${note.title}\n${note.type} · ${formatDate(note.createdAt)}\n\n${note.cleanText}\n`], { type: "text/plain" }));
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

// The summary on Home (FR-06) is part of 4.0 too: it reads D1 and adds things up.
render.home = () => {
  const notes = Store.notes().filter((n) => Number.isFinite(n.words) && Rules.NOTE_TYPES.includes(n.type));
  $("#stat-notes").textContent = notes.length.toLocaleString();
  $("#stat-words").textContent = notes.reduce((sum, n) => sum + n.words, 0).toLocaleString();
  $("#stat-fillers").textContent = notes.reduce((sum, n) => sum + (n.fillersRemoved || 0), 0).toLocaleString();
  const most = Math.max(1, ...Rules.NOTE_TYPES.map((t) => notes.filter((n) => n.type === t).length));
  $("#by-type").innerHTML = Rules.NOTE_TYPES.map((t) => {
    const count = notes.filter((n) => n.type === t).length;
    return `<li><span>${t}</span><span class="bar"><span style="width:${(count / most) * 100}%"></span></span><b>${count}</b></li>`;
  }).join("");
};

// =====================================================================
// Dictionary screen: 6.0 Manage Dictionary (BR-04)
// =====================================================================
const dict = { form: $("#dict-form"), spoken: $("#dict-spoken"), written: $("#dict-written"), save: $("#dict-save"),
  cancel: $("#dict-cancel"), list: $("#dict-list"), msg: $("#dict-msg") };
let editingId = null;
const tidy = (s) => s.trim().replace(/\s+/g, " ");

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
    const spoken = tidy(dict.spoken.value);
    const written = tidy(dict.written.value);
    // BR-04: both parts 1 to 40 characters, and no phrase twice.
    if (!spoken || !written) throw new RuleError("BR-04", "Fill in both boxes: what you say, and how it should be written.");
    if (spoken.length > Rules.MAX_ENTRY || written.length > Rules.MAX_ENTRY) throw new RuleError("BR-04", `Each box can hold at most ${Rules.MAX_ENTRY} characters.`);
    const entries = Store.dictionary();
    const clash = entries.find((e) => e.id !== editingId && tidy(e.spoken).toLowerCase() === spoken.toLowerCase());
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
// Reset demo data: 5.0 (button on every screen)
// =====================================================================
$("#reset-button").addEventListener("click", () => {
  if (!confirm("Replace all notes and dictionary entries with the sample data? Anything you added will be lost.")) return;
  const result = Store.resetDemoData();
  clearDraft();
  endEdit();
  const current = SCREENS.find((s) => !$(`#${s}`).hidden);
  if (render[current]) render[current]();
  say($("#toast"), `Demo data restored: ${plural(result.notes, "sample note")} and ${plural(result.entries, "word fix", "word fixes")}.`);
  setTimeout(() => hide($("#toast")), 5000);
});

// ---------- Start ----------
try {
  Store.seedIfNew();
} catch {
  say($("#toast"), "This browser is blocking local storage, so notes cannot be saved here. Allow site data for this page, or try another browser.", "error");
}
clearDraft();
if (!Speech.supported) $("#mic-note").hidden = false;
route();
