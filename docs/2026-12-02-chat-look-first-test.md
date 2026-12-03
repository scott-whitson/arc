# Chat look: first manual test

This script compares ARC's chat buffer with agent-shell, side by side, on the same prompt. It runs before you switch your keys over. It assumes the `feat/chat-look` branch is merged to main at `~/projects/arc` and loaded in your Emacs.

The scratch project is a small git repo under `/tmp`, so no real project is touched. Every step has an action, an expected result and a verdict line. Fill in the verdict as you go: write pass, fail or a note.

## Steps

1. Confirm the checkout is the loaded copy. Run `M-: (locate-library "arc-chat")`. It returns a path ending in `projects/arc/arc-chat.el`, or `.elc` if compiled. Then run `git -C ~/projects/arc log --oneline -1`. It shows the last commit of `feat/chat-look`, "docs(chat): fix the first-test steps", or a later one. A fast-forward leaves no merge commit.

   Verdict: pass / fail / note:

2. Make the scratch project. Run:

   ```sh
   mkdir /tmp/arc-look-scratch && cd /tmp/arc-look-scratch && git init && printf 'alpha\nbeta\ngamma\n' > notes.txt && git add notes.txt && git -c user.name=t -c user.email=t@t commit -m init
   ```

   Expected: a repo with one committed file, `notes.txt`.

   Verdict: pass / fail / note:

3. Start agent-shell's Claude in the scratch project. Open `/tmp/arc-look-scratch/notes.txt`, then press `C-c C-'`. Agent-shell keeps its own keys, `C-c C-'` and `C-c p`, until you apply `~/projects/arc/.private-history/chat-switch/APPLY.md`, as the "Switching over" section describes.

   Expected: an agent-shell Claude buffer opens.

   Verdict: pass / fail / note:

4. Start an ARC Claude session in the same project. From the same `notes.txt` buffer run `C-u M-x arc-session-new`, choose `claude · default` (or a cached `claude · <model>`), and accept the offered directory. `M-x arc-session-new` without `C-u` starts at once with the agent and model used last, so use it here only when that was Claude.

   Expected: a second chat buffer opens for `/tmp/arc-look-scratch/`. Put the two buffers side by side in two windows.

   Verdict: pass / fail / note:

5. Compare the idle header lines. The ARC header is text style: name, model, thought level, mode, project, context and cost, joined by `➤`. Agent-shell shows the same text-style header. While a turn is running, ARC adds a busy indicator.

   Expected: the same segments in the same order, the same faces, and the same separators. Context and cost may be empty before the first turn.

   Verdict: pass / fail / note:

6. Compare the idle prompt and the busy prompt. Both buffers show a prompt before you type. In step 7 the ARC prompt changes while the agent works.

   Expected: the idle prompts look the same. While busy, ARC's prompt shows `Claude|> ` with a spinning bar, and returns to `Claude> ` when the turn ends. For pi the prompt reads `Pi|> ` and `Pi> `.

   Verdict: pass / fail / note:

7. Send the same prompt to both buffers, one after the other. Type it and press `RET`:

   ```text
   Read notes.txt. Then change the word beta in it to BETA. Then run `date` in the shell and tell me the output.
   ```

   Expected: each agent reads the file, asks permission to edit it, and asks permission to run the command, unless the session mode already allows it. If the mode skips the prompts, switch to a mode that asks (`C-c C-m` in either buffer) and rerun in a fresh scratch file.

   Verdict: pass / fail / note:

8. Compare the blocks. Look at the read, the edit and the command in each buffer.

   Expected: the tool blocks have the same labels, the same status marks, the same colors and the same layout. The edit shows a diff in both.

   Verdict: pass / fail / note:

9. Compare folding. In each buffer put point on a block and press `RET`, `TAB`, `n`, `p`, `<backtab>` and `C-M-u` in turn.

   Expected: `RET` folds or unfolds the block at point, as `mouse-1` does. `TAB` and `n` move to the next item, and `p` moves to the previous item. `<backtab>` also moves to the previous item. `C-M-u` moves to the enclosing item. The ARC buffer behaves as the agent-shell one does.

   Verdict: pass / fail / note:

10. Compare the permission menu with `arc-chat-permission-mode` off. First reset the file with `git -C /tmp/arc-look-scratch checkout notes.txt`, because step 7 already changed `beta`. Then run the step 7 prompt again in each buffer and stop at the permission request.

    Expected: the request shows in the buffer in both. In ARC, `C-c C-p` opens the permission menu. Agent-shell uses its own transient permission menu.

    Verdict: pass / fail / note:

