#!/usr/bin/env python3
"""Draws the FreeFlow Web DFDs and BPM as SVG, then checks the DFD rules from the same data.

Run from anywhere: python3 scripts/build-system-diagrams.py
Writes docs/system/diagrams/*.svg. Exits non-zero if a rule check fails.

Rules checked (from the course handout):
  - every flow is named; no flow runs entity-to-entity, store-to-store or entity-to-store
  - every process has an input and an output (no black holes, no miracles)
  - the context diagram has no data stores
  - Level-0 balances with the context diagram, and each Level-1 with its parent
  - Level-1 numbering continues from the parent (2.1, 3.1)
  - Level-0 has 4 to 8 processes
  - every data store is read and written, and its name matches a localStorage key in storage.js
  - every business rule in rules.js is noted on a Level-0 process
  - a Level-1 explodes the process that enforces the most business rules
Labels being noun phrases, and everything about the BPM, are checked by eye.
"""
import re
import sys
from html import escape
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "docs" / "system" / "diagrams"
STORAGE_JS = ROOT / "docs" / "system" / "js" / "storage.js"
RULES_JS = ROOT / "docs" / "system" / "js" / "rules.js"

INK, ACCENT, TAN, PALE, GREY = "#1f2328", "#5b3fd6", "#efeafd", "#f7f6fb", "#8a8f98"
FONT = "Helvetica, Arial, sans-serif"


def text_lines(x, y, s, size, anchor="middle", weight="normal", fill=INK, halo=False):
    rows = s.split("\n")
    y0 = y - (len(rows) - 1) * (size + 2) / 2
    halo_attr = ' stroke="#fff" stroke-width="4" paint-order="stroke"' if halo else ""
    return "".join(
        f'<text x="{x}" y="{y0 + i * (size + 2):.1f}" font-size="{size}" text-anchor="{anchor}" '
        f'dominant-baseline="middle" font-weight="{weight}" fill="{fill}"{halo_attr}>{escape(row)}</text>'
        for i, row in enumerate(rows)
    )


MARKERS = (
    f'<defs><marker id="head" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="8" markerHeight="8" orient="auto">'
    f'<path d="M0 0 L10 5 L0 10 z" fill="{INK}"/></marker>'
    f'<marker id="tail" viewBox="0 0 10 10" refX="1" refY="5" markerWidth="8" markerHeight="8" orient="auto">'
    f'<path d="M10 0 L0 5 L10 10 z" fill="{INK}"/></marker>'
    f'<marker id="headx" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="8" markerHeight="8" orient="auto">'
    f'<path d="M0 0 L10 5 L0 10 z" fill="{ACCENT}"/></marker></defs>'
)


