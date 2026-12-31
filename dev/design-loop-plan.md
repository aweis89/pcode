# Visuals and the design loop: checklist

What is left of the multimedia plan, plus what we chose to adopt from Claude Design
(December 2026). Tick an item once it is on `master`, tested, and installed with `make app`
where it touches the app.

The aim: an HTML page an agent makes should be something you can point at, adjust and answer
from, not only look at. The page itself stays shut in (`WebPageRules.swift`): no network
beyond the library hosts, no files, and nothing reaches the agent until the user sends it.

## 1. Answer from a page (P0)

- [x] **Point at part of a page.** In the large view, pick an element and add it to the message
      with a note: its selector, tag, text and box, and a picture of it. Several can be added.
- [x] Draw a box instead, for a canvas or a drawing that has no elements to pick.
- [x] **Send a page's settings.** A page can offer its current state (`window.pcodeState()`); a
      button in the large view adds it to the message. One way to offer it, not two.
- [x] Tell the model how to make a page with adjustable settings, and correct the line in
      `agent.py` that says a page can't hand anything back.

## 2. Compare pages (P1)

- [x] `compare` takes `.html` files: Python parser, shared Swift spec, terminal fallback.
- [x] Mac: still pictures in the transcript; the working pages in the large view.
- [x] iPhone: the same.

## 3. The project's own look (P1)

- [x] A skill that reads a project's real styling and writes a short `DESIGN.md`.
- [x] Mockups use that file when there is one.

## 4. A page beside the conversation (P2)

- [x] Show a page live in the Files tab, reloading when the file changes.
- [x] Pointing and settings work there too.

## 5. Backlog

- [x] `af0d1871`: the CI line on the iPhone.
- [x] `af0d1871`: the CI line for sessions in a shared checkout.
- [x] `f3d6ccc3`: light SVG files on white paper on the Mac, as on the iPhone. Reproduce first.

## 6. Gaps from the original multimedia plan

- [x] Give pages Pcode's theme colours, so a mockup can match the window it is shown in.
- [x] Sort a Markdown table by clicking a column heading.
- [x] Click a box in a diagram to ask about it.
- [x] Keep a small set of prompts to judge visuals by, and a way to count them in real sessions:
      [visual-prompts.md](visual-prompts.md) and `make visuals-report`.
- [ ] Count again after a week of use, against the numbers there from before.

## Finishing

- [x] User docs in `docs/` for each change.
- [x] Sub-agent review of the commits, findings addressed.
- [ ] Merged to `master`, CI green, `make app` run from the main checkout.
- [ ] Backlog tasks marked done.

## Known limits

- With unsaved edits in the source, the page in the side panel waits for the conflict to be
  settled before it shows what was saved by someone else.
- A shared checkout's commit shows no CI when the session's own command doesn't prove it made it.

## Decided against

Not to be built unless real use shows a need:

- A `timeline` fence: layout tags and tables cover it.
- A `mockup` wireframe language: raw SVG for still ones, HTML for clickable ones.
- A general registry of live cards the model can call. Live status stays drawn by the app from
  its own data, one card at a time, as the CI line is.
- A calculator or simulation language: HTML pages do this.
- From Claude Design: a separate design mode or canvas editor, handoff bundles, PPTX, Canva and
  Adobe exports, shared cloud design systems, and HTML for still visuals (it was slower and
  looked no better in our own comparison).
