# Crew: first manual test

This script runs one small crew end to end on rafik: a lead and an owner working one item in a scratch project. It assumes the `feat/crew` branch is merged to main at `~/projects/arc`.

The scratch project is an empty git repo under `/tmp`, so no real project is touched. The crew's queue file does go into your real crew directory, `~/docs/org/work/agents/`. The last step removes it.

## Steps

1. Switch your config over first. Follow `~/projects/arc/.private-history/crew-switch/APPLY.md` from the top: it checks the merge, backs up four files, applies the dotfiles patch, copies the replacement files and runs the gate script tests. Quit the old agent-shell crew's members before you start. Then rebuild the dotfiles as `APPLY.md` says and restart Emacs. The rebuild is required, because `~/.config/emacs/personal.el` is a nix-store symlink and the patch changes nothing until it runs. Only `crew-profiles.el` loads live from `~/docs`. Without the rebuild, `arc-crew-directory` stays at its default and step 18 misses the queue file.

2. Confirm the checkout is the loaded copy. Run `M-: (list (locate-library "arc-crew") arc-crew-directory)`. It returns `("/home/scott/projects/arc/arc-crew.el" "/home/scott/docs/org/work/agents/")`.

3. Make the scratch project. Run:

   ```sh
   mkdir /tmp/arc-crew-scratch && git -C /tmp/arc-crew-scratch init
   ```

   The crew takes its project name, `arc-crew-scratch`, from the directory name.

4. Make the owner a pi member, so the test crosses two backends. Run `M-:` and evaluate:

   ```elisp
   (setf (alist-get "owner" arc-crew-roles nil nil #'equal) (plist-put (copy-sequence (cdr (assoc "owner" arc-crew-roles))) :backend "pi"))
   ```

   The lead keeps its default, claude. The setting lasts until Emacs restarts.

5. Start the crew. Run `M-x arc-crew-start`. Answer the directory prompt with `/tmp/arc-crew-scratch/` and the roles prompt with `lead,owner`. Two sessions start. To try a profile instead, run `M-x arc-crew-start-profile` and pick one; this test uses `arc-crew-start` so that no real profile starts.

6. Open the sessions pane with `M-x arc-sessions`. Running it again hides an open pane, so run it once. Under the heading for `arc-crew-scratch` it lists `lead@arc-crew-scratch` and `owner@arc-crew-scratch`, each with the glyph `○` (idle). The other glyphs are `●` working, `◐` needs-you and `✓` done. If a role sets `:model`, the session uses that model, because the crew picks it with the ACP `session/set_config_option` call.

7. Open the lead's chat buffer from the pane with `RET`. Type the text below and press `C-c C-c`:

   ```text
   Create one item for owner@arc-crew-scratch with crew_create. Title: "write hello.txt". Brief: "Run `date` in the shell and put its output in hello.txt in your worktree, then commit it. Hand the item to lead@arc-crew-scratch with one summary line in the form ITEM <id> | HANDED | branch <b> | sha <s> | tests 0p/0f | next: lead review." Then stop.
   ```

   The lead calls `crew_create` and says it made an item. The owner's pane glyph changes to `●`, because the crew nudges an owner when an item arrives.

8. Open the crew queue with `M-x arc-crew-open`, choose `/tmp/arc-crew-scratch/`, and find the item. It is a top-level heading with `:OWNER: owner@arc-crew-scratch`. Once the owner claims it, the keyword is `ACTIVE` and the log has a `claimed by owner@arc-crew-scratch` line. Check that it is `ACTIVE` before the next step.

9. Answer the permission prompt in the owner's chat buffer. A line starting `? ` and ending `[y]es [n]o [a]lways` appears, and the pane glyph is `◐`. Typing in the prompt does not answer it. Move point onto that line with `C-p` and press `y`. The turn then continues. Do not press `a` in this test. If pi never asks, because its tools run without prompts, ask the claude lead in its own chat to "Run `date` in the shell" and answer that prompt the same way. Step 10 then applies only if the lead has an `ACTIVE` item; otherwise skip step 10 and record that.

10. Check the permission log. In the queue file, the owner's item has a log line `permission for owner@arc-crew-scratch: TOOL -> allow`. The crew logs a permission only on the member's `ACTIVE` item, which is why the prompt comes inside the item's own turn.

11. Watch the owner finish. When its turn ends, the item is `HANDED` and a new item for `lead@arc-crew-scratch` appears, carrying the owner's summary line. The lead is nudged. The owner returns to `○`.

12. Test an urgent message at a working member. In the owner's chat buffer, send "Count slowly from 1 to 200, one number per line, then stop." While its pane glyph is `●`, go to the lead's chat and send "Call crew_create for owner@arc-crew-scratch with title urgent test and urgent set to true." The urgent message is steered into the owner's turn, or the turn is cancelled and the message resent. Either way the owner acts on it next.

13. Test an urgent message at a prompt. Wait for the owner to return to `○` first, or the message queues behind the step-12 turn. Then in the owner's chat buffer send "Run `uname -a` in the shell." When the prompt shows and the glyph is `◐`, have the lead create another urgent item for the owner as in step 12. The message waits. It is sent only after you answer the prompt, so the answer is never cancelled. Skip this step and record it if pi shows no prompt.

14. Show the crew list with `M-x arc-crew-list`, choosing `/tmp/arc-crew-scratch/`. It has one row per member with status, item state, title and id. Press `RET` on a row to jump to that member's session.

15. Show the board with `M-x arc-crew-board`, choosing the same project. Only open items show, because the board hides closed rows that have no ref. Press `a` to toggle closed rows, so the first, handed-off item appears. Press `RET` on a row to open it.

16. Check that `crew_gate.py` still reaches Emacs. It has no list command of its own, so make one read-only call through its helper. Run:

    ```sh
    cd ~/docs/org/work/agents/pearl-platform && CREW_AGENT=lead@arc-crew-scratch CREW_PROJECT=/tmp/arc-crew-scratch/ python3 -c "import crew_gate; print(crew_gate.call_emacs('list', {}))"
    ```

    It prints a pair such as `([...], None)`: a non-empty list, because items are open, and no error. It uses the default emacsclient socket; set `CREW_EMACS_SOCKET` to override it. `Could not reach Emacs` means the gate cannot call `arc-crew-rpc`. This needs an Emacs server running in your session.

17. Stop the crew. Run `M-x arc-crew-stop` and choose `/tmp/arc-crew-scratch/`. It asks for no confirmation, and raises a `user-error` while an item is `ACTIVE` or a member is working, at a prompt or holding messages. Then run `C-u M-x arc-crew-stop` to force it. The sessions stay in the pane as `✓` (done).

18. Remove the test's leftovers. Run:

    ```sh
    rm -rf /tmp/arc-crew-scratch && rm ~/docs/org/work/agents/arc-crew-scratch-*.org
    ```

    If `~/docs/org/work/agents/` also holds an `arc-crew-scratch-*.org.archive` file, remove it too.

19. If a step fails, record the step number, the text of any error in `*Messages*`, and the member's chat buffer.

## What this test does not cover

- Recall. Members are not yet told to search ARC.
- A real project profile such as `pearl`. Try that after this test passes.
- The gate's `bundle`, `run`, `bisect` and `finish` commands. Step 16 only checks that the script reaches Emacs.
- Reverting the switch. The revert commands are at the end of `APPLY.md`.

## Verdict

Mark one: pass / fail at step ___.

Note:
