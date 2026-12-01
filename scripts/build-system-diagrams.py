#!/usr/bin/env python3
"""Draws the FreeFlow Web DFDs and BPM as SVG, then checks the DFD rules from the same data.

Run from anywhere: python3 scripts/build-system-diagrams.py
Writes docs/system/diagrams/*.svg. Exits non-zero if a rule check fails.

Rules checked (from the course handout):
  - every flow is named; no flow runs entity-to-entity, store-to-store or entity-to-store
  - every process has an input and an output (no black holes, no miracles)
  - the context diagram has no data stores
  - Level-0 balances with the context diagram
  - each Level-1 balances with its parent process on Level-0
  - every data store is read and written by at least one process
  - data store names match the localStorage keys in docs/system/js/storage.js exactly
  - Level-0 has 4 to 8 processes
  - every business rule in docs/system/js/rules.js is noted on a Level-0 process
  - the Level-1 diagrams include the process that enforces the most business rules
It cannot check that labels are noun phrases or anything about the BPM: those are checked by eye.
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
        self.body, self.labels, self.nodes, self.flows = [], [], {}, []

    def entity(self, key, label, x, y, w, h):
        self.nodes[key] = "entity"
        self.body.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" fill="{TAN}" stroke="{ACCENT}" stroke-width="1.5"/>')
        self.body.append(text_lines(x + w / 2, y + h / 2, label, 14, weight="bold"))

    def process(self, key, label, x, y, w, h, note=None, ghost=False):
        """A rounded box with the process number on top. ghost=True draws a neighbour from the parent diagram."""
        self.nodes[key] = "ghost" if ghost else "process"
        self.notes = getattr(self, "notes", {})
        self.notes[key] = note or ""
        dash = ' stroke-dasharray="6 4"' if ghost else ""
        self.body.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="12" fill="#fff" stroke="{ACCENT}" stroke-width="1.5"{dash}/>')
        self.body.append(f'<line x1="{x}" y1="{y + 24}" x2="{x + w}" y2="{y + 24}" stroke="{ACCENT}" stroke-width="1.2"{dash}/>')
        self.body.append(text_lines(x + w / 2, y + 13, key, 13, weight="bold", fill=ACCENT))
        center = y + 24 + (h - 24) / 2 - (9 if note else 0)
        self.body.append(text_lines(x + w / 2, center, label, 14, weight="bold"))
        if note:
            self.body.append(text_lines(x + w / 2, y + h - 13, note, 12, fill=ACCENT))

    def store(self, key, label, x, y, w, h=45):
        """An open-ended data store: the D-number box, then the name between two lines."""
        self.nodes[key] = "store"
        self.store_names = getattr(self, "store_names", {})
        self.store_names[key] = label
        self.body.append(f'<rect x="{x}" y="{y}" width="46" height="{h}" fill="{TAN}" stroke="{ACCENT}" stroke-width="1.5"/>')
        self.body.append(f'<path d="M{x + 46} {y} H{x + w} M{x + 46} {y + h} H{x + w}" stroke="{ACCENT}" stroke-width="1.5" fill="none"/>')
        self.body.append(text_lines(x + 23, y + h / 2, key, 13, weight="bold", fill=ACCENT))
        self.body.append(text_lines(x + 46 + (w - 46) / 2, y + h / 2, label, 14, weight="bold"))

    def flow(self, src, dst, label, pts, at, both=False, anchor="middle", path=None):
        """pts run from src to dst. both=True is a two-way flow (read and write) between a process and a store.
        path, if given, is drawn instead of the straight segments (used for a small hop over a crossing line)."""
        self.flows.append((src, dst, label.replace("\n", " "), both))
        path = path or "M" + " L".join(f"{x} {y}" for x, y in pts)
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


def side_flows(d, entity_x, proc_x, proc_y, items, label_x):
    """Horizontal flows between the Student on the left and one process. items: (label, inbound, y offset)."""
    for label, inbound, dy in items:
        y = proc_y + dy
        at = (label_x, y - 10 - 8 * label.count("\n"))
        if inbound:
            d.flow("Student", d.current, label, [(entity_x, y), (proc_x, y)], at)
        else:
            d.flow(d.current, "Student", label, [(proc_x, y), (entity_x, y)], at)


# ===== Context diagram =====
ctx = Diagram("context", "Context diagram for FreeFlow Web", 900, 640)
ctx.entity("Student", "Student", 30, 60, 130, 560)
ctx.entity("Speech", "Browser Speech\nService", 500, 10, 200, 56)
ctx.process("0", "FreeFlow Web", 470, 120, 260, 500)
CONTEXT_FLOWS = [
    ("Speech", True), ("Typed Text", True), ("Raw Transcript", False), ("Microphone Status", False),
    ("Cleaned Text Preview", False), ("Rule Error Message", False), ("Title, Type and Proofread Text", True),
    ("Save Confirmation", False), ("Note Request", True), ("Matching Notes", False), ("Exported Note Text", False),
    ("Usage Summary", False), ("Reset Request", True), ("Reset Confirmation", False), ("Dictionary Change", True),
    ("Dictionary List", False),
]
for i, (label, inbound) in enumerate(CONTEXT_FLOWS):
    y = 142 + i * 29
    if inbound:
        ctx.flow("Student", "0", label, [(160, y), (470, y)], (315, y - 10))
    else:
        ctx.flow("0", "Student", label, [(470, y), (160, y)], (315, y - 10))
ctx.flow("0", "Speech", "Audio Stream", [(560, 120), (560, 66)], (550, 93), anchor="end")
ctx.flow("Speech", "0", "Recognized Words", [(640, 66), (640, 120)], (650, 93), anchor="start")

# ===== Level-0 DFD =====
l0 = Diagram("level0", "Level-0 DFD for FreeFlow Web", 1040, 1010)
l0.entity("Student", "Student", 30, 50, 120, 936)
l0.entity("Speech", "Browser Speech\nService", 690, 50, 200, 96)
PX, PW, PH = 330, 200, 96
ROWS = {"1.0": 50, "2.0": 190, "3.0": 330, "4.0": 470, "5.0": 610, "6.0": 750, "7.0": 890}
l0.process("1.0", "Capture Speech", PX, ROWS["1.0"], PW, 110)
l0.process("2.0", "Clean Up Text", PX, ROWS["2.0"], PW, PH, note="BR-01, BR-02, BR-05")
l0.process("3.0", "Save Note", PX, ROWS["3.0"], PW, PH, note="BR-01, BR-02, BR-03, BR-05")
l0.process("4.0", "Find, Export and\nDelete Notes", PX, ROWS["4.0"], PW, PH)
l0.process("5.0", "Summarize Usage", PX, ROWS["5.0"], PW, PH, note="BR-06")
l0.process("6.0", "Reset Demo Data", PX, ROWS["6.0"], PW, PH)
l0.process("7.0", "Manage Dictionary", PX, ROWS["7.0"], PW, PH, note="BR-01, BR-04")
l0.store("D1", "freeflow-notes", 680, 590, 230)
l0.store("D2", "freeflow-dictionary", 680, 215, 250)

STUDENT_SIDE = {
    "1.0": [("Speech", True, 18), ("Typed Text", True, 44), ("Raw Transcript", False, 70), ("Microphone Status", False, 96)],
    "2.0": [("Cleaned Text Preview", False, 34), ("Rule Error Message", False, 66)],
    "3.0": [("Title, Type and\nProofread Text", True, 22), ("Save Confirmation", False, 50), ("Rule Error Message", False, 78)],
    "4.0": [("Note Request", True, 22), ("Matching Notes", False, 50), ("Exported Note Text", False, 78)],
    "5.0": [("Usage Summary", False, 50)],
    "6.0": [("Reset Request", True, 34), ("Reset Confirmation", False, 66)],
    "7.0": [("Dictionary Change", True, 22), ("Dictionary List", False, 50), ("Rule Error Message", False, 78)],
}
for key, items in STUDENT_SIDE.items():
    l0.current = key
    side_flows(l0, 150, PX, ROWS[key], items, 240)

l0.flow("1.0", "Speech", "Audio Stream", [(530, 72), (690, 72)], (610, 62))
l0.flow("Speech", "1.0", "Recognized Words", [(690, 104), (530, 104)], (610, 94))
l0.flow("1.0", "2.0", "Raw Transcript", [(430, 160), (430, 190)], (440, 175), anchor="start")
# Transcript Details (raw transcript, spoken word count, mic time) go straight to 3.0. The line hops over Dictionary Entries.
l0.flow("1.0", "3.0", "Transcript Details", [(530, 140), (600, 140), (600, 350), (530, 350)], (608, 300), anchor="start",
        path="M530 140 L600 140 L600 230 A8 8 0 0 1 600 246 L600 350 L530 350")
l0.flow("2.0", "3.0", "Cleaned Draft", [(430, 286), (430, 330)], (440, 308), anchor="start")
l0.flow("D2", "2.0", "Dictionary\nEntries", [(680, 238), (530, 238)], (640, 218))
l0.flow("3.0", "D1", "Note Record", [(530, 378), (860, 378), (860, 590)], (700, 368))
l0.flow("4.0", "D1", "Note Deletion", [(530, 500), (780, 500), (780, 590)], (650, 490))
l0.flow("D1", "4.0", "Note Records", [(720, 590), (720, 540), (530, 540)], (620, 530))
l0.flow("D1", "5.0", "Note Records", [(740, 635), (740, 658), (530, 658)], (630, 648))
l0.flow("6.0", "D1", "Sample Notes", [(530, 780), (860, 780), (860, 635)], (690, 770))
l0.flow("6.0", "D2", "Sample Dictionary", [(530, 816), (970, 816), (970, 250), (930, 250)], (700, 806))
l0.flow("7.0", "D2", "Dictionary Entries", [(530, 938), (1010, 938), (1010, 228), (930, 228)], (720, 928), both=True)

# ===== Level-1: explode 2.0 Clean Up Text (the process that enforces the most business rules) =====
l1a = Diagram("level1-2", "Level-1 DFD exploding process 2.0 Clean Up Text", 1240, 460)
l1a.process("1.0", "Capture Speech", 30, 40, 150, 80, ghost=True)
l1a.entity("Student", "Student", 30, 300, 150, 130)
l1a.store("D2", "freeflow-dictionary", 460, 40, 230)
l1a.process("3.0", "Save Note", 1060, 30, 150, 80, ghost=True)
l1a.process("2.1", "Check Length", 230, 180, 170, 100, note="BR-02")
l1a.process("2.2", "Apply\nDictionary", 490, 180, 170, 100)
l1a.process("2.3", "Remove Fillers\nand Repeats", 750, 180, 170, 100, note="BR-01")
l1a.process("2.4", "Fix Capitals and\nPunctuation", 1010, 180, 170, 100, note="BR-05")
l1a.flow("1.0", "2.1", "Raw Transcript", [(180, 80), (315, 80), (315, 180)], (250, 70))
l1a.flow("2.1", "Student", "Rule Error Message", [(315, 280), (315, 330), (180, 330)], (250, 320))
l1a.flow("2.1", "2.2", "Checked\nTranscript", [(400, 230), (490, 230)], (445, 205))
l1a.flow("D2", "2.2", "Dictionary Entries", [(575, 85), (575, 180)], (585, 132), anchor="start")
l1a.flow("2.2", "2.3", "Corrected\nTranscript", [(660, 230), (750, 230)], (705, 205))
l1a.flow("2.3", "2.4", "Trimmed\nTranscript", [(920, 230), (1010, 230)], (965, 205))
l1a.flow("2.4", "3.0", "Cleaned Draft", [(1135, 180), (1135, 110)], (1145, 145), anchor="start")
l1a.flow("2.4", "Student", "Cleaned Text Preview", [(1095, 280), (1095, 400), (180, 400)], (640, 390))

# ===== Level-1: explode 3.0 Save Note =====
l1b = Diagram("level1-3", "Level-1 DFD exploding process 3.0 Save Note", 1120, 440)
l1b.process("2.0", "Clean Up Text", 30, 40, 150, 80, ghost=True)
l1b.process("1.0", "Capture Speech", 600, 30, 150, 80, ghost=True)
l1b.entity("Student", "Student", 30, 230, 150, 180)
l1b.store("D1", "freeflow-notes", 850, 30, 230)
l1b.process("3.1", "Validate Note\nDetails", 330, 170, 190, 100, note="BR-01, BR-02, BR-03, BR-05")
l1b.process("3.2", "Build Note\nRecord", 600, 170, 190, 100)
l1b.process("3.3", "Store Note", 870, 170, 190, 100)
l1b.flow("2.0", "3.1", "Cleaned Draft", [(180, 80), (425, 80), (425, 170)], (300, 70))
l1b.flow("1.0", "3.2", "Transcript Details", [(675, 110), (675, 170)], (685, 140), anchor="start")
l1b.flow("Student", "3.1", "Title, Type and\nProofread Text", [(180, 250), (330, 250)], (255, 226))
l1b.flow("3.1", "Student", "Rule Error Message", [(425, 270), (425, 345), (180, 345)], (300, 335))
l1b.flow("3.1", "3.2", "Valid Note", [(520, 220), (600, 220)], (560, 210))
l1b.flow("3.2", "3.3", "New Note\nRecord", [(790, 220), (870, 220)], (830, 200))
l1b.flow("3.3", "D1", "Note Record", [(965, 170), (965, 75)], (975, 122), anchor="start")
l1b.flow("3.3", "Student", "Save Confirmation", [(965, 270), (965, 390), (180, 390)], (570, 380))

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

    # Level-0 balances with the context diagram: same flows cross the system boundary.
    externals = {k for k, v in ctx.nodes.items() if v == "entity"}
    context_io = endpoints(ctx.flows)
    level0_io = {("0" if s not in externals else s, "0" if t not in externals else t, l)
                 for s, t, l in endpoints(l0.flows) if (s in externals) != (t in externals)}
    if context_io != level0_io:
        errors.append(f"Level-0 and context differ: {sorted(context_io ^ level0_io, key=str)}")

    # Each Level-1 balances with its parent: the same flows enter and leave the parent process.
    for parent, child in LEVEL1:
        own = {k for k, v in child.nodes.items() if v == "process"}
        bad = [k for k in own if not k.startswith(parent[0] + ".")]
        if bad:
            errors.append(f"Level-1 of {parent}: numbering does not continue from the parent: {bad}")
        l1_io = {(parent if s in own else s, parent if t in own else t, l)
                 for s, t, l in endpoints(child.flows) if (s in own) != (t in own)}
        parent_io = {(s, t, l) for s, t, l in endpoints(l0.flows) if parent in (s, t)}
        if l1_io != parent_io:
            errors.append(f"Level-1 of {parent} differs from its parent: {sorted(l1_io ^ parent_io, key=str)}")

    # Every store is read and written by at least one process.
    flows = endpoints(l0.flows)
    for key, kind in l0.nodes.items():
        if kind == "store":
            if not any(s == key for s, _, _ in flows):
                errors.append(f"{key} is never read")
            if not any(t == key for _, t, _ in flows):
                errors.append(f"{key} is never written")

    # Level-0 has 4 to 8 numbered processes.
    count = sum(1 for v in l0.nodes.values() if v == "process")
    if not 4 <= count <= 8:
        errors.append(f"Level-0 has {count} processes; the handout asks for 4 to 8")

    # Every business rule in rules.js is noted on a Level-0 process, and the Level-1 diagrams
    # include the process that enforces the most rules.
    rule_ids = sorted(set(re.findall(r'"(BR-\d\d)":', RULES_JS.read_text()))) if RULES_JS.exists() else []
    per_process = {k: set(re.findall(r"BR-\d\d", n)) for k, n in l0.notes.items() if l0.nodes[k] == "process"}
    for rule in rule_ids:
        if not any(rule in ids for ids in per_process.values()):
            errors.append(f"{rule} is not noted on any Level-0 process")
    most = max(len(ids) for ids in per_process.values())
    exploded = {parent for parent, _ in LEVEL1}
    if not any(len(per_process[k]) == most for k in exploded):
        errors.append(f"No Level-1 explodes a process with the most business rules ({most})")

    # Store names match the localStorage keys in the code exactly.
    code = STORAGE_JS.read_text() if STORAGE_JS.exists() else ""
    for d in DFDS:
        for key, name in getattr(d, "store_names", {}).items():
            if f'"{name}"' not in code:
                errors.append(f"{d.name}: store {key} '{name}' is not a localStorage key in {STORAGE_JS.name}")
    return errors


# ===== BPM: one discussion post written by voice, start to finish =====
def bpm_svg():
    w, h = 1600, 560
    b, labels = [], []

    def arrow(pts, exception=False):
        """A sequence flow. The exception path is drawn in the accent colour (solid, as BPMN sequence flows are)."""
        path = "M" + " L".join(f"{x} {y}" for x, y in pts)
        color, marker = (ACCENT, "headx") if exception else (INK, "head")
        b.append(f'<path d="{path}" fill="none" stroke="{color}" stroke-width="{2 if exception else 1.5}" marker-end="url(#{marker})"/>')

    def task(x, y, label, tag):
        manual = tag == "manual"
        b.append(f'<rect x="{x}" y="{y}" width="160" height="72" rx="10" fill="{TAN if manual else "#fff"}" stroke="{ACCENT}" stroke-width="1.5"/>')
        b.append(text_lines(x + 80, y + 28, label, 14, weight="bold"))
        b.append(text_lines(x + 80, y + 61, tag, 12, fill=ACCENT))

    for y, lh, name in [(40, 190, "Student"), (230, 310, "FreeFlow Web")]:
        b.append(f'<rect x="20" y="{y}" width="{w - 40}" height="{lh}" fill="{PALE}" stroke="{GREY}"/>')
        b.append(f'<rect x="20" y="{y}" width="36" height="{lh}" fill="{ACCENT}"/>')
        cx, cy = 38, y + lh / 2
        b.append(f'<text x="{cx}" y="{cy}" fill="#fff" font-size="14" font-weight="bold" text-anchor="middle" '
                 f'dominant-baseline="middle" transform="rotate(-90 {cx} {cy})">{name}</text>')

    # Sequence flows first, so shapes sit on top of them.
    arrow([(112, 130), (130, 130)])                         # start -> plan
    arrow([(210, 166), (210, 300)])                         # plan -> capture
    arrow([(290, 336), (360, 336)])                         # capture -> clean
    arrow([(520, 336), (560, 336), (560, 130), (590, 130)])  # clean -> proofread
    arrow([(750, 130), (785, 130)])                         # proofread -> decision
    arrow([(835, 130), (870, 130)])                         # yes -> fix by hand
    arrow([(950, 166), (950, 300)])                         # fix -> add word fix
    arrow([(1030, 336), (1090, 336)])                       # add word fix -> save
    arrow([(810, 155), (810, 420), (1170, 420), (1170, 372)])  # no -> save
    arrow([(1250, 336), (1300, 336)])                       # save -> copy
    arrow([(1380, 300), (1380, 166)])                       # copy -> paste and submit
    arrow([(1460, 130), (1512, 130)])                       # submit -> end
    # Exception path
    arrow([(500, 392), (500, 440)], exception=True)          # error boundary event -> show error
    arrow([(360, 476), (320, 476), (320, 130), (360, 130)], exception=True)  # error -> fix the length
    arrow([(440, 166), (440, 300)], exception=True)          # fix the length -> clean again

    b.append(f'<circle cx="94" cy="130" r="18" fill="#fff" stroke="{INK}" stroke-width="1.5"/>')
    labels.append(text_lines(94, 166, "Post to\nwrite", 12))
    b.append(f'<circle cx="1530" cy="130" r="18" fill="#fff" stroke="{INK}" stroke-width="4"/>')
    labels.append(text_lines(1530, 166, "Post\nsubmitted", 12))

    task(130, 94, "Read the prompt\nand plan the post", "manual")
    task(360, 94, "Fix the draft\nlength", "manual")
    task(590, 94, "Proofread the\ncleaned text", "manual")
    task(870, 94, "Fix the words\nby hand", "manual")
    task(1300, 94, "Paste into Canvas\nand submit", "manual")
    task(130, 300, "Capture speech\nor typed text", "system-supported · DFD 1.0")
    task(360, 300, "Clean up\nthe text", "system-supported · DFD 2.0")
    task(360, 440, "Show error\nciting BR-02", "system-supported · DFD 2.0")
    task(870, 300, "Add a word fix\nfor next time", "system-supported · DFD 7.0")
    task(1090, 300, "Save the note with\ntitle and type", "system-supported · DFD 3.0")
    task(1300, 300, "Copy the\nnote text", "system-supported · DFD 4.0")

    # Exclusive decision
    b.append(f'<path d="M810 105 L835 130 L810 155 L785 130 z" fill="#fff" stroke="{ACCENT}" stroke-width="1.8"/>')
    labels.append(text_lines(810, 130, "X", 14, weight="bold", fill=ACCENT))
    labels.append(text_lines(810, 78, "Any wrong\nwords?", 13, weight="bold"))
    labels.append(text_lines(852, 118, "Yes", 13, halo=True))
    labels.append(text_lines(820, 200, "No", 13, anchor="start", halo=True))

    # Exception: boundary event on "Clean up the text"
    b.append(f'<circle cx="500" cy="380" r="12" fill="#fff" stroke="{ACCENT}" stroke-width="1.5"/>')
    b.append(f'<circle cx="500" cy="380" r="9" fill="none" stroke="{ACCENT}" stroke-width="1.5"/>')
    b.append(f'<path d="M497 386 L499.5 378.5 L502 381 L504 374 L501.5 381.5 L499 379 z" fill="{ACCENT}" stroke="{ACCENT}" stroke-width="1"/>')
    labels.append(text_lines(520, 410, "Exception: empty or over\n2,000 words (BR-02)", 12, anchor="start", weight="bold", fill=ACCENT, halo=True))
    labels.append(text_lines(450, 233, "Retry", 12, anchor="start", fill=ACCENT, halo=True))

    # Legend
    b.append(f'<rect x="1090" y="470" width="22" height="16" rx="3" fill="{TAN}" stroke="{ACCENT}"/>')
    labels.append(text_lines(1120, 478, "manual task (student judgment, no system processing)", 12, anchor="start"))
    b.append(f'<rect x="1090" y="498" width="22" height="16" rx="3" fill="#fff" stroke="{ACCENT}"/>')
    labels.append(text_lines(1120, 506, "system-supported task (maps to a DFD process)", 12, anchor="start"))
    b.append(f'<path d="M1440 506 H1480" stroke="{ACCENT}" stroke-width="2"/>')
    labels.append(text_lines(1488, 506, "exception path", 12, anchor="start"))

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
    print("DFD rule check passed: flows, balancing, numbering, process count, rule notes, data stores and store names.")


if __name__ == "__main__":
    main()
