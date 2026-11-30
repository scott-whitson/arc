# Self-improvement: first manual test

This script runs one small self-improvement session end to end on rafik. It assumes the `feat/self-improvement` branch is merged to main at `~/projects/arc`.

The change it asks for is a docstring edit in `arc-chat.el`. That file is not a retrieval file, so the score gate does not run and the whole test takes a few minutes.

## Steps

1. Load the checkout into the running Emacs without a rebuild. Run `M-:` and evaluate:

   ```elisp
   (progn (add-to-list 'load-path (expand-file-name "~/projects/arc")) (dolist (f (directory-files (expand-file-name "~/projects/arc") t "\\`arc.*\\.el\\'")) (load f nil t)))
   ```

   The checkout is now first on `load-path`, and it shadows the nix-pinned copy. The load lasts until Emacs restarts.

2. Confirm the checkout is the loaded copy. Run `M-: (locate-library "arc")`. It returns `/home/scott/projects/arc/arc.el`.

3. Confirm the checkout is clean. Run `git -C ~/projects/arc status --short`. The output is empty.

4. Confirm the sandbox tool is present. Run `bwrap --version`. It prints a version.

5. Open the sessions pane with `M-x arc-sessions`. It opens on the left. Running the command again hides it.

6. Start a self-improvement session. In the pane, press `I`. Press `C-u I` instead to choose the backend, for example pi, when the default is not wanted.

7. Answer the `Change to ARC: ` prompt with `first test`. The chat buffer `*arc: self: first test*` opens. The pane lists the session under a heading for a new worktree in `~/.cache/arc/self/`.

8. Send a small, safe request. In the chat buffer, type the text below and press `C-c C-c`:

   ```text
   In arc-chat.el, change the docstring of arc-chat-cancel to say "Cancel the agent's current turn." Change nothing else, and do not run the tests.
   ```

9. Answer each permission request on its own line. A request appears in the transcript as a line that starts with `?` and ends with `[y]es [n]o [a]lways`. The keys work only with point on that line, so typing `y` in the prompt inserts a `y` and the turn keeps waiting. Move point up onto the line, with `C-p` or with `C-r [y]es RET`, and press `y`. Then press `M->` to go back to the prompt. Repeat until the turn ends and the session status returns to `idle`.

   Do not press `a` in this test. An "always" answer may make the agent write a settings file into the worktree, and the gate then refuses every proposal as outside the gated tree.

10. Watch the gate. A `proposal to ARC` entry appears and shows `gating (static)…`, then `gating (test)…`. The full suite takes a few minutes.

11. While the gate runs, switch buffers and type. Emacs stays responsive.

12. Read the verdict. The entry ends as `arc-chat.el  static pass · test pass  accepted`, with no score, because `arc-chat.el` is not a retrieval file. The line under it reads `[RET] view diff  [A] apply + reload`.

13. Put point on the entry and press `RET`. The diff opens in `*arc proposal ID/N*`. It changes only the docstring of `arc-chat-cancel`.

14. Go back to the chat buffer, put point on the entry, and press `A`. The session must be `idle`. A notice reads `Applied as SHA and reloaded: arc-chat.el`, and the entry reads `✓ applied as SHA`.

15. Check the commit. Run `git -C ~/projects/arc log -1`. The subject is `self: first test`, and the body has a `Gate: static pass, test pass, score n/a.` line.

16. Check the reload. Run `C-h f arc-chat-cancel`. It shows the new docstring, and no restart was needed.

17. Check the journal. Run `M-x arc-loop-journal`. The newest row has status `applied`.

18. Optional: undo the change. Run `git -C ~/projects/arc revert HEAD`, then `M-x load-file` on `~/projects/arc/arc-chat.el`.

19. If a step fails, record the step number, the verdict line, the note shown under it, and the `*Messages*` buffer.

## Making it permanent

Step 1 lasts until Emacs restarts. The dotfiles change that keeps the checkout first on `load-path` is uncommitted and keeps the nix pin as a fallback.

1. Review it. Run `git -C ~/dotfiles diff -- home/scott/default.nix home/scott/emacs/personal.el`. The diff also contains unrelated uncommitted mu4e work: about 24 comment lines and one bookmark. Review only the hunks that touch arc.

2. Commit or set aside any unrelated uncommitted dotfiles work. `nixos-rebuild switch` activates everything in the tree, not only this change.

3. Run `sudo nixos-rebuild switch --flake ~/dotfiles#rafik`.

4. Restart Emacs.

## What this test does not cover

Pick the second test from these deliberately.

- A retrieval file. It adds the score gate (about 155 s cold) and the reload into the `arc` daemon.
- A proposal that changes an existing test. It is `needs-you`, so it waits for `a` before `A`.
- A reload failure, which reverts the commit and marks the journal row `apply-failed`.

One limit is known and parked:

- Worktrees under `~/.cache/arc/self/` are not cleaned up. Remove one by hand with `git -C ~/projects/arc worktree remove PATH`.

The reload in the `arc` daemon runs `emacsclient` with `--timeout=120`. A daemon that does not answer in 120 seconds fails the apply, and the commit is reverted.

If the checkout moves between the gate and `A`, for example because another self session's proposal was applied, `A` changes nothing. A notice says "The checkout moved since this proposal was gated; end another turn to gate it again", and the next turn that ends gates the same diff again.
