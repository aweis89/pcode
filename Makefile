.DEFAULT_GOAL := help
.PHONY: help install update uninstall run test test-socket test-tmux test-all lint fmt docs docs-serve screenshots screenshot-live icons cache-report shell-report harness-src app app-build app-test app-lock app-patches-checkout app-patches-export app-status app-restart app-prune app-release worktree worktree-merge worktree-remove worktree-clean worktrees clean-merged brew-stats brew-install brew-update brew-uninstall sync release

# Harness lives in the pydantic-ai repo (src/pydantic_ai_harness, docs/harness,
# tests/harness) and ships with each Pydantic AI release.
HARNESS_DIR := tmp/pydantic-ai
HARNESS_URL := https://github.com/pydantic/pydantic-ai.git

help: ## Show available targets
	@grep -hE '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-16s\033[0m %s\n", $$1, $$2}'

# Optional extras to install; `make install EXTRAS=` leaves out claude: models.
EXTRAS ?= claude

install: ## Install `pcode` on PATH (editable: source edits are live)
	@# `uv tool install` ignores uv.lock and resolves afresh, so a new release
	@# (anthropic 2.x once) breaks the global pcode while the tested .venv is
	@# fine. Constraining it to the lock's versions installs what was tested.
	@mkdir -p tmp
	uv export --frozen --no-hashes --no-emit-project --all-extras --all-groups --quiet -o tmp/install-constraints.txt
	uv tool install --python 3.15 --editable '.$(if $(EXTRAS),[$(EXTRAS)])' --reinstall --compile-bytecode --constraints tmp/install-constraints.txt

update: install ## Rebuild the tool env after dependency changes

uninstall: ## Remove the `pcode` command
	uv tool uninstall pcode

run: ## Run from source without installing (make run ARGS="--theme-preview")
	uv run pcode $(ARGS)

test: ## Run the fast suite in parallel (real-tmux regressions skipped)
	uv run pytest -n auto

test-socket: ## Run the fast suite with each session in a host over a socket (tests/socket_transport.py)
	uv run pytest -n auto --transport socket

test-tmux: ## Run only the real-tmux regressions, in parallel
	uv run pytest --tmux -m tmux -n auto

test-all: test test-socket test-tmux ## Run everything: the fast suite in-process and hosted, then the tmux regressions

lint: ## Check formatting and lint rules
	uv run ruff check .
	uv run ruff format --check .
	uv run python scripts/swift_boundaries.py
	uv run python scripts/file_sizes.py

fmt: ## Apply formatting and autofixes
	uv run ruff check --fix .
	uv run ruff format .

docs: ## Build the docs site into site/ (fails on broken links)
	uv run --group docs zensical build --strict

docs-serve: ## Preview the docs site with live reload at http://localhost:8000
	uv run --group docs zensical serve

screenshots: ## Regenerate docs screenshots from scripted scenes (SCENES="tree jobs" for some, ARGS=--iterm for your iTerm2 colors)
	uv run python scripts/screenshots/run.py $(ARGS) $(SCENES)

screenshot-live: ## Play one scene in this terminal to screenshot it yourself (SCENE=diffs)
	uv run python scripts/screenshots/run.py --live $(or $(SCENE),diffs)

icons: ## Browse terminal icon candidates (ARGS="--category thinking --single-cell")
	uv run python scripts/icons.py $(ARGS)

cache-report: ## Report prompt-cache behavior from saved sessions (SESSION=latest|all|<id>)
	uv run python scripts/cache_report.py $(or $(SESSION),latest) $(ARGS)

shell-report: ## Report how the model used the shell tool in saved sessions (SESSION=latest|all|<id>)
	uv run python scripts/shell_report.py $(or $(SESSION),latest) $(ARGS)

harness-src: ## Check out upstream Harness source at the locked Pydantic AI release under tmp/
	@version=$$(awk '/^name = "pydantic-ai-slim"$$/ {getline; gsub(/version = |"/, ""); print; exit}' uv.lock); \
	if [ -z "$$version" ]; then echo 'no locked pydantic-ai-slim in uv.lock' >&2; exit 1; fi; \
	tag="v$$version"; \
	if [ ! -d $(HARNESS_DIR)/.git ]; then git clone --quiet --filter=blob:none --no-checkout $(HARNESS_URL) $(HARNESS_DIR); fi; \
	git -C $(HARNESS_DIR) rev-parse --verify --quiet "$$tag^{commit}" >/dev/null || git -C $(HARNESS_DIR) fetch --quiet origin tag "$$tag"; \
	git -C $(HARNESS_DIR) checkout --quiet --detach "$$tag"; \
	echo "$(HARNESS_DIR) @ $$tag"

