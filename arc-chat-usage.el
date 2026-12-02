;;; arc-chat-usage.el --- Session usage tracking utilities -*- lexical-binding: t; -*-

;; Copyright (C) 2024 Alvaro Ramirez

;; Author: Alvaro Ramirez https://xenodium.com
;; URL: https://github.com/xenodium/agent-shell

;; This package is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation; either version 3, or (at your option)
;; any later version.

;; This package is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.
;; Copied into ARC from agent-shell 20261120.1305, agent-shell-usage.el, and renamed.

;;; Commentary:
;;
;; Report issues at https://github.com/xenodium/agent-shell/issues
;;
;; ✨ Please support this work https://github.com/sponsors/xenodium ✨

;;; Commentary:
;;
;; Provides session usage tracking functionality for arc.
;;
;; In ARC this file only displays usage.  `arc-session-usage-summary' is
;; the one parser of the agent's usage payloads, so agent-shell's two
;; parsers (`--save-usage' and `--update-usage-from-notification') and
;; the turn-end usage box's option are not copied, and the chat buffer's
;; session stands in for `agent-shell--state'.

;;; Code:

(eval-when-compile
  (require 'cl-lib))
(require 'map)
(require 'arc-faces)
(require 'arc-session)

(defvar arc-chat--session)

(defun arc--session-usage ()
  "Return the chat buffer's session usage in agent-shell's usage shape.
An alist of :context-used, :context-size, :cost-amount and
:cost-currency, read from `arc-session-usage-summary'.  ARC keeps no
token counts, so the token keys agent-shell also has are absent."
  (let ((usage (arc-session-usage-summary arc-chat--session)))
    `((:context-used . ,(plist-get usage :used))
      (:context-size . ,(plist-get usage :size))
      (:cost-amount . ,(plist-get usage :cost))
      (:cost-currency . ,(plist-get usage :currency)))))

(defcustom arc-show-context-usage-indicator 'detailed
  "Whether and how to show the context usage indicator.

When set to t, displays a vertical bar character indicating
fill level.  When set to `detailed', displays a numeric format
like \"➤ 29k/200k (29%%)\".  When nil, no indicator is shown.

Color-coded: green (low), yellow (high), red (critical).
Only appears when the ACP server provides usage information."
  :type '(choice (const :tag "Hidden" nil)
                 (const :tag "Bar" t)
                 (const :tag "Detailed" detailed))
  :group 'arc)

