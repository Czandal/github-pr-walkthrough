# pr-walkthrough.nvim

Review GitHub pull requests in Neovim with an AI assistant at hand.

- **One list of what needs you**: open pull requests you created, are assigned to or are asked to review, across all
  repositories.
- **A diff that reads like GitHub's "Files changed" tab**: every file in one buffer, line numbers for both sides,
  syntax highlighting, review comments shown under the lines they belong to, files you can fold and mark as viewed
  (synced with GitHub's "Viewed" checkboxes).
- **Review without leaving the editor**: comment on a line or a range, reply to review threads and resolve them,
  then approve, comment or request changes. Like "Start a review" on GitHub, your comments stay pending until you
  submit the review, so the author gets one notification.
- **An assistant that knows the pull request**: ask Claude Code about any piece of the diff, or use the built-in
  skills (explain, look for bugs, explain every file). Every pull request has one conversation; the diff is sent once
  and follow-up questions reuse it. Flush it to start over.
- **Your local clones are part of it**: files open in your clone at the right line, and the assistant runs inside that
  clone so it can read the surrounding code.

## Requirements

- Neovim 0.10 or newer
- [GitHub CLI](https://cli.github.com) (`gh`), logged in with `gh auth login`
- [Claude Code](https://docs.anthropic.com/claude-code) (`claude`), logged in, for the AI features

Run `:checkhealth pr-walkthrough` to check all three.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "Czandal/github-pr-walkthrough",
  cmd = "PRWalkthrough",
  keys = { { "<leader>gp", "<cmd>PRWalkthrough<cr>", desc = "Pull requests" } },
  opts = {
    repos = { roots = { "~/code" } },
  },
}
```

Any other plugin manager works the same way: put the repository on the runtime path and optionally call
`require("pr-walkthrough").setup({...})`.

## Usage

| Command | What it does |
| --- | --- |
| `:PRWalkthrough` | Open the pull request list |
| `:PRWalkthrough open owner/name#12` | Open a pull request (also takes a URL, or a number in the current repository) |
| `:PRWalkthrough owner/name#12` | Same as `open` |
| `:[range]PRWalkthrough ask` | Ask the assistant about the selection, the hunk under the cursor, or the file |
| `:[range]PRWalkthrough explain` / `bugs` | Run a skill on the selection or hunk |
| `:PRWalkthrough files` | Ask for a short explanation of every changed file |
| `:[range]PRWalkthrough skill [name]` | Run any skill, or pick one |
| `:PRWalkthrough chat` / `flush` | Toggle the AI chat / forget the conversation |
| `:[range]PRWalkthrough comment` | Comment on a line or range of the diff (pending until the review is submitted) |
| `:PRWalkthrough reply` | Reply to the review thread on the line under the cursor |
| `:PRWalkthrough resolve` | Resolve the review thread on the line under the cursor, or unresolve it |
| `:PRWalkthrough review` | Approve, comment or request changes, with the pending comments |
| `:PRWalkthrough merge` | Merge the pull request: squash, merge commit or rebase, then choose whether to delete the source branch |
| `:PRWalkthrough checkout` | Check the pull request out in its local clone (asks first) |
| `:PRWalkthrough refresh` | Reload the current pull request or the list |

### Pull request list

`<CR>` opens a pull request in a new tab, `gx` opens it in the browser, `r` reloads, `q` closes, `?` shows help.

### Pull request view

The left panel shows the pull request, its review state, where its local clone is, and the changed files. The right
window shows the diff.

| Key | Action |
| --- | --- |
| `<CR>` (files panel) | Jump to the file |
| `]f` / `[f` | Next / previous file |
| `]c` / `[c` | Next / previous hunk |
| `za` | Fold or unfold the file under the cursor |
| `x` | Mark the file as viewed, or not viewed, here and on GitHub (folds it and moves on) |
| `gf` | Open the file at this line in the local clone (or fetch it from GitHub) |
| `gd` | Side-by-side diff of the file against the merge base |
| `c` | Comment on the line, or on the visual selection (on a line with a pending comment: edit or delete it) |
| `C` | Reply to the review thread shown under the line |
| `gr` | Resolve the review thread shown under the line, or unresolve it if it is resolved |
| `R` | Submit a review with the pending comments (approve, comment or request changes), list or discard them |
| `M` | Merge: pick squash, merge commit or rebase, then say whether to delete the source branch |
| `o` | Description and conversation |
| `gx` | Open in the browser |
| `r` | Reload |
| `q` | Close the tab |
| `?` | Help |
| `<leader>aa` | Ask the assistant about the selection, hunk or file |
| `<leader>ae` | Explain the selection or hunk |
| `<leader>ab` | Look for bugs in the selection or hunk |
| `<leader>af` | Explain briefly what every file does |
| `<leader>as` | Pick a skill |
| `<leader>ac` | Toggle the chat |
| `<leader>ax` | Flush the AI session |

The AI keys work in visual mode on a selection too. A question asked while an answer is still streaming is queued
and sent when that answer is done. In the chat window: `i` asks a follow-up, `<C-c>` cancels the
answer, `X` flushes the session, `q` closes the chat.

Viewed files are the same as on GitHub: the files you marked as viewed there are folded and checked when the pull
request loads, and `x` saves the change on GitHub too. A file that changed since you viewed it is shown as not viewed,
as on GitHub. If GitHub cannot be reached, `x` still works for this session and a warning says so; a reload keeps
those files as you left them.

Review threads are shown under the line they belong to (a file-level thread under the file header); resolved ones
are marked `✓ resolved`. `C` and `gr` act on the thread under the cursor line and ask which one when the line has
several. Replying shows the thread above the editor; outdated threads, which are not shown in the diff, are answered
on GitHub.

### Pending review

By default a comment is not posted when you write it. It is kept as a draft, shown under its line as
`✎ pending comment`, counted in the files panel and in the file header, and saved on disk so it survives closing the
pull request or Neovim. `R` sends every pending comment together with your verdict and optional message in one
review (`POST /repos/{owner}/{repo}/pulls/{number}/reviews`), so the author is notified once. A "Comment" review needs
no message when it carries pending comments; "Request changes" always does. If GitHub refuses the review, the pending
comments are kept and the editor opens again with your message. `c` on a line that has a pending comment lets you
edit it, delete it or add another one. `R` also lists every pending comment (`Pending comments…`, including those
whose line is no longer in the diff) to edit or delete, and offers to discard them all.

A pending comment remembers the commit and the text of the line(s) it was written on. When the pull request gets new
commits and those lines read the same at the same place, it moves to the new head. Otherwise it stays on its commit:
it is no longer drawn in the diff (which shows other code at that line now), the files panel counts it as on an older
commit, and `Pending comments…` still lists it. One review refers to one commit, so when the pending comments are on
different commits, `R` offers to send those on the current commit and keep the others pending; they can be sent in a
later review (against the commit they were written on) or deleted.

To post every comment right away on its own instead, as "Add single comment" does on GitHub, set
`review = { comment_mode = "single" }`.

Messages (comments, replies, reviews, questions) are written in a floating editor: `<C-s>` (or `<CR>` in normal
mode) submits, `q` or `<Esc>` in normal mode cancels (it asks first when the draft is not empty). If posting fails, the editor
opens again with your text.

## How the assistant works

Each question runs `claude -p` with `--output-format stream-json`, so the answer streams into the chat as it is
written. The first question of a pull request creates a Claude Code session (`--session-id`) and sends the pull
request's title, description, file list and diff. Later questions resume that session (`--resume`) and send only the
question and the selected code, so the context is paid for once. Sessions are stored per pull request and survive
restarts. When the pull request gets new commits, the next question sends the updated diff in the same session.
Flushing forgets the session and its transcript.

If a local clone is found, Claude Code runs in it so it can read the surrounding code. Large diffs are written to a
file the assistant reads on demand instead of being sent inline.

### Safety

Pull request titles, descriptions and diffs are written by other people and go to the model as input, so treat them
as untrusted. The defaults keep the assistant read-only:

- It may use `Read`, `Grep` and `Glob` without asking. `Edit`, `Write`, `NotebookEdit`, `Bash`, `WebFetch` and
  `WebSearch` are denied, which also overrides allow rules in your own `~/.claude/settings.json`. It runs in the
  `dontAsk` permission mode, so any other tool that is not pre-approved is denied instead of waiting for a prompt.
  Allow rules from your user settings still apply to tools that are not on the deny list.
- Shell commands are off by default: even `git log`, `git show` and `git diff` can write files through `--output`.
  To allow them anyway, remove `Bash` from `ai.disallowed_tools` and add rules such as `Bash(git log *)` to
  `ai.allowed_tools`.
- Claude Code loads only your user settings (`--setting-sources user --strict-mcp-config`). After a checkout the
  clone's `.claude/settings.json` (hooks) and `.mcp.json` come from the pull request's author, and print mode skips
  the workspace trust prompt. Set `ai.trust_project = true` to load them anyway.
- The `dontAsk` permission mode needs a recent Claude Code; with an older one set `ai.permission_mode = false`.
- Each answer is stopped after `ai.timeout_ms` (10 minutes), and running answers are stopped when Neovim exits.

The local clone may be on another branch than the pull request. The assistant is told so, and `gf` warns you when the
clone's `HEAD` is not the pull request's head commit. `:PRWalkthrough checkout` runs `gh pr checkout` in the clone
after asking.

## Configuration

Defaults, all optional:

```lua
require("pr-walkthrough").setup({
  gh_cmd = "gh",
  list_limit = 50, -- per search: created, assigned, review requested
  repos = {
    map = {}, -- { ["owner/name"] = "~/code/name" } wins over the scan
    roots = { "~/code", "~/src", "~/projects", "~/dev", "~/git", "~/repos", "~/work" },
    depth = 2, -- how deep below each root to look for clones
  },
  ui = {
    files_width = 40,
    chat_width = 70,
    border = "rounded",
    show_comments = true,
    syntax = true, -- tree-sitter highlighting inside the diff
  },
  review = {
    comment_mode = "pending", -- "single" posts every comment right away on its own
  },
  ai = {
    provider = "claude",
    cmd = "claude",
    model = "sonnet", -- false uses the Claude Code default
    system_prompt = "...", -- the persona, appended to Claude Code's system prompt
    allowed_tools = { "Read", "Grep", "Glob" },
    disallowed_tools = { "Edit", "Write", "NotebookEdit", "Bash", "WebFetch", "WebSearch" },
    permission_mode = "dontAsk", -- false keeps the mode from your Claude Code settings
    trust_project = false, -- load the clone's own .claude settings and .mcp.json
    timeout_ms = 600000,
    extra_args = {}, -- e.g. { "--effort", "low" } or { "--agent", "reviewer" }
    max_inline_diff_chars = 120000,
    stream = true,
    persist = true,
    skills = {
      explain = { desc = "...", scope = "selection", prompt = "..." },
      bugs = { desc = "...", scope = "selection", prompt = "..." },
      files = { desc = "...", scope = "pr", prompt = "..." },
    },
  },
  keymaps = { list = { ... }, pr = { ... }, chat = { ... }, input = { ... } }, -- set a key to false to disable it
})
```

### Skills

A skill is a prompt with a scope. `selection` skills get the visual selection, or the hunk under the cursor, or the
whole file when the cursor is on a file header. `pr` skills get no code; the assistant already has the diff. Add your
own and run them with `<leader>as` or `:PRWalkthrough skill <name>`:

```lua
ai = {
  skills = {
    tests = {
      desc = "Suggest tests for this change",
      scope = "selection",
      prompt = "Which tests would catch a regression in this code? Give them as code.",
    },
    bugs = false, -- remove a built-in skill
  },
}
```

To change the persona, set `ai.system_prompt`. To use your own Claude Code agents or settings, pass them through
`ai.extra_args`, for example `{ "--agent", "reviewer" }` or `{ "--settings", "~/.config/claude/review.json" }`.

### Highlights

All groups link to standard ones and can be overridden: `PrwAdd`, `PrwDelete`, `PrwHunk`, `PrwFileHeader`,
`PrwLineNr`, `PrwComment`, `PrwCommentAuthor`, `PrwPending`, `PrwPendingBody`, `PrwViewed`, `PrwTitle`, `PrwSection`, `PrwRepo`, `PrwMeta`, `PrwInfo`.

## Development

```sh
make test   # headless test suite with fake gh and claude executables (needs nvim on PATH)
make lint   # luacheck and stylua --check
```

## Trade-offs

- Pending comments are kept in Neovim, not as a pending review on GitHub, so they do not show up in the browser
  until the review is submitted, and a pending review started in the browser is not shown here. GitHub allows one
  pending review per person, so while one started in the browser exists it refuses the review sent from here: submit
  or discard that one first (the comments here stay pending).
- Replies to review threads are posted at once (each one notifies the participants); they are not added to the
  pending review.
- In the pull request buffers `gr` resolves threads at once (it does not wait for a second key), so Neovim 0.11's
  built-in `grn`/`grr`/`gra`/`gri` LSP keys are not available there; those buffers have no language server anyway.
  Remap `keymaps.pr.resolve` if you prefer another key.
- Syntax highlighting parses each hunk as a fragment, so constructs cut by a hunk boundary can be coloured imperfectly.
