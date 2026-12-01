// FreeFlow Web: browser test for every screen, function and business rule.
// How to run: open the FreeFlow Web page, open the browser's developer console,
// paste this whole file and press Enter. It prints "N/N passed" or lists what failed.
// Note: it starts by pressing Reset demo data, so anything you added is replaced.
// It never downloads a file or uses the real microphone: both are simulated.

(async () => {
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const results = [];
  const t = (name, pass, detail = "") => results.push({ name, pass: !!pass, detail: String(detail).slice(0, 160) });
  const q = (s) => document.querySelector(s);
  const qa = (s) => [...document.querySelectorAll(s)];
  const set = (el, v) => { el.value = v; el.dispatchEvent(new Event("input", { bubbles: true })); el.dispatchEvent(new Event("change", { bubbles: true })); };
  const msg = (id) => { const b = document.getElementById(id); return b.hidden ? "" : b.textContent; };
  const go = async (h) => { location.hash = h; await sleep(60); };
  const status = () => q("#draft-steps").dataset.status;
  const realConfirm = window.confirm;
  const realSpeech = { start: Speech.start, stop: Speech.stop, supported: Speech.supported };

  try {
    // ---------- Reset demo data (FR-11, 6.0) ----------
    window.confirm = () => true;
    q("#reset-button").click();
    t("FR-11 Reset demo data restores 5 sample notes and 6 dictionary entries", Store.notes().length === 5 && Store.dictionary().length === 6, `${Store.notes().length} notes, ${Store.dictionary().length} entries`);
    t("FR-11 Reset shows a confirmation message", msg("toast").includes("Demo data restored"), msg("toast"));
    t("Sample dictionary has no everyday words (no excel, no canvas)", !Store.dictionary().some((e) => ["excel", "canvas"].includes(e.spoken)));
    Store.saveDictionary([...Store.dictionary(), { id: "tmp", spoken: "tmp", written: "TMP" }]);
    window.confirm = () => false;
    q("#reset-button").click();
    t("FR-11 Cancelling the reset changes nothing", Store.dictionary().some((e) => e.id === "tmp"));
    window.confirm = () => true;
    q("#reset-button").click();

    // ---------- Navigation, footers, role ----------
    for (const s of ["home", "dictate", "notes", "dictionary", "how"]) {
      await go("#" + s);
      const visible = ["home", "dictate", "notes", "dictionary", "how"].filter((x) => !document.getElementById(x).hidden);
      const footer = q(`#${s} footer.req`);
      t(`Screen "${s}" opens alone and has a requirement footer`, visible.length === 1 && visible[0] === s && footer && /FR-|end page/i.test(footer.textContent), visible.join(","));
    }
    for (const s of ["home", "dictate", "notes", "dictionary"]) t(`The ${s} footer lists FR-11 (Reset is on every screen)`, q(`#${s} footer.req`).textContent.includes("FR-11"));
    await go("#how-bpm");
    t("End-page link (#how-bpm) opens the end page", !q("#how").hidden && q("#home").hidden);
    await go("#nonsense");
    t("Unknown address falls back to Home", !q("#home").hidden);
    t("The only role is shown in the header and explained on Home", q(".role").textContent.includes("only role") && q("#home").textContent.includes("no role selector"));
    t("Prototype label is visible", q(".proto").textContent === "Prototype" && q(".banner").textContent.includes("synthetic"));

    // ---------- 2.0 Clean Up Text: rules on real-world text ----------
    const d = Store.dictionary();
    const clean = (s) => Cleanup.clean(s, d);
    const cases = [
      ["the ER was busy", "The ER was busy."],
      ["a 5 mm screw", "A 5 mm screw."],
      ["to err is human", "To err is human."],
      ["uh-huh I agree", "Uh-huh I agree."],
      ["a 5 Ah battery", "A 5 Ah battery."],
      ["Er, I think so", "I think so."],
      ["use it, i.e. the model", "Use it, i.e. the model."],
      ["the meeting is at 5 p.m.", "The meeting is at 5 p.m."],
      ["we left uh. then we ate", "We left. Then we ate."],
      ["\"hello there\" she said", "\"Hello there\" she said."],
      ["Hi Professor,\nI wanted to ask about the exam\n\nThanks,\nJordan", "Hi Professor, I wanted to ask about the exam.\n\nThanks, Jordan."],
    ];
    for (const [input, expected] of cases) t(`Cleanup: ${JSON.stringify(input)}`, clean(input).text === expected, JSON.stringify(clean(input).text));
    t("Dictionary fixes count only real changes (\"Thursday\" already right = 0)", clean("Post it by Thursday").dictionaryFixes === 0 && clean("post it by thursday").dictionaryFixes === 1);
    t("\"no no no\" counts 2 repeated words removed", clean("no no no").repeatsRemoved === 2);

    // ---------- Dictate: 2.0 with the UI ----------
    await go("#dictate");
    q("#clear-button").click();
    t("FR-12 Draft status starts Empty", status() === "Empty");
    q("#clean-button").click();
    t("BR-02 Clean up with no text is refused and cites BR-02 (FR-10)", msg("dictate-msg").includes("BR-02"), msg("dictate-msg"));
    set(q("#raw-text"), Array(2001).fill("word").join(" "));
    t("FR-12 Typing moves the draft to Raw", status() === "Raw");
    q("#clean-button").click();
    t("BR-02 A 2,001-word transcript is refused and cites BR-02", msg("dictate-msg").includes("BR-02") && msg("dictate-msg").includes("2,001"), msg("dictate-msg"));

    const tokens = ["um", "so", "the", "the", "cap", "m", "i", "think", "wack", "uh"];
    const big = Array.from({ length: 2000 }, (_, i) => tokens[i % tokens.length] + ((i + 1) % 12 === 0 ? "\n" : " ")).join("");
    const t0 = performance.now();
    Cleanup.clean(big, Store.dictionary());
    const ms = performance.now() - t0;
    window.__cleanMs = ms;
    t("NFR-01 Cleaning a 2,000-word transcript takes under 1 second", countWords(big) === 2000 && ms < 1000, `${ms.toFixed(1)} ms`);

    set(q("#raw-text"), "um so i think the the cap m is is useful\nuh it uses beta, and the market risk premium\nwe meet on thursday right?");
    q("#clean-button").click();
    const cleaned = q("#clean-text").value;
    t("FR-03 Cleanup applies dictionary, removes fillers and repeats, fixes capitals and punctuation", cleaned === "So I think the CAPM is useful. It uses beta, and the market risk premium. We meet on Thursday right?", cleaned);
    const changes = q("#changes").textContent;
    t("FR-03 Each kind of change is counted (2 fillers, 2 repeats, 2 dictionary fixes, 5 capitals and end marks)", changes.includes("2 fillers") && changes.includes("2 repeated words") && changes.includes("2 dictionary fixes") && changes.includes("5 capitals and end marks"), changes);
    t("FR-12 Clean up moves the draft to Cleaned", status() === "Cleaned");

    // ---------- Dictate: 3.0 Save Note checks ----------
    set(q("#note-title"), ""); set(q("#note-type"), "");
    q("#save-button").click();
    t("BR-03 Saving with no title is refused and cites BR-03", msg("dictate-msg").includes("BR-03"), msg("dictate-msg"));
    set(q("#note-title"), "x".repeat(61));
    q("#save-button").click();
    t("BR-03 A 61-character title is refused and cites BR-03", msg("dictate-msg").includes("BR-03") && msg("dictate-msg").includes("61"), msg("dictate-msg"));
    set(q("#note-title"), "Finance test note");
    q("#save-button").click();
    t("BR-03 Saving with no type is refused and cites BR-03", msg("dictate-msg").includes("BR-03") && msg("dictate-msg").includes("type"), msg("dictate-msg"));
    set(q("#note-type"), "Assignment draft");
    set(q("#clean-text"), "   ");
    q("#save-button").click();
    t("BR-02 Saving an empty cleaned text is refused and cites BR-02", msg("dictate-msg").includes("BR-02"), msg("dictate-msg"));
    set(q("#clean-text"), cleaned + " um, edited by hand.");
    q("#save-button").click();
    t("BR-01 Proofreading cannot bring back a filler: Save cites BR-01", msg("dictate-msg").includes("BR-01") && msg("dictate-msg").includes("um"), msg("dictate-msg"));
    set(q("#clean-text"), cleaned + " edited by hand.");
    q("#save-button").click();
    t("BR-05 A sentence starting in lowercase is refused and cites BR-05", msg("dictate-msg").includes("BR-05") && msg("dictate-msg").includes("lowercase"), msg("dictate-msg"));
    set(q("#clean-text"), cleaned + " Edited by hand");
    q("#save-button").click();
    t("BR-05 A note without a final end mark is refused and cites BR-05", msg("dictate-msg").includes("BR-05") && msg("dictate-msg").includes("end mark"), msg("dictate-msg"));
    set(q("#clean-text"), cleaned + " Edited by hand.");
    const before = Store.notes().length;
    q("#save-button").click();
    const saved = Store.notes()[0];
    t("FR-04 The note is saved with title, type, source, word count and date", Store.notes().length === before + 1 && saved.title === "Finance test note" && saved.type === "Assignment draft" && saved.source === "typed" && saved.spokenWords === 0 && saved.words === countWords(cleaned + " Edited by hand.") && !isNaN(Date.parse(saved.createdAt)), JSON.stringify(saved).slice(0, 150));
    t("FR-04 Proofreading edits are kept in the saved note", saved.cleanText.endsWith("Edited by hand."));
    t("FR-04 A save confirmation is shown", msg("dictate-msg").includes("Saved"), msg("dictate-msg"));
    t("FR-12 Saving moves the draft to Saved, and the form clears", status() === "Saved" && q("#note-title").value === "" && q("#raw-text").value === "" && q("#cleaned").hidden);

    set(q("#raw-text"), "um hello there");
    q("#clean-button").click();
    set(q("#raw-text"), "um hello there friend");
    t("FR-12 Editing the raw text after cleaning goes back to Raw and hides the old cleaned text", status() === "Raw" && q("#cleaned").hidden && msg("dictate-msg").includes("Clean up again"), msg("dictate-msg"));
    set(q("#note-title"), "No clean"); set(q("#note-type"), "Lecture notes");
    q("#save-button").click();
    t("Saving before Clean up is refused", msg("dictate-msg").includes("Press Clean up first"), msg("dictate-msg"));
    set(q("#raw-text"), "um uh hmm");
    q("#clean-button").click();
    t("A transcript of only fillers cleans to nothing, with a warning", q("#clean-text").value === "" && msg("dictate-msg").includes("Nothing is left"), msg("dictate-msg"));
    q("#save-button").click();
    t("BR-02 ... and it cannot be saved", msg("dictate-msg").includes("BR-02"), msg("dictate-msg"));
    q("#clear-button").click();
    t("FR-02 Clear empties the draft", status() === "Empty" && q("#raw-text").value === "" && q("#note-title").value === "");

    // ---------- Dictate: 1.0 Capture Speech (simulated speech service) ----------
    const src = await (await fetch("js/speech.js", { cache: "no-store" })).text();
    const build = (win) => new Function("window", src + "\nreturn Speech;")(win);
    const result = (text, isFinal) => Object.assign([{ transcript: text }], { isFinal });
    // Chrome-like: phrases arrive while listening; stop() delivers one last phrase, then ends.
    const makeRecognition = (phrases, last = "") => class {
      start() {
        this.sent = [];
        phrases.forEach((p, i) => setTimeout(() => {
          this.sent.push(result(p, true));
          this.onresult({ resultIndex: this.sent.length - 1, results: [...this.sent] });
        }, 20 + i * 30));
      }
      stop() {
        setTimeout(() => {
          if (last) { this.sent.push(result(last, true)); this.onresult({ resultIndex: this.sent.length - 1, results: [...this.sent] }); }
          this.onend();
        }, 15);
      }
    };

    Object.assign(Speech, build({ webkitSpeechRecognition: makeRecognition(["um so the the wack is lowest", "uh that is the answer"]) }));
    set(q("#note-title"), "Spoken test"); set(q("#note-type"), "Lecture notes");
    q("#mic-button").click();
    await sleep(10);
    t("FR-01 Microphone status moves from Ready to Listening", q("#pill").dataset.state === "listening" && q("#pill-status").textContent.startsWith("Listening") && q("#mic-label").textContent === "Stop");
    t("While listening, the raw box is read-only and Clean up, Clear and Save are disabled", q("#raw-text").readOnly && q("#clean-button").disabled && q("#clear-button").disabled && q("#save-button").disabled);
    await sleep(120);
    t("FR-01 Speech appears as a raw transcript, one line per pause", q("#raw-text").value === "um so the the wack is lowest\nuh that is the answer", JSON.stringify(q("#raw-text").value));
    q("#mic-button").click();
    await sleep(60);
    t("FR-01 Microphone status moves to Stopped and the box is editable again", q("#pill").dataset.state === "stopped" && !q("#raw-text").readOnly && !q("#clean-button").disabled);
    q("#clean-button").click();
    t("Spoken text cleans correctly", q("#clean-text").value === "So the WACC is lowest. That is the answer.", q("#clean-text").value);
    q("#save-button").click();
    const spoken = Store.notes()[0];
    t("A spoken note records source voice, 12 spoken words and the mic time", spoken.title === "Spoken test" && spoken.source === "voice" && spoken.spokenWords === 12 && Number.isFinite(spoken.micSeconds), JSON.stringify({ source: spoken.source, spokenWords: spoken.spokenWords, micSeconds: spoken.micSeconds }));

    Object.assign(Speech, build({ webkitSpeechRecognition: makeRecognition(["hello"]) }));
    q("#mic-button").click();
    await sleep(60);
    q("#mic-button").click();
    await sleep(60);
    set(q("#raw-text"), q("#raw-text").value + "\n" + Array.from({ length: 1800 }, (_, i) => "w" + i).join(" "));
    set(q("#note-title"), "One spoken word"); set(q("#note-type"), "Assignment draft");
    q("#clean-button").click();
    q("#save-button").click();
    const mixed = Store.notes()[0];
    t("BR-06 One spoken word plus 1,800 pasted words earns almost no minutes saved", mixed.title === "One spoken word" && mixed.spokenWords === 1 && minutesSaved(mixed) < 0.05, `${mixed.spokenWords} spoken, ${minutesSaved(mixed).toFixed(2)} min`);

    Object.assign(Speech, build({ webkitSpeechRecognition: makeRecognition(["first part"], "late words") }));
    q("#mic-button").click();
    await sleep(60);
    q("#reset-button").click();
    await sleep(80);
    t("Reset while listening: late speech does not leak into the new draft", q("#raw-text").value === "" && draft.spokenWords === 0 && draft.micSeconds === 0 && status() === "Empty" && q("#pill").dataset.state === "ready", JSON.stringify({ raw: q("#raw-text").value, words: draft.spokenWords }));
    await go("#dictate");

    Object.assign(Speech, build({ webkitSpeechRecognition: makeRecognition([]) }));
    q("#mic-button").click();
    await sleep(30);
    q("#mic-button").click();
    await sleep(40);
    t("Start then Stop with no speech says no speech was heard", msg("dictate-msg").includes("No speech was heard"), msg("dictate-msg"));

    class BlockedRecognition { start() { setTimeout(() => { this.onerror({ error: "not-allowed" }); this.onend(); }, 20); } stop() {} }
    Object.assign(Speech, build({ webkitSpeechRecognition: BlockedRecognition }));
    const micBefore = draft.micSeconds;
    q("#mic-button").click();
    await sleep(60);
    t("FR-02 A blocked mic shows 'Mic unavailable' and says to type instead", q("#pill").dataset.state === "off" && q("#pill-status").textContent === "Mic unavailable" && msg("dictate-msg").includes("blocked") && !q("#raw-text").readOnly, msg("dictate-msg"));
    t("Mic time is still counted after a speech error", draft.micSeconds > micBefore, draft.micSeconds);
    Object.assign(Speech, build({}));
    q("#mic-button").click();
    await sleep(20);
    t("FR-02 A browser without speech recognition says to type instead", msg("dictate-msg").includes("no built-in speech recognition"), msg("dictate-msg"));
    set(q("#raw-text"), "typed after the mic failed");
    q("#clean-button").click();
    t("FR-02 Typing still works after the mic fails", q("#clean-text").value === "Typed after the mic failed.", q("#clean-text").value);
    Object.assign(Speech, realSpeech);
    q("#clear-button").click();

    // ---------- Notes: 4.0 Find, Export and Delete Notes ----------
    await go("#notes");
    const shown = () => qa("#note-list .note").length;
    t("The Notes screen lists every saved note", shown() === Store.notes().length, `${shown()} of ${Store.notes().length}`);
    set(q("#search"), "wacc");
    const withWacc = Store.notes().filter((n) => `${n.title} ${n.cleanText}`.toLowerCase().includes("wacc")).length;
    t("FR-05 Searching 'wacc' finds every note that mentions WACC, and only those", withWacc >= 1 && shown() === withWacc && shown() < Store.notes().length, `${shown()} of ${withWacc}`);
    set(q("#search"), "");
    set(q("#type-filter"), "Lecture notes");
    t("FR-05 Filtering by type shows only that type", shown() === Store.notes().filter((n) => n.type === "Lecture notes").length && qa("#note-list .tag:not(.quiet)").every((x) => x.textContent === "Lecture notes"));
    set(q("#search"), "ebitda");
    t("FR-05 Search and filter work together", shown() === 1, shown());
    set(q("#search"), "zzzz");
    t("FR-05 No match shows a helpful message", q("#note-list").textContent.includes("No notes match"));
    set(q("#search"), ""); set(q("#type-filter"), "");
    t("Note count text is right", q("#note-count").textContent === `Showing ${Store.notes().length} of ${Store.notes().length} notes`, q("#note-count").textContent);

    // Browsers only let a page write to the clipboard after a real click, so simulate a browser that allows it.
    const realWrite = navigator.clipboard && navigator.clipboard.writeText;
    const realExec = document.execCommand;
    let copied = null;
    if (navigator.clipboard) navigator.clipboard.writeText = (text) => { copied = text; return Promise.resolve(); };
    q('[data-action="copy"]').click();
    await sleep(100);
    t("FR-06 Copy puts the note's cleaned text on the clipboard and confirms it", copied === Store.notes()[0].cleanText && msg("notes-msg").includes("Copied"), msg("notes-msg"));
    if (navigator.clipboard) navigator.clipboard.writeText = () => Promise.reject(new Error("blocked"));
    document.execCommand = () => false;
    q('[data-action="copy"]').click();
    await sleep(100);
    if (navigator.clipboard) navigator.clipboard.writeText = realWrite;
    document.execCommand = realExec;
    t("FR-06 A blocked copy says so instead of claiming success", msg("notes-msg").includes("blocked copying"), msg("notes-msg"));

    let download = null;
    const realClick = HTMLAnchorElement.prototype.click;
    HTMLAnchorElement.prototype.click = function () { download = { name: this.download, href: this.href }; };
    q('[data-action="download"]').click();
    HTMLAnchorElement.prototype.click = realClick;
    const fileText = download ? await (await fetch(download.href)).text() : "";
    const top = Store.notes()[0];
    t("FR-06 Download builds a .txt file with the title and cleaned text", download && download.name.endsWith(".txt") && fileText.startsWith(top.title) && fileText.includes(top.cleanText), download && download.name);

    const n0 = Store.notes().length;
    window.confirm = () => false;
    q('[data-action="delete"]').click();
    t("FR-07 Cancelling a delete keeps the note", Store.notes().length === n0);
    window.confirm = () => true;
    q('[data-action="delete"]').click();
    t("FR-07 Confirming a delete removes the note", Store.notes().length === n0 - 1 && shown() === n0 - 1 && msg("notes-msg").includes("Deleted"), msg("notes-msg"));

    // ---------- Dictionary: 7.0 Manage Dictionary ----------
    await go("#dictionary");
    const submit = () => q("#dict-save").click();
    const rows = () => qa("#dict-list tr");
    t("The dictionary lists every entry, and Cancel is hidden when not editing", rows().length === Store.dictionary().length && getComputedStyle(q("#dict-cancel")).display === "none");
    set(q("#dict-spoken"), ""); set(q("#dict-written"), "");
    submit();
    t("An empty word fix is refused", msg("dict-msg").includes("Fill in both boxes"), msg("dict-msg"));
    set(q("#dict-spoken"), "  E  BIT da "); set(q("#dict-written"), "Ebitda");
    submit();
    t("BR-04 A duplicate phrase (ignoring case and spaces) is refused and cites BR-04", msg("dict-msg").includes("BR-04"), msg("dict-msg"));
    set(q("#dict-spoken"), "x".repeat(41)); set(q("#dict-written"), "X");
    submit();
    t("BR-04 A 41-character phrase is refused and cites BR-04", msg("dict-msg").includes("BR-04") && msg("dict-msg").includes("40"), msg("dict-msg"));
    set(q("#dict-spoken"), "i go to"); set(q("#dict-written"), "um");
    submit();
    t("BR-01 A filler cannot be a word fix (cites BR-01)", msg("dict-msg").includes("BR-01"), msg("dict-msg"));
    set(q("#dict-spoken"), "roe"); set(q("#dict-written"), "ROE");
    submit();
    const roe = Store.dictionary().find((e) => e.spoken === "roe");
    t("FR-08 A new word fix is added", roe && roe.written === "ROE" && rows().some((r) => r.textContent.includes("ROE")), msg("dict-msg"));
    rows().find((r) => r.textContent.includes("ROE")).querySelector('[data-action="edit"]').click();
    t("Edit fills the form and shows Cancel", q("#dict-spoken").value === "roe" && q("#dict-save").textContent === "Save changes" && getComputedStyle(q("#dict-cancel")).display !== "none");
    set(q("#dict-written"), "return on equity (ROE)");
    submit();
    t("FR-08 Editing changes the entry without adding one", Store.dictionary().find((e) => e.id === roe.id).written === "return on equity (ROE)" && Store.dictionary().filter((e) => e.spoken === "roe").length === 1);
    rows().find((r) => r.textContent.includes("ROE")).querySelector('[data-action="edit"]').click();
    set(q("#dict-spoken"), "WACK");
    submit();
    t("BR-04 Editing a phrase into a duplicate is refused", msg("dict-msg").includes("BR-04"), msg("dict-msg"));
    q("#dict-cancel").click();
    await go("#dictate");
    set(q("#raw-text"), "our roe went up");
    q("#clean-button").click();
    t("A new word fix is used by Clean up", q("#clean-text").value === "Our return on equity (ROE) went up.", q("#clean-text").value);
    q("#clear-button").click();
    await go("#dictionary");
    rows().find((r) => r.textContent.includes("ROE")).querySelector('[data-action="delete"]').click();
    t("FR-08 Deleting a word fix removes it", !Store.dictionary().some((e) => e.spoken === "roe") && msg("dict-msg").includes("Deleted"), msg("dict-msg"));

    // ---------- Home: 5.0 Summarize Usage ----------
    await go("#home");
    const notes = Store.notes();
    const words = notes.reduce((s, n) => s + n.words, 0);
    const fillers = notes.reduce((s, n) => s + n.fillersRemoved, 0);
    const minutes = notes.reduce((s, n) => s + minutesSaved(n), 0);
    t("FR-09 Summary totals match the saved notes", q("#stat-notes").textContent === String(notes.length) && q("#stat-words").textContent === words.toLocaleString() && q("#stat-fillers").textContent === String(fillers) && q("#stat-minutes").textContent === minutes.toFixed(1), `${notes.length} notes, ${words} words, ${fillers} fillers, ${minutes.toFixed(1)} min`);
    const lecture = notes.filter((n) => n.type === "Lecture notes").length;
    t("FR-09 Notes by type and spoken/typed counts are shown", qa("#by-type li")[0].textContent.endsWith(String(lecture)) && q("#stat-split").textContent.includes("spoken"));
    t("BR-06 Worked examples: typed = 0; 450 spoken words with 2 mic minutes = 8; never below 0",
      minutesSaved({ source: "typed", words: 450, spokenWords: 0, micSeconds: 0 }) === 0 &&
      Math.abs(minutesSaved({ source: "voice", words: 450, spokenWords: 450, micSeconds: 120 }) - 8) < 1e-9 &&
      minutesSaved({ source: "voice", words: 10, spokenWords: 10, micSeconds: 600 }) === 0);

    // ---------- Safety: text is shown as text ----------
    Store.saveNotes([{ id: "x", title: "<img src=x onerror=window.__xss=1>", type: "Lecture notes", source: "typed", rawText: "a", cleanText: "<b>bold?</b>", words: 1, spokenWords: 0, fillersRemoved: 0, dictionaryFixes: 0, micSeconds: 0, createdAt: new Date().toISOString() }, ...Store.notes()]);
    await go("#notes");
    await sleep(50);
    t("Note titles and text are shown as plain text, never run as code", !window.__xss && q("#note-list h3").textContent.startsWith("<img") && !q("#note-list b"));
    Store.saveNotes(Store.notes().filter((n) => n.id !== "x"));

    // ---------- End page ----------
    await go("#how");
    await sleep(300);
    const imgs = qa("#how img");
    t("The end page shows all 5 diagrams", imgs.length === 5 && imgs.every((i) => i.complete && i.naturalWidth > 0), imgs.map((i) => i.naturalWidth).join(","));
    const how = q("#how").textContent;
    const ids = ["FR-01", "FR-12", "NFR-01", "NFR-05", "BR-01", "BR-06", "C-01", "C-05"];
    t("The end page lists target user, persona, value model and every requirement ID", ids.every((id) => how.includes(id)) && how.includes("free service") && how.includes("Persona"));
    const ruleRows = qa("#how table.rules tbody tr");
    t("Every business rule on the end page is a 'shall' statement with a reason", ruleRows.length === 6 && ruleRows.every((r) => r.cells[1].textContent.includes("shall") && r.cells[2].textContent.trim().length > 20));
    t("Every constraint on the end page is a 'shall' statement", qa("#how tr").filter((r) => /^C-0\d/.test(r.cells[0]?.textContent || "")).every((r) => r.cells[1].textContent.includes("shall")));
  } catch (e) {
    t("Test script crashed", false, e.stack || e.message);
  } finally {
    window.confirm = realConfirm;
    Object.assign(Speech, realSpeech);
  }
  window.__results = results;
  const failed = results.filter((r) => !r.pass);
  return `${results.length - failed.length}/${results.length} passed` + (failed.length ? "\nFAILED:\n" + failed.map((f) => `- ${f.name} :: ${f.detail}`).join("\n") : "");
})().then((summary) => { console.log(summary); return summary; });
