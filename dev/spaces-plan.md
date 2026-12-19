# Spaces and window presentations

A Space is a named collection of work, not an app instance. Switch between Work and Personal on a laptop, or put them on separate displays. Switching, moving or closing the view must not stop a session, change identity, or lose a tab. A profile answers “who am I signed in as?”, a project identifies the work, a Space selects what to show and a window decides where to show it.

## Contracts

- Promote Browser Spaces, keeping IDs, order, active selection, names, icons, colours, favourite and tab references, and optional new-tab profile. Existing Spaces see all projects on upgrade. Support all projects and explicit sets (including an empty set); a project can belong to multiple Spaces. Use canonical project roots, not worktree paths. Removing membership or deleting a Space never deletes work. Offer an all-projects escape hatch.
- Use one Space switcher across Sessions, Browser, Board and Terminal (the four *surfaces*). Support creation, editing, project management, Add/Move to Space, quick switching and opening a Space separately. Keep selections, splits, sidebar state and navigation per Space. Scope project lists, session search, project terminals, board and connected tabs. Inbox stays global; make activity elsewhere discoverable, with a way to search all Spaces and reveal the owning context. Background events never change the foreground Space unprompted.
- Keep one source of truth for sessions, history, browser resources and tasks. A presentation references those resources; it doesn't start another app, restore sessions twice, or run duplicate watchers. A live terminal or WebKit view may have only one host. Initially focus the existing owner when already displayed. Keep browser identity separate: project/session links resolve through the project, generic tabs use the Space preference and existing fallback, favourites retain their profile and moving a tab preserves its identity. Membership grants no access.
- Keep logical presentation independent from NSWindow. One visible presentation per Space at first. Commands target the originating window; application callbacks target their resource owner. Persist open windows and their frames separately from Space state. Closing a window dismisses its presentation, not its work; app shutdown performs shared teardown once. Recover from removed Spaces and missing displays.

## Delivery and parallel ownership

1. Agree interfaces for Space membership and presentation, shared resource lifetime and command routing. Audit singleton assumptions and distinguish application, presentation and window state. Split persistence/migration, window management, presentation and shared services into separate workstreams. One integrator owns changes to shared seams.
2. Ship the single-window path first: migrate Browser Spaces in place, wire global switching, project menus, profile suggestions, filtering, per-Space restoration and navigation. Parallelize sidebar, browser, board/terminal and search/Inbox work against the same contracts.
3. Add simultaneous windows, routing, focus and restoration. Exercise two windows with overlapping project sets, close and reopen them, and relaunch. Review lifecycle and migration independently. Update published docs, merge, check CI and install from the main checkout.
4. Extend membership with opt-in profile/directory rules and consider alternative hosts (tabs or side-by-side presentations) without changing project identity or tying Space lifetime to a window. Don't introduce a second browser-only switcher or duplicate live views.

## Acceptance checks

- Upgrade legacy saved Spaces without losing tabs, favourites, default profiles or project visibility. Round-trip explicit membership, including empty, overlapping and removed projects.
- Switch away and back, retaining selected session, browser selection and layout. Keep running sessions alive and don't mount a terminal or page twice.
- Move or remove a project and a tab without changing credentials or deleting work. Check connected tabs and project links separately from generic new tabs.
- Search locally and globally, follow a notification into the correct Space and confirm background events don't steal focus.
- Use shortcuts in both windows, focus an already open Space, close either window independently, and restart with both open. Verify per-window geometry, selections and shared persistence.
- Run focused native tests, check actual test counts, inspect an isolated app, lint and obtain an independent review before rollout.