(defcustom arc-show-cost-indicator nil
  "Whether to show the session's cumulative cost in the header.

When non-nil, the header shows the cost reported by the agent, for
example \"$0.42\", after the context usage indicator.  Only appears
once the ACP server reports a cost above zero.

Has no effect when `arc-header-style' is nil or none, since
the cost is not shown in the mode line."
  :type 'boolean
  :group 'arc)

(defun arc--format-number-compact (num)
  "Format NUM compactly with k/m/b suffixes."
  (cond
   ((>= num 1000000000) (format "%.0fb" (/ num 1000000000.0)))
   ((>= num 1000000) (format "%.0fm" (/ num 1000000.0)))
   ((>= num 1000) (format "%.0fk" (/ num 1000.0)))
   (t (format "%d" num))))

(defun arc--usage-has-data-p (usage)
  "Return non-nil if USAGE contains meaningful data.
Checks if any token counts or context size are non-zero."
  (or (> (or (map-elt usage :total-tokens) 0) 0)
      (> (or (map-elt usage :context-size) 0) 0)))

(defun arc-show-usage ()
  "Display current session usage information in the minibuffer.
This is a stub UI function for testing usage tracking before implementing
a more polished presentation method."
  (interactive)
  (unless (derived-mode-p 'arc-chat-mode)
    (error "Not in an arc buffer"))
  (unless (arc--usage-has-data-p (arc--session-usage))
    (error "Usage not available"))
  (message "\n%s\n" (arc--format-usage (arc--session-usage) t)))

(defun arc--format-usage (usage &optional multiline)
  "Format USAGE data as a display string.
USAGE should be an alist/plist with keys for token counts, context, and cost.
When MULTILINE is non-nil, format as right-aligned labeled rows."
  (let ((tokens
         (string-join
          (delq nil
                (list
                 (when (> (or (map-elt usage :input-tokens) 0) 0)
                   (format "%s in" (arc--format-number-compact
                                    (map-elt usage :input-tokens))))
                 (when (> (or (map-elt usage :output-tokens) 0) 0)
                   (format "%s out" (arc--format-number-compact
                                     (map-elt usage :output-tokens))))
                 (when (and (map-elt usage :thought-tokens)
                            (> (map-elt usage :thought-tokens) 0))
                   (format "%s thought" (arc--format-number-compact
                                         (map-elt usage :thought-tokens))))
                 (when (and (map-elt usage :cached-read-tokens)
                            (> (map-elt usage :cached-read-tokens) 0))
                   (format "%s cached" (arc--format-number-compact
                                        (map-elt usage :cached-read-tokens))))))
          " · "))
        (context
         (concat
          (if (> (or (map-elt usage :context-used) 0) 0)
              (arc--format-number-compact (or (map-elt usage :context-used) 0))
            "0")
          "/"
          (if (> (or (map-elt usage :context-size) 0) 0)
              (arc--format-number-compact (or (map-elt usage :context-size) 0))
            "?")
          (if (and (map-elt usage :context-size)
                   (> (map-elt usage :context-size) 0))
              (format " (%.1f%%)" (* 100.0 (/ (float (or (map-elt usage :context-used) 0))
                                              (map-elt usage :context-size))))
            "")))
        (total
         (let ((n (or (map-elt usage :total-tokens) 0)))
           (if (> n 0)
               (format " (%s total)" (arc--format-number-compact n))
             "")))
        (cost (arc--format-cost usage)))
    (if multiline
        (concat
         (propertize " Context: "
                     'face 'arc-secondary
                     'font-lock-face 'arc-secondary)
         context "\n"
         (propertize "  Tokens: "
                     'face 'arc-secondary
                     'font-lock-face 'arc-secondary)
         tokens total "\n"
         (propertize "    Cost: "
                     'face 'arc-secondary
                     'font-lock-face 'arc-secondary)
         cost)
      (concat
       (propertize "Context: "
                   'face 'arc-secondary
                   'font-lock-face 'arc-secondary)
       context " "
       (propertize "Tokens: "
                   'face 'arc-secondary
                   'font-lock-face 'arc-secondary)
       tokens total " "
       (propertize "Cost: "
                   'face 'arc-secondary
                   'font-lock-face 'arc-secondary)
       cost))))

(defun arc--format-cost (usage)
  "Format USAGE's cost as currency followed by amount.

Dollars are the common case, so USD (or no currency at all) renders
as \"$\".  Any other ISO 4217 code is kept as reported.

Amounts round up to the next cent, so a session that spent a
fraction of a cent never reads as free.

For example, :cost-amount 0.4237 with :cost-currency \"USD\" gives
\"$0.43\", with \"CHF\" gives \"CHF 0.43\", :cost-amount 0.000597
gives \"$0.01\", and no cost gives \"$0.00\"."
  (concat (if (member (map-elt usage :cost-currency) '(nil "USD"))
              "$"
            (concat (map-elt usage :cost-currency) " "))
          ;; Back off by a tolerance before rounding up, since an exact
          ;; cent does not survive the scaling: (* 0.07 100) is
          ;; 7.00000000000000089, which would otherwise reach 8 cents.
          (format "%.2f" (/ (ceiling (- (* (or (map-elt usage :cost-amount) 0) 100)
                                        1e-9))
                            100.0))))

(defun arc--cost-indicator ()
  "Return the session's cumulative cost for the header, or nil.

Shown only when `arc-show-cost-indicator' is non-nil and the
ACP server has reported a cost above zero, so agents that never
report cost leave the header unchanged.

For example, a session at 0.4237 USD gives \"$0.42\"."
  (when-let* ((arc-show-cost-indicator)
              (usage (arc--session-usage))
              ((> (or (map-elt usage :cost-amount) 0) 0)))
    (propertize (arc--format-cost usage)
                'face 'arc-secondary
                'help-echo (arc--format-usage usage))))

(defun arc--context-usage-face (percentage)
  "Return the face for context usage at PERCENTAGE.
Green for normal, yellow for warning, red for critical."
  (cond
   ((>= percentage 85) 'arc-error)
   ((>= percentage 60) 'arc-warning)
   (t 'arc-success)))

(defun arc--context-usage-indicator-bar (usage context-used context-size)
  "Return a bar indicator for context USAGE.
CONTEXT-USED and CONTEXT-SIZE are token counts."
  (let* ((percentage (/ (* 100.0 context-used) context-size))
         (indicator (cond
                     ((>= percentage 100) "█")
                     ((>= percentage 87.5) "▇")
                     ((>= percentage 75) "▆")
                     ((>= percentage 62.5) "▅")
                     ((>= percentage 50) "▄")
                     ((>= percentage 37.5) "▃")
                     ((>= percentage 25) "▂")
                     ((> percentage 0) "▁")
                     (t nil))))
    (when indicator
      (propertize indicator
                  'face (arc--context-usage-face percentage)
                  'help-echo (arc--format-usage usage)))))

(defun arc--context-usage-indicator-detailed (usage context-used context-size)
  "Return a detailed indicator for context USAGE.
CONTEXT-USED and CONTEXT-SIZE are token counts.
Format: \"29k/200k (29%)\"."
  (let ((percentage (/ (* 100.0 context-used) context-size)))
    (propertize (format "%s/%s (%.0f%%%%)"
                        (arc--format-number-compact context-used)
                        (arc--format-number-compact context-size)
                        percentage)
                'face (arc--context-usage-face percentage)
                'help-echo (arc--format-usage usage))))

(defun arc--context-usage-indicator ()
  "Return a string indicating context usage percentage.
Dispatches to bar or detailed indicator based on
`arc-show-context-usage-indicator'.
Only returns an indicator if enabled and usage data is available."
  (when-let* ((arc-show-context-usage-indicator)
              ((arc--usage-has-data-p (arc--session-usage)))
              (usage (arc--session-usage))
              (context-used (map-elt usage :context-used))
              (context-size (map-elt usage :context-size))
              ((> context-size 0)))
    (pcase arc-show-context-usage-indicator
      ('detailed
       (arc--context-usage-indicator-detailed usage context-used context-size))
      (_
       (arc--context-usage-indicator-bar usage context-used context-size)))))

(provide 'arc-chat-usage)
;;; arc-chat-usage.el ends here