class Diagram:
    """One DFD. Shapes are drawn as they are added; flows are also kept for the rule checks."""

    def __init__(self, name, title, width, height):
        self.name, self.title, self.w, self.h = name, title, width, height
        self.body, self.labels, self.nodes, self.flows, self.notes, self.store_names = [], [], {}, [], {}, {}

    def entity(self, key, label, x, y, w, h):
        self.nodes[key] = "entity"
        self.body.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" fill="{TAN}" stroke="{ACCENT}" stroke-width="1.5"/>')
        self.body.append(text_lines(x + w / 2, y + h / 2, label, 14, weight="bold"))

    def process(self, key, label, x, y, w, h, note="", ghost=False):
        """A rounded box with the process number on top. ghost=True draws a neighbour from the parent diagram."""
        self.nodes[key] = "ghost" if ghost else "process"
        self.notes[key] = note
        dash = ' stroke-dasharray="6 4"' if ghost else ""
        self.body.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="12" fill="#fff" stroke="{ACCENT}" stroke-width="1.5"{dash}/>')
        self.body.append(f'<line x1="{x}" y1="{y + 24}" x2="{x + w}" y2="{y + 24}" stroke="{ACCENT}" stroke-width="1.2"{dash}/>')
        self.body.append(text_lines(x + w / 2, y + 13, key, 13, weight="bold", fill=ACCENT))
        self.body.append(text_lines(x + w / 2, y + 24 + (h - 24) / 2 - (9 if note else 0), label, 14, weight="bold"))
        if note:
            self.body.append(text_lines(x + w / 2, y + h - 13, note, 12, fill=ACCENT))

    def store(self, key, label, x, y, w, h=45):
        """An open-ended data store: the D-number box, then the name between two lines."""
        self.nodes[key] = "store"
        self.store_names[key] = label
        self.body.append(f'<rect x="{x}" y="{y}" width="46" height="{h}" fill="{TAN}" stroke="{ACCENT}" stroke-width="1.5"/>')
        self.body.append(f'<path d="M{x + 46} {y} H{x + w} M{x + 46} {y + h} H{x + w}" stroke="{ACCENT}" stroke-width="1.5" fill="none"/>')
        self.body.append(text_lines(x + 23, y + h / 2, key, 13, weight="bold", fill=ACCENT))
        self.body.append(text_lines(x + 46 + (w - 46) / 2, y + h / 2, label, 14, weight="bold"))

    def flow(self, src, dst, label, pts, at, both=False, anchor="middle"):
        """pts run from src to dst. both=True is a two-way flow (read and write) between a process and a store."""
        self.flows.append((src, dst, label.replace("\n", " "), both))
        path = "M" + " L".join(f"{x} {y}" for x, y in pts)
        start = ' marker-start="url(#tail)"' if both else ""
        self.body.append(f'<path d="{path}" fill="none" stroke="{INK}" stroke-width="1.3" marker-end="url(#head)"{start}/>')
        self.labels.append(text_lines(at[0], at[1], label, 13, anchor=anchor, halo=True))

    def svg(self):
        return (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.w} {self.h}" width="{self.w}" height="{self.h}" '
            f'role="img" aria-label="{escape(self.title)}" font-family="{FONT}"><title>{escape(self.title)}</title>'
            + MARKERS + f'<rect width="{self.w}" height="{self.h}" fill="#fff"/>'
            + "".join(self.body) + "".join(self.labels) + "</svg>"
        )


# ===== Context diagram: 13 flows cross the boundary =====
ctx = Diagram("context", "Context diagram for FreeFlow Web", 860, 560)
ctx.entity("Student", "Student", 30, 60, 130, 480)
ctx.entity("Speech", "Browser Speech\nService", 480, 10, 200, 56)
ctx.process("0", "FreeFlow Web", 450, 120, 260, 420)
CONTEXT_FLOWS = [
    ("Speech or Typed Text", True), ("Raw Transcript", False), ("Cleaned Text", False), ("Note Details", True),
    ("Status Message", False), ("Note Request", True), ("Notes and Summary", False), ("Note Text", False),
    ("Reset Request", True), ("Dictionary Entry", True), ("Dictionary List", False),
]
for i, (label, inbound) in enumerate(CONTEXT_FLOWS):
    y = 150 + i * 36
    if inbound:
        ctx.flow("Student", "0", label, [(160, y), (450, y)], (305, y - 10))
    else:
        ctx.flow("0", "Student", label, [(450, y), (160, y)], (305, y - 10))
ctx.flow("0", "Speech", "Audio Stream", [(540, 120), (540, 66)], (530, 93), anchor="end")
ctx.flow("Speech", "0", "Recognized Words", [(620, 66), (620, 120)], (630, 93), anchor="start")

# ===== Level-0 DFD: 6 processes, 2 data stores =====
l0 = Diagram("level0", "Level-0 DFD for FreeFlow Web", 1040, 880)
l0.entity("Student", "Student", 30, 50, 120, 796)
l0.entity("Speech", "Browser Speech\nService", 690, 50, 200, 96)
PX, PW, PH = 330, 200, 96
ROWS = {"1.0": 50, "2.0": 190, "3.0": 330, "4.0": 470, "5.0": 610, "6.0": 750}
l0.process("1.0", "Capture Speech", PX, ROWS["1.0"], PW, PH)
l0.process("2.0", "Clean Up Text", PX, ROWS["2.0"], PW, PH, note="BR-01, BR-02")
l0.process("3.0", "Save Note", PX, ROWS["3.0"], PW, PH, note="BR-01, BR-02, BR-03")
l0.process("4.0", "Review Notes", PX, ROWS["4.0"], PW, PH)
l0.process("5.0", "Reset Demo Data", PX, ROWS["5.0"], PW, PH)
l0.process("6.0", "Manage Dictionary", PX, ROWS["6.0"], PW, PH, note="BR-04")
l0.store("D2", "freeflow-dictionary", 680, 215, 250)
l0.store("D1", "freeflow-notes", 680, 455, 230)

