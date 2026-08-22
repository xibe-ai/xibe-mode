;;; Directory Local Variables for agentty-mode  -*- no-byte-compile: t; -*-
;;; See (info "(emacs) Directory Variables").

((emacs-lisp-mode
  . ((indent-tabs-mode . nil)
     (fill-column . 80)
     (sentence-end-double-space . t)
     ;; Let byte-compile / flycheck find sibling agentty-*.el at the root.
     (flycheck-emacs-lisp-load-path . inherit)))
 (c-mode
  . ((indent-tabs-mode . nil)
     (c-basic-offset . 4)
     (fill-column . 80))))
