;;; agentty-grid-demo.el --- standalone grid render test  -*- lexical-binding: t; -*-
;; M-x load-file this file, then M-x agentty-grid-demo
;; Writes a diagnostic to ~/agentty-demo-dump.txt no matter what happens.

(defvar agentty-grid-demo--dump (expand-file-name "agentty-demo-dump.txt" "~"))

(defun agentty-grid-demo--say (fmt &rest args)
  (write-region (concat (apply #'format fmt args) "\n") nil
                agentty-grid-demo--dump t))

(defun agentty-grid-demo ()
  "Diagnose + render agentty via the grid backend, logging every step."
  (interactive)
  ;; start a fresh dump
  (write-region "=== agentty-grid-demo ===\n" nil agentty-grid-demo--dump)
  (condition-case err
      (let ((dir (expand-file-name "~/.emacs.d/agentty-mode/")))
        (agentty-grid-demo--say "step1: dir=%s exists=%s" dir (file-directory-p dir))
        (agentty-grid-demo--say "step2: grid.el=%s so=%s"
                                (file-exists-p (expand-file-name "agentty-grid.el" dir))
                                (file-exists-p (expand-file-name "agentty-grid.so" dir)))
        (load (expand-file-name "agentty-grid.el" dir) nil t)
        (agentty-grid-demo--say "step3: loaded grid.el; available-p=%s"
                                (ignore-errors (agentty-grid-available-p)))
        (let ((prog (or (executable-find "agentty")
                        "/home/ayush/projects/agentty/build/agentty")))
          (agentty-grid-demo--say "step4: prog=%s exists=%s" prog (file-exists-p prog))
          (let ((buf (get-buffer-create "*agentty-demo*")))
            (switch-to-buffer buf)
            (sit-for 0.1)
            (with-current-buffer buf
              (agentty-grid-mode)
              (let* ((win (get-buffer-window buf))
                     (h (agentty-grid--spawn prog "-w /" "/tmp"
                                             (max 20 (window-body-width win))
                                             (max 4 (window-body-height win)))))
                (setq agentty-grid--handle h
                      agentty-grid--cols (max 20 (window-body-width win))
                      agentty-grid--rows (max 4 (window-body-height win))
                      agentty-grid--live-start nil)
                (agentty-grid-demo--say "step5: win=%sx%s handle=%s alive=%s"
                                        (window-body-width win) (window-body-height win)
                                        h (and h (agentty-grid--alive-p h)))
                ;; poll+paint loop with redisplay
                (dotimes (_ 30)
                  (sit-for 0.1)
                  (when-let ((s (agentty-grid--poll h)))
                    (agentty-grid--paint s)))
                (agentty-grid-demo--say "step6: after 3s buf-lines=%d live-start=%s"
                                        (count-lines (point-min) (point-max))
                                        (and agentty-grid--live-start
                                             (marker-position agentty-grid--live-start)))
                (agentty-grid-demo--say "--- buffer ---\n%s"
                                        (buffer-substring-no-properties
                                         (point-min) (min (point-max) (+ (point-min) 1200)))))))))
    (error (agentty-grid-demo--say "ERROR: %S" err)))
  (message "agentty-grid-demo done -> %s" agentty-grid-demo--dump))

(provide 'agentty-grid-demo)