# Flows between the Student and each process: (label, into the process?, height inside the box)
STUDENT_SIDE = {
    "1.0": [("Speech or Typed Text", True, 34), ("Raw Transcript", False, 66)],
    "2.0": [("Cleaned Text", False, 34), ("Status Message", False, 66)],
    "3.0": [("Note Details", True, 34), ("Status Message", False, 66)],
    "4.0": [("Note Request", True, 22), ("Notes and Summary", False, 50), ("Note Text", False, 78)],
    "5.0": [("Reset Request", True, 34), ("Status Message", False, 66)],
    "6.0": [("Dictionary Entry", True, 22), ("Dictionary List", False, 50), ("Status Message", False, 78)],
}
for key, items in STUDENT_SIDE.items():
    for label, inbound, dy in items:
        y = ROWS[key] + dy
        if inbound:
            l0.flow("Student", key, label, [(150, y), (PX, y)], (240, y - 10))
        else:
            l0.flow(key, "Student", label, [(PX, y), (150, y)], (240, y - 10))

l0.flow("1.0", "Speech", "Audio Stream", [(530, 80), (690, 80)], (610, 70))
l0.flow("Speech", "1.0", "Recognized Words", [(690, 118), (530, 118)], (610, 108))
l0.flow("1.0", "2.0", "Raw Transcript", [(430, 146), (430, 190)], (440, 168), anchor="start")
l0.flow("2.0", "3.0", "Cleaned Text", [(430, 286), (430, 330)], (440, 308), anchor="start")
l0.flow("D2", "2.0", "Dictionary Entries", [(680, 238), (530, 238)], (605, 228))
l0.flow("3.0", "D1", "Note Record", [(530, 378), (800, 378), (800, 455)], (665, 368))
l0.flow("4.0", "D1", "Note Records", [(530, 478), (680, 478)], (605, 468), both=True)
l0.flow("5.0", "D1", "Sample Notes", [(530, 640), (800, 640), (800, 500)], (665, 630))
l0.flow("5.0", "D2", "Sample Dictionary", [(530, 676), (950, 676), (950, 248), (930, 248)], (700, 666))
l0.flow("6.0", "D2", "Dictionary Entries", [(530, 800), (990, 800), (990, 228), (930, 228)], (700, 790), both=True)

# ===== Level-1: explode 2.0 Clean Up Text =====
l1a = Diagram("level1-2", "Level-1 DFD exploding process 2.0 Clean Up Text", 1240, 460)
l1a.process("1.0", "Capture Speech", 30, 40, 150, 80, ghost=True)
l1a.entity("Student", "Student", 30, 300, 150, 130)
l1a.store("D2", "freeflow-dictionary", 460, 40, 230)
l1a.process("3.0", "Save Note", 1060, 30, 150, 80, ghost=True)
l1a.process("2.1", "Check Length", 230, 180, 170, 100, note="BR-02")
l1a.process("2.2", "Apply\nDictionary", 490, 180, 170, 100)
l1a.process("2.3", "Remove\nFillers", 750, 180, 170, 100, note="BR-01")
l1a.process("2.4", "Fix Capitals\nand Periods", 1010, 180, 170, 100)
l1a.flow("1.0", "2.1", "Raw Transcript", [(180, 80), (315, 80), (315, 180)], (250, 70))
l1a.flow("2.1", "Student", "Status Message", [(315, 280), (315, 330), (180, 330)], (250, 320))
l1a.flow("2.1", "2.2", "Checked\nTranscript", [(400, 230), (490, 230)], (445, 205))
l1a.flow("D2", "2.2", "Dictionary Entries", [(575, 85), (575, 180)], (585, 132), anchor="start")
l1a.flow("2.2", "2.3", "Corrected\nTranscript", [(660, 230), (750, 230)], (705, 205))
l1a.flow("2.3", "2.4", "Transcript\nWithout Fillers", [(920, 230), (1010, 230)], (965, 205))
l1a.flow("2.4", "3.0", "Cleaned Text", [(1135, 180), (1135, 110)], (1145, 145), anchor="start")
l1a.flow("2.4", "Student", "Cleaned Text", [(1095, 280), (1095, 400), (180, 400)], (640, 390))