11. Turn on `arc-chat-permission-mode`, which is ARC's replacement for `agent-shell-permission-transient`. Run `M-x arc-chat-permission-mode`, then reset the file again with `git -C /tmp/arc-look-scratch checkout notes.txt` and send the step 7 prompt in the ARC buffer.

    Expected: the menu opens only when the window showing that session's chat buffer is selected. Its keys are `y` to allow once, `!` to allow always, `n` to reject, `v` to view a diff and `q` to defer. While another window is selected, the menu stays closed and the request waits. Selecting the session's window opens it. A typed `y` or `n` in that window answers the request, as with the upstream package. Press `v` and check the diff opens, then answer with `y`.

    Verdict: pass / fail / note:

12. Test queueing. In the ARC buffer send "Count from 1 to 100, one number per line." While it works, type a second prompt and press `RET`.

    Expected: the prompt shows `Claude|> ` while busy. The second prompt is queued, shown as queued in the buffer, and sent when the first turn ends. Repeat in agent-shell and compare how the queue looks.

    Verdict: pass / fail / note:

13. Test steering. Send the counting prompt again. While it runs, type "Stop counting and say done." and press `M-RET`.

    Expected: the text goes into the running turn at once, without waiting for the turn to end, and the agent acts on it. Agent-shell steers with `M-RET` too (`agent-shell-submit-override`) and does the same.

    Verdict: pass / fail / note:

14. Test cancel. Send the counting prompt, queue a second prompt with `RET`, then press `C-c C-c`.

    Expected: the turn stops. Because the queue is not empty, ARC asks whether to send the queued prompt next or keep it. With an empty queue it does not ask.

    Verdict: pass / fail / note:

15. Test completion. At the prompt type `@no` and wait for completions. Then type `/` at the start of a fresh prompt.

    Expected: `@no` offers `notes.txt` and inserts the path. `/` offers the agent's slash commands. Both lists match agent-shell's.

    Verdict: pass / fail / note:

16. Test the other keys in the ARC buffer. Press `C-c C-m` and `C-<tab>` for mode, `C-c C-v` for model, `C-c C-t` for thought level, `C-c C-s` for a config option and `C-c C-o` to switch to the other session buffer. Select some text in the buffer and press `r`.

    Expected: each key opens its menu or changes its setting, and the header updates. `C-c C-o` goes to the other session's buffer. `r` quotes the region into the prompt.

    Verdict: pass / fail / note:

17. Test images. Copy an image to the clipboard and yank it at the ARC prompt. Then put point on the image in the transcript and press `+`, `-` and `0`.

    Expected: the yank saves the image under `/tmp/arc-look-scratch/.arc/screenshots/` and adds an `@` mention of it to the prompt. `+` and `-` scale the image and `0` resets the scale. Run `ls /tmp/arc-look-scratch/.arc/screenshots/` to check the file.

    Verdict: pass / fail / note:

18. Repeat with pi on rafik. Whistle has no `pi-bolt`, so steps 18, 20 and 21 run on rafik only, and step 19 runs on whistle. Start agent-shell's pi with `C-c p` and ARC's pi with `C-u M-x arc-session-new`, choosing `pi · default`, both from `notes.txt`. Then repeat steps 5 to 9 and 12 to 15 with the step 7 prompt.

    Expected: both start and behave as the claude pair did. The busy prompt reads `Pi|> ` instead of `Claude|> `. Pi may skip permission prompts; record that and skip steps 10 and 11 for pi.

    Verdict: pass / fail / note:

19. On whistle, run `C-u M-x arc-session-new`, look at the choices, and quit with `C-g`. Then run `M-: (arc-session-new nil "pi")`.

    Expected: the picker offers no `pi` entry. The `M-:` call refuses at once with ``Cannot start pi: `pi-bolt' is not on PATH (see `arc-session-backends')`` and starts no session.

    Verdict: pass / fail / note:

20. Compare the pi headers. Look at the model and thought level segments in the ARC pi buffer, and change the thought level with `C-c C-t`.

    Expected: the header shows pi's model and thought level, and the change shows at once.

    Verdict: pass / fail / note:

21. Clean up the scratch project. Run:

    ```sh
    rm -rf /tmp/arc-look-scratch
    ```

    Quit the test buffers.

    Verdict: pass / fail / note:

If a step fails, record the step number, the text of any error in `*Messages*`, and a screenshot of both buffers.

## Switching over

When every verdict above is pass, follow `~/projects/arc/.private-history/chat-switch/APPLY.md` from the top. It moves `C-c C-'`, `C-c p` and `s-S-<return>` to `arc-session-new`, so all three start a session with the agent and model used last and `C-u` opens the picker, and turns on `arc-chat-permission-mode`. If any verdict is fail, do not apply it; send the step numbers back.

## What this test does not cover

- Crew sessions. See `docs/2026-12-01-crew-first-test.md`.
- Removal of agent-shell. It stays installed after the switch.