# Pcode.app: upstream Ghostty at app/ghostty.lock, plus app/ghostty/patches and
# app/macos (app/scripts/build.sh).
GHOSTTY_URL := https://github.com/ghostty-org/ghostty.git
# Where app-patches-checkout puts the patches as commits: one per checkout,
# since tmp/ is shared by every worktree.
GHOSTTY_PATCHES ?= tmp/ghostty-patches-$(notdir $(CURDIR))

app: ## Build Pcode.app (Release) and install it as builds/current (main checkout only); DEV=1 installs ~/Applications/Pcode Dev.app instead (any checkout)
	app/scripts/build.sh $(if $(filter 1,$(DEV)),--dev)

app-build: ## Build Pcode.app without installing it (any checkout; fast incremental Debug)
	app/scripts/build.sh --no-install

app-test: ## Run Pcode.app's Swift unit tests (any checkout; optional ONLY=PCodeFooTests)
	@app/scripts/build.sh --test -- $(if $(ONLY),$(addprefix -only-testing:PcodeTests/,$(ONLY)),-only-testing:PcodeTests/PCodeCompletionTests -only-testing:PcodeTests/PCodeProjectGroupsCacheTests -only-testing:PcodeTests/PCodeFloatingCardTests -only-testing:PcodeTests/PCodeLaunchTests -only-testing:PcodeTests/PCodePickMatchTests -only-testing:PcodeTests/PCodePickStyleTests -only-testing:PcodeTests/PCodeSyntaxPaletteTests -only-testing:PcodeTests/PCodeSidebarTests -only-testing:PcodeTests/PCodeSidebarAutoHideTests -only-testing:PcodeTests/PCodeNavigationHistoryTests -only-testing:PcodeTests/PCodeNavigationInputTests -only-testing:PcodeTests/PCodeTypographyTests -only-testing:PcodeTests/PCodeThemeTests -only-testing:PcodeTests/PCodeTranscriptTests -only-testing:PcodeTests/PCodeTurnWorkTests -only-testing:PcodeTests/PCodeIncrementalProjectionTests -only-testing:PcodeTests/PCodeToolCardLineCountTests -only-testing:PcodeTests/PCodeBtwDrawerTests -only-testing:PcodeTests/PCodeHostStateTests -only-testing:PcodeTests/PCodePaneStateTests -only-testing:PcodeTests/PCodeInspectorModelsTests -only-testing:PcodeTests/PCodeInspectorFilesStoreTests -only-testing:PcodeTests/PCodeUnreadTests -only-testing:PcodeTests/PCodeDiffParserTests -only-testing:PcodeTests/PCodeSessionChangesStoreTests -only-testing:PcodeTests/PCodeInspectorHistoryReplayTests -only-testing:PcodeTests/PCodeParkedTranscriptTests -only-testing:PcodeTests/PCodeInspectorTabsTests -only-testing:PcodeTests/PCodeAgentOverviewTests -only-testing:PcodeTests/PCodeAgentOverviewCardTests -only-testing:PcodeTests/PCodeInspectorBrowserTests -only-testing:PcodeTests/PCodeGlobalBrowserTests -only-testing:PcodeTests/PCodeBrowserRegistryTests -only-testing:PcodeTests/PCodeBrowserNavigatorTests -only-testing:PcodeTests/PCodeConductorTests -only-testing:PcodeTests/PCodeBrowserDiagnosticsTests -only-testing:PcodeTests/PCodeBrowserTabTests -only-testing:PcodeTests/PCodeBrowserPictureInPictureTests -only-testing:PcodeTests/PCodeBrowserAgentOverlayTests -only-testing:PcodeTests/PCodeBrowserSettingsTests -only-testing:PcodeTests/PCodeProfilesTests -only-testing:PcodeTests/PCodePathMemoTests -only-testing:PcodeTests/PCodeBrowserProfileTrustTests -only-testing:PcodeTests/PCodeBrowserAddressBarTests -only-testing:PcodeTests/PCodeBrowserTitleBarTests -only-testing:PcodeTests/PCodeBrowserViewportTests -only-testing:PcodeTests/PCodeBrowserBriefTests -only-testing:PcodeTests/PCodeBrowserAssistantTests -only-testing:PcodeTests/PCodeBrowserAssistantBackgroundTabTests -only-testing:PcodeTests/PCodeBrowserAssistantConversationTests -only-testing:PcodeTests/PCodeBrowserPageToolsTests -only-testing:PcodeTests/PCodeBrowserPointTests -only-testing:PcodeTests/PCodeBrowserShareTests -only-testing:PcodeTests/PCodeBrowserSplitTests -only-testing:PcodeTests/PCodeBrowserTabSelectionTests -only-testing:PcodeTests/PCodeBrowserExtensionTests -only-testing:PcodeTests/PCodeBrowserIsolationTests -only-testing:PcodeTests/PCodeCredentialProviderTests -only-testing:PcodeTests/PCodeExternalEditorTests -only-testing:PcodeTests/PCodePathLinkTests -only-testing:PcodeTests/PCodeConversationTreeTests -only-testing:PcodeTests/PCodeSessionResultPlacementTests -only-testing:PcodeTests/PCodeSessionResultsTests -only-testing:PcodeTests/PCodeRecordedChangesTests -only-testing:PcodeTests/PCodeActiveAgentsTests -only-testing:PcodeTests/PCodeMenuTests -only-testing:PcodeTests/PCodeKeyboardShortcutsTests -only-testing:PcodeTests/PCodeFileIndexTests -only-testing:PcodeTests/PCodeCommandCatalogTests -only-testing:PcodeTests/PCodePromptHistoryTests -only-testing:PcodeTests/PCodePastedImageTests -only-testing:PcodeTests/PCodeComposerTests -only-testing:PcodeTests/PCodeComposerToolbarLayoutTests -only-testing:PcodeTests/PCodeComposerStripFitTests -only-testing:PcodeTests/PCodeComposerStyleTests -only-testing:PcodeTests/PCodeSendModeTests -only-testing:PcodeTests/PCodeSpeechTests -only-testing:PcodeTests/PCodeClosedSessionComposerTrayTests -only-testing:PcodeTests/PCodeComposerCompactionTests -only-testing:PcodeTests/PCodeInspectorPlanAndWrapTests -only-testing:PcodeTests/PCodeInspectorWorkspaceTests -only-testing:PcodeTests/PCodeChromeTests -only-testing:PcodeTests/PCodeSettingsPreviewTests -only-testing:PcodeTests/PCodeSettingsSearchTests -only-testing:PcodeTests/PCodeComposerViTests -only-testing:PcodeTests/PCodeNativeCommandsTests -only-testing:PcodeTests/PCodeSessionSearchTests -only-testing:PcodeTests/PCodeSearchMatchTests -only-testing:PcodeTests/PCodeSessionForkTests -only-testing:PcodeTests/PCodeLSPTests -only-testing:PcodeTests/PCodeLSPSettingsTests -only-testing:PcodeTests/PCodeLSPCompletionTests -only-testing:PcodeTests/PCodeTaskStoreTests -only-testing:PcodeTests/PCodeWorkTests -only-testing:PcodeTests/PCodeChangeDashboardTests -only-testing:PcodeTests/PCodeGitHubHumanServiceTests -only-testing:PcodeTests/PCodeHumanReviewControlsTests -only-testing:PcodeTests/PCodeInProgressSectionTests -only-testing:PcodeTests/PCodeInProgressViewTests -only-testing:PcodeTests/PCodeReviewViewTests -only-testing:PcodeTests/PCodeScheduleStoreTests -only-testing:PcodeTests/PCodeMotionTests -only-testing:PcodeTests/PCodeAnimationLifecycleTests -only-testing:PcodeTests/PCodeSessionSeedTests -only-testing:PcodeTests/PCodeActivitySpinnerTests -only-testing:PcodeTests/PCodeSpinnerColorCacheTests -only-testing:PcodeTests/PCodeNotificationsTests -only-testing:PcodeTests/PCodeKeepAwakeTests -only-testing:PcodeTests/PCodeUsageEstimateTests -only-testing:PcodeTests/PCodeImplementationRoutingTests -only-testing:PcodeTests/PCodeAgentSettingsTests -only-testing:PcodeTests/PCodeRevealEffectTests -only-testing:PcodeTests/PCodeStreamingDraftTests -only-testing:PcodeTests/PCodeSidebarRowPropsTests -only-testing:PcodeTests/PCodeSidebarStoreTests -only-testing:PcodeTests/PCodeViewObservationTests -only-testing:PcodeTests/PCodeWindowBrowserTests -only-testing:PcodeTests/PCodeSessionDoneTests -only-testing:PcodeTests/PCodeSessionStartTests -only-testing:PcodeTests/PCodeSessionContextTests -only-testing:PcodeTests/PCodeBrowserShortcutTests -only-testing:PcodeTests/PCodeBrowserFixTests -only-testing:PcodeTests/PCodeBrowserPaletteTests -only-testing:PcodeTests/PCodeCommandPaletteTests -only-testing:PcodeTests/PCodeQuickKeysTests -only-testing:PcodeTests/PCodeBrowserSpacesTests -only-testing:PcodeTests/PCodeHangWatchdogTests -only-testing:PcodeTests/PCodeProjectScopeTests -only-testing:PcodeTests/PCodeSpacePresentationTests -only-testing:PcodeTests/PCodeWorkspaceWindowsTests -only-testing:PcodeTests/PCodeBrowserPresentationTests -only-testing:PcodeTests/PCodeSpaceLayoutTests -only-testing:PcodeTests/PCodeSessionLinkRoutingTests -only-testing:PcodeTests/PCodeBrowserAgentActivityTests -only-testing:PcodeTests/PCodeOpenURLServerTests -only-testing:PcodeTests/PCodeBrowserPrintAndPasskeyTests -only-testing:PcodeTests/PCodeBrowserSitePermissionTests -only-testing:PcodeTests/PCodeBrowserAudioTests -only-testing:PcodeTests/PCodeBrowserHistoryTimelineTests -only-testing:PcodeTests/PCodeBrowserBookmarkTests -only-testing:PcodeTests/PCodeBrowserPaletteCommandTests -only-testing:PcodeTests/PCodeBrowserUnloadTests -only-testing:PcodeTests/PCodeGUISandboxAllowlistTests -only-testing:PcodeTests/PCodeGUISandboxGeometryTests -only-testing:PcodeTests/PCodeGUISandboxTreeTests -only-testing:PcodeTests/PCodeGUISandboxLifecycleTests -only-testing:PcodeTests/PCodeGUISandboxLauncherTests -only-testing:PcodeTests/PCodeTestDisplayTests -only-testing:PcodeTests/PCodePeekDigestTests -only-testing:PcodeTests/PCodeTrackedWorkTests -only-testing:PcodeTests/PCodeWorkTypesTests)

