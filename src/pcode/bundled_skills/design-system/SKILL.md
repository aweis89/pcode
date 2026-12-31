---
name: design-system
description: Write a short DESIGN.md of this project's real colors, type, spacing and components, so mockups and UI changes match it. Use when asked to document or sync the design system, or before mocking up a screen in a project that has no DESIGN.md.
---

# Design system

Write `DESIGN.md` at the root of the project: what someone needs to make a new screen look
like it belongs, taken from the code, in at most 150 lines. It is read before every mockup,
so each line has to earn its place.

## Find the source of truth

Read an existing `DESIGN.md` first and update it, keeping what people wrote by hand. Then look,
in this order, and stop once the look is accounted for. Search for the files; don't read every
component.

1. Tokens: CSS custom properties (`:root`, `@theme`), a Tailwind config, `tokens.json`, theme
   objects in TypeScript, or for native apps the palette, color and font types in Swift or Kotlin.
2. Shared components: buttons, fields, cards, dialogs, tables. Two or three that most screens
   use, chosen by how often they are imported.
3. One or two real screens, for density, alignment and tone. A screenshot helps if one is at hand.

Where the code disagrees with itself, count: give the value used most, and name the other one
under Exceptions. Never fill a gap with a guess. Leave it out, or say it isn't defined.

## What it holds

- **Source:** the files the values came from, and today's commit, so it can be checked later.
- **Tokens:** a CSS block of custom properties with the real values, light and dark, ready to
  paste into a mockup. Convert native colors to hex. Only the ones screens use.
- **Type:** families, the sizes and weights in use, and what each is for.
- **Space and shape:** the spacing scale, radii, borders, shadows, usual control heights.
- **Components:** for each shared one, its file, its variants, and a line on when to use it.
- **Do and don't:** rules the code shows, such as "one filled button per dialog". Each needs an
  example file.
- **Exceptions:** known disagreements.

## Check it

Make one small HTML page using only the token block and the components described (a heading, a
form, a table row, primary and secondary buttons) and show it beside a real screen if you have
one. If it doesn't look like the project, fix `DESIGN.md`, not the page. Keep the page out of
the repository.

Finish with what you left out or couldn't tell.