# ===== Level-1: explode 3.0 Save Note (the process with the most business rules) =====
l1b = Diagram("level1-3", "Level-1 DFD exploding process 3.0 Save Note", 1100, 440)
l1b.process("2.0", "Clean Up Text", 30, 40, 150, 80, ghost=True)
l1b.entity("Student", "Student", 30, 230, 150, 180)
l1b.store("D1", "freeflow-notes", 840, 30, 230)
l1b.process("3.1", "Validate Note", 330, 170, 190, 100, note="BR-01, BR-02, BR-03")
l1b.process("3.2", "Build Note\nRecord", 600, 170, 190, 100)
l1b.process("3.3", "Store Note", 870, 170, 190, 100)
l1b.flow("2.0", "3.1", "Cleaned Text", [(180, 80), (425, 80), (425, 170)], (300, 70))
l1b.flow("Student", "3.1", "Note Details", [(180, 250), (330, 250)], (255, 240))
l1b.flow("3.1", "Student", "Status Message", [(425, 270), (425, 345), (180, 345)], (300, 335))
l1b.flow("3.1", "3.2", "Valid Note", [(520, 220), (600, 220)], (560, 210))
l1b.flow("3.2", "3.3", "New Note\nRecord", [(790, 220), (870, 220)], (830, 200))
l1b.flow("3.3", "D1", "Note Record", [(965, 170), (965, 75)], (975, 122), anchor="start")
l1b.flow("3.3", "Student", "Status Message", [(965, 270), (965, 390), (180, 390)], (570, 380))

DFDS = (ctx, l0, l1a, l1b)
LEVEL1 = (("2.0", l1a), ("3.0", l1b))


# ===== Rule checks =====
def endpoints(flows):
    out = set()
    for src, dst, label, both in flows:
        out.add((src, dst, label))
        if both:
            out.add((dst, src, label))
    return out


def check():
    errors = []
    for d in DFDS:
        kinds = d.nodes
        for src, dst, label, both in d.flows:
            a, b = kinds[src], kinds[dst]
            if a == b and a in ("entity", "store"):
                errors.append(f"{d.name}: '{label}' runs {a} to {b}")
            if {a, b} == {"entity", "store"}:
                errors.append(f"{d.name}: '{label}' runs entity to store")
            if not label.strip():
                errors.append(f"{d.name}: unnamed flow {src}->{dst}")
        flows = endpoints(d.flows)
        for key, kind in kinds.items():
            if kind == "process":
                if not any(s == key for s, _, _ in flows):
                    errors.append(f"{d.name}: {key} has no output (black hole)")
                if not any(t == key for _, t, _ in flows):
                    errors.append(f"{d.name}: {key} has no input (miracle)")

    if any(k == "store" for k in ctx.nodes.values()):
        errors.append("context: has a data store")

    # Level-0 balances with the context diagram: the same named flows cross the system boundary.
    externals = {k for k, v in ctx.nodes.items() if v == "entity"}
    level0_io = {("0" if s not in externals else s, "0" if t not in externals else t, l)
                 for s, t, l in endpoints(l0.flows) if (s in externals) != (t in externals)}
    if endpoints(ctx.flows) != level0_io:
        errors.append(f"Level-0 and context differ: {sorted(endpoints(ctx.flows) ^ level0_io, key=str)}")

    # Each Level-1 balances with its parent, and its numbering continues from the parent.
    for parent, child in LEVEL1:
        own = {k for k, v in child.nodes.items() if v == "process"}
        if any(not k.startswith(parent[0] + ".") for k in own):
            errors.append(f"Level-1 of {parent}: numbering does not continue from the parent")
        l1_io = {(parent if s in own else s, parent if t in own else t, l)
                 for s, t, l in endpoints(child.flows) if (s in own) != (t in own)}
        parent_io = {(s, t, l) for s, t, l in endpoints(l0.flows) if parent in (s, t)}
        if l1_io != parent_io:
            errors.append(f"Level-1 of {parent} differs from its parent: {sorted(l1_io ^ parent_io, key=str)}")

    # Level-0 has 4 to 8 processes.
    count = sum(1 for v in l0.nodes.values() if v == "process")
    if not 4 <= count <= 8:
        errors.append(f"Level-0 has {count} processes; the handout asks for 4 to 8")

    # Every store is read and written by a process.
    flows = endpoints(l0.flows)
    for key, kind in l0.nodes.items():
        if kind == "store":
            if not any(s == key for s, _, _ in flows):
                errors.append(f"{key} is never read")
            if not any(t == key for _, t, _ in flows):
                errors.append(f"{key} is never written")

    # Store names match the localStorage keys in storage.js exactly.
    code = STORAGE_JS.read_text() if STORAGE_JS.exists() else ""
    for d in DFDS:
        for key, name in d.store_names.items():
            if f'"{name}"' not in code:
                errors.append(f"{d.name}: store {key} '{name}' is not a localStorage key in {STORAGE_JS.name}")

    # Every business rule is noted on a Level-0 process, and a Level-1 explodes the process with the most rules.
    rule_ids = sorted(set(re.findall(r'"(BR-\d\d)":', RULES_JS.read_text()))) if RULES_JS.exists() else []
    per_process = {k: set(re.findall(r"BR-\d\d", n)) for k, n in l0.notes.items() if l0.nodes[k] == "process"}
    for rule in rule_ids:
        if not any(rule in ids for ids in per_process.values()):
            errors.append(f"{rule} is not noted on any Level-0 process")
    most = max(len(ids) for ids in per_process.values())
    if not any(len(per_process[parent]) == most for parent, _ in LEVEL1):
        errors.append(f"No Level-1 explodes a process with the most business rules ({most})")
    return errors


