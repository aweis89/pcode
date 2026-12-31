# Visuals and the design loop: checklist

What is left of the multimedia plan, plus what we chose to adopt from Claude Design
(December 2026). Tick an item once it is on `master`, tested, and installed with `make app`
where it touches the app.

The aim: an HTML page an agent makes should be something you can point at, adjust and answer
from, not only look at. The page itself stays shut in (`WebPageRules.swift`): no network
beyond the library hosts, no files, and nothing reaches the agent until the user sends it.

## 1. Answer from a page (P0)

- [ ] **Point at part of a page.** In the large view, pick an element and add it to the message
      with a note: its selector, tag, text and box, and a picture of it. Several can be added.
- [ ] Draw a box instead, for a canvas or a drawing that has no elements to pick.
- [ ] **Send a page's settings.** A page can offer its current state (`window.pcodeState()` or
      controls marked `data-pcode-tweak`); a button in the large view adds it to the message.
- [ ] Tell the model how to make a page with adjustable settings, and correct the line in
      `agent.py` that says a page can't hand anything back.

## 2. Compare pages (P1)

- [ ] `compare` takes `.html` files: Python parser, shared Swift spec, terminal fallback.
- [ ] Mac: still pictures in the transcript; the working pages in the large view.
- [ ] iPhone: the same.

## 3. The project's own look (P1)

- [ ] A skill that reads a project's real styling and writes a short `DESIGN.md`.
- [ ] Mockups use that file when there is one.

## 4. A page beside the conversation (P2)

- [ ] Show a page live in the Files tab, reloading when the file changes.
- [ ] Pointing and settings work there too.

## 5. Backlog

- [ ] `af0d1871`: the CI line on the iPhone.
- [ ] `af0d1871`: the CI line for sessions in a shared checkout.
- [ ] `f3d6ccc3`: light SVG files on white paper on the Mac, as on the iPhone. Reproduce first.

## 6. Gaps from the original multimedia plan

- [ ] Give pages Pcode's theme colours, so a mockup can match the window it is shown in.
- [ ] Sort a Markdown table by clicking a column heading.
- [ ] Click a box in a diagram to ask about it.
- [ ] Check in real sessions whether models use these visuals when they help, and keep a small
      set of prompts to compare against. Needs about a week of use after the above ships.

## Finishing

- [ ] User docs in `docs/` for each change.
- [ ] Sub-agent review of the commits, findings addressed.
- [ ] Merged to `master`, CI green, `make app` run from the main checkout.
- [ ] Backlog tasks marked done.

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