app-lock: ## Point app/ghostty.lock at an upstream Ghostty branch, tag or full SHA; the patches must still apply (make app-lock REF=main)
	@ref=$${REF:?usage: make app-lock REF=<upstream branch, tag or full SHA>}; \
	heads=$$(git ls-remote $(GHOSTTY_URL) "refs/heads/$$ref" "refs/tags/$$ref^{}" "refs/tags/$$ref") || { echo 'git ls-remote on upstream failed' >&2; exit 1; }; \
	sha=$$(printf '%s\n' "$$heads" | awk '{ s = s ? s : $$1 } $$2 ~ /\^\{\}$$/ { p = $$1 } END { print p ? p : s }'); \
	case "$$ref" in *[!0-9a-f]*) ;; *) [ $${#ref} = 40 ] && sha=$$ref ;; esac; \
	if [ -z "$$sha" ]; then echo "no branch or tag $$ref upstream (or pass a full commit SHA)" >&2; exit 1; fi; \
	printf '%s\n' "$$sha" > app/ghostty.lock; echo "app/ghostty.lock -> $$sha ($$ref)"

app-patches-checkout: ## Clone upstream at the lock into GHOSTTY_PATCHES with app/ghostty/patches applied as commits, to edit or rebase them
	@dir=$(GHOSTTY_PATCHES); lock=$$(tr -d '[:space:]' < app/ghostty.lock); \
	if [ -e "$$dir" ]; then echo "$$dir exists: export from it, or remove it" >&2; exit 1; fi; \
	git clone --quiet --filter=blob:none --no-checkout $(GHOSTTY_URL) "$$dir" && \
	git -C "$$dir" checkout --quiet -b pcode "$$lock" && \
	git -C "$$dir" config user.name "$$(git config user.name)" && \
	git -C "$$dir" config user.email "$$(git config user.email)" && \
	git -C "$$dir" am --quiet "$(CURDIR)"/app/ghostty/patches/*.patch && \
	echo "$$dir: branch pcode, $$(ls app/ghostty/patches | wc -l | tr -d ' ') patches on $$lock"

app-patches-export: ## Rewrite app/ghostty/patches from GHOSTTY_PATCHES's commits since the lock
	@dir=$(GHOSTTY_PATCHES); lock=$$(tr -d '[:space:]' < app/ghostty.lock); \
	git -C "$$dir" merge-base --is-ancestor "$$lock" HEAD || { echo "$$dir is not on app/ghostty.lock ($$lock); rebase it or run make app-lock" >&2; exit 1; }; \
	git -C "$$dir" diff --quiet HEAD || { echo "$$dir has uncommitted changes: commit them first" >&2; exit 1; }; \
	rm -f app/ghostty/patches/*.patch; \
	git -C "$$dir" format-patch --quiet --zero-commit --no-signature -o "$(CURDIR)/app/ghostty/patches" "$$lock..HEAD" && \
	grep -h '^From: ' app/ghostty/patches/*.patch | sort -u && \
	ls app/ghostty/patches

app-status: ## Show whether running Pcode.app builds are current
	@app/scripts/status.sh

app-restart: ## Quit running Pcode.app builds and reopen builds/current with the same sessions
	app/scripts/restart.sh

app-prune: ## Delete old builds/ bundles, keeping current and any running one (ARGS=--dry-run)
	app/scripts/prune.sh $(ARGS)

app-release: ## Tag origin's master as the next Pcode.app release and push it (BUMP=minor|major, VERSION=x.y.z); CI publishes to Homebrew
	@sh app/scripts/release.sh

worktree: ## Create an isolated worktree under .worktrees/ (make worktree NAME=fix-foo [BASE=ref]); `pcode --worktree` does this per session
	@uv run python -m pcode.worktree new $(NAME) $(if $(BASE),--base $(BASE))

worktree-merge: ## Merge a worktree's branch back into the mainline (make worktree-merge NAME=fix-foo)
	@uv run python -m pcode.worktree merge $(NAME)

worktree-remove: ## Delete a worktree, keeping its branch (make worktree-remove NAME=fix-foo)
	@uv run python -m pcode.worktree remove $(NAME)

worktrees: ## List worktrees
	@uv run python -m pcode.worktree list

worktree-clean: ## Delete every worktree with nothing uncommitted or unmerged, and its branch
	@uv run python -m pcode.worktree clean

sync: ## Set up hooks and identity, then align the mainline with origin (safe after a history rewrite; use instead of git pull there)
	@sh scripts/sync.sh

clean-merged: worktree-clean ## Also delete merged branches left behind, local and on origin (ARGS=--dry-run)
	@sh scripts/clean-merged-branches.sh $(ARGS)

release: ## Tag origin's master, wait for publish, then upgrade Homebrew pcode (BUMP=minor|major, VERSION=x.y.z)
	@sh scripts/release.sh

brew-stats: ## Homebrew downloads per release and in total (installs plus upgrades, not unique users)
	@gh api --paginate repos/aweis89/pcode/releases \
		--jq '.[] | .tag_name as $$tag | .assets[] | select(.name | endswith("-src.tar.gz")) | "\($$tag)\t\(.download_count)"' \
		| awk -F'\t' '{ print; total += $$2 } END { print "total\t" total + 0 }'

brew-install: ## Alternative: install the latest release via Homebrew (ARGS=--HEAD for master)
	brew install $(ARGS) aweis89/tap/pcode

brew-update: ## Upgrade the Homebrew build (ARGS=--fetch-HEAD for a HEAD install)
	brew update
	brew upgrade $(ARGS) aweis89/tap/pcode

brew-uninstall: ## Remove the Homebrew build and tap
	brew uninstall pcode
	brew untap aweis89/tap