# ===== BPM: one discussion post written by voice, start to finish =====
def bpm_svg():
    w, h = 1400, 540
    b, labels = [], []

    def arrow(pts, exception=False):
        path = "M" + " L".join(f"{x} {y}" for x, y in pts)
        color, marker = (ACCENT, "headx") if exception else (INK, "head")
        b.append(f'<path d="{path}" fill="none" stroke="{color}" stroke-width="{2 if exception else 1.5}" marker-end="url(#{marker})"/>')

    def task(x, y, label, tag):
        manual = tag == "manual"
        b.append(f'<rect x="{x}" y="{y}" width="160" height="72" rx="10" fill="{TAN if manual else "#fff"}" stroke="{ACCENT}" stroke-width="1.5"/>')
        b.append(text_lines(x + 80, y + 28, label, 14, weight="bold"))
        b.append(text_lines(x + 80, y + 61, tag, 12, fill=ACCENT))

    for y, lh, name in [(40, 190, "Student"), (230, 290, "FreeFlow Web")]:
        b.append(f'<rect x="20" y="{y}" width="{w - 40}" height="{lh}" fill="{PALE}" stroke="{GREY}"/>')
        b.append(f'<rect x="20" y="{y}" width="36" height="{lh}" fill="{ACCENT}"/>')
        cx, cy = 38, y + lh / 2
        b.append(f'<text x="{cx}" y="{cy}" fill="#fff" font-size="14" font-weight="bold" text-anchor="middle" '
                 f'dominant-baseline="middle" transform="rotate(-90 {cx} {cy})">{name}</text>')

    # Sequence flows first, so shapes sit on top of them.
    arrow([(112, 130), (130, 130)])                          # start -> plan
    arrow([(210, 166), (210, 300)])                          # plan -> capture
    arrow([(290, 336), (360, 336)])                          # capture -> clean
    arrow([(520, 336), (560, 336), (560, 130), (590, 130)])  # clean -> proofread
    arrow([(750, 130), (785, 130)])                          # proofread -> decision
    arrow([(835, 130), (870, 130)])                          # yes -> fix by hand
    arrow([(950, 166), (950, 300)])                          # fix by hand -> save
    arrow([(810, 155), (810, 336), (870, 336)])              # no -> save
    arrow([(1030, 336), (1090, 336)])                        # save -> copy
    arrow([(1170, 300), (1170, 166)])                        # copy -> paste and submit
    arrow([(1250, 130), (1302, 130)])                        # submit -> end
    arrow([(500, 392), (500, 420)], exception=True)          # error boundary event -> show error
    arrow([(360, 456), (210, 456), (210, 372)], exception=True)  # show error -> capture again

    b.append(f'<circle cx="94" cy="130" r="18" fill="#fff" stroke="{INK}" stroke-width="1.5"/>')
    labels.append(text_lines(94, 166, "Post to\nwrite", 12))
    b.append(f'<circle cx="1320" cy="130" r="18" fill="#fff" stroke="{INK}" stroke-width="4"/>')
    labels.append(text_lines(1320, 166, "Post\nsubmitted", 12))

    task(130, 94, "Read the prompt\nand plan the post", "manual")
    task(590, 94, "Proofread the\ncleaned text", "manual")
    task(870, 94, "Fix the words\nby hand", "manual")
    task(1090, 94, "Paste into Canvas\nand submit", "manual")
    task(130, 300, "Capture speech\nor typed text", "system · DFD 1.0")
    task(360, 300, "Clean up\nthe text", "system · DFD 2.0")
    task(360, 420, "Show error\nciting BR-02", "system · DFD 2.0")
    task(870, 300, "Save the note", "system · DFD 3.0")
    task(1090, 300, "Copy the\nnote text", "system · DFD 4.0")

    # Exclusive decision
    b.append(f'<path d="M810 105 L835 130 L810 155 L785 130 z" fill="#fff" stroke="{ACCENT}" stroke-width="1.8"/>')
    labels.append(text_lines(810, 130, "X", 14, weight="bold", fill=ACCENT))
    labels.append(text_lines(810, 78, "Any wrong\nwords?", 13, weight="bold"))
    labels.append(text_lines(852, 118, "Yes", 13, halo=True))
    labels.append(text_lines(820, 220, "No", 13, anchor="start", halo=True))

    # Exception: error boundary event on "Clean up the text"
    b.append(f'<circle cx="500" cy="380" r="12" fill="#fff" stroke="{ACCENT}" stroke-width="1.5"/>')
    b.append(f'<circle cx="500" cy="380" r="9" fill="none" stroke="{ACCENT}" stroke-width="1.5"/>')
    b.append(f'<path d="M497 386 L499.5 378.5 L502 381 L504 374 L501.5 381.5 L499 379 z" fill="{ACCENT}" stroke="{ACCENT}" stroke-width="1"/>')
    labels.append(text_lines(530, 400, "Exception: empty or over\n2,000 words (BR-02)", 12, anchor="start", weight="bold", fill=ACCENT, halo=True))

    # Legend
    b.append(f'<rect x="870" y="440" width="22" height="16" rx="3" fill="{TAN}" stroke="{ACCENT}"/>')
    labels.append(text_lines(900, 448, "manual task (student judgment)", 12, anchor="start"))
    b.append(f'<rect x="870" y="468" width="22" height="16" rx="3" fill="#fff" stroke="{ACCENT}"/>')
    labels.append(text_lines(900, 476, "system task (done with FreeFlow Web; maps to a DFD process)", 12, anchor="start"))
    b.append(f'<path d="M870 498 H892" stroke="{ACCENT}" stroke-width="2"/>')
    labels.append(text_lines(900, 498, "exception path", 12, anchor="start"))

    title = "BPM: writing one discussion post by voice, start to finish"
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" '
        f'aria-label="{title}" font-family="{FONT}"><title>{title}</title>' + MARKERS
        + f'<rect width="{w}" height="{h}" fill="#fff"/>' + "".join(b) + "".join(labels) + "</svg>"
    )


def main():
    errors = check()
    OUT.mkdir(parents=True, exist_ok=True)
    for d in DFDS:
        (OUT / f"{d.name}.svg").write_text(d.svg())
    (OUT / "bpm.svg").write_text(bpm_svg())
    if errors:
        print("DFD rule check FAILED:")
        for e in errors:
            print(" -", e)
        sys.exit(1)
    print("DFD rule check passed: flows, balancing, numbering, process count, data stores, store names and rule notes.")


if __name__ == "__main__":
    main()
