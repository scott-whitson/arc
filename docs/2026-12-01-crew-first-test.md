# Crew: first manual test

This script runs one small crew end to end on rafik: a lead and an owner working one item in a scratch project. It assumes the `feat/crew` branch is merged to main at `~/projects/arc`.

The scratch project is an empty git repo under `/tmp`, so no real project is touched. The crew's queue file does go into your real crew directory, `~/docs/org/work/agents/`. The last step removes it.

## Steps

1. Switch your config over first. Follow `~/projects/arc/.private-history/crew-switch/APPLY.md` from the top: it checks the merge, backs up four files, applies the dotfiles patch, copies the replacement files and runs the gate script tests. Quit the old agent-shell crew's members before you start. When it ends, restart Emacs. No `nixos-rebuild` is needed, because the patched `personal.el` loads ARC and the crew from `~/projects/arc`.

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

6. Open the sessions pane with `M-x arc-sessions`. It lists `lead@arc-crew-scratch` and `owner@arc-crew-scratch`. Each shows status `idle` once its brief is read. If a role sets `:model`, the session shows that model, because the crew picks it with the ACP `session/set_config_option` call.

7. Open the lead's chat buffer from the pane with `RET`. Type the text below and press `C-c C-c`:

   ```text
   Create one item for owner with crew_create. Title: "write hello.txt". Brief: "Create hello.txt in your worktree containing the word hello, commit it, then hand the item to lead with a one-line summary." Then stop.
   ```

   The lead calls `crew_create` and says it made an item. The owner's pane row changes to `working`, because the crew nudges an owner when an item arrives.

8. Open the crew queue with `M-x arc-crew-open`, choose `/tmp/arc-crew-scratch/`, and find the item. It is a top-level heading `PENDING` or `ACTIVE`, with `:OWNER: owner`. The owner claims it, which sets `ACTIVE` and adds a `claimed by owner` log line.

9. Watch the owner finish. When its turn ends, the item is `HANDED` and a new item for `lead` appears, carrying the owner's summary. The lead is nudged. The owner returns to `idle`.

10. Test an urgent message. In the owner's chat buffer, send "Count slowly from 1 to 200, one number per line, then stop." While its pane row shows `working`, go to the lead's chat and send "Call crew_create for owner with title urgent test and urgent set to true." The owner's turn is cancelled and the urgent message is sent next, so its transcript shows the cancelled turn followed by the new message.

11. Test the permission prompt. In the owner's chat buffer ask "Run `date` in the shell." If the agent asks for permission, a line starting `? ` and ending `[y]es [n]o [a]lways` appears, and the pane row shows `needs-you`. Typing in the prompt does not answer it. Move point onto that line with `C-p` and press `y`. The turn then continues. Do not press `a` in this test.

12. Check the urgent rule at a prompt. Make the owner ask for permission again, and before you answer, have the lead send it an urgent message as in step 10. The message waits. It is sent only after you answer the prompt, so the answer is never cancelled.

13. Check the permission log. Run `M-x arc-crew-open` and find the owner's `ACTIVE` item. It has a log line of the form `permission for owner@arc-crew-scratch: TOOL -> allow`.

14. Show the crew list with `M-x arc-crew-list`, choosing `/tmp/arc-crew-scratch/`. It has one row per member with status, item state, title and id. Press `RET` on a row to jump to that member's session.

15. Show the board with `M-x arc-crew-board`, choosing the same project. The items from steps 7 to 12 appear with their state. Press `RET` on one to open it.

16. Check that `crew_gate.py` still reaches Emacs. It has no list command of its own, so make one read-only call through its helper. Run:

    ```sh
    cd ~/docs/org/work/agents/pearl-platform && CREW_AGENT=lead@arc-crew-scratch CREW_PROJECT=/tmp/arc-crew-scratch/ python3 -c "import crew_gate; print(crew_gate.call_emacs('list', {}))"
    ```

    It prints a pair, `([...], None)`: the open items of the scratch crew and no error. `Could not reach Emacs` means the gate cannot call `arc-crew-rpc`. This needs an Emacs server running in your session.

17. Stop the crew. Run `M-x arc-crew-stop`, choose `/tmp/arc-crew-scratch/`, and answer any confirmation. Use `C-u M-x arc-crew-stop` to force it when a member is mid-turn. Both sessions end and leave the pane.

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
